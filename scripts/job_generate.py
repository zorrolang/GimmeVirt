#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

"""Render a schema v1 job JSON -- pure CLI mode, or from a template
file plus CLI overrides -- or validate a hand-written job file. A
pure local tool: no root needed, nothing talks to the VMs, and it is
completely suite-agnostic (no scenario names are hardcoded).

Usage:
  job_generate.py [--template FILE|NAME] [options]
  job_generate.py --validate job.json [--schema-only]

Pure CLI mode (no --template): the job starts from a minimal skeleton
(schema_version 1, job_name "job", network "default") and the VMs are
built from --vm-name (role-less), --server and --client; at least one
VM is required. The defaults block is only created when an option
actually sets it (no empty defaults.test.env). -- CMD ... writes
tests=[{"name": "run", "cmd": [...]}] to every constructed VM.

Template mode: --template takes a local JSON file path, or a name
resolved under job-templates/<name>.json (the job-templates/
directory is not required to exist). The per-role options then
REPLACE the matching VM lists of the template (--vm-name replaces the
role-less VMs), and -- CMD ... targets every CLIENT VM when the
template has CLIENT roles, all its VMs otherwise.

Options:
  --out FILE          write the JSON to FILE (without it, the stdout
                      carries the pure JSON; the submit hint line only
                      prints with --out, on stderr)
  --job-name NAME     the job_name field
  --network NET       the network field ("default", "br0", ...)
  --fail-fast         set fail_fast to true
  --vm-name NAME ...  role-less VMs (repeatable, multi-name)
  --server NAME ...   SERVER VMs (repeatable, multi-name)
  --client NAME ...   CLIENT VMs (repeatable, multi-name)
  --src DIR           defaults.test.src (the test source tree)
  --dst DIR           defaults.test.dst
  --timeout N         defaults.test.timeout
  -e KEY=VAL          into defaults.test.env (repeatable)
  --kernel WAY SRC    build a defaults.kernel block (koji/repo/dir/src)
  --pkg NAME          with --kernel: the package family
  --once              with --kernel: grub2-reboot once
  --no-reboot         with --kernel: install without rebooting
  --kernel-timeout N  with --kernel: the install timeout
  -- CMD ...          the test command (see the target rules above)
  --set PATH=VAL      deep override, strongest, repeatable. The path
                      is dot-separated; integer segments index lists
                      (non-negative, out of range is an error); a
                      value whose second-to-last segment is "env"
                      stays a raw string, other values are parsed as
                      JSON literals when possible (bool/int/null),
                      falling back to the raw string

The generated job is self-checked against the schema (without the
host path existence checks) before it is written out.
"""

import argparse
import copy
import json
import os
import sys
from pathlib import Path

from job_schema import validate_job, validate_job_dict

GMV_DIR = Path(__file__).resolve().parent.parent
TPL_DIR = GMV_DIR / "job-templates"


