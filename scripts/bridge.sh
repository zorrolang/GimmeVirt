#!/bin/bash
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

# Manage host bridges for gmv (RHEL family only, via NetworkManager).
# libvirt has no command to create a bridge; a host bridge makes VMs
# reachable from other machines, unlike the default NAT network.
#
# Usage:
#   sudo scripts/bridge.sh create <brN> [-i|--iface nic] [--ip addr/prefix] [--gw addr] [--dns addr] [--stp]
#   scripts/bridge.sh show
#   sudo scripts/bridge.sh delete <brN> [--force]
#
# create: brN must not exist. With -i the given nic is enslaved; without
# -i the first usable physical nic is picked automatically (an ethernet
# nic backed by real hardware and without a master -- veth/vnet/wifi
# etc. are skipped, a nic with a cable plugged is preferred). A nic can
# only be enslaved once. The bridge connection uses DHCP by default,
# or static with --ip/--gw/--dns; the static ip config of the nic's
# ACTIVE connection is inherited automatically when no --ip is given.
# STP is off by default (--stp turns it on), the bridge MAC always
# comes from the slave nic.
#
# Safety guards: never touches an existing bridge (by device AND by
# connection name), nor a nic which already has a master. Enslaving a
# nic which carries the default route (e.g. the management nic on the
# first conversion) only prints a warning: make sure the connection
# you run this from survives (e.g. the console or another nic).
# delete refuses a bridge which has enslaved nics or carries the host
# default route, unless --force.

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
		echo "Usage: $0 create <brN> [-i|--iface nic] [--ip addr/prefix] [--gw addr] [--dns addr] [--stp]" >&2
		echo "       $0 show" >&2
		echo "       $0 delete <brN> [--force]" >&2
		_fatal "$@" >&2
	fi
	echo "Usage: $0 create <brN> [-i|--iface nic] [--ip addr/prefix] [--gw addr] [--dns addr] [--stp]"
	echo "       $0 show"
	echo "       $0 delete <brN> [--force]"
	exit 0
}

# pick_nic
#
# The first usable physical nic, one with a cable plugged preferred:
# real hardware (the device link exists in sysfs, veth/vnet/tun and
# friends don't have it), ethernet type (wifi and others have a
# different type or the wireless sysfs marker), not enslaved
# somewhere. Print the name, return 1 if none.
pick_nic()
{
	local nic
	local fallback=""

	for nic in /sys/class/net/*; do
		nic=${nic##*/}
		# Skip known virtual kinds by name as a first filter
		case "$nic" in
		lo|veth*|vnet*|virbr*|br[0-9]*|docker*|podman*|zt*|tun*)
			continue
			;;
		esac
		# A wireless nic has the wireless sysfs marker, and some
		# drivers even report type=1 (ethernet) for it -- check both
		[ -e "/sys/class/net/$nic/wireless" ] && continue
		[ -e "/sys/class/net/$nic/device" ] || continue
		[ "$(cat /sys/class/net/$nic/type 2>/dev/null)" = "1" ] || continue
		[ -e "/sys/class/net/$nic/master" ] && continue
		if [ "$(cat /sys/class/net/$nic/carrier 2>/dev/null)" = "1" ];then
			echo "$nic"
			return 0
		fi
		# Remember the first cable-less nic as the fallback
		[ -z "$fallback" ] && fallback="$nic"
	done

	if [ -n "$fallback" ];then
		echo "Warning: no nic with a cable plugged, fall back to $fallback" >&2
		echo "$fallback"
		return 0
	fi
	return 1
}

# old_conn_of <iface>
#
# The UUIDs of the existing connection profiles bound to the nic: the
# one currently active on it (DEVICE match -- covers profiles bound
# dynamically, e.g. the default "Wired connection 1" style names) and
# the dormant ones explicitly bound via connection.interface-name.
# Only UUIDs are handled here: connection names may contain spaces,
# UUIDs never do. Used to take the nic over: bring the old connection
# down, disable its autoconnect, and inherit its static ip config.
old_conn_of()
{
	local iface="$1"
	local uuid

	$NMCLI_PROG -t -f UUID,DEVICE connection show --active 2>/dev/null | \
		awk -F: -v d="$iface" '$2 == d {print $1}'
	while IFS= read -r uuid; do
		[ "$($NMCLI_PROG -g connection.interface-name connection show uuid "$uuid" 2>/dev/null)" = "$iface" ] && \
			echo "$uuid"
	done < <($NMCLI_PROG -t -f UUID connection show 2>/dev/null)
}

