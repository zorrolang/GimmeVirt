# SPDX-License-Identifier: GPL-2.0+
# Copyright (c) 2026 Zorro Lang <zlang@kernel.org>. All Rights Reserved.

"""Validation of the schema v1 job JSON, shared by job_submit.py and
the upcoming job_generate.py.

A pure library: no sys.exit, nothing printed -- the callers decide how
to present the errors. Both entry points collect ALL problems (not
fail-fast) and return (job, errors):

  validate_job(path, check_paths=True)       read + validate a file
  validate_job_dict(data, check_paths=True)  validate a parsed dict

job is the normalized dict carrying the merged effective config (the
per-VM eff_kernel, the per-test eff (src, dst, timeout) tuple);
errors is a list of (field_path, message) tuples, empty when the job
is valid. A wrong-typed parent node is reported once and never
descended into, so its children can't produce cascading errors.

check_paths gates the host-side path existence checks (the test src
directory and the dir/src kernel sources); schema-only callers pass
False. Path normalization (abspath/normpath) always happens.
"""

import json
import os
import re

RE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
RE_ENVKEY = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
RE_PKG = re.compile(r"^[A-Za-z0-9._-]+$")
RE_HTTP = re.compile(r"^https?://")

TOP_FIELDS = {"schema_version", "job_name", "network", "fail_fast",
              "defaults", "vms"}
DEFAULTS_FIELDS = {"kernel", "test"}
KERNEL_FIELDS = {"way", "source", "pkg", "once", "no_reboot", "timeout"}
TEST_DEFAULTS_FIELDS = {"src", "dst", "timeout", "env"}
VM_FIELDS = {"name", "role", "kernel", "env", "tests"}
TEST_FIELDS = {"name", "cmd", "src", "dst", "env", "timeout"}
KERNEL_WAYS = ("koji", "repo", "dir", "src")

_ABSENT = object()


def _err(errors, where, msg):
    errors.append((where, msg))


def _path(where, key):
    """The dotted field path: callers pass the PARENT path (or "" at
    the top level), so the paths never double the field name."""
    return key if not where else f"{where}.{key}"


def check_fields(obj, allowed, where, errors):
    for key in obj:
        if key not in allowed:
            _err(errors, _path(where, key), "unknown field")


def get_req_str(obj, key, where, errors, regex=None):
    """The required string, or None: missing/wrong type/empty/invalid
    each append exactly one error."""
    if key not in obj:
        _err(errors, _path(where, key), "is required")
        return None
    v = obj[key]
    if not isinstance(v, str):
        _err(errors, _path(where, key), "must be a string")
        return None
    if not v.strip():
        _err(errors, _path(where, key), "must not be empty")
        return None
    if regex and not regex.match(v):
        _err(errors, _path(where, key), f'invalid value "{v}"')
        return None
    return v


def opt_str(obj, key, where, errors, regex=None):
    if key not in obj or obj[key] is None:
        return None
    v = obj[key]
    if not isinstance(v, str):
        _err(errors, _path(where, key), "must be a string")
        return None
    if regex and not regex.match(v):
        _err(errors, _path(where, key), f'invalid value "{v}"')
        return None
    return v


def opt_bool(obj, key, where, errors, default=False):
    if key not in obj:
        return default
    v = obj[key]
    if not isinstance(v, bool):
        _err(errors, _path(where, key), "must be a boolean")
        return default
    return v


def opt_int(obj, key, where, errors):
    if key not in obj or obj[key] is None:
        return None
    v = obj[key]
    if isinstance(v, bool) or not isinstance(v, int):
        _err(errors, _path(where, key),
             "must be an integer (bool is not accepted)")
        return None
    if v < 0:
        _err(errors, _path(where, key), f"must not be negative: {v}")
        return None
    return v


def check_env(env, where, errors):
    if not isinstance(env, dict):
        _err(errors, where, "must be an object of KEY: value strings")
        return {}
    out = {}
    for k, v in env.items():
        if not isinstance(k, str) or not RE_ENVKEY.match(k):
            _err(errors, _path(where, k), "invalid env key")
            continue
        if not isinstance(v, str):
            _err(errors, _path(where, k), "must be a string")
            continue
        out[k] = v
    return out


