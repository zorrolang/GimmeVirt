#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

"""Run a multi-machine test job (Phase 2 of the job system).

Parse a JSON job config, verify every VM and the network, install the
kernels concurrently (a hard barrier), inject the tests concurrently
with scripts/test_run.sh, and write the summary.

Four stages:
  1. validate the JSON, precheck the host paths/VMs/network, resolve
     every VM's ipv4 on the job network and archive the job.json
  2. run scripts/kernel_install.sh concurrently on every VM which has
     a kernel config; any failure aborts the whole job (never kill an
     install in flight)
  3. run the tests: one worker thread per VM (tests of one VM in
     order, VMs in parallel); each test goes through
     scripts/test_run.sh with the merged env file. fail_fast stops the
     other VMs' current runs when one hits a node-level failure
     (124/125/126)
  4. write summary.json (topology, kernel versions, per-test exit
     codes and log paths) and print the summary table

The network field names the nic like gmv/test_run.sh do: a libvirt
network name ("default") or a host bridge name ("br0").

Exit codes: 0 = everything passed, 1 = anything else (the per-step
details are in summary.json).

Usage: sudo job_submit.py <job.json> [--job-id <id>] [-h]
"""

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

GMV_DIR = Path(__file__).resolve().parent.parent
KI_SH = GMV_DIR / "scripts" / "kernel_install.sh"
TR_SH = GMV_DIR / "scripts" / "test_run.sh"
JOB_ROOT = Path("/var/log/gmv/jobs")

SSH_OPTS = ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=10",
            "-o", "LogLevel=ERROR"]

from job_schema import RE_NAME, validate_job

RE_MAC = re.compile(r"^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$")


