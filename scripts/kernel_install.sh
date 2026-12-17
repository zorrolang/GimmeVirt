#!/bin/bash
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

# Install a specified kernel into a running VM, then reboot the VM to
# boot it.
#
# The VM must be running (see "gmv -n <name> -S"). The host accesses
# the VM via ssh with the invoking user's keys (sudo -u $SUDO_USER), so
# the user's public key must be imported into the VM (drop it into
# ssh-keys/ before creating the VM).
#
# Four install ways, one and only one of them must be given:
#   -k|--koji <link>  a koji buildinfo link, or a direct kojipkgs rpm
#                     link. The needed sub-packages of the kernel build
#                     are downloaded and installed by dnf
#   -r|--repo <link>  a dnf repository (a baseurl, or a *.repo file
#                     link), added to the VM, then dnf installs from it
#   -d|--dir <path>   a local directory of kernel rpms: the whole
#                     directory is copied into the VM, the rpms of the
#                     chosen package family are installed by dnf
#   -s|--src <path>   a kernel source directory (with a top level
#                     Makefile): rsync'ed into the VM, compiled there
#                     (build deps are installed first), make install
#
#   -p|--pkg <name>   the rpm package to install for the koji/repo/dir
#                     ways, "kernel" by default. e.g. kernel-debug, or
#                     with a version: kernel-7.4.0-0.rc7.53.fc46 (the
#                     version part is ignored by the koji way)
#
# After the installation, grubby is used to make sure the new kernel
# is the default boot entry (do not trust the dnf/make install
# post-scripts), then the VM is rebooted and uname -r is checked.
#
# Usage: sudo kernel_install.sh <-n|--name virt_name> <-k link|-r link|-d dir|-s dir>
#            [-p|--pkg name] [--once] [--no-reboot] [--timeout <secs>] [-h]

# Make the script runnable from any directory (and through a symlink),
# same as gmv
GMV_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"

. "$GMV_DIR/common/rc"
. "$GMV_DIR/common/require"
. "$GMV_DIR/common/virt"

print_usage()
{
	echo "Usage: $0 <-n|--name virt_name> <-k|--koji link|-r|--repo link|-d|--dir dir|-s|--src dir>"
	echo "       [-p|--pkg name] [--once] [--no-reboot] [--timeout <secs>] [-h]"
	echo
	echo "  -k|--koji <link>  a koji buildinfo link or a direct kojipkgs rpm link"
	echo "  -r|--repo <link>  a dnf repository baseurl or a *.repo file link"
	echo "  -d|--dir <path>   a local directory of kernel rpms"
	echo "  -s|--src <path>   a kernel source directory (built in the VM)"
	echo "  -p|--pkg <name>   the package to install (kernel, kernel-debug, or"
	echo "                    with a version), kernel by default"
	echo "  --once            boot the new kernel once (grub2-reboot)"
	echo "  --no-reboot       only install, don't reboot"
	echo "  --timeout <secs>  how long to wait for the VM after reboot, 600 by default"
	echo "  -h                usage"
}