# bridge_create <br> <iface> <ip> <gw> <dns> <stp>
bridge_create()
{
	local br="$1"
	local iface="$2"
	local ip="$3"
	local gw="$4"
	local dns="$5"
	local stp="$6"
	local ipv4=(ipv4.method auto)
	local bridge_opts=(stp no)
	local slave_con
	local active_uuid
	local old_uuid_list=()
	local old_uuid
	local old_name
	local method
	local addr
	local s_gw
	local s_dns

	[[ "$br" =~ ^br[0-9]+$ ]] || \
		usage "Invalid bridge name \"$br\", only brN (br0, br1, ...) is allowed"
	# The bridge device may not exist while a connection profile of
	# the same name does (e.g. down or deleted by hand): creating a
	# second one would make every later nmcli call ambiguous
	if [ -e "/sys/class/net/$br" ];then
		_fatal "Bridge $br already exists, please check it first!"
	fi
	if $NMCLI_PROG -t -f NAME connection show 2>/dev/null | grep -qxF "$br";then
		_fatal "A connection named $br already exists, please check it first!"
	fi
	[ "$stp" = "yes" ] && bridge_opts=(stp yes)

	if [ -z "$iface" ];then
		iface=$(pick_nic) || \
			_fatal "No usable physical nic found (ethernet, no master), please check with 'ip link' or use -i"
		echo "Using the physical nic: $iface (auto-picked)"
	else
		# The same filters pick_nic applies: -i must not accept a
		# loopback, a virtual or a wireless device
		[ -e "/sys/class/net/$iface" ] || \
			_fatal "Miss the physical nic: $iface"
		case "$iface" in
		lo|veth*|vnet*|virbr*|br[0-9]*|docker*|podman*|zt*|tun*)
			_fatal "$iface is not a physical ethernet nic, please check it first!"
			;;
		esac
		[ -e "/sys/class/net/$iface/wireless" ] && \
			_fatal "$iface is a wireless nic, please check it first!"
		[ -e "/sys/class/net/$iface/device" ] || \
			_fatal "$iface is not backed by real hardware, please check it first!"
		[ "$(cat /sys/class/net/$iface/type 2>/dev/null)" = "1" ] || \
			_fatal "$iface is not an ethernet nic, please check it first!"
		# A nic can only be enslaved once, never touch a nic which
		# already belongs to another bridge (e.g. the production one)
		[ -e "/sys/class/net/$iface/master" ] && \
			_fatal "$iface already has a master ($(basename "$(readlink /sys/class/net/$iface/master)")), please check it first!"
	fi
	ip route show default dev "$iface" 2>/dev/null | grep -q . && \
		echo "Warning: $iface carries the default route, enslaving it switches the host network over -- make sure the connection you run this from survives (e.g. console or another nic)"

	slave_con="${br}-slave-${iface}"
	if $NMCLI_PROG -t -f NAME connection show 2>/dev/null | grep -qxF "$slave_con";then
		_fatal "A connection named $slave_con already exists, please check it first!"
	fi

	# Take the nic over from its existing connection(s). A static ip
	# config is inherited only from the connection which is currently
	# ACTIVE on the nic (a dormant old static profile must not win),
	# and only when no --ip is given. Collect the UUID list ONCE,
	# before the bridge and slave connections exist: a later scan
	# would also return the fresh slave connection itself (it binds
	# to the same iface), and the switch loop below reuses this list
	active_uuid=$($NMCLI_PROG -t -f UUID,DEVICE connection show --active 2>/dev/null | \
		awk -F: -v d="$iface" '$2 == d {print $1}')
	while IFS= read -r old_uuid;do
		old_uuid_list+=("$old_uuid")
	done < <(old_conn_of "$iface" | sort -u)
	for old_uuid in "${old_uuid_list[@]}";do
		old_name=$($NMCLI_PROG -g connection.id connection show uuid "$old_uuid" 2>/dev/null)
		echo "Take over the existing connection \"$old_name\" of $iface"
		if [ -z "$ip" ] && [ "$old_uuid" = "$active_uuid" ];then
			method=$($NMCLI_PROG -g ipv4.method connection show uuid "$old_uuid" 2>/dev/null)
			if [ "$method" = "manual" ];then
				addr=$($NMCLI_PROG -g ipv4.addresses connection show uuid "$old_uuid" 2>/dev/null)
				s_gw=$($NMCLI_PROG -g ipv4.gateway connection show uuid "$old_uuid" 2>/dev/null)
				s_dns=$($NMCLI_PROG -g ipv4.dns connection show uuid "$old_uuid" 2>/dev/null)
				if [ -n "$addr" ] && [ "$addr" != "--" ];then
					ipv4=(ipv4.method manual ipv4.addresses "$addr")
					[ -n "$s_gw" ] && [ "$s_gw" != "--" ] && \
						ipv4+=(ipv4.gateway "$s_gw")
					[ -n "$s_dns" ] && [ "$s_dns" != "--" ] && \
						ipv4+=(ipv4.dns "$s_dns")
					echo "Inherit its static ip config: $addr (gw ${s_gw:-none}, dns ${s_dns:-none})"
				else
					echo "Warning: \"$old_name\" is manual but has no ipv4 address, the bridge uses DHCP"
				fi
			fi
		fi
	done

	if [ -n "$ip" ];then
		ipv4=(ipv4.method manual ipv4.addresses "$ip")
		[ -n "$gw" ] && ipv4+=(ipv4.gateway "$gw")
		[ -n "$dns" ] && ipv4+=(ipv4.dns "$dns")
	elif [ -n "$gw$dns" ];then
		echo "Warning: --gw/--dns without --ip are ignored"
	fi

	# Create both profiles FIRST, the old connections are only
	# disabled after the takeover is committed: a failure here must
	# leave the host network fully intact (the old autoconnect is
	# still on)
	$NMCLI_PROG connection add type bridge con-name "$br" ifname "$br" \
		"${bridge_opts[@]}" connection.autoconnect-slaves 1 "${ipv4[@]}" \
		>/dev/null || _fatal "Fail to create the bridge connection $br"
	$NMCLI_PROG connection add type ethernet slave-type bridge \
		con-name "$slave_con" ifname "$iface" master "$br" \
		>/dev/null || {
		# Roll the half-created bridge profile back
		$NMCLI_PROG connection delete "$br" >/dev/null 2>&1
		_fatal "Fail to create the slave connection $slave_con"
	}

	# The takeover is committed: disable the old autoconnect so the
	# old profiles never fight the slave after a reboot
	for old_uuid in "${old_uuid_list[@]}";do
		$NMCLI_PROG connection modify uuid "$old_uuid" connection.autoconnect no >/dev/null
	done

	# The switch: down the old connection(s) and up the bridge in one
	# tight sequence, the network gap stays as short as possible.
	# The list is the one collected above, it never contains the new
	# slave connection. Up the slave explicitly as well, some NM
	# versions don't activate the slave with the master right away
	for old_uuid in "${old_uuid_list[@]}";do
		$NMCLI_PROG connection down uuid "$old_uuid" >/dev/null 2>&1 || true
	done
	if ! $NMCLI_PROG connection up "$br";then
		# Remove the half-activated profiles first: their default
		# autoconnect yes would fight the restored old connection
		# after a reboot and block a create retry
		$NMCLI_PROG connection delete "$slave_con" >/dev/null 2>&1 || true
		$NMCLI_PROG connection delete "$br" >/dev/null 2>&1 || true
		# Try to restore the old connection, a failed switch must
		# not leave the host offline (e.g. a remote operator)
		if [ -n "$active_uuid" ];then
			$NMCLI_PROG connection modify uuid "$active_uuid" connection.autoconnect yes >/dev/null 2>&1
			if $NMCLI_PROG connection up uuid "$active_uuid" >/dev/null 2>&1;then
				_fatal "Fail to activate $br, the old connection was restored"
			fi
			_fatal "Fail to activate $br AND fail to restore the old connection, the host network may be down -- check it now!"
		fi
		_fatal "Fail to activate $br, no old connection to restore -- check the host network!"
	fi
	$NMCLI_PROG connection up "$slave_con" >/dev/null 2>&1 || true

	echo "Bridge $br is up:"
	ip -br link show "$br" 2>/dev/null
	echo "  slave: $iface ($slave_con)"
}