def check_host_dir(path, where, errors, check_paths=True):
    """The host test source directory, normalized to an absolute path.
    The existence check is gated by check_paths (a generated job may
    reference a directory which doesn't exist yet)."""
    if not isinstance(path, str) or not path.strip():
        _err(errors, where, "must be a non-empty string (a host directory)")
        return None
    p = os.path.abspath(os.path.normpath(path))
    if check_paths and not os.path.isdir(p):
        _err(errors, where, f"can't find the test source directory: {path}")
    return p


def check_abs_path(path, where, errors):
    if not isinstance(path, str):
        _err(errors, where, "must be a string")
        return None
    if not path.startswith("/"):
        _err(errors, where, f"must be an absolute path: {path}")
        return None
    return os.path.normpath(path)


def parse_kernel_block(k, where, errors, check_paths=True):
    """Parse and type-check a complete kernel block (way/source set).
    Returns the dict or None when the block is unusable."""
    check_fields(k, KERNEL_FIELDS, where, errors)
    way = get_req_str(k, "way", where, errors)
    if way is not None and way not in KERNEL_WAYS:
        _err(errors, f"{where}.way",
             f'invalid kernel way "{way}" (koji/repo/dir/src)')
        way = None
    source = get_req_str(k, "source", where, errors)
    pkg = k.get("pkg", "kernel")
    if not isinstance(pkg, str) or not RE_PKG.match(pkg):
        _err(errors, f"{where}.pkg", f'invalid package name "{pkg}"')
        pkg = "kernel"
    once = opt_bool(k, "once", where, errors)
    no_reboot = opt_bool(k, "no_reboot", where, errors)
    timeout = opt_int(k, "timeout", where, errors)
    if way is None or source is None:
        return None
    block = {"way": way, "source": source, "pkg": pkg, "once": once,
             "no_reboot": no_reboot, "timeout": timeout}
    check_kernel_source(block, where, errors, check_paths)
    return block


def check_kernel_partial(k, where, errors):
    """Type-check a per-VM kernel object (fields may be partial). A
    null field gets exactly one error and skips its type checks, and
    the way membership is only tested after the non-empty-string
    check -- no duplicate errors for the same field."""
    check_fields(k, KERNEL_FIELDS, where, errors)
    # Only the KNOWN fields, in the dict order (a set would randomize
    # the error order), and unknown fields with null values are left
    # to their own "unknown field" error alone
    null_keys = [key for key in k if key in KERNEL_FIELDS
                 and k[key] is None]
    for key in null_keys:
        _err(errors, _path(where, key),
             "null is not allowed, omit the field instead")
    if "way" in k and "way" not in null_keys:
        if not isinstance(k["way"], str) or not k["way"].strip():
            _err(errors, _path(where, "way"), "must be a non-empty string")
        elif k["way"] not in KERNEL_WAYS:
            _err(errors, _path(where, "way"),
                 f'invalid kernel way "{k["way"]}" (koji/repo/dir/src)')
    if "source" in k and "source" not in null_keys and \
       (not isinstance(k["source"], str) or not k["source"].strip()):
        _err(errors, _path(where, "source"), "must be a non-empty string")
    if "pkg" in k and "pkg" not in null_keys and \
       (not isinstance(k["pkg"], str) or not RE_PKG.match(k["pkg"])):
        _err(errors, _path(where, "pkg"),
             f'invalid package name "{k["pkg"]}"')
    for key in ("once", "no_reboot"):
        if key in k and key not in null_keys and \
           not isinstance(k[key], bool):
            _err(errors, _path(where, key), "must be a boolean")
    if "timeout" in k and "timeout" not in null_keys:
        opt_int(k, "timeout", where, errors)