def die(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


def print_schema_errors(errors):
    """Print the full validation report, one (field: message) line per
    error, then the caller exits 1."""
    for where, msg in errors:
        print(f"{where}: {msg}", file=sys.stderr)


def run_virsh(*args, ok_fail=False):
    env = dict(os.environ, LC_ALL="C")
    p = subprocess.run(["virsh", *args], capture_output=True, text=True,
                       env=env)
    if p.returncode != 0:
        if ok_fail:
            return None
        die(f"virsh {' '.join(args)} fails: {p.stderr.strip()}")
    return p.stdout


def as_real_user(argv):
    """Run ssh as the invoking user (the user's keys), same as the
    bash _as_real_user helper: only when root under sudo, and never
    for root itself."""
    if os.geteuid() == 0:
        su = os.environ.get("SUDO_USER", "")
        if su and su != "root":
            pre = ["sudo", "-H", "-u", su]
            if os.environ.get("SSH_AUTH_SOCK"):
                pre.append("--preserve-env=SSH_AUTH_SOCK")
            return pre + argv
    return argv


def run_ssh(ip, *cmd):
    argv = as_real_user(["ssh", *SSH_OPTS, "--", f"root@{ip}", *cmd])
    p = subprocess.run(argv, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def wait_virt_ssh(name, ip):
    """The VM might still be booting: retry for up to a minute (the
    same 5s cadence as the bash scripts), and show the ssh error on
    the final failure."""
    last_err = ""
    for i in range(13):
        rc, _, err = run_ssh(ip, "true")
        if rc == 0:
            return
        last_err = err.strip()
        if i < 12:
            time.sleep(5)
    die(f"Can't ssh to {name} ({ip}), make sure your public key is in "
        f"ssh-keys/ (last error: {last_err})")


def vm_running(name):
    out = run_virsh("list", "--name", "--state-running")
    return name in out.split()


def check_network(net):
    """A host bridge (sysfs) or an active libvirt network. The
    net-list --name --active form is tried first; some libvirt
    versions don't support --active, and the plain net-list lists
    only active networks anyway, so a membership test works on either
    path (LC_ALL=C everywhere, never locale-dependent)."""
    if not RE_NAME.match(net):
        die(f'Invalid network name "{net}"')
    if os.path.isdir(f"/sys/class/net/{net}/bridge"):
        return
    out = run_virsh("net-list", "--name", "--active", ok_fail=True)
    if out is not None:
        if net in out.split():
            return
        die(f'Unknown network "{net}": neither a host bridge nor an '
            'active libvirt network')
    if net not in run_virsh("net-list", "--name").split():
        die(f'Unknown network "{net}": neither a host bridge nor an '
            'active libvirt network')


def virt_ip_list(name):
    """Resolve "<mac> <ipv4>" pairs of the virt (lease + agent sources
    merged, keyed by the MAC), and the MAC -> network/bridge map of
    the domain xml. The agent source also reports the guest-internal
    nics: any named row (first column not "-") starts a new interface,
    so a MAC-less nic (tun0, wg0) never inherits the MAC of the one
    above it; continuation rows keep the MAC; the loopback and the
    all-zero MAC are dropped."""
    xml = run_virsh("dumpxml", name)
    mac_src = {}
    for block in re.findall(r"<interface .*?</interface>", xml, re.S):
        macm = re.search(r"mac address='([^']+)'", block)
        src = None
        nm = re.search(r"network='([^']+)'", block)
        bm = re.search(r"bridge='([^']+)'", block)
        if nm:
            src = nm.group(1)
        elif bm:
            src = bm.group(1)
        if macm and src:
            mac_src[macm.group(1).lower()] = src

    addrs = {}
    for args in (["domifaddr", name], ["domifaddr", name, "--source", "agent"]):
        out = run_virsh(*args, ok_fail=True)
        if out is None:
            continue
        mac = None
        for line in out.splitlines():
            f = line.split()
            if not f:
                continue
            if f[0] == "Name":
                continue
            # Any named row starts a new interface (reset before the
            # column-count check: a short named row must not keep the
            # MAC of the interface above it either)
            if f[0] != "-":
                mac = None
            if len(f) < 4:
                continue
            if RE_MAC.match(f[1]):
                mac = f[1].lower()
            if f[2] == "ipv4" and mac and mac != "00:00:00:00:00:00" \
               and not f[3].startswith("127."):
                addrs.setdefault(mac, f[3].split("/")[0])
    return mac_src, addrs


def resolve_ip(name, network):
    mac_src, addrs = virt_ip_list(name)
    for mac, src in mac_src.items():
        if src == network and mac in addrs:
            return addrs[mac]
    return None


def ensure_vm_logdir(name):
    """/var/log/gmv/<name> for the kernel install log; a dir this
    script creates itself gets the .gmv-log marker, same rule as
    test_run.sh (never mark a pre-existing dir)."""
    d = Path(f"/var/log/gmv/{name}")
    if d.exists():
        if not d.is_dir():
            die(f"{d} exists and is not a directory!")
        return
    d.mkdir(parents=True)
    (d / ".gmv-log").write_text(f"{name} {time.strftime('%F %T')}\n")


class JobState:
    """The shared state of stage 3: the fail_fast abort event and the
    registry of the currently running test per VM (the --stop targets)."""

    def __init__(self, fail_fast, network):
        self.abort = threading.Event()
        self.lock = threading.Lock()
        self.fail_fast = fail_fast
        self.network = network
        self.current = {}
        self.stopped_marks = []


def trigger_fail_fast(my_vm, state, job_dir):
    """Set the abort event and stop the other VMs' current runs.
    Returns True when THIS call actually triggered (a concurrent call
    just returns False, so a victim's own 126 never re-triggers and
    the message is only printed by the real trigger). The stopped
    marks are recorded inside the same lock as the abort (a victim
    whose watchdog exits 126 right after the SIGTERM must find the
    mark already there; it only counts with rc == 126 anyway, so a
    run which finished normally before the stop is never mislabeled).
    The stops themselves run concurrently outside the lock (an
    unreachable VM must not delay the other victims' stops); the
    remote run dir may not exist yet when the worker just registered
    the run, retry a few times and keep the output in the job dir."""
    with state.lock:
        if state.abort.is_set():
            return False
        state.abort.set()
        targets = [(vm, rid) for vm, rid in state.current.items()
                   if vm != my_vm]
        if targets:
            print(f"[{my_vm}] node-level failure, stopping the other "
                  "VMs (fail_fast)", file=sys.stderr)
        for vm, rid in targets:
            state.stopped_marks.append({"vm": vm, "run_id": rid})

    def stop_one(vm, rid):
        log_path = job_dir / f"stop-{rid}.log"
        with open(log_path, "w") as lf:
            argv = [str(TR_SH), "-n", vm, "--stop", rid,
                    "--network", state.network]
            for attempt in range(3):
                if attempt:
                    time.sleep(5)
                if subprocess.call(argv, stdout=lf, stderr=lf,
                                   cwd=str(GMV_DIR)) == 0:
                    return
        print(f"Warning: fail to stop {vm} (run {rid}), the test may "
              f"still be running, see {log_path}", file=sys.stderr)

    threads = [threading.Thread(target=stop_one, args=t) for t in targets]
    for th in threads:
        th.start()
    for th in threads:
        th.join()
    return True


def run_vm_tests(job, vm, state, job_dir, job_id):
    """The per-VM worker: run its tests in order. The source is only
    synced for the first test of each (src, dst) sequence."""
    last_sync = None
    for n, t in enumerate(vm["tests"], 1):
        if state.abort.is_set():
            vm["test_marks"].append({"name": t["name"], "skipped": True})
            continue
        src, dst, timeout = t["eff"]
        rid = f"{job_id}-{vm['name']}-{n}"
        sync = src is not None and (src, dst) != last_sync
        env_path = None
        try:
            with tempfile.NamedTemporaryFile("w", prefix="gmv-job-env.",
                                             delete=False) as ef:
                env_path = ef.name
                for k in sorted(job["d_env"]):
                    ef.write(f"{k}={shlex.quote(job['d_env'][k])}\n")
                if vm["role"] in ("SERVER", "CLIENT"):
                    for k, v in job["topology"].items():
                        ef.write(f"{k}={shlex.quote(v)}\n")
                for k, v in vm["env"].items():
                    ef.write(f"{k}={shlex.quote(v)}\n")
                for k, v in t["env"].items():
                    ef.write(f"{k}={shlex.quote(v)}\n")
            os.chmod(env_path, 0o644)
            argv = [str(TR_SH), "-n", vm["name"], "--run-id", rid,
                    "--network", state.network, "--env-file", env_path]
            if sync:
                argv += ["-s", src]
            argv += ["--dst", dst]
            if timeout is not None:
                argv += ["--timeout", str(timeout)]
            argv += ["--"] + t["cmd"]
            with state.lock:
                if state.abort.is_set():
                    # A fail_fast fired while this test was being
                    # prepared: never register (and never launch) a
                    # new run now, it would never get stopped
                    skip = True
                else:
                    state.current[vm["name"]] = rid
                    skip = False
            if skip:
                vm["test_marks"].append({"name": t["name"], "skipped": True})
                continue
            print(f"[{vm['name']}] test {n}/{len(vm['tests'])}: {t['name']} "
                  f"(run id {rid})")
            with open(job_dir / f"test-{rid}.log", "w") as tf:
                start = time.monotonic()
                p = subprocess.Popen(argv, stdout=tf, stderr=tf,
                                     cwd=str(GMV_DIR))
            rc = p.wait()
            elapsed = time.monotonic() - start
        finally:
            with state.lock:
                state.current.pop(vm["name"], None)
            if env_path:
                try:
                    os.unlink(env_path)
                except OSError:
                    pass
        # Only a fully successful run advances the sync marker: a
        # failed rsync (or a failed test, conservatively) makes the
        # next test re-sync with --delete, so the work dir is clean
        if rc == 0 and sync:
            last_sync = (src, dst)
        with state.lock:
            # A stop is only credited when it really landed: a victim
            # which finished normally before the --stop arrived keeps
            # its own rc
            stopped = rc == 126 and any(
                m["vm"] == vm["name"] and m["run_id"] == rid
                for m in state.stopped_marks)
        # 124/125 don't pull the guest log back, report it as missing
        # instead of pointing at a file which doesn't exist
        guest_log = f"/var/log/gmv/{vm['name']}/test-{rid}.log"
        if not os.path.exists(guest_log):
            guest_log = None
        rec = {"name": t["name"], "run_id": rid, "rc": rc,
               "elapsed_s": round(elapsed, 1),
               "log": guest_log,
               "stdout": str(job_dir / f"test-{rid}.log"),
               "stopped_by_fail_fast": stopped}
        vm["test_results"].append(rec)
        print(f"[{vm['name']}] test {n} done: rc {rc}"
              f"{' (stopped by fail_fast)' if stopped else ''}")
        if state.fail_fast and rc in (124, 125, 126):
            trigger_fail_fast(vm["name"], state, job_dir)


def kernel_argv(vm_name, k):
    """Map the merged kernel config to a kernel_install.sh invocation."""
    argv = [str(KI_SH), "-n", vm_name, f"-{k['way'][0]}", k["source"]]
    if k["pkg"] != "kernel":
        argv += ["-p", k["pkg"]]
    if k["once"]:
        argv += ["--once"]
    if k["no_reboot"]:
        argv += ["--no-reboot"]
    if k["timeout"] is not None:
        argv += ["--timeout", str(k["timeout"])]
    return argv


def stage2_kernels(job, job_id):
    """Install the kernels concurrently, one kernel_install.sh per VM,
    each with its own log. A failing install waits for the other
    in-flight installs to finish naturally before the job aborts."""
    procs = []
    for vm in job["vms"]:
        k = vm["eff_kernel"]
        if k is None:
            continue
        ensure_vm_logdir(vm["name"])
        log_path = Path(f"/var/log/gmv/{vm['name']}/kernel-install-{job_id}.log")
        lf = open(log_path, "w")
        argv = kernel_argv(vm["name"], k)
        print(f"[{vm['name']}] installing the kernel ({k['way']}) ...")
        p = subprocess.Popen(argv, stdout=lf, stderr=lf, cwd=str(GMV_DIR))
        procs.append((vm, p, lf, log_path))
    for vm, p, lf, log_path in procs:
        rc = p.wait()
        lf.close()
        vm["kernel_rc"] = rc
        vm["kernel_log"] = str(log_path)
        if rc != 0:
            print(f"[{vm['name']}] kernel install FAILED (rc {rc}), "
                  f"log: {log_path}", file=sys.stderr)
        else:
            print(f"[{vm['name']}] kernel installed")
    return all(vm["kernel_rc"] == 0 for vm in job["vms"]
               if vm["eff_kernel"] is not None)


def stage3_tests(job, state, job_dir, job_id):
    with ThreadPoolExecutor(max_workers=len(job["vms"])) as ex:
        futs = [ex.submit(run_vm_tests, job, vm, state, job_dir, job_id)
                for vm in job["vms"]]
        for f in futs:
            f.result()
    if state.abort.is_set():
        return 1
    for vm in job["vms"]:
        if any(r["rc"] != 0 for r in vm["test_results"]):
            return 1
    return 0


def build_topology(job):
    """SERVERS/CLIENTS (the Beaker convention doltests reads) from the
    resolved ips of the role'd VMs."""
    topology = {}
    if any(vm["role"] in ("SERVER", "CLIENT") for vm in job["vms"]):
        topology["SERVERS"] = " ".join(vm["ip"] for vm in job["vms"]
                                       if vm["role"] == "SERVER")
        topology["CLIENTS"] = " ".join(vm["ip"] for vm in job["vms"]
                                       if vm["role"] == "CLIENT")
    return topology


def write_summary(job, state, job_dir, job_id, job_rc):
    s = {"job_id": job_id, "job_name": job["job_name"],
         "network": job["network"], "fail_fast": job["fail_fast"],
         "job_json": str(job_dir / "job.json"), "vms": [], "job_rc": job_rc}
    for vm in job["vms"]:
        if vm["eff_kernel"] is not None:
            kernel = {"rc": vm["kernel_rc"], "uname": vm["uname"],
                      "no_reboot": vm["eff_kernel"]["no_reboot"],
                      "log": vm["kernel_log"]}
        else:
            kernel = {"skipped": True, "uname": vm["uname"]}
        tests = list(vm["test_results"])
        tests += [{"name": m["name"], "skipped": True}
                  for m in vm["test_marks"]]
        s["vms"].append({"name": vm["name"], "role": vm["role"],
                         "ip": vm["ip"], "kernel": kernel, "tests": tests})
    with open(job_dir / "summary.json", "w") as f:
        json.dump(s, f, indent=2)
    return s


def print_summary(s):
    print(f"Job {s['job_id']} summary (network {s['network']}, "
          f"fail_fast {s['fail_fast']}):")
    for vm in s["vms"]:
        k = vm["kernel"]
        if k.get("skipped"):
            kline = "no kernel install"
        elif k["rc"] != 0:
            kline = f"kernel install FAILED (rc {k['rc']})"
        elif k["uname"] is None:
            # The uname probe did not run yet (e.g. a stage-2 abort)
            kline = "kernel installed"
        elif k["no_reboot"]:
            kline = f"kernel installed (not rebooted): {k['uname']}"
        else:
            kline = f"kernel: {k['uname']}"
        print(f"  {vm['name']} ({vm['role'] or '-'}, {vm['ip']}): {kline}")
        for t in vm["tests"]:
            if t.get("skipped"):
                print(f"    test {t['name']}: skipped (fail_fast)")
            else:
                extra = ", stopped by fail_fast" if t["stopped_by_fail_fast"] else ""
                print(f"    test {t['name']} ({t['run_id']}): rc {t['rc']} "
                      f"({t['elapsed_s']}s){extra}")
                print(f"      log: {t['log']}")
    print(f"job rc: {s['job_rc']}")
    print(f"summary: /var/log/gmv/jobs/{s['job_id']}/summary.json")


def main():
    ap = argparse.ArgumentParser(
        prog="job_submit", add_help=True,
        description="Run a multi-machine test job (see the README)")
    ap.add_argument("job_json", help="the job config JSON file")
    ap.add_argument("--job-id", help="override the job id "
                    "(default <job_name>-<date>-<pid>)")
    args = ap.parse_args()

    if os.geteuid() != 0:
        die("Permission not enough! Please run with root or sudo")
    for cmd in ("virsh", "ssh"):
        if shutil.which(cmd) is None:
            die(f"Miss {cmd} command!")

    job, errors = validate_job(args.job_json)
    if errors:
        print_schema_errors(errors)
        sys.exit(1)
    # The runtime fields of every VM, filled by the stages
    for vm in job["vms"]:
        vm["ip"] = None
        vm["kernel_rc"] = None
        vm["kernel_log"] = None
        vm["uname"] = None
        vm["test_results"] = []
        vm["test_marks"] = []
    job_id = args.job_id
    if job_id is None:
        job_id = f"{job['job_name']}-{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}"
    if not RE_NAME.match(job_id):
        die(f"Invalid job id \"{job_id}\"")
    job_dir = JOB_ROOT / job_id
    if job_dir.exists():
        die(f"The job archive dir {job_dir} already exists, pick another --job-id")

    # Stage 1: precheck, topology, archive
    check_network(job["network"])
    for vm in job["vms"]:
        if not vm_running(vm["name"]):
            die(f"{vm['name']} is not running, please start it first: "
                f"gmv -n {vm['name']} -S")
        vm["ip"] = resolve_ip(vm["name"], job["network"])
        if vm["ip"] is None:
            die(f"Can't get an ipv4 address of {vm['name']} on the "
                f"{job['network']} network")
        wait_virt_ssh(vm["name"], vm["ip"])
    job["topology"] = build_topology(job)
    job_dir.mkdir(parents=True)
    shutil.copyfile(args.job_json, job_dir / "job.json")
    print(f"Job {job_id} started, archive: {job_dir}")

    state = JobState(job["fail_fast"], job["network"])

    # Stage 2: the kernel barrier
    if not stage2_kernels(job, job_id):
        print("Aborting the job: a kernel install failed", file=sys.stderr)
        s = write_summary(job, state, job_dir, job_id, 1)
        print_summary(s)
        sys.exit(1)

    # The kernel install rebooted the VMs: refresh the ips (a bridge
    # DHCP can hand out a new one) and rebuild the topology before the
    # uname probe and the tests. A bridge nic's agent-reported address
    # can take a few seconds longer than the NAT ssh, retry like the
    # ssh wait; a failure here still writes the summary first
    for vm in job["vms"]:
        for i in range(13):
            vm["ip"] = resolve_ip(vm["name"], job["network"])
            if vm["ip"] is not None:
                break
            if i < 12:
                time.sleep(5)
        if vm["ip"] is None:
            print(f"Can't get an ipv4 address of {vm['name']} on the "
                  f"{job['network']} network after the kernel install",
                  file=sys.stderr)
            s = write_summary(job, state, job_dir, job_id, 1)
            print_summary(s)
            sys.exit(1)
        try:
            wait_virt_ssh(vm["name"], vm["ip"])
        except SystemExit:
            s = write_summary(job, state, job_dir, job_id, 1)
            print_summary(s)
            sys.exit(1)
    job["topology"] = build_topology(job)

    # uname -r of every VM for the summary
    for vm in job["vms"]:
        rc, out, _ = run_ssh(vm["ip"], "uname -r")
        vm["uname"] = out.strip() if rc == 0 else None

    # Stage 3: the tests
    job_rc = stage3_tests(job, state, job_dir, job_id)

    # Stage 4: the summary
    s = write_summary(job, state, job_dir, job_id, job_rc)
    print_summary(s)
    sys.exit(job_rc)


if __name__ == "__main__":
    main()
