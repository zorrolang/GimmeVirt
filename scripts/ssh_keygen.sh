#!/bin/bash
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

# Generate the shared ssh key for VM-to-VM passwordless access. gmv
# installs this key into each new VM automatically (see the
# @@GMV_SSH_PUBKEYS@@ / @@GMV_SSH_KEYFILES@@ placeholders in
# cloud-template/*.yaml).
#
# No root permission is needed.
#
# Usage: ssh_keygen.sh [--force]
#   --force    overwrite the existing key

# Make the script runnable from any directory (and through a symlink),
# same as gmv
GMV_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"

. "$GMV_DIR/common/rc"
. "$GMV_DIR/common/require"

usage()
{
	# -h/--help (no error message) prints the usage to stdout and
	# exits 0; with an error message everything goes to stderr
	if [ $# -gt 0 ];then
		echo "Usage: $0 [--force]" >&2
		_fatal "$@"
	fi
	echo "Usage: $0 [--force]"
	exit 0
}

force=no
if [ $# -gt 1 ];then
	usage "Too many arguments!"
elif [ $# -eq 1 ];then
	if [ "$1" = "-h" ] || [ "$1" = "--help" ];then
		usage
	elif [ "$1" = "--force" ];then
		force=yes
	else
		usage "Unknown option: $1"
	fi
fi

_require_progs ssh-keygen

keydir="$GMV_DIR/ssh-keys"
key="$keydir/gmv_id"
if [ -f "$key" ] || [ -f "$key.pub" ];then
	if [ "$force" != "yes" ];then
		_fatal "$key exists, use --force to regenerate it!"
	fi
	rm -f "$key" "$key.pub"
fi

mkdir -p "$keydir" || _fatal "Fail to create $keydir"
# The directory holds private keys, keep it private
chmod 700 "$keydir"
$SSH_KEYGEN_PROG -q -t ed25519 -N "" -C "gmv-shared-key" -f "$key" || \
	_fatal "Fail to generate the ssh key"
chmod 600 "$key"
chmod 644 "$key.pub"

echo "Generated $key and $key.pub"
echo "All key files under $keydir/ are installed into each new VM (root"
echo "user) automatically: key pairs and standalone *.pub files."
echo "Note: existing VMs keep the old key, recreate them if you regenerate."