def check_kernel_source(k, where, errors, check_paths=True):
    """Validate way/source together, AFTER the defaults+vm merge. The
    local paths are made absolute right away: stage 2 runs
    kernel_install.sh with cwd=GMV_DIR, a relative source would
    resolve against the repo, not the caller's directory."""
    way, source = k["way"], k["source"]
    if way in ("koji", "repo"):
        if not RE_HTTP.match(source):
            _err(errors, f"{where}.source",
                 "must be an http(s) link for the "
                 f"{way} way: {source}")
    else:
        source = os.path.abspath(os.path.normpath(source))
        if way == "dir":
            if check_paths and not os.path.isdir(source):
                _err(errors, f"{where}.source",
                     f"can't find the kernel rpm directory: {source}")
        elif check_paths and not os.path.isfile(os.path.join(source,
                                                             "Makefile")):
            _err(errors, f"{where}.source",
                 f"can't find the kernel source tree (no Makefile): {source}")
        k["source"] = source


def validate_job(path, check_paths=True):
    path = str(path)
    try:
        with open(path) as f:
            data = json.load(f)
    except OSError as e:
        return None, [(path, f"can't read the job file: {e}")]
    except json.JSONDecodeError as e:
        return None, [(path, f"invalid JSON: {e}")]
    return validate_job_dict(data, check_paths)


