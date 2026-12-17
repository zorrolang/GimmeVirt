#!/bin/bash
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

# Run a test command in a running VM in the background, watch it from
# the host, and pull the log back when it's done. The command runs
# detached (nohup + setsid, its own process group) under the persistent
# /root/gmv-test/<run_id>/ directory in the VM: the remote run survives
# the host script, and the run directory/logs stay on disk across a VM
# crash or reboot (for scripts/log_pull.sh). The host side is only a
# stateless watchdog:
# Ctrl+C detaches (exit 130, the run keeps going), --attach
# <run_id|latest> re-attaches any time, --stop kills the whole remote
# process group.
#
# Exit codes: 0 = the test passed (or --detach/--stop succeeded), 1 =
# a local error or the remote exit 1, 2..123 = the remote test's own
# exit code, 124 = watchdog timeout (the run keeps going), 125 = the
# VM died during the test, 126 = the remote test process died without
# a status, 130 = detached with Ctrl+C (the run keeps going).
#
# Usage: sudo test_run.sh <-n|--name virt_name> <--cmd-file file | -- cmd [args...]>
#            [-s|--src dir] [--dst dir] [-e|--env KEY=VAL ...]
#            [--env-file file ...] [-L|--log-dir dir] [--network net]
#            [--run-id id] [--timeout secs] [--poll secs]
#            [-f|--follow] [--detach] [--continue-on-fail]
#        sudo test_run.sh <-n|--name virt_name> --attach <run_id|latest>
#            [-L|--log-dir dir] [--network net] [--timeout secs]
#            [--poll secs] [-f|--follow]
#        sudo test_run.sh <-n|--name virt_name> --stop <run_id|latest>
#            [--network net]

# Make the script runnable from any directory (and through a symlink),
# same as gmv
GMV_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"

. "$GMV_DIR/common/rc"
. "$GMV_DIR/common/require"
. "$GMV_DIR/common/virt"

print_usage()
{
	echo "Usage: $0 <-n|--name virt_name> <--cmd-file file | -- cmd [args...]>"
	echo "       [-s|--src dir] [--dst dir] [-e|--env KEY=VAL ...]"
	echo "       [--env-file file ...] [-L|--log-dir dir] [--network net]"
	echo "       [--run-id id] [--timeout secs] [--poll secs]"
	echo "       [-f|--follow] [--detach] [--continue-on-fail]"
	echo "   or: $0 <-n|--name virt_name> --attach <run_id|latest>"
	echo "       [-L|--log-dir dir] [--network net] [--timeout secs]"
	echo "       [--poll secs] [-f|--follow]"
	echo "   or: $0 <-n|--name virt_name> --stop <run_id|latest>"
	echo "       [--network net]"
	echo
	echo "  -n|--name <virt>     run the test in this running virt"
	echo "  --cmd-file <file>    run the non-empty non-comment lines of the"
	echo "                       file one by one as shell commands"
	echo "  -- cmd [args...]     run this command in the VM (passed verbatim)"
	echo "  -s|--src <dir>       host test dir to rsync into the VM first"
	echo "  --dst <dir>          working dir in the VM, /root/<basename of src>"
	echo "                       by default (or /root without -s)"
	echo "  -e|--env <KEY=VAL>   export into the test environment (repeatable,"
	echo "                       wins over --env-file)"
	echo "  --env-file <file>    host env file to source in the VM (repeatable)"
	echo "  -L|--log-dir <dir>   host dir to pull the run log into,"
	echo "                       /var/log/gmv/<virt> by default"
	echo "  --network <net>      network/bridge of a multi-nic virt to use,"
	echo "                       the default network is preferred"
	echo "  --run-id <id>        id of the run, <date>-<pid> by default"
	echo "  --timeout <secs>     watchdog timeout, 0 (default) waits forever"
	echo "  --poll <secs>        watchdog poll interval, 15 by default"
	echo "  -f|--follow          tail the remote run.log while watching"
	echo "  --detach             launch and return at once (no watchdog)"
	echo "  --continue-on-fail   run the remaining cmd-file steps after a"
	echo "                       failure (only with --cmd-file)"
	echo "  --attach <id|latest> watch an existing run (Ctrl+C detaches)"
	echo "  --stop <id|latest>   kill the whole process group of a run"
	echo "  -h                   usage"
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
SRC_DIR=""
DST_DIR=""
DST_DIR_SET=no
ENV_PAIRS=()
ENV_FILES=()
LOG_DIR=""
LOG_DIR_SET=no
NETWORK=""
RUN_ID=""
RUN_ID_SET=no
TIMEOUT=0
TIMEOUT_SET=no
POLL=15
POLL_SET=no
FOLLOW=no
DETACH=no
ATTACH_ID=""
STOP_ID=""
CMD_FILE=""
CONT_ON_FAIL=no
CMD_ARGS=()
IP=""
tmpdir=""
LOG_PULLED=no
watchdog_start=0
follow_pid=""
sleep_pid=""

# Note: the '+' prefix in getopt's option string stops the parsing at
# the first non-option argument, so a tested command like "echo -n -e"
# is never eaten by the option parser (the explicit -- separator works
# too)
parsed_opts=$(getopt -n "test_run" -o +n:s:e:L:fh \
	-l name:,src:,dst:,env:,env-file:,log-dir:,network:,run-id:,timeout:,poll:,follow,detach,attach:,stop:,cmd-file:,continue-on-fail,help -- "$@")
test $? -ne 0 && usage "getopt fails"

eval set -- "$parsed_opts"
while [ $# -gt 0 ]; do
	case "$1" in
	-n|--name)
		VIRT_NAME="$2"
		shift
		;;
	-s|--src)
		SRC_DIR="$2"
		shift
		;;
	--dst)
		DST_DIR="$2"
		DST_DIR_SET=yes
		shift
		;;
	-e|--env)
		ENV_PAIRS+=("$2")
		shift
		;;
	--env-file)
		ENV_FILES+=("$2")
		shift
		;;
	-L|--log-dir)
		LOG_DIR="$2"
		LOG_DIR_SET=yes
		shift
		;;
	--network)
		NETWORK="$2"
		shift
		;;
	--run-id)
		RUN_ID="$2"
		RUN_ID_SET=yes
		shift
		;;
	--timeout)
		TIMEOUT="$2"
		TIMEOUT_SET=yes
		shift
		;;
	--poll)
		POLL="$2"
		POLL_SET=yes
		shift
		;;
	-f|--follow)
		FOLLOW=yes
		;;
	--detach)
		DETACH=yes
		;;
	--attach)
		ATTACH_ID="$2"
		shift
		;;
	--stop)
		STOP_ID="$2"
		shift
		;;
	--cmd-file)
		CMD_FILE="$2"
		shift
		;;
	--continue-on-fail)
		CONT_ON_FAIL=yes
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
# Everything after -- (or after the first non-option argument) is the
# command to run in the VM, keep it verbatim
CMD_ARGS=("$@")

