#!/bin/bash
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

# Get the ip address(es) of a virt. Print the raw "virsh domifaddr"
# output as-is, leave the parsing to the user or script.
#
# Usage: sudo ip_get.sh <virt_name> [virsh domifaddr options]
# e.g.   $ sudo ./scripts/ip_get.sh fedora-xfstests-xfs
#        $ sudo ./scripts/ip_get.sh foo | awk '/ipv4/ {print $4}' | cut -d/ -f1
#        $ sudo ./scripts/ip_get.sh foo --source agent
# Note: the default (lease) source only knows libvirt-managed networks,
# a bridge nic needs "--source agent" (requires qemu-guest-agent)

# Make the script runnable from any directory (and through a symlink),
# same as gmv
GMV_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"

. "$GMV_DIR/common/rc"
. "$GMV_DIR/common/require"

usage()
{
	# -h/--help (no error message) prints the usage to stdout and
	# exits 0; with an error message everything goes to stderr, so
	# piped callers don't get it mixed into their parse stream
	if [ $# -gt 0 ];then
		echo "Usage: $0 <virt_name> [virsh domifaddr options]" >&2
		_fatal "$@"
	fi
	echo "Usage: $0 <virt_name> [virsh domifaddr options]"
	exit 0
}

name=$1
shift
if [ "$name" = "-h" ] || [ "$name" = "--help" ];then
	usage
elif [ -z "$name" ];then
	usage "Miss virt name!"
fi
# Only allow libvirt-style names (start with a letter or digit), same
# rule as gmv
if ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]];then
	usage "Invalid virt name \"$name\", must start with a letter or digit, only [A-Za-z0-9._-] is allowed!"
fi

_require_root_permission
_require_progs virsh

# Pass the remaining args to virsh as-is (e.g. --source agent, --full)
$VIRSH_PROG domifaddr "$name" "$@"