def die(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


def load_template(value):
    """A local JSON file path, or a name under job-templates/."""
    if os.path.isfile(value):
        path = value
    else:
        path = TPL_DIR / f"{value}.json"
        if not path.is_file():
            die(f"Can't find the template {value} (not a file, and no "
                f"{path})")
    try:
        with open(path) as f:
            data = json.load(f)
    except OSError as e:
        die(f"Can't read the template {path}: {e}")
    except json.JSONDecodeError as e:
        die(f"Invalid JSON in {path}: {e}")
    if not isinstance(data, dict):
        die(f"The template {path} must be an object")
    return data


def type_value(raw, segs):
    """The --set value: raw strings under env paths, JSON literals
    elsewhere when they parse (bool/int/null/...), raw otherwise."""
    if len(segs) >= 2 and segs[-2] == "env":
        return raw
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return raw


def set_one(obj, path, raw):
    """Overlay one PATH=VAL onto the job dict: dot segments, integer
    segments index lists (non-negative, never creating new elements)."""
    segs = path.split(".")
    if not all(segs):
        die(f'Invalid --set path "{path}"')
    val = type_value(raw, segs)
    node = obj
    for seg in segs[:-1]:
        if isinstance(node, dict):
            if seg not in node:
                node[seg] = {}
            node = node[seg]
        elif isinstance(node, list):
            if not seg.isdigit():
                die(f'Invalid --set path "{path}": "{seg}" is not a '
                    "list index")
            idx = int(seg)
            if idx < 0 or idx >= len(node):
                die(f'Invalid --set path "{path}": index {idx} is out '
                    "of range")
            node = node[idx]
        else:
            die(f'Invalid --set path "{path}": "{seg}" crosses a '
                "non-container value")
    last = segs[-1]
    if isinstance(node, dict):
        node[last] = val
    elif isinstance(node, list):
        if not last.isdigit():
            die(f'Invalid --set path "{path}": "{last}" is not a '
                "list index")
        idx = int(last)
        if idx < 0 or idx >= len(node):
            die(f'Invalid --set path "{path}": index {idx} is out of '
                "range")
        node[idx] = val
    else:
        die(f'Invalid --set path "{path}": the last segment lands on a '
            "non-container value")


def flatten(groups):
    vals = [n for grp in (groups or []) for n in grp]
    return vals or None


def replace_role(vms, role, names):
    """Replace the whole VM list of a role (SERVER/CLIENT/None) with
    copies of the template's entry, one per given name (the template
    defaults are dropped, never appended to)."""
    proto = next((vm for vm in vms if vm.get("role") == role), None)
    idx = vms.index(proto) if proto else len(vms)
    vms[:] = [vm for vm in vms if vm.get("role") != role]
    if not names:
        return
    if proto is None:
        label = "role-less" if role is None else role
        die(f"The template has no {label} VM to replace")
    repl = [dict(copy.deepcopy(proto), name=n) for n in names]
    vms[min(idx, len(vms)):min(idx, len(vms))] = repl


def build_vm(name, role):
    vm = {"name": name, "tests": []}
    if role is not None:
        vm["role"] = role
    return vm


def generate(args):
    template_used = args.template is not None
    if template_used:
        job = load_template(args.template)
    else:
        job = {"schema_version": 1, "job_name": "job",
               "network": "default", "vms": []}

    if args.job_name is not None:
        job["job_name"] = args.job_name
    if args.network is not None:
        job["network"] = args.network
    if args.fail_fast:
        job["fail_fast"] = True

    # defaults.test, only when something actually sets it. The -e
    # pairs MERGE into the env (a template may already carry env keys
    # which must survive), the scalar fields are written separately
    env = {}
    for e in args.envs or []:
        k, sep, v = e.partition("=")
        if not sep or not k:
            die(f'Invalid env "{e}", need KEY=VAL')
        env[k] = v
    if env:
        job.setdefault("defaults", {}).setdefault("test", {}) \
            .setdefault("env", {}).update(env)
    t = {}
    if args.src is not None:
        t["src"] = args.src
    if args.dst is not None:
        t["dst"] = args.dst
    if args.timeout is not None:
        t["timeout"] = args.timeout
    if t:
        job.setdefault("defaults", {}).setdefault("test", {}).update(t)

    if not args.kernel and (args.pkg is not None or args.once
                            or args.no_reboot
                            or args.kernel_timeout is not None):
        die("--pkg/--once/--no-reboot/--kernel-timeout require --kernel")
    if args.kernel:
        way, source = args.kernel
        k = job.setdefault("defaults", {}).setdefault("kernel", {})
        k["way"] = way
        k["source"] = source
        if args.pkg is not None:
            k["pkg"] = args.pkg
        if args.once:
            k["once"] = True
        if args.no_reboot:
            k["no_reboot"] = True
        if args.kernel_timeout is not None:
            k["timeout"] = args.kernel_timeout

    servers = flatten(args.server)
    clients = flatten(args.client)
    plain = flatten(args.vm_name)
    vms = job.get("vms", [])
    if template_used:
        if servers is not None:
            replace_role(vms, "SERVER", servers)
        if clients is not None:
            replace_role(vms, "CLIENT", clients)
        if plain is not None:
            replace_role(vms, None, plain)
    else:
        for n in servers or []:
            vms.append(build_vm(n, "SERVER"))
        for n in clients or []:
            vms.append(build_vm(n, "CLIENT"))
        for n in plain or []:
            vms.append(build_vm(n, None))
        if not vms:
            die("Miss at least one VM: use --vm-name/--server/--client "
                "(or --template)")
        job["vms"] = vms

    if args.cmd:
        if template_used:
            targets = [vm for vm in vms if vm.get("role") == "CLIENT"]
            if not targets:
                targets = vms
        else:
            targets = vms
        for vm in targets:
            # Only the command is replaced: a template's tests[0] may
            # carry env/src/dst/timeout and further tests, keep them
            tests = vm.setdefault("tests", [])
            if not tests:
                tests.append({"name": "run"})
            tests[0]["cmd"] = list(args.cmd)

    for s in args.sets or []:
        path, sep, raw = s.partition("=")
        if not sep or not path:
            die(f'Invalid --set "{s}", need PATH=VAL')
        set_one(job, path, raw)

    # The schema check runs on a copy: it returns the NORMALIZED form
    # (d_env/eff_kernel/eff), while the output must stay in the schema
    # shape
    _, errors = validate_job_dict(copy.deepcopy(job), check_paths=False)
    if errors:
        for where, msg in errors:
            print(f"{where}: {msg}", file=sys.stderr)
        die("the generated job does not pass the schema check")

    out = json.dumps(job, indent=2) + "\n"
    if args.out:
        try:
            with open(args.out, "w") as f:
                f.write(out)
        except OSError as e:
            die(f"Can't write {args.out}: {e}")
        print(f"sudo ./scripts/job_submit.py {args.out}", file=sys.stderr)
    else:
        print(out, end="")


def validate_mode(args):
    job, errors = validate_job(args.validate,
                               check_paths=not args.schema_only)
    if errors:
        for where, msg in errors:
            print(f"{where}: {msg}", file=sys.stderr)
        print(f"{len(errors)} error(s) in {args.validate}", file=sys.stderr)
        sys.exit(1)
    print(f"{args.validate}: valid schema v1 job")
    sys.exit(0)


def main():
    ap = argparse.ArgumentParser(
        prog="job_generate",
        description="Render a schema v1 job JSON (pure CLI or from a "
                    "template file), or validate a hand-written job file")
    ap.add_argument("--validate", metavar="JOB",
                    help="validate a job JSON file instead of generating")
    ap.add_argument("--schema-only", action="store_true",
                    help="with --validate: skip the host path checks")
    ap.add_argument("--template", metavar="FILE|NAME",
                    help="start from a local JSON file, or a name under "
                    "job-templates/")
    ap.add_argument("--out", metavar="FILE")
    ap.add_argument("--job-name")
    ap.add_argument("--network")
    ap.add_argument("--fail-fast", action="store_true")
    ap.add_argument("--vm-name", action="append", nargs="+", metavar="NAME")
    ap.add_argument("--server", action="append", nargs="+", metavar="NAME")
    ap.add_argument("--client", action="append", nargs="+", metavar="NAME")
    ap.add_argument("--src")
    ap.add_argument("--dst")
    ap.add_argument("--timeout", type=int)
    ap.add_argument("-e", "--env", action="append", metavar="KEY=VAL",
                    dest="envs")
    ap.add_argument("--kernel", nargs=2, metavar=("WAY", "SOURCE"))
    ap.add_argument("--pkg")
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--no-reboot", action="store_true")
    ap.add_argument("--kernel-timeout", type=int)
    ap.add_argument("--set", action="append", metavar="PATH=VAL",
                    dest="sets")
    ap.add_argument("cmd", nargs="*", help="after --: the test command "
                    "(every constructed VM, or every CLIENT of a "
                    "template which has CLIENT roles)")
    args = ap.parse_args()

    if args.validate is not None:
        gen_opts = (args.template, args.out, args.job_name, args.network,
                    args.fail_fast, args.vm_name, args.server, args.client,
                    args.src, args.dst, args.envs, args.kernel, args.pkg,
                    args.once, args.no_reboot, args.sets, args.cmd)
        if any(gen_opts) or args.timeout is not None or \
           args.kernel_timeout is not None:
            die("--validate conflicts with the generation options")
        validate_mode(args)
    if args.schema_only:
        die("--schema-only only works with --validate")
    generate(args)


if __name__ == "__main__":
    main()