usage()
{
	# -h/--help (no error message) prints the usage to stdout and
	# exits 0; with an error message everything goes to stderr
	if [ $# -gt 0 ];then
		print_usage >&2
		_fatal "$@" >&2
	fi
	print_usage
	exit 0
}

VIRT_NAME=""
WAY_SOURCE=""
INSTALL_WAY=""
PKG="kernel"
BOOT_ONCE="no"
NO_REBOOT="no"
WAIT_TIMEOUT=600

tmp=/tmp/$$
trap 'rm -rf $tmp.*' EXIT

parsed_opts=$(getopt -n "kernel_install" -o +n:k:r:d:s:p:h \
	-l name:,koji:,repo:,dir:,src:,pkg:,once,no-reboot,timeout:,help -- "$@")
test $? -ne 0 && usage "getopt fails"

eval set -- "$parsed_opts"
while [ $# -gt 0 ]; do
	case "$1" in
	-n|--name)
		VIRT_NAME="$2"
		shift
		;;
	-k|--koji)
		[ -n "$INSTALL_WAY" ] && usage "Conflict options: -k, -r, -d, -s"
		INSTALL_WAY="koji"
		WAY_SOURCE="$2"
		shift
		;;
	-r|--repo)
		[ -n "$INSTALL_WAY" ] && usage "Conflict options: -k, -r, -d, -s"
		INSTALL_WAY="repo"
		WAY_SOURCE="$2"
		shift
		;;
	-d|--dir)
		[ -n "$INSTALL_WAY" ] && usage "Conflict options: -k, -r, -d, -s"
		INSTALL_WAY="dir"
		WAY_SOURCE="$2"
		shift
		;;
	-s|--src)
		[ -n "$INSTALL_WAY" ] && usage "Conflict options: -k, -r, -d, -s"
		INSTALL_WAY="src"
		WAY_SOURCE="$2"
		shift
		;;
	-p|--pkg)
		if ! [[ "$2" =~ ^[A-Za-z0-9._-]+$ ]];then
			usage "Invalid package name: $2"
		fi
		PKG="$2"
		shift
		;;
	--once)
		BOOT_ONCE="yes"
		;;
	--no-reboot)
		NO_REBOOT="yes"
		;;
	--timeout)
		if ! [[ "$2" =~ ^[0-9]+$ ]];then
			usage "Invalid --timeout value: $2"
		fi
		WAIT_TIMEOUT="$2"
		shift
		;;
	-h|--help)
		usage
		;;
	--)
		shift
		break
		;;
	*)
		usage
		;;
	esac
	shift
