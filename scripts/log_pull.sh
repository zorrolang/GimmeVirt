#!/bin/bash
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

# Pull files out of a virt into its log directory on the host. The
# rescue path for when the guest can't push its logs out by itself
# (dead network, hung userspace, or the VM is already shut off): no
# guest cooperation is needed, the guest filesystems are read with
# libguestfs (guestfish). The VM must be shut off: qemu holds a write
# lock on the images of a running VM, which guestfs can't share. A
# hung VM has to be destroyed to recover anyway -- its logs stay on
# disk and can be pulled right after.
#
# Usage: sudo scripts/log_pull.sh [-d|--log-dir dir] <virt_name> <guest-file> [<guest-file>...]
# e.g.   $ sudo ./scripts/log_pull.sh myvirt /var/log/messages
#        $ sudo ./scripts/log_pull.sh -d /data/myvirt-logs myvirt /var/lib/xfstests/results
#
# Note: a path which is a symlink to a DIRECTORY can't be resolved
# (guestfs can't copy-out a symlink source), pass the resolved target
# path for it.

# Make the script runnable from any directory (and through a symlink),
# same as gmv
GMV_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"

. "$GMV_DIR/common/rc"
. "$GMV_DIR/common/require"
. "$GMV_DIR/common/virt"

usage()
{
	# -h/--help (no error message) prints the usage to stdout and
	# exits 0; with an error message everything goes to stderr
	if [ $# -gt 0 ];then
		echo "Usage: $0 [-d|--log-dir dir] <virt_name> <guest-file> [<guest-file>...]" >&2
		_fatal "$@" >&2
	fi
	echo "Usage: $0 [-d|--log-dir dir] <virt_name> <guest-file> [<guest-file>...]"
	exit 0
}

# Note: the '+' prefix in getopt's option string preserves the same
# behavior as gmv: option parsing stops at the first non-option arg,
# so the options must come before the virt name
parsed_opts=$(getopt -n "log_pull" -o +"d:h" -l "log-dir:,help" -- "$@")
test $? -ne 0 && usage "getopt fails"
eval set -- "$parsed_opts"

logdir=""
while [ $# -gt 0 ];do
	case "$1" in
	-d|--log-dir)
		logdir="$2"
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

[ $# -lt 2 ] && usage "Miss a virt name or guest file(s)!"
name=$1
shift
for p in "$@";do
	# guestfish path arguments must be absolute, a relative path
	# would abort the whole probe session
	[[ "$p" = /* ]] || usage "Guest path must be absolute: $p"
done
# Only allow libvirt-style names (start with a letter or digit), same
# rule as gmv
if ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]];then
	usage "Invalid virt name \"$name\", must start with a letter or digit, only [A-Za-z0-9._-] is allowed!"
fi

_require_root_permission
_require_progs virsh guestfish

# qemu holds a write lock on the disk images of a running VM, guestfs
# can't open them (not even read-only). Shut the VM off first -- a
# hung VM has to be destroyed to recover anyway, its logs stay on
# disk. If the network of the VM is fine, pulling over ssh is always
# the better choice.
if _is_virt_running "$name";then
	_fatal "$name is running. Shut it off first (virsh shutdown/destroy) and retry, or pull the files over ssh"
fi
_is_virt_exist "$name" || _fatal "$name does not exist!"

# Pass 1: probe the type of each path (3 booleans per path, in the
# guestfs chroot). is-file/is-dir/is-symlink never abort the session,
# not even on missing paths
probe_out=$(for p in "$@";do
	echo "is-file \"$p\""
	echo "is-dir \"$p\""
	echo "is-symlink \"$p\""
done | $GUESTFISH_PROG --ro -i -d "$name") || \
	_fatal "Fail to inspect the guest filesystems"

[ -z "$logdir" ] && logdir="/var/log/gmv/$name"
# Never write the .gmv-log marker into a pre-existing directory: gmv
# only wipes marked dirs on --overwrite, marking a random dir would
# defeat that protection
if [ -e "$logdir" ] && [ ! -d "$logdir" ];then
	_fatal "$logdir exists and is not a directory!"
fi
existed=no
[ -d "$logdir" ] && existed=yes
mkdir -p "$logdir" || _fatal "Can't create log dir: $logdir"
# Mark a newly created dir as a gmv log dir, so a later
# "gmv --overwrite" knows it's safe to wipe
[ "$existed" = "no" ] && echo "$name $(date '+%F %T')" > "$logdir/.gmv-log"

# Pass 2: build the pull commands per path:
#  - regular file or symlink-to-file: download (follows the symlink)
#  - directory: copy-out (recursive)
#  - all false: the path doesn't exist in the VM (warn, pull the
#    rest, exit non-zero at the end)
pulls=()
missing=""
i=0
for p in "$@";do
	is_file=$(sed -n "$((i*3+1))p" <<<"$probe_out")
	is_dir=$(sed -n "$((i*3+2))p" <<<"$probe_out")
	is_sym=$(sed -n "$((i*3+3))p" <<<"$probe_out")
	if [ "$is_file" = "true" ];then
		pulls+=("download \"$p\" \"$logdir/$(basename "$p")\"")
	elif [ "$is_dir" = "true" ];then
		pulls+=("copy-out \"$p\" \"$logdir\"")
	elif [ "$is_sym" = "true" ];then
		# download follows symlinks, copy-out doesn't: resolve the
		# target first and probe its type. A dangling symlink
		# fails the realpath and is warned instead of aborting
		# Note: guestfish takes the command as separate argv, a
		# single "realpath \"$p\"" string would just print the usage
		resolved=$($GUESTFISH_PROG --ro -i -d "$name" realpath "$p" 2>/dev/null) || {
			echo "Warning: \"$p\" is a dangling symlink in $name" >&2
			missing="yes"
			i=$((i+1))
			continue
		}
		rfile=$($GUESTFISH_PROG --ro -i -d "$name" is-file "$resolved" 2>/dev/null)
		if [ "$rfile" = "true" ];then
			pulls+=("download \"$resolved\" \"$logdir/$(basename "$p")\"")
		else
			pulls+=("copy-out \"$resolved\" \"$logdir\"")
		fi
	else
		echo "Warning: \"$p\" doesn't exist in $name" >&2
		missing="yes"
	fi
	i=$((i+1))
done

if [ -n "$missing" ] && [ ${#pulls[@]} -eq 0 ];then
	_fatal "Nothing to pull, check the guest paths"
fi

printf '%s\n' "${pulls[@]}" | $GUESTFISH_PROG --ro -i -d "$name" || \
	_fatal "Fail to pull the files from $name"

[ -n "$missing" ] && exit 1
exit 0