bridge_show()
{
	echo "Bridge connections:"
	$NMCLI_PROG -t -f NAME,DEVICE,TYPE,STATE connection show 2>/dev/null | \
		awk -F: '$3 == "bridge"' || true
	echo "Bridge devices:"
	ip -br link show type bridge
}

# bridge_delete <br> <force>
bridge_delete()
{
	local br="$1"
	local force="$2"
	local devslaves=""
	local br_uuid
	local slaves=""
	local uuid
	local m

	[[ "$br" =~ ^br[0-9]+$ ]] || \
		usage "Invalid bridge name \"$br\", only brN (br0, br1, ...) is allowed"
	# The device and the profile can exist independently: a downed
	# bridge (device gone, profile still there) must be deletable,
	# otherwise create and delete would dead-lock on it
	if [ ! -d "/sys/class/net/$br/bridge" ] && \
	   ! $NMCLI_PROG -t -f NAME connection show 2>/dev/null | grep -qxF "$br";then
		_fatal "Miss the bridge: $br"
	fi
	br_uuid=$($NMCLI_PROG -g connection.uuid connection show "$br" 2>/dev/null)
	if [ -n "$br_uuid" ];then
		# Find ALL slave profiles by connection.master (the
		# ${br}-slave-${iface} convention is only what this script
		# creates, a hand-made or Cockpit-made slave has a
		# different name)
		for uuid in $($NMCLI_PROG -t -f UUID connection show 2>/dev/null | cut -d: -f1);do
			m=$($NMCLI_PROG -g connection.master connection show uuid "$uuid" 2>/dev/null)
			if [ "$m" = "$br" ] || [ "$m" = "$br_uuid" ];then
				slaves="$slaves $uuid"
			fi
		done
	fi
	devslaves=$(ls /sys/class/net/$br/brif 2>/dev/null)
	# A downed bridge has no brif entry but may still have slave
	# profiles, the guard must cover both
	if { [ -n "$devslaves" ] || [ -n "$slaves" ]; } && [ "$force" != "yes" ];then
		_fatal "$br has enslaved nic(s): ${devslaves:-$(echo $slaves)}, use --force to delete it together"
	fi
	if ip route show default dev "$br" 2>/dev/null | grep -q . && \
	   [ "$force" != "yes" ];then
		_fatal "$br carries a default route, use --force to delete it"
	fi
	if [ "$force" = "yes" ];then
		echo "Warning: force deleting $br (slaves: ${devslaves:-none}), the network of this bridge will go DOWN"
	fi

	# Delete the slave profiles first, nmcli refuses to delete a
	# master which still has slaves
	for uuid in $slaves;do
		$NMCLI_PROG connection delete uuid "$uuid" || \
			_fatal "Fail to delete the slave connection $uuid"
	done
	if $NMCLI_PROG -t -f NAME connection show 2>/dev/null | grep -qxF "$br";then
		$NMCLI_PROG connection delete "$br" || _fatal "Fail to delete $br"
	fi
	# NM removes the bridge device asynchronously, delete it directly
	# if it lingers, so a right-after create never sees a stale device
	if [ -e "/sys/class/net/$br" ];then
		ip link del "$br" 2>/dev/null || \
			echo "Warning: the $br device still exists, please check it"
	fi
	echo "Bridge $br deleted"
}