[ -z "$VIRT_NAME" ] && usage "Miss virt name, please use -n option!"
if ! [[ "$VIRT_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]];then
	usage "Invalid virt name \"$VIRT_NAME\"!"
fi
[ -n "$ATTACH_ID" ] && [ -n "$STOP_ID" ] && usage "Conflict options: --attach, --stop"

if [ -n "$ATTACH_ID" ];then
	MODE=attach
elif [ -n "$STOP_ID" ];then
	MODE=stop
else
	MODE=start
fi

if ! [[ "$TIMEOUT" =~ ^[0-9]+$ ]];then
	usage "Invalid --timeout value: $TIMEOUT"
fi
if ! [[ "$POLL" =~ ^[0-9]+$ ]] || [ "$POLL" -eq 0 ];then
	usage "Invalid --poll value: $POLL"
fi

if [ "$MODE" = "start" ];then
	[ -n "$CMD_FILE" ] && [ ${#CMD_ARGS[@]} -gt 0 ] && \
		usage "Conflict options: --cmd-file and the command after --"
	[ -z "$CMD_FILE" ] && [ ${#CMD_ARGS[@]} -eq 0 ] && \
		usage "Miss the test command, use --cmd-file <file> or -- <command...>"
	[ -n "$CMD_FILE" ] && [ ! -f "$CMD_FILE" ] && \
		usage "Can't find the command file: $CMD_FILE"
	[ "$CONT_ON_FAIL" = "yes" ] && [ -z "$CMD_FILE" ] && \
		usage "--continue-on-fail only works with --cmd-file"
	[ "$DETACH" = "yes" ] && [ "$FOLLOW" = "yes" ] && \
		usage "Conflict options: -f/--follow and --detach"
	if [ -n "$SRC_DIR" ] && [ ! -d "$SRC_DIR" ];then
		usage "Can't find the test source directory: $SRC_DIR"
	fi
	if [ -n "$DST_DIR" ] && ! [[ "$DST_DIR" = /* ]];then
		usage "The --dst path must be absolute: $DST_DIR"
	fi
	for kv in "${ENV_PAIRS[@]}";do
		[[ "$kv" == *=* ]] || usage "Invalid env \"$kv\", need KEY=VAL"
		k="${kv%%=*}"
		[[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || usage "Invalid env key \"$k\""
	done
	for f in "${ENV_FILES[@]}";do
		[ -f "$f" ] || usage "Can't find the env file: $f"
	done
else
	# --attach/--stop must not carry any launch option
	[ -n "$SRC_DIR" ] && usage "--attach/--stop can't be used with -s/--src"
	[ "$DST_DIR_SET" = "yes" ] && usage "--attach/--stop can't be used with --dst"
	[ ${#ENV_PAIRS[@]} -gt 0 ] && usage "--attach/--stop can't be used with -e/--env"
	[ ${#ENV_FILES[@]} -gt 0 ] && usage "--attach/--stop can't be used with --env-file"
	[ "$RUN_ID_SET" = "yes" ] && usage "--attach/--stop can't be used with --run-id"
	[ "$DETACH" = "yes" ] && usage "--attach/--stop can't be used with --detach"
	[ -n "$CMD_FILE" ] && usage "--attach/--stop can't be used with --cmd-file"
	[ "$CONT_ON_FAIL" = "yes" ] && usage "--attach/--stop can't be used with --continue-on-fail"
	[ ${#CMD_ARGS[@]} -gt 0 ] && usage "--attach/--stop can't be used with a command"
	if [ "$MODE" = "stop" ];then
		[ "$TIMEOUT_SET" = "yes" ] && usage "--stop can't be used with --timeout"
		[ "$POLL_SET" = "yes" ] && usage "--stop can't be used with --poll"
		[ "$FOLLOW" = "yes" ] && usage "--stop can't be used with -f/--follow"
		[ "$LOG_DIR_SET" = "yes" ] && usage "--stop can't be used with -L/--log-dir"
	fi
fi

if [ "$MODE" = "start" ];then
	[ -z "$RUN_ID" ] && RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
	# The same shape as the virt name: never ".", ".." or a leading
	# dash. "latest" passes the shape but collides with the symlink
	[[ "$RUN_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || usage "Invalid run id \"$RUN_ID\"!"
	[ "$RUN_ID" = "latest" ] && usage "The run id \"latest\" is reserved for the latest symlink!"
elif [ "$MODE" = "attach" ];then
	[[ "$ATTACH_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || usage "Invalid run id \"$ATTACH_ID\"!"
else
	[[ "$STOP_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || usage "Invalid run id \"$STOP_ID\"!"
fi

# The defaults which depend on the other arguments
if [ -z "$DST_DIR" ];then
	if [ -n "$SRC_DIR" ];then
		DST_DIR="/root/$(basename "$SRC_DIR")"
	else
		DST_DIR="/root"
	fi
fi
[ -z "$LOG_DIR" ] && LOG_DIR="/var/log/gmv/$VIRT_NAME"

# resolve_virt_ip
#
# Pick the ipv4 address to talk to the virt: the --network one if
# given, otherwise the default network one (the natural choice for the
# host), or the first one of a multi-nic virt.
resolve_virt_ip()
{
	local pairs

	pairs=$(_virt_ip_list "$VIRT_NAME")
	if [ -n "$NETWORK" ];then
		IP=$(echo "$pairs" | $GAWK_PROG -v n="$NETWORK" '$1 == n {print $2; exit}')
		[ -z "$IP" ] && \
			_fatal "Can't get an ipv4 address of $VIRT_NAME on the $NETWORK network"
	else
		IP=$(echo "$pairs" | $GAWK_PROG '$1 == "default" {print $2; exit}')
		[ -z "$IP" ] && IP=$(echo "$pairs" | $GAWK_PROG 'NR == 1 {print $2}')
		[ -z "$IP" ] && _fatal "Can't get an ipv4 address of $VIRT_NAME"
	fi
}

# wait_virt_ssh
#
# Make sure the virt is reachable over ssh (it might still be booting)
wait_virt_ssh()
{
	local waited=0

	while ! _ssh_run "root@$IP" true 2>/dev/null;do
		[ $waited -ge 120 ] && \
			_fatal "Can't ssh to $VIRT_NAME ($IP), make sure your public key is in ssh-keys/"
		sleep 5
		waited=$((waited + 5))
	done
}

# prepare_remote_dir
#
# Create the work dir in the VM. Needed for a --dst which doesn't exist
# yet (with or without -s), a no-op for /root
prepare_remote_dir()
{
	local q_dst

	q_dst=$(printf '%q' "$DST_DIR")
	_ssh_run "root@$IP" "mkdir -p $q_dst" || \
		_fatal "Fail to prepare $DST_DIR in the VM"
}

# sync_test_src
#
# Sync the host test directory into the VM (with -s only). The default
# VM image has no rsync, install it if needed.
sync_test_src()
{
	[ -n "$SRC_DIR" ] || return 0

	if ! _ssh_run "root@$IP" "type -P rsync >/dev/null 2>&1";then
		echo "Installing rsync in the VM..."
		_ssh_run "root@$IP" "dnf install -y rsync" || \
			_fatal "Fail to install rsync in $VIRT_NAME"
	fi
	echo "Syncing $SRC_DIR to $VIRT_NAME:$DST_DIR ..."
	_rsync_run -az --delete --exclude=.git "$SRC_DIR/" "root@$IP:$DST_DIR/" || \
		_fatal "Fail to sync $SRC_DIR to the VM"
}

# build_env_script
#
# Merge the --env-file files (in the given order) and then the -e
# KEY=VAL pairs (later ones win) into one env.sh for the VM
build_env_script()
{
	local f
	local kv
	local k
	local v

	: > "$tmpdir/env.sh"
	for f in "${ENV_FILES[@]}";do
		cat "$f" >> "$tmpdir/env.sh"
		echo >> "$tmpdir/env.sh"
	done
	for kv in "${ENV_PAIRS[@]}";do
		k="${kv%%=*}"
		v="${kv#*=}"
		printf '%s=%q\n' "$k" "$v" >> "$tmpdir/env.sh"
	done
	chmod 644 "$tmpdir/env.sh"
}

# build_run_script
#
# Build the remote wrapper: write the pgid ($$ == pgid under setsid),
# export ENV_FILE (the doltests mechanism), source the env with
# set -a, cd into the dst dir, run the command (or the cmd-file steps
# one by one), and write the final exit code into status atomically.
# The status write sits in an EXIT trap, so even a user command which
# calls exit is captured; but bash also runs EXIT traps on terminating
# signals, so an INT/TERM trap sets a killed flag first (then re-kills
# the shell) and the status write is skipped -- a stopped/killed run
# must leave NO status, that's how the watchdog tells an abnormal
# death (126) from a clean one. KILL can't run any trap at all.
#
# The file is generated line by line with printf (NOT a heredoc: an
# unquoted heredoc would re-process the %q escapes, and a trailing
# backslash would become a line continuation), and every dynamic piece
# is %q-escaped for the remote shell, so arbitrary command content
# survives the trip.
build_run_script()
{
	# Quoted, so the date is ONE argument of the remote printf (an
	# unquoted $(date "+%F %T") word-splits into two words, misaligns
	# the printf arguments and makes printf repeat its format string)
	local datestr='"$(date "+%F %T")"'
	local esc
	local line
	local step
	local q_dst

	q_dst=$(printf '%q' "$DST_DIR")

	{
		printf '%s\n' '#!/bin/bash'
		printf "gmv_run_dir='%s'\n" "/root/gmv-test/$RUN_ID"
		printf '%s\n' 'echo $$ > "$gmv_run_dir/pgid"'
		printf '%s\n' 'export ENV_FILE="$gmv_run_dir/env.sh"'
		printf '%s\n' 'gmv_killed=0'
		printf '%s\n' 'gmv_sig_die()'
		printf '%s\n' '{'
		printf '%s\n' '	trap - INT TERM'
		printf '%s\n' '	gmv_killed=1'
		printf '%s\n' '	kill -TERM $$'
		printf '%s\n' '}'
		printf '%s\n' 'trap gmv_sig_die INT TERM'
		printf '%s\n' 'gmv_write_status()'
		printf '%s\n' '{'
		printf '%s\n' '	local code=$?'
		printf '%s\n' '	[ "$gmv_killed" -eq 0 ] || return 0'
		printf '%s\n' '	printf "%d\n" "$code" > "$gmv_run_dir/status.tmp"'
		printf '%s\n' '	mv -f "$gmv_run_dir/status.tmp" "$gmv_run_dir/status"'
		printf '%s\n' '}'
		printf '%s\n' 'trap gmv_write_status EXIT'
		printf '%s\n' 'set -a'
		printf '%s\n' '. "$ENV_FILE" || { echo "Fail to source $ENV_FILE" >&2; exit 1; }'
		printf '%s\n' 'set +a'
		# printf %s prints the real path: an echo with the %q form
		# would show the escaped backslashes of e.g. "my\ dir"
		printf 'cd %s || { printf "Fail to cd %%s\\n" %s >&2; exit 1; }\n' "$q_dst" "$q_dst"
		printf '%s\n' 'gmv_rc=0'
	} > "$tmpdir/run.sh"

	if [ -n "$CMD_FILE" ];then
		step=1
		while IFS= read -r line || [ -n "$line" ];do
			# Skip empty, whitespace-only and comment lines
			[[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
			esc=$(printf '%q' "$line")
			{
				printf '	printf "[step %d] %%s %%s\\n" %s %s\n' "$step" "$datestr" "$esc"
				# Run the step in a subshell: an "exit" inside a step
				# must only end the step (--continue-on-fail has to
				# survive it), never the whole wrapper. The group kill
				# still reaches the subshell and its children.
				printf '	( eval %s )\n' "$esc"
				printf '	gmv_s=$?\n'
				printf '	printf "[step %d] %%s done (exit=%%d)\\n" %s "$gmv_s"\n' "$step" "$datestr"
				printf '	if [ "$gmv_s" -ne 0 ];then\n'
				printf '		[ "$gmv_rc" -eq 0 ] && gmv_rc=$gmv_s\n'
				[ "$CONT_ON_FAIL" = "yes" ] || printf '		exit $gmv_rc\n'
				printf '	fi\n'
			} >> "$tmpdir/run.sh"
			step=$((step + 1))
		done < "$CMD_FILE"
		[ "$step" -eq 1 ] && echo "Warning: no commands in $CMD_FILE" >&2
	else
		esc=""
		for a in "${CMD_ARGS[@]}";do
			esc="$esc$(printf ' %q' "$a")"
		done
		{
			printf '	%s\n' "$esc"
			printf '	gmv_rc=$?\n'
		} >> "$tmpdir/run.sh"
	fi

	{
		printf '%s\n' 'exit $gmv_rc'
	} >> "$tmpdir/run.sh"
	chmod 755 "$tmpdir/run.sh"
}

# launch_remote_run
#
# Create the run dir in the VM, upload env.sh and run.sh, point the
# latest symlink at the run, and launch run.sh detached: nohup ignores
# the HUP when the ssh session closes, setsid makes run.sh the leader
# of its own session and process group ($$ == pgid, written to the
# pgid file), and every fd points at run.log or /dev/null so the ssh
# channel closes right away. Refuse to overwrite an existing run dir.
launch_remote_run()
{
	local waited
	local got

	if _ssh_run "root@$IP" "test -e '/root/gmv-test/$RUN_ID'";then
		_fatal "/root/gmv-test/$RUN_ID already exists in $VIRT_NAME, pick another --run-id"
	fi
	_ssh_run "root@$IP" "mkdir -p '/root/gmv-test/$RUN_ID' && \
ln -sfn '/root/gmv-test/$RUN_ID' /root/gmv-test/latest" || \
		_fatal "Fail to prepare /root/gmv-test/$RUN_ID in the VM"
	_scp_run "$tmpdir/env.sh" "$tmpdir/run.sh" "root@$IP:/root/gmv-test/$RUN_ID/" || \
		_fatal "Fail to upload the run scripts to the VM"

	echo "Launching the test in $VIRT_NAME (run id: $RUN_ID)..."
	_ssh_run "root@$IP" "nohup setsid bash '/root/gmv-test/$RUN_ID/run.sh' \
</dev/null > '/root/gmv-test/$RUN_ID/run.log' 2>&1 &" || \
		_fatal "Fail to launch the remote test"

	# Make sure the remote run really started (a broken launch must not
	# return silently)
	waited=0
	got=""
	while [ "$waited" -lt 10 ];do
		got=$(_ssh_run "root@$IP" "cat '/root/gmv-test/$RUN_ID/pgid' 2>/dev/null || \
cat '/root/gmv-test/$RUN_ID/status' 2>/dev/null")
		[ -n "$got" ] && break
		sleep 1
		waited=$((waited + 1))
	done
	[ -z "$got" ] && _fatal "Fail to start the remote test, check /root/gmv-test/$RUN_ID/run.log in $VIRT_NAME"
}

# pull_remote_log
#
# Pull the remote run.log into the log dir on the host atomically. The
# .gmv-log marker is only written when this script itself created the
# dir (never mark a pre-existing random dir). The log dir is written by
# root (this script), not by the invoking user (scp as $SUDO_USER would
# fail on the /var/log/gmv permissions).
pull_remote_log()
{
	local existed
	local tmp_log

	if [ -e "$LOG_DIR" ] && [ ! -d "$LOG_DIR" ];then
		_fatal "$LOG_DIR exists and is not a directory!"
	fi
	existed=no
	[ -d "$LOG_DIR" ] && existed=yes
	mkdir -p "$LOG_DIR" || _fatal "Can't create log dir: $LOG_DIR"
	# Mark a newly created dir as a gmv log dir, so a later
	# "gmv --overwrite" knows it's safe to wipe
	[ "$existed" = "no" ] && echo "$VIRT_NAME $(date '+%F %T')" > "$LOG_DIR/.gmv-log"

	tmp_log="$LOG_DIR/.test-${RUN_ID}.log.tmp.$$"
	if _ssh_run "root@$IP" "cat '/root/gmv-test/$RUN_ID/run.log'" > "$tmp_log" 2>/dev/null;then
		mv -f "$tmp_log" "$LOG_DIR/test-${RUN_ID}.log"
		LOG_PULLED=yes
	else
		rm -f "$tmp_log"
		echo "Warning: fail to pull remote log /root/gmv-test/$RUN_ID/run.log" >&2
		LOG_PULLED=no
	fi
}

# stop_follow_child <pid>
#
# Kill the process and its whole subtree bottom-up (recursive)
stop_follow_child()
{
	local child

	for child in $(pgrep -P "$1" 2>/dev/null);do
		stop_follow_child "$child"
	done
	kill "$1" 2>/dev/null
}

# stop_follow
#
# Kill the background tail ssh of the -f/--follow mode, together with
# its whole subtree: the backgrounded subshell may sit above sudo above
# ssh (or may exec into them), a lone "kill $follow_pid" would orphan
# the survivors and they would keep the stdout pipe open (a captured
# stdout of job_submit.sh would block forever). Killing the ssh closes
# the connection, which makes sshd SIGHUP the remote tail (the remote
# side also binds tail to the run with --pid, see run_watchdog).
stop_follow()
{
	if [ -z "$follow_pid" ];then
		return 0
	fi
	stop_follow_child "$follow_pid"
	wait "$follow_pid" 2>/dev/null
	follow_pid=""
}

# finish_run <rc>
#
# The common end of a watched run: pull the log back and print the
# summary, then exit with the code. 124/125/126 reserved by the
# watchdog never arrive here (they exit directly), so a code >= 124
# here is the remote test's own one.
finish_run()
{
	local rc="$1"

	trap - INT TERM
	stop_follow
	pull_remote_log
	echo "Summary:"
	echo "  virt: $VIRT_NAME"
	echo "  run id: $RUN_ID"
	echo "  elapsed: $((SECONDS - watchdog_start))s"
	echo "  remote exit code: $rc"
	if [ "$LOG_PULLED" = "yes" ];then
		echo "  host log: $LOG_DIR/test-${RUN_ID}.log"
	fi
	if [ "$rc" -ge 124 ];then
		echo "  note: this code is the remote test's own; 124/125/126 are"
		echo "        reserved by the watchdog (timeout/crash/abort)"
	fi
	exit "$rc"
}

# run_watchdog
#
# Poll the remote run until it finishes (or the VM crashes, or the
# timeout runs out). Ctrl+C (SIGINT) / SIGTERM detach: kill the follow
# tail, print the --attach hint and exit 130, the remote run keeps
# going untouched.
run_watchdog()
{
	local probe
	local status_val
	local pgid_alive
	local warned_ssh=no

	watchdog_start=$SECONDS
	follow_pid=""

	echo "Watching the run (poll ${POLL}s)..."
	if [ "$FOLLOW" = "yes" ];then
		# --pid binds the remote tail to the run: it exits by itself
		# when run.sh dies (a bare tail -F would stay in the VM
		# forever, one leaked per -f run); for an already finished
		# run just cat the log. The whole log is pulled back at the
		# end anyway
		_ssh_run "root@$IP" "p=\$(cat '/root/gmv-test/$RUN_ID/pgid' 2>/dev/null); \
if [ -n \"\$p\" ] && kill -0 \"\$p\" 2>/dev/null;then \
exec tail -n +1 -F --pid=\"\$p\" '/root/gmv-test/$RUN_ID/run.log'; \
else cat '/root/gmv-test/$RUN_ID/run.log' 2>/dev/null; fi" &
		follow_pid=$!
	fi

	detach_on_signal()
	{
		# Re-entry guard: a second Ctrl+C while the handler runs must
		# not run it again (bash defers traps until the handler is
		# done, clear it first)
		trap - INT TERM
		echo
		echo "Detached: the test keeps running in $VIRT_NAME"
		echo "Re-attach: sudo $0 -n $VIRT_NAME --attach $RUN_ID"
		stop_follow
		[ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null
		exit 130
	}
	trap detach_on_signal INT TERM

	while :;do
		# The virt might crash or shut down during the test
		if ! _is_virt_running "$VIRT_NAME";then
			trap - INT TERM
			stop_follow
			echo "Warning: $VIRT_NAME shut down during the test!" >&2
			echo "Check $LOG_DIR/dmesg.log, or pull the guest files with scripts/log_pull.sh" >&2
			exit 125
		fi
		# The watchdog timeout (0 = wait forever)
		if [ "$TIMEOUT" -gt 0 ] && [ $((SECONDS - watchdog_start)) -ge "$TIMEOUT" ];then
			trap - INT TERM
			stop_follow
			echo "Warning: waited ${TIMEOUT}s for the test, timeout! The run keeps going in $VIRT_NAME." >&2
			echo "Re-attach later: sudo $0 -n $VIRT_NAME --attach $RUN_ID" >&2
			exit 124
		fi
		# One ssh round trip for both: the status file and the pgid
		# liveness. A temporary ssh failure must not be mistaken for a
		# dead run (the test can saturate the VM), keep waiting. An
		# empty pgid counts as alive: run.sh writes it as its very
		# first statement, an early --attach must not be read as a
		# dead run
		if probe=$(_ssh_run "root@$IP" "s=\$(cat '/root/gmv-test/$RUN_ID/status' 2>/dev/null); \
echo \"\$s\"; p=\$(cat '/root/gmv-test/$RUN_ID/pgid' 2>/dev/null); \
if [ -n \"\$p\" ];then kill -0 \"\$p\" 2>/dev/null && echo alive || echo dead; \
else echo alive; fi" 2>/dev/null);then
			warned_ssh=no
			status_val=$(echo "$probe" | sed -n '1p')
			pgid_alive=$(echo "$probe" | sed -n '2p')
			if [[ "$status_val" =~ ^[0-9]+$ ]];then
				finish_run "$status_val"
			fi
			if [ "$pgid_alive" = "dead" ];then
				# Re-check the status once to close the exit race
				# between the dying run.sh and its status write
				status_val=$(_ssh_run "root@$IP" "cat '/root/gmv-test/$RUN_ID/status'" 2>/dev/null)
				if [[ "$status_val" =~ ^[0-9]+$ ]];then
					finish_run "$status_val"
				fi
				trap - INT TERM
				stop_follow
				echo "Warning: the remote test process died without a status (OOM, SIGKILL, or an external --stop)!" >&2
				pull_remote_log
				echo "Summary:"
				echo "  virt: $VIRT_NAME"
				echo "  run id: $RUN_ID"
				echo "  elapsed: $((SECONDS - watchdog_start))s"
				echo "  remote exit code: 126 (the process died without a status)"
				[ "$LOG_PULLED" = "yes" ] && echo "  host log: $LOG_DIR/test-${RUN_ID}.log"
				exit 126
			fi
		else
			if [ "$warned_ssh" = "no" ];then
				echo "Warning: can't reach $VIRT_NAME ($IP) right now, keep waiting..." >&2
				warned_ssh=yes
			fi
		fi
		# A bare sleep would delay a trap (e.g. a SIGTERM from
		# job_submit.sh) until it slept through; waiting on a
		# backgrounded sleep makes the wait interruptible at once
		sleep "$POLL" &
		sleep_pid=$!
		wait "$sleep_pid" 2>/dev/null
		sleep_pid=""
	done
}

# resolve_run_id <id|latest>
#
# "latest" resolves to the id the /root/gmv-test/latest symlink points
# at in the VM
resolve_run_id()
{
	local target

	if [ "$1" = "latest" ];then
		target=$(_ssh_run "root@$IP" "readlink /root/gmv-test/latest" 2>/dev/null)
		[ -n "$target" ] || _fatal "No latest run in $VIRT_NAME"
		RUN_ID=$(basename "$target")
		# Never follow a symlink into a path outside the run dir
		[[ "$RUN_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || \
			_fatal "The latest symlink in $VIRT_NAME points at an invalid run dir: $target"
	else
		RUN_ID="$1"
	fi
}

# stop_remote_run
#
# Kill the whole process group of the remote run: TERM first, KILL if
# the group survives. A run which already finished is left alone (and
# a later --attach pulls its log).
stop_remote_run()
{
	local status_val
	local pgid
	local waited

	_ssh_run "root@$IP" "test -d '/root/gmv-test/$RUN_ID'" || \
		_fatal "Can't find the run /root/gmv-test/$RUN_ID in $VIRT_NAME"
	status_val=$(_ssh_run "root@$IP" "cat '/root/gmv-test/$RUN_ID/status' 2>/dev/null")
	if [[ "$status_val" =~ ^[0-9]+$ ]];then
		echo "Run $RUN_ID already finished (exit code $status_val), nothing to stop"
		exit 0
	fi
	pgid=$(_ssh_run "root@$IP" "cat '/root/gmv-test/$RUN_ID/pgid' 2>/dev/null")
	[[ "$pgid" =~ ^[0-9]+$ ]] || \
		_fatal "Can't find the process group of run $RUN_ID in $VIRT_NAME"
	echo "Stopping run $RUN_ID in $VIRT_NAME (process group $pgid)..."
	_ssh_run "root@$IP" "kill -TERM -- -$pgid" 2>/dev/null
	waited=0
	# Check the whole group, not just the leader: run.sh dies on TERM
	# at once, a TERM-ignoring child (fio/xfstests) would outlive it
	# and wrongly skip the KILL escalation
	while [ "$waited" -lt 5 ];do
		_ssh_run "root@$IP" "kill -0 -- -$pgid" 2>/dev/null || break
		sleep 1
		waited=$((waited + 1))
	done
	if _ssh_run "root@$IP" "kill -0 -- -$pgid" 2>/dev/null;then
		echo "The process group survived TERM, killing it..."
		_ssh_run "root@$IP" "kill -KILL -- -$pgid" 2>/dev/null
	fi
	echo "Run $RUN_ID stopped. The log stays in the VM, attach later to pull it back:"
	echo "  sudo $0 -n $VIRT_NAME --attach $RUN_ID"
	exit 0
}

# The main flow
_require_root_permission

if [ "$MODE" = "start" ];then
	_require_progs gawk virsh ssh scp
	[ -n "$SRC_DIR" ] && _require_progs rsync
	[ "$FOLLOW" = "yes" ] && _require_progs pgrep
	_is_virt_running "$VIRT_NAME" || \
		_fatal "$VIRT_NAME is not running, please start it first: gmv -n $VIRT_NAME -S"
	resolve_virt_ip
	wait_virt_ssh
	tmpdir=$(mktemp -d /tmp/gmv-test-run.XXXXXX) || _fatal "Can't create a temp dir"
	# _scp_run runs as the invoking user, make the temp dir readable
	# for that user (root's umask might be 0077)
	chmod 755 "$tmpdir"
	trap 'rm -rf "$tmpdir"' EXIT
	prepare_remote_dir
	sync_test_src
	build_env_script
	build_run_script
	launch_remote_run
	if [ "$DETACH" = "yes" ];then
		echo "The test is running in the background:"
		echo "  virt: $VIRT_NAME"
		echo "  run id: $RUN_ID"
		echo "  remote log: /root/gmv-test/$RUN_ID/run.log (in the VM)"
		echo "Attach: sudo $0 -n $VIRT_NAME --attach $RUN_ID"
		echo "Stop:   sudo $0 -n $VIRT_NAME --stop $RUN_ID"
		exit 0
	fi
	run_watchdog
elif [ "$MODE" = "attach" ];then
	_require_progs gawk virsh ssh
	[ "$FOLLOW" = "yes" ] && _require_progs pgrep
	# A dead VM means the run is dead too; report it like the watchdog
	# does (the ip of a dead VM can't be resolved anyway)
	if ! _is_virt_running "$VIRT_NAME";then
		echo "Warning: $VIRT_NAME is not running!" >&2
		echo "Check $LOG_DIR/dmesg.log, or pull the guest files with scripts/log_pull.sh" >&2
		exit 125
	fi
	resolve_virt_ip
	wait_virt_ssh
	resolve_run_id "$ATTACH_ID"
	_ssh_run "root@$IP" "test -d '/root/gmv-test/$RUN_ID'" || \
		_fatal "Can't find the run /root/gmv-test/$RUN_ID in $VIRT_NAME"
	run_watchdog
else
	_require_progs gawk virsh ssh
	_is_virt_running "$VIRT_NAME" || _fatal "$VIRT_NAME is not running, nothing to stop"
	resolve_virt_ip
	wait_virt_ssh
	resolve_run_id "$STOP_ID"
	stop_remote_run
fi