done
# No arguments are passed through, refuse leftovers silently
[ $# -gt 0 ] && usage "Unknown arguments: $*"

if [ -z "$VIRT_NAME" ];then
	usage "Miss virt name, please use -n option!"
fi
if ! [[ "$VIRT_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]];then
	usage "Invalid virt name \"$VIRT_NAME\"!"
fi
if [ -z "$INSTALL_WAY" ];then
	usage "Miss the kernel source, please use one of -k, -r, -d, -s!"
fi
if [ "$INSTALL_WAY" = "dir" ] && [ ! -d "$WAY_SOURCE" ];then
	usage "Can't find the rpm directory: $WAY_SOURCE"
fi
if [ "$INSTALL_WAY" = "src" ] && [ ! -f "$WAY_SOURCE/Makefile" ];then
	usage "Can't find the kernel source directory (no Makefile): $WAY_SOURCE"
fi
if [ "$INSTALL_WAY" = "koji" ] && ! [[ "$WAY_SOURCE" =~ ^https?:// ]];then
	usage "The koji link must be an http(s) link: $WAY_SOURCE"
fi
if [ "$INSTALL_WAY" = "repo" ] && ! [[ "$WAY_SOURCE" =~ ^https?:// ]];then
	usage "The repo link must be an http(s) link: $WAY_SOURCE"
fi

_require_root_permission
# gawk is used by _virt_ip_list
_require_progs gawk virsh ssh scp
# Only the koji way needs host-side curl (the repo way curls inside
# the VM); the koji and dir ways read the core rpm with rpm -qpl
if [ "$INSTALL_WAY" = "koji" ];then
	_require_progs curl rpm
elif [ "$INSTALL_WAY" = "dir" ];then
	_require_progs rpm
fi

if ! _is_virt_running "$VIRT_NAME";then
	_fatal "$VIRT_NAME is not running, please start it first: gmv -n $VIRT_NAME -S"
fi

# Resolve the ipv4 address, prefer the default network one
pairs=$(_virt_ip_list "$VIRT_NAME")
IP=$(echo "$pairs" | awk '$1 == "default" {print $2; exit}')
[ -z "$IP" ] && IP=$(echo "$pairs" | awk 'NR == 1 {print $2}')
[ -z "$IP" ] && _fatal "Can't get an ipv4 address of $VIRT_NAME"

# Make sure we can talk to the VM at all (it might still be booting)
ssh_waited=0
while ! _ssh_run "root@$IP" true 2>/dev/null;do
	[ $ssh_waited -ge 120 ] && \
		_fatal "Can't ssh to $VIRT_NAME ($IP), make sure your public key is in ssh-keys/"
	sleep 5
	ssh_waited=$((ssh_waited + 5))
done

# parse_pkg
#
# Split $PKG into the package family name (e.g. kernel, kernel-debug)
# and the optional version string (e.g. 7.4.0-0.rc7.53.fc46)
parse_pkg()
{
	FAM=$(echo "$PKG" | sed 's/-[0-9].*//')
	# Strip the family prefix: a regex like ^[^-]*-\([0-9].*\)$ only
	# sees the first dash, it can't parse kernel-debug-<version>
	VERSTR=""
	[ "$FAM" != "$PKG" ] && VERSTR="${PKG#"$FAM-"}"
}

# install_kernel_from_koji
#
# Support both a koji buildinfo link and a direct kojipkgs rpm link:
# resolve the link to the needed sub-packages of the kernel build,
# download them to a temp dir, then install them all by dnf (a koji
# kernel build usually needs several sub-packages, installing a single
# kernel-core rpm would fail on the kernel-modules-core dependency).
install_kernel_from_koji()
{
	parse_pkg
	rm -rf "$tmp.koji" && mkdir -p "$tmp.koji"
	# _scp_run runs as the invoking user, make the temp dir readable
	# for that user (root's umask might be 0077)
	chmod a+rx "$tmp.koji"

	# The rpms actually needed to boot the kernel. A blacklist can't
	# work here: kernel-debuginfo/selftests-internal/uki-virt/doc are
	# gigabytes and selftests often fails to install due to missing
	# dependencies
	local whitelist="^.*/${FAM}(-core|-modules-core|-modules-extra|-modules)?-[0-9]"

	if [[ "$WAY_SOURCE" =~ buildinfo ]];then
		# The buildinfo page lists all rpms of the build with their
		# download links, parse the links of the chosen package
		# family for the arch of the VM (the koji api endpoint is
		# restricted, don't use it)
		local arch
		arch=$(_ssh_run "root@$IP" "uname -m")
		echo "Resolving $WAY_SOURCE for the $arch $FAM rpms ..."
		curl -fsSL --connect-timeout 30 "$WAY_SOURCE" | grep -oE 'href="https?://kojipkgs[^"]*\.rpm"' | \
			sed 's/href="//; s/"$//' | \
			grep "/$arch/" | grep -E "$whitelist" | \
			sort -u > "$tmp.koji"/rpms.list || \
			_fatal "Fail to get the rpm list from $WAY_SOURCE"
		if [ ! -s "$tmp.koji"/rpms.list ];then
			_fatal "No $FAM rpms ($arch) found in $WAY_SOURCE"
		fi
		echo "Downloading the kernel rpms..."
		while read -r url; do
			# Check each rpm: a pipeline after the loop would only
			# see the exit code of the last curl
			curl -fsSL --connect-timeout 30 -o "$tmp.koji/$(basename "$url")" "$url" || \
				_fatal "Fail to download $url"
		done < "$tmp.koji"/rpms.list
	else
		# A direct rpm link: download the whole family from its dir
		local dirurl
		dirurl=$(dirname "$WAY_SOURCE")
		echo "Downloading the $FAM rpms from $dirurl ..."
		curl -fsSL --connect-timeout 30 "$dirurl/" | grep -oE "href=\"[^\"]*\.rpm\"" | \
			sed 's/href="//; s/"$//' | \
			grep -E "^${FAM}(-core|-modules-core|-modules-extra|-modules)?-[0-9]" \
			> "$tmp.koji"/rpms.list || \
			_fatal "Fail to list the rpms of $dirurl"
		while read -r rpm; do
			curl -fsSL --connect-timeout 30 -o "$tmp.koji/$rpm" "$dirurl/$rpm" || \
				_fatal "Fail to download $dirurl/$rpm"
		done < "$tmp.koji"/rpms.list
	fi
	chmod a+r "$tmp.koji"/*.rpm

	# Read the real vmlinuz path from the rpm, not from the rpm
	# filename: debug/64k/rt variants install vmlinuz with a suffix
	# (e.g. 6.12.0-1.fc42.x86_64+debug)
	local core_rpm
	core_rpm=$(ls "$tmp.koji"/${FAM}-core-*.rpm 2>/dev/null | head -1)
	[ -z "$core_rpm" ] && _fatal "Can't find the ${FAM}-core rpm"
	EXPECTED=$(rpm -qpl "$core_rpm" | sed -n 's|^/boot/vmlinuz-||p')
	[ -z "$EXPECTED" ] && _fatal "Can't find the vmlinuz in $core_rpm"

	echo "Copying the rpms to the VM..."
	_ssh_run "root@$IP" "rm -rf /root/gmv-kernel-rpms && mkdir -p /root/gmv-kernel-rpms" || \
		_fatal "Fail to prepare /root/gmv-kernel-rpms in the VM"
	_scp_run "$tmp.koji"/*.rpm "root@$IP:/root/gmv-kernel-rpms/" || \
		_fatal "Fail to copy the rpms to the VM"
	echo "Installing the rpms in the VM..."
	_ssh_run "root@$IP" "dnf install -y --nogpgcheck /root/gmv-kernel-rpms/*.rpm" || \
		_fatal "Fail to install the rpms"
}

# install_kernel_from_repo
#
# Add the dnf repository into the VM (a baseurl, or a *.repo file link),
# then install the chosen package from it.
install_kernel_from_repo()
{
	parse_pkg
	echo "Adding the repo $WAY_SOURCE in the VM..."

	if [[ "$WAY_SOURCE" =~ \.repo$ ]];then
		_ssh_run "root@$IP" "curl -fsSL --connect-timeout 30 -o /etc/yum.repos.d/gmv-kernel.repo $WAY_SOURCE" || \
			_fatal "Fail to add the repo file"
	else
		_ssh_run "root@$IP" "printf '[gmv-kernel]\nname=gmv kernel repo\nbaseurl=$WAY_SOURCE\nenabled=1\ngpgcheck=0\n' \
			> /etc/yum.repos.d/gmv-kernel.repo" || \
			_fatal "Fail to add the repo"
	fi

	# The installed version is unknown before the install, find the new
	# kernel by diffing /boot/vmlinuz-* before/after
	local before
	local after
	before=$(_ssh_run "root@$IP" "ls /boot/vmlinuz-* 2>/dev/null")
	echo "Installing $PKG in the VM..."
	_ssh_run "root@$IP" "dnf install -y --nogpgcheck $PKG" || \
		_fatal "Fail to install $PKG"
	after=$(_ssh_run "root@$IP" "ls /boot/vmlinuz-* 2>/dev/null")
	EXPECTED=$(comm -13 <(echo "$before" | sort) <(echo "$after" | sort) | \
		head -1 | sed 's|.*/vmlinuz-||')
	# Never fall back to picking the newest kernel: that would boot the
	# wrong entry when $PKG is already installed (or is an older one)
	if [ -z "$EXPECTED" ];then
		_fatal "No new vmlinuz found, $PKG might be installed already"
	fi
}

# install_kernel_from_dir
#
# Copy the whole rpm directory into the VM (so all sub-packages are
# available locally), then dnf install the rpms of the chosen package
# family (with the version filter if $PKG has one).
install_kernel_from_dir()
{
	parse_pkg
	echo "Copying $WAY_SOURCE to the VM..."
	_ssh_run "root@$IP" "rm -rf /root/gmv-kernel-rpms && mkdir -p /root/gmv-kernel-rpms" || \
		_fatal "Fail to prepare /root/gmv-kernel-rpms in the VM"
	_scp_run -r "$WAY_SOURCE"/. "root@$IP:/root/gmv-kernel-rpms/" || \
		_fatal "Fail to copy $WAY_SOURCE to the VM"

	# Iterate a glob, not $(ls ...): word splitting would break on
	# spaces in filenames. VERSTR contains dots, match it with -F
	local rpmlist=""
	local r
	for r in "$WAY_SOURCE"/${FAM}-*.rpm; do
		[ -f "$r" ] || continue
		echo "$r" | grep -q "/${FAM}-debug-" && continue
		[ -z "$VERSTR" ] || echo "$r" | grep -q -F -- "$VERSTR" || continue
		rpmlist="$rpmlist /root/gmv-kernel-rpms/$(basename "$r")"
	done
	[ -z "$rpmlist" ] && _fatal "No $PKG rpms found in $WAY_SOURCE"

	echo "Installing the rpms in the VM..."
	_ssh_run "root@$IP" "dnf install -y --nogpgcheck $rpmlist" || \
		_fatal "Fail to install the rpms"
	# Read the real vmlinuz path from the rpm (debug/64k/rt variants
	# install vmlinuz with a suffix, e.g. ...+debug)
	local core_rpm
	core_rpm=$(ls "$WAY_SOURCE"/${FAM}-core-*.rpm 2>/dev/null | \
		grep -F -- "$VERSTR" | head -1)
	[ -z "$core_rpm" ] && _fatal "Can't find the ${FAM}-core rpm in $WAY_SOURCE"
	EXPECTED=$(rpm -qpl "$core_rpm" | sed -n 's|^/boot/vmlinuz-||p')
	[ -z "$EXPECTED" ] && _fatal "Can't find the vmlinuz in $core_rpm"
}

# install_kernel_from_src
#
# rsync the kernel source tree into the VM, install the build deps,
# compile it there (in background, log: /root/kernel-build.log), then
# make install.
install_kernel_from_src()
{
	echo "Syncing $WAY_SOURCE to the VM..."
	# Install the build deps BEFORE the rsync: the default VM image
	# has no rsync installed
	echo "Installing the kernel build dependencies in the VM..."
	_ssh_run "root@$IP" "dnf install -y gcc make flex bison openssl-devel \
		elfutils-libelf-devel dwarves bc perl rsync" || \
		_fatal "Fail to install the build dependencies"
	_ssh_run "root@$IP" "mkdir -p /root/kernel" || \
		_fatal "Fail to prepare /root/kernel in the VM"
	_rsync_run -a \
		--exclude=.git --exclude='*.o' --exclude='*.ko' \
		--exclude='*.a' --exclude='*.cmd' --exclude='*.mod' \
		--exclude='vmlinux' --exclude='System.map' \
		"$WAY_SOURCE"/ "root@$IP:/root/kernel/" || \
		_fatal "Fail to sync the kernel source"
	echo "Building the kernel in the VM (log: /root/kernel-build.log in the VM)..."
	_ssh_run "root@$IP" "cd /root/kernel && rm -f /root/kernel-build.status && \
		nohup bash -c 'if [ ! -f .config ];then \
			cp /boot/config-\$(uname -r) .config; fi && \
			make olddefconfig && make -j\$(nproc) && \
			make modules_install && make install; \
			echo BUILD_DONE_\$?:\$(make kernelrelease) > /root/kernel-build.status' \
			> /root/kernel-build.log 2>&1 < /dev/null &" || \
		_fatal "Fail to start the kernel build"
	while ! _ssh_run "root@$IP" "cat /root/kernel-build.status" 2>/dev/null | \
	      grep -q BUILD_DONE; do
		# Don't wait forever if the VM died during the build
		_is_virt_running "$VIRT_NAME" || \
			_fatal "$VIRT_NAME stopped during the kernel build, check its state"
		sleep 15
	done
	local build_status
	build_status=$(_ssh_run "root@$IP" "cat /root/kernel-build.status")
	echo "$build_status" | grep -q BUILD_DONE_0 || \
		_fatal "The kernel build failed, check /root/kernel-build.log in the VM"
	EXPECTED=$(echo "$build_status" | sed 's/^BUILD_DONE_[0-9]*://')
	echo "The kernel build finished: $EXPECTED"
}

# install_kernel: dispatch by the install way
install_kernel()
{
	case "$INSTALL_WAY" in
	koji)
		install_kernel_from_koji
		;;
	repo)
		install_kernel_from_repo
		;;
	dir)
		install_kernel_from_dir
		;;
	src)
		install_kernel_from_src
		;;
	*)
		_fatal "Unknown $INSTALL_WAY install way!"
		;;
	esac

	# Select the installed kernel by the expected version: every way
	# resolves it explicitly (or fatals), never by picking the newest
	# /boot/vmlinuz-*
	local newest
	newest=/boot/vmlinuz-$EXPECTED
	_ssh_run "root@$IP" "ls $newest" > /dev/null 2>&1 || \
		_fatal "Can't find $newest in the VM, the kernel might not be installed properly"
	echo "Installed kernel: $newest"

	if [ "$BOOT_ONCE" = "yes" ];then
		local title
		local qtitle
		title=$(_ssh_run "root@$IP" "grubby --info=$newest" | sed -n 's/^title="\(.*\)"$/\1/p')
		[ -z "$title" ] && _fatal "Fail to get the grub title of $newest"
		# Quote for the remote shell, a title can contain special
		# characters
		qtitle=$(printf '%q' "$title")
		_ssh_run "root@$IP" "grub2-reboot $qtitle" || \
			_fatal "Fail to set the one-shot boot entry"
		echo "The VM will boot $newest once (grub2-reboot)"
	else
		_ssh_run "root@$IP" "grubby --set-default=$newest" || \
			_fatal "Fail to set $newest as the default kernel"
		# Compare basenames only, grubby renders the path differently
		# depending on the boot layout (e.g. /boot/boot/vmlinuz-x)
		local def
		def=$(_ssh_run "root@$IP" "grubby --default-kernel" 2>/dev/null | sed 's|.*/||')
		if [ "$def" != "$(echo $newest | sed 's|.*/||')" ];then
			echo "Warning: default kernel is $def, not $(echo $newest | sed 's|.*/||')!"
		else
			echo "$newest is the default kernel now"
		fi
	fi
}

install_kernel

if [ "$NO_REBOOT" = "yes" ];then
	echo "$VIRT_NAME has the new kernel installed, reboot it to boot it"
	exit 0
fi

# Reboot the VM, wait for it to come back, then check uname -r
echo "Rebooting $VIRT_NAME ..."
# "ssh reboot" always returns non-zero because sshd is killed
# mid-reboot. That's expected -- do NOT fall back to "virsh reboot":
# an extra ACPI event during the ongoing shutdown races and powers
# the VM off. The wait loop below reports a real failure anyway.
# Record the boot id first: the sshd of the old kernel might still be
# up for a while, connecting to it would report the OLD kernel as a
# false failure
old_boot_id=$(_ssh_run "root@$IP" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null)
_ssh_run "root@$IP" "reboot" 2>/dev/null || true
sleep 5

expected="$EXPECTED"
got=""
waited=0
restarted=no
while [ "$waited" -lt "$WAIT_TIMEOUT" ];do
	sleep 5
	waited=$((waited + 5))
	# Some guests power off instead of rebooting when the reboot
	# comes right after a kernel install. The goal is booting the
	# new kernel, so just start the domain again if that happens
	if ! _is_virt_running "$VIRT_NAME" && [ "$restarted" = "no" ];then
		echo "The guest powered off instead of rebooting, starting it..."
		$VIRSH_PROG start "$VIRT_NAME" > /dev/null 2>&1
		restarted=yes
		continue
	fi
	# Only trust a connection after the guest really rebooted (new
	# boot id), never a stale sshd of the old kernel
	if new_boot_id=$(_ssh_run "root@$IP" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null) && \
	   [ -n "$new_boot_id" ] && [ "$new_boot_id" != "$old_boot_id" ];then
		got=$(_ssh_run "root@$IP" "uname -r" 2>/dev/null)
		break
	fi
done

if [ -z "$got" ];then
	_fatal "$VIRT_NAME didn't come back in ${WAIT_TIMEOUT}s, check its serial log: /var/log/gmv/${VIRT_NAME}/dmesg.log"
fi
if [ -n "$expected" ] && [ "$got" != "$expected" ];then
	_fatal "$VIRT_NAME is running $got, not the expected $expected!"
fi
echo "$VIRT_NAME is running the new kernel: $got"
exit 0