def validate_job_dict(data, check_paths=True):
    """Validate a parsed job dict. Returns (job, errors): job carries
    the merged effective config (eff_kernel per VM, the eff (src, dst,
    timeout) tuple per test), errors is the full (field_path, message)
    list."""
    errors = []
    job = {"job_name": None, "network": None, "fail_fast": False,
           "d_env": {}, "vms": []}

    if not isinstance(data, dict):
        _err(errors, "the job object", "must be an object")
        return job, errors
    check_fields(data, TOP_FIELDS, "", errors)

    # In Python "True == 1" holds, an explicit bool check keeps a
    # JSON "schema_version": true from slipping through
    sv = data.get("schema_version")
    if isinstance(sv, bool) or sv != 1:
        _err(errors, "schema_version",
             f"only schema_version 1 is supported, got {sv!r}")

    job["job_name"] = get_req_str(data, "job_name", "", errors, RE_NAME)
    net = get_req_str(data, "network", "", errors)
    if net is not None:
        if net.startswith("bridge:"):
            _err(errors, "network", f'invalid network "{net}": use the '
                 'bridge name directly (e.g. "br0"), not "bridge:<name>"')
        elif not RE_NAME.match(net):
            _err(errors, "network", f'invalid network name "{net}"')
    job["network"] = net
    job["fail_fast"] = opt_bool(data, "fail_fast", "", errors)

    # defaults: a wrong-typed parent is never descended into
    defaults = data.get("defaults", {})
    if defaults is None or not isinstance(defaults, dict):
        _err(errors, "defaults", "must be an object (or omitted)")
        defaults = {}
    else:
        check_fields(defaults, DEFAULTS_FIELDS, "defaults", errors)

    d_kernel = None
    if "kernel" in defaults:
        if defaults["kernel"] is None or not isinstance(defaults["kernel"],
                                                        dict):
            _err(errors, "defaults.kernel", "must be an object")
        else:
            d_kernel = parse_kernel_block(defaults["kernel"],
                                          "defaults.kernel", errors,
                                          check_paths)

    d_test = defaults.get("test", {})
    if d_test is None or not isinstance(d_test, dict):
        _err(errors, "defaults.test", "must be an object")
        d_test = {}
    else:
        check_fields(d_test, TEST_DEFAULTS_FIELDS, "defaults.test", errors)
    d_src = opt_str(d_test, "src", "defaults.test", errors)
    if d_src is not None:
        d_src = check_host_dir(d_src, "defaults.test.src", errors,
                               check_paths)
    d_dst = opt_str(d_test, "dst", "defaults.test", errors)
    if d_dst is not None:
        d_dst = check_abs_path(d_dst, "defaults.test.dst", errors)
    d_timeout = opt_int(d_test, "timeout", "defaults.test", errors)
    job["d_env"] = check_env(d_test.get("env", {}), "defaults.test.env",
                             errors)

    vms_raw = data.get("vms")
    if not isinstance(vms_raw, list) or not vms_raw:
        _err(errors, "vms", "must be a list with at least one VM")
        return job, errors

    seen = set()
    for i, vm in enumerate(vms_raw):
        where = f"vms[{i}]"
        if not isinstance(vm, dict):
            _err(errors, where, "must be an object")
            continue
        check_fields(vm, VM_FIELDS, where, errors)
        name = get_req_str(vm, "name", where, errors, RE_NAME)
        if name is not None:
            if name in seen:
                _err(errors, f"{where}.name", f'duplicate VM name "{name}"')
            seen.add(name)
        role = vm.get("role")
        if role is not None and role not in ("SERVER", "CLIENT"):
            _err(errors, f"{where}.role",
                 f'invalid role "{role}" (SERVER, CLIENT, or omitted/null)')
        vmenv = check_env(vm.get("env", {}), f"{where}.env", errors)

        vm_kernel = vm.get("kernel", _ABSENT)
        eff_kernel = None
        if vm_kernel is not _ABSENT:
            if vm_kernel is not None:
                if not isinstance(vm_kernel, dict):
                    _err(errors, f"{where}.kernel",
                         "must be an object, null, or omitted")
                else:
                    before = len(errors)
                    check_kernel_partial(vm_kernel, f"{where}.kernel",
                                         errors)
                    # Only validate the merged result when the partial
                    # block itself is clean (a broken child must not
                    # cascade into the merged checks)
                    if len(errors) == before:
                        eff_kernel = dict(d_kernel or {})
                        eff_kernel.update(vm_kernel)
                        # The merged block always carries every key,
                        # even without defaults.kernel (stage 2 and
                        # the summary read pkg/once/no_reboot/timeout)
                        eff_kernel.setdefault("pkg", "kernel")
                        eff_kernel.setdefault("once", False)
                        eff_kernel.setdefault("no_reboot", False)
                        eff_kernel.setdefault("timeout", None)
                        if "way" not in eff_kernel or \
                           "source" not in eff_kernel:
                            _err(errors, f"{where}.kernel",
                                 "misses way/source and no "
                                 "defaults.kernel is set")
                        else:
                            check_kernel_source(eff_kernel,
                                                f"{where}.kernel", errors,
                                                check_paths)
        else:
            eff_kernel = d_kernel

        tests_raw = vm.get("tests", [])
        if tests_raw is None:
            tests_raw = []
        if not isinstance(tests_raw, list):
            _err(errors, f"{where}.tests", "must be a list")
            tests_raw = []
        tests = []
        for j, t in enumerate(tests_raw):
            tw = f"{where}.tests[{j}]"
            if not isinstance(t, dict):
                _err(errors, tw, "must be an object")
                continue
            check_fields(t, TEST_FIELDS, tw, errors)
            tname = get_req_str(t, "name", tw, errors)
            cmd = t.get("cmd")
            if not isinstance(cmd, list) or not cmd or \
               any(not isinstance(c, str) for c in cmd):
                _err(errors, f"{tw}.cmd",
                     "must be a non-empty list of strings")
                cmd = []
            src = t.get("src", _ABSENT)
            if src is not _ABSENT and src is not None:
                src = check_host_dir(src, f"{tw}.src", errors, check_paths)
            dst = opt_str(t, "dst", tw, errors)
            if dst is not None:
                dst = check_abs_path(dst, f"{tw}.dst", errors)
            tenv = check_env(t.get("env", {}), f"{tw}.env", errors)
            ttimeout = opt_int(t, "timeout", tw, errors)

            # The effective (src, dst, timeout): an explicit null src
            # skips the sync; the default dst is /root/<src basename>.
            # A skipped sync still keeps the working directory of
            # defaults.test.src (skipping must not change it), unless
            # dst is given
            esrc = src if src is not _ABSENT else d_src
            edst = dst if dst is not None else d_dst
            if esrc is not None and not edst:
                edst = "/root/" + os.path.basename(esrc.rstrip("/"))
            if not edst:
                if d_src:
                    edst = "/root/" + os.path.basename(d_src.rstrip("/"))
                else:
                    edst = "/root"
            etimeout = ttimeout if ttimeout is not None else d_timeout
            tests.append({"name": tname, "cmd": list(cmd), "env": tenv,
                          "eff": (esrc, edst, etimeout)})

        job["vms"].append({"name": name, "role": role,
                           "eff_kernel": eff_kernel, "env": vmenv,
                           "tests": tests})

    return job, errors
