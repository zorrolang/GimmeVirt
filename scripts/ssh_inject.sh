#!/bin/bash
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

# Inject all ssh keys in $SSH_KEY_DIR into a qcow2 disk image offline,
# via virt-customize (libguestfs). Useful to add/update keys of an
# existing VM without recreating it, or to prepare an image before its
# first boot. The VM owning the image must be SHUT OFF first, injecting
# into the disk of a running VM would corrupt it.
#
# The host must be able to inspect the image filesystems: it needs the
# guestfs tools and the filesystem support of the image.
#
# Usage: sudo ssh_inject.sh <qcow2> [--user <name>] [-h]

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
		echo "Usage: $0 <qcow2> [--user <name>] [-h]" >&2
		_fatal "$@" >&2
	fi
	echo "Usage: $0 <qcow2> [--user <name>] [-h]"
	exit 0
}

IMAGE=""
TARGET_USER="root"

while [ $# -gt 0 ]; do
	case "$1" in
	--user)
		[ $# -lt 2 ] || [ -z "$2" ] && usage "Miss user name for --user"
		# A conservative Linux user name check: the name is spliced
		# into shell commands in the guestfs appliance
		if ! [[ "$2" =~ ^[A-Za-z_][A-Za-z0-9_.-]*\$?$ ]];then
			usage "Invalid user name: $2"
		fi
		TARGET_USER="$2"
		shift
		;;
	-h|--help)
		usage
		;;
	--)
		shift
		break
		;;
	-*)
		usage "Unknown option: $1"
		;;
	*)
		if [ -z "$IMAGE" ];then
			IMAGE="$1"
		else
			usage "Too many arguments: $1"
		fi
		;;
	esac
	shift
done
[ $# -gt 0 ] && usage "Too many arguments: $1"

[ -z "$IMAGE" ] && usage "Miss the qcow2 image!"
# Check the permission first: a non-root user often can't even see
# into /var/lib/libvirt/images, "Can't find the image" would be
# misleading
_require_root_permission
[ -f "$IMAGE" ] || _fatal "Can't find the image: $IMAGE"

_require_progs ssh-keygen virt-customize virt-filesystems

# Scan once up front: with no valid key at all, fail before starting
# any guestfs appliance and don't claim a success afterwards
_sshkeys_scan || _fatal "Fail to scan the ssh keys"
if [ ${#SSH_PUB_FILES[@]} -eq 0 ] && \
   [ ${#SSH_DERIVED_PUBS[@]} -eq 0 ] && \
   [ ${#SSH_PRIV_FILES[@]} -eq 0 ];then
	_fatal "No valid ssh keys found in $SSH_KEY_DIR, nothing to inject"
fi

if ! _virt_image_inspectable "$IMAGE";then
	_fatal "Can't inspect $IMAGE with virt-filesystems (missing \
filesystem support or corrupted image?), try: virt-filesystems -a $IMAGE"
fi

_virt_inject_sshkeys "$IMAGE" "$TARGET_USER" || \
	_fatal "Fail to inject ssh keys into $IMAGE"

echo "$IMAGE has the ssh keys injected (user: $TARGET_USER)"