# Note: no '+' prefix here (unlike gmv), GNU getopt permutes the
# options to the front, so "create br1 -i eth0" parses fine
parsed_opts=$(getopt -n "bridge" -o "i:h" -l "iface:,ip:,gw:,dns:,stp,force,help" -- "$@")
test $? -ne 0 && usage "getopt fails"
eval set -- "$parsed_opts"

iface=""
ip=""
gw=""
dns=""
stp="no"
force="no"
while [ $# -gt 0 ];do
	case "$1" in
	-i|--iface)
		iface="$2"
		shift
		;;
	--ip)
		ip="$2"
		shift
		;;
	--gw)
		gw="$2"
		shift
		;;
	--dns)
		dns="$2"
		shift
		;;
	--stp)
		stp="yes"
		;;
	--force)
		force="yes"
		;;
	-h|--help)
		usage
		;;
	--)
		shift
		break
		;;
	esac
	shift
done

[ $# -gt 0 ] || usage "Miss the command (create/show/delete)"
cmd=$1
shift

_require_progs nmcli ip

case "$cmd" in
create)
	[ $# -gt 1 ] && usage "Unknown arguments: ${*:2}"
	_require_root_permission
	[ -n "$1" ] || usage "Miss the bridge name"
	bridge_create "$1" "$iface" "$ip" "$gw" "$dns" "$stp"
	;;
show)
	# Read-only, no root needed
	[ $# -gt 0 ] && usage "Unknown arguments: $*"
	bridge_show
	;;
delete)
	[ $# -gt 1 ] && usage "Unknown arguments: ${*:2}"
	_require_root_permission
	[ -n "$1" ] || usage "Miss the bridge name"
	bridge_delete "$1" "$force"
	;;
*)
	usage "Unknown command: $cmd"
	;;
esac
