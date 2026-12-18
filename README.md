# GimmeVirt

"Give me virt". A personal tool to install, boot, and destroy test VMs on
a libvirt host, driven by `virt-install` + cloud-init.

## Requirements

- A Linux host with libvirt (KVM) and the `default` network active
- `curl`, `gawk`, `qemu-img`, `realpath`, `ssh-keygen`, `virsh`,
  `virt-install` (the `new` mode needs them all; `boot` needs `gawk` and
  `virsh`, `list`/`destroy` only `virsh`)
- `virt-customize` and `virt-filesystems` (libguestfs-tools) for the
  offline ssh key injection; without them (or when the host can't
  inspect the image filesystems) gmv falls back to the cloud-init
  injection automatically
- `semanage` (policycoreutils-python-utils) for the persistent SELinux
  labeling of the log directory; without it gmv falls back to `chcon`
  (the label survives only until the next relabel)
- `scripts/test_run.sh` needs `ssh`, `scp` and `gawk` on the host (plus
  `rsync` when `-s` is used; rsync is installed in the VM automatically
  if it's missing)
- `scripts/job_submit.py` needs `python3` (already present on the host
  via virt-install), `virsh` and `ssh`, plus the requirements of the
  stages it runs (kernel_install.sh / test_run.sh)
- `scripts/job_generate.py` only needs `python3`, no root
- Root permission (`sudo` works)
- Runs from any directory (the scripts locate the project root
  themselves)

### RHEL 10 hosts: btrfs image support

RHEL 10 removed the btrfs kernel module from the default repos, so the
guestfs appliance can't inspect btrfs images (e.g. the Fedora Rawhide
cloud image) out of the box. To enable it (note: the `devel` repo and
the package names are RHEL-internal; downstream clones like Rocky may
name them differently):

```bash
sudo dnf config-manager --set-enabled devel
sudo dnf install kernel-modules-internal libguestfs-fssupport
# kernel-modules-internal provides btrfs.ko
# libguestfs-fssupport provides the btrfs userspace tools in the appliance
```

## Quick start

```bash
# Generate the shared ssh key (once), used for VM-to-VM passwordless access
./scripts/ssh_keygen.sh

# (Optional) Copy your host's public key so you can ssh into VMs from the host
cp ~/.ssh/id_ed25519.pub ssh-keys/

# Create a VM from a local cloud qcow2 image
sudo ./gmv -n myvirt -s ./my_image_file.qcow2
```

`gmv` copies the image, sizes it up, creates the extra test disks,
injects the ssh keys, installs the VM, and starts it. See the work modes
below for all the details.

## Work modes

`gmv` has four work modes: `new` (create a VM, the default), `boot`
(start an existing one), `list`, and `destroy`.

### new — create a VM

```
gmv -n|--name <name> [-c ncpu] [-m memsize] [-s|--image-file file]
    [-D|--download-image name] [--image-root path]
    [-T|--template name] [-L|--log-dir dir]
    [--share-dir dir] [--network net ...] [--overwrite] [--console]
    [--ip-timeout <secs>]
```

This is the main mode. It copies a source image as the VM's rootfs
(resized to 20G), creates extra test disks (e.g., for `/mnt/test` and
`/mnt/scratch` in xfstests), injects the ssh keys from `ssh-keys/`,
installs the VM with `virt-install` + cloud-init, and starts it.

| Option | Description |
|---|---|
| `-n`, `--name` | Name of the virt (required). Must start with a letter or digit; only `[A-Za-z0-9._-]` is allowed |
| `-s`, `--image-file` | Local (source) image file, copied as the VM's rootfs. Without it, a cloud image is downloaded automatically to `<image-root>/src_images/` |
| `-D`, `--download-image` | Which cloud image to download when no `-s` is given: `fedora-rawhide` (default), `rocky8`, `rocky9` or `rocky10` |
| `--image-root` | The root path of libvirt images, `/var/lib/libvirt/images` by default |
| `-T`, `--template` | Cloud-init template `cloud-template/<name>.yaml`, `default` by default (see below) |
| `-c` | The number of vCPUs, `4` by default |
| `-m` | The size of memory in MB, `8192` by default |
| `-L`, `--log-dir` | Directory to keep the VM logs in (`dmesg.log`, `output.log`), `/var/log/gmv/<name>` by default (see below) |
| `--share-dir` | Share a host directory into the VM as virtiofs, mounted at `/share` (see below) |
| `--network` | One nic per option, repeatable: a libvirt network name (`default`, the default) or `bridge:<brN>` for a host bridge (see below) |
| `--overwrite` | Destroy and recreate an existing VM with the same name (a running one is refused) |
| `--console` | Attach to the VM's serial console immediately (`Ctrl+]` to detach) |
| `--ip-timeout` | Seconds to wait for an IPv4 address after boot, `180` by default (`0` to skip) |

Examples:

```bash
# Create from a local image, with default hardware
sudo ./gmv -n myvirt -s ./my_image_file.qcow2

# Create without -s: download the latest Fedora Rawhide image first
sudo ./gmv -n rawhide-test

# Download a Rocky Linux cloud image instead
sudo ./gmv -n rocky-test -D rocky10

# Custom hardware and image root (e.g. another disk)
sudo ./gmv -n big-test -s ./fedora.qcow2 -c 8 -m 16384 --image-root /data/libvirt-images

# Use a custom cloud-init template (cloud-template/my-tpl.yaml)
sudo ./gmv -n fedora-xfs -s ./fedora.qcow2 -T my-tpl

# Recreate an existing (shut off) VM from scratch
sudo ./gmv -n fedora-xfs -s ./fedora.qcow2 --overwrite
```

#### The log directory (-L/--log-dir)

Every new VM gets three serial channels; two of them are saved as files
in the log directory of the VM:

| Serial | Purpose | Host file |
|---|---|---|
| ttyS0 | pty console (`virsh console <name>`) | — |
| ttyS1 | kernel dmesg | `<dir>/dmesg.log` |
| ttyS2 | cloud-init / userspace output | `<dir>/output.log` |

`-L` (or `--log-dir`) sets the directory, `/var/log/gmv/<name>` by
default (note: the directory and all its parent directories must be
traversable by the `qemu` user — a custom dir under a 0700 home
directory will not work). All the logs of a VM — these two serial
files today, and the logs its test programs push out by themselves
later — are kept in this directory.

The log files are opened in append mode, so they survive domain
restarts: every reboot (guest reboot, `-S`, or a restart after a kernel
install) keeps appending to the same files, so the log of a failed boot
(e.g. a kernel panic) is never wiped.

A new VM is a new generation: `new` refuses to run if the log directory
already holds files (e.g. the post-mortem logs of a destroyed VM), so
the old logs are never silently lost — check them first, or pass
`--overwrite` to wipe the directory and start fresh. gmv only wipes
directories it created itself (they carry a `.gmv-log` marker with the
VM name and creation date); a random non-empty directory passed as `-L`
is refused even with `--overwrite`. `destroy` leaves the log directory
for post-mortem analysis.

The directory is labeled for qemu automatically (persistent `semanage
fcontext` rule, `chcon` fallback), so the serial logs can be written on
SELinux enforcing hosts.

```bash
sudo ./gmv -n myvirt -s ./fedora.qcow2
tail -f /var/log/gmv/myvirt/dmesg.log    # watch the kernel messages
tail -f /var/log/gmv/myvirt/output.log   # watch the cloud-init install
```

Test programs inside the VM can submit their logs to the host (or any
other file server) over ssh: the VM already carries the shared key
`/root/.ssh/gmv_id`. Authorizing that key on the receiving side is up
to the user, see the ssh keys section below. If the guest can't push
by itself (dead network, already shut off), pull the files out with
`scripts/log_pull.sh` (see below).

#### Sharing a host directory (--share-dir)

`--share-dir <dir>` exports a host directory into the VM as a virtiofs
filesystem, mounted at `/share` on the first boot by cloud-init (and
re-mounted after every reboot via `/etc/fstab`):

```bash
sudo ./gmv -n myvirt -s ./fedora.qcow2 --share-dir /data/vm-share
```

The guest kernel needs virtiofs support (stock >= 5.4 kernels have it,
RHEL 8 family backported it in 8.6+), and gmv sets up the host side
automatically (the `virt_use_fusefs` SELinux boolean and the
`svirt_image_t` label of the shared directory and the files already
inside it). Note: virtiofs only supports the passthrough access mode,
so guest-created files keep their guest ownership on the host. Use a
dedicated directory for the share (not `$HOME` or a system directory).
A custom template without the `@@GMV_SHARE_MOUNT@@` placeholder gets a
warning and the share stays unmounted.

#### Networks (--network)

One nic per `--network`, repeatable for a multi-nic VM. Without the
option, the VM gets one nic on the `default` NAT network as before:

```bash
sudo ./gmv -n nat-only -s ./fedora.qcow2

# A VM on a host bridge, reachable from other machines on the LAN
# (the bridge is created with scripts/bridge.sh, see below)
sudo ./gmv -n on-lan -s ./fedora.qcow2 --network bridge:br0

# Two nics: the NAT one for the host, the bridge one for the LAN
sudo ./gmv -n both -s ./fedora.qcow2 \
    --network default --network bridge:br0
```

The value is either a libvirt network name (NAT for `default`) or
`bridge:<brN>` for a host bridge; both are validated before the image
is downloaded, and the creation fails with a clear error if the
network or the bridge doesn't exist.

The IP address output after `new`/`boot` covers **all** nics: the
waiting ends only when every nic has an ipv4 (or the timeout runs
out) — the NAT nic shows up in the libvirt lease database right away,
a bridge nic has no lease there and its address is queried from the
guest through the qemu-guest-agent channel (every new VM gets the
channel automatically; most cloud images ship the agent (the default template installs and
starts qemu-guest-agent on the first boot, so it works out of the box)). If the
agent returns nothing for a while, gmv prints a hint to check
`qemu-guest-agent` in the image instead of hanging silently. A nic
with no discoverable address (e.g. a static ip without the agent) is
just not listed.

### boot — start an existing VM

```
gmv -n|--name <name> -S|--start [--console] [--ip-timeout <secs>]
```

Starts an existing VM, then waits for its IPv4 address and prints the
login hints (unless `--console` is used).

```bash
sudo ./gmv -n myvirt -S                 # start and wait for the IP
sudo ./gmv -n myvirt -S --console       # start and attach to the console
sudo ./gmv -n myvirt -S --ip-timeout 0  # don't wait for an IP address
```

#### The IPv4 address output

After `new` or `boot` (with `--ip-timeout` > 0), `gmv` waits up to
`--ip-timeout` seconds (`180` by default) for **every nic** of the VM
to get an IPv4 address — the libvirt DHCP lease database covers the
libvirt networks, the qemu-guest-agent covers the bridge nics — then
prints **all** addresses found, each labeled with its source
network/bridge name, and one `ssh root@<ip>` hint per address:

```
Waiting for myvirt to get an ipv4 address (timeout 180s)...
myvirt ipv4 address(es):
  default    <ip>
You can login by:
  ssh root@<ip>    (default)
```

If the VM has multiple NICs, pick the right address (e.g. the `default`
NAT one for the host user). Addresses from networks libvirt doesn't
manage (e.g. a host bridge with an external DHCP) are not visible yet.

To query the address(es) of an existing VM separately, use
`scripts/ip_get.sh`, which prints the raw `virsh domifaddr` output for
scripts to parse:

```bash
sudo ./scripts/ip_get.sh myvirt
IP=$(sudo ./scripts/ip_get.sh myvirt | awk '/ipv4/ {print $4}' | cut -d/ -f1)
```

### list — list all VMs

```
gmv <-l|--list>
```

```bash
sudo ./gmv -l
```

### destroy — destroy a VM

```
gmv -n|--name <name> -d|--destroy
```

Asks for an interactive confirmation, then removes the domain, its
disks, and the whole image directory of the VM.

```bash
sudo ./gmv -n myvirt -d
Dangerous! You're going to cleanup the whole myvirt VM, are you sure? [y|[n]]: y
```

## Common notes

- `-h`/`--help` prints the usage and exits 0; works without root permission
- All arguments after `--` are passed through verbatim to
  `virt-install` (e.g. `-- --dry-run` or `-- --print-xml` for testing)
- The exit code is non-zero on any failure, so `gmv` can be safely used
  in scripts
- `VIRT_OSINFO` overrides the default `linux2024` osinfo profile (e.g.
  `fedora-rawhide`)

## ssh keys (VM-to-VM passwordless access)

For multi-machine synchronized testing, VMs need to access each other via
ssh without a password. All key files dropped into `$SSH_KEY_DIR`
(default `$GMV_DIR/ssh-keys`, overridable by the environment, e.g.
`SSH_KEY_DIR=/data/my-keys` — note: sudo resets the environment, use
`sudo SSH_KEY_DIR=/data/my-keys ./gmv ...`) are installed into every
**new** VM automatically:

- `*.pub` files go to root's `authorized_keys` (drop your host's public
  key here as well if you want passwordless login from the host)
- each private key is installed as `/root/.ssh/<basename>` (0600); for a
  private key whose `*.pub` file is missing or invalid, the public key
  is derived automatically
- if any private key exists, an ssh client config is installed with one
  `IdentityFile` per key, `StrictHostKeyChecking no`, and
  `UserKnownHostsFile /dev/null` (test VM IPs get reused, so host keys
  change all the time)
- invalid key files print a warning and are skipped; without any key,
  no ssh keys or client config are injected

The default `ssh-keys/` directory is gitignored (an overridden
directory elsewhere is not - make sure not to commit it). Never commit
a private key.

The keys are injected into the rootfs image **offline** with
`virt-customize` before the first boot (deterministic, SELinux-clean).
If the host can't inspect the image filesystems, gmv **falls back** to
the cloud-init injection automatically: the fallback expands the
`@@GMV_SSH_PUBKEYS@@` / `@@GMV_SSH_KEYFILES@@` placeholders of the
template into a temp user-data (in the offline case they are stripped
instead, so the literal placeholders never reach the VM). The creation
output tells you which way was used:

```
ssh keys: offline (virt-customize)     # the preferred way
ssh keys: cloud-init (fallback)        # guestfs unavailable, or the
                                       #   offline injection failed
ssh keys: none                         # no valid key in $SSH_KEY_DIR
```

Both ways share the same key scanning/validation, and both were tested
on Fedora (btrfs) and Rocky 8 (xfs). To add/update the keys of an
**existing** shut-off VM without recreating it, use the standalone
tool (it reads the same `$SSH_KEY_DIR`, and supports `--user <name>`;
unlike gmv it REQUIRES virt-customize/virt-filesystems — there is no
fallback):

```bash
sudo ./scripts/ssh_inject.sh /var/lib/libvirt/images/myvm/rootfs.qcow2
sudo ./scripts/ssh_inject.sh /var/lib/libvirt/images/myvm/rootfs.qcow2 --user fsgqa
```

Generate the shared key with:

```bash
./scripts/ssh_keygen.sh            # no root needed
./scripts/ssh_keygen.sh --force    # regenerate
```

Then create two VMs and check the connectivity:

```bash
sudo ./gmv -n vm1 -s ./fedora.qcow2
sudo ./gmv -n vm2 -s ./fedora.qcow2
ssh root@<vm1-ip>            # login to vm1 with your own key
# ssh root@<vm2-ip>          # from vm1 to vm2, no password needed
```

Note: existing VMs keep the old keys; recreate them (or use
`scripts/ssh_inject.sh`) if you regenerate.

For pushing logs **out of a VM** to a file server (e.g. the host): the
VM already carries the shared key `/root/.ssh/gmv_id`, but authorizing
it on the server (adding `ssh-keys/gmv_id.pub` to the server's
`authorized_keys`) is up to the user.

## Cloud-init templates

`-T <name>` selects `cloud-template/<name>.yaml` as the cloud-init
user-data. The `default` template:

- sets the hostname, creates the `fsgqa`/`fsgqa2`/`123456-fsgqa` test
  users, and prepares the extra test disks (`/mnt/test`, `/mnt/scratch`)
- creates three extra thinly-provisioned qcow2 test disks (test-dev 30G,
  scratch-dev 50G, spare-dev 200G, left bare for tests)
- sets the root password to `hammer` and enables root password login
  (handy for `--console` sessions)
- installs the ssh keys from `ssh-keys/` (see above)
- installs the xfstests build dependencies
- streams the kernel ring buffer to ttyS1 and all boot output to ttyS2

Add your own templates as `cloud-template/<name>.yaml` files. The ssh key
placeholders are optional per template.

## Installing a kernel (scripts/kernel_install.sh)

Install a specified kernel into a running VM and reboot the VM to boot
it:

```
sudo ./scripts/kernel_install.sh -n <name> <-k link | -r link | -d dir | -s dir>
    [-p <pkg>] [--once] [--no-reboot] [--timeout <secs>]
```

The VM must be running (`gmv -n <name> -S`), and the host accesses it
via ssh with your own user key — drop your public key into `ssh-keys/`
before creating the VM (see above). After the installation the script
explicitly makes the new kernel the default boot entry with `grubby`
(not trusting the dnf/make install post-scripts, e.g. debug kernels are
not set by default), reboots the VM, waits for it to come back and
checks `uname -r`. The host needs `ssh` and `scp` (openssh-clients),
and `rsync` for the `-s` way.

Four install ways, one and only one of them must be given:

**`-k|--koji <link>`** — a koji buildinfo link
(`https://koji.fedoraproject.org/koji/buildinfo?buildID=...`) or a
direct kojipkgs rpm link. The needed sub-packages of the kernel build
(the kernel meta package, kernel-core, kernel-modules,
kernel-modules-core, kernel-modules-extra — installing a single
kernel-core rpm would fail on the kernel-modules-core dependency) are
downloaded and installed by dnf:

```bash
sudo ./scripts/kernel_install.sh -n test-vm \
    -k 'https://koji.fedoraproject.org/koji/buildinfo?buildID=3165383'
```

**`-r|--repo <link>`** — a dnf repository baseurl or a `*.repo` file
link, added to the VM, then the package is installed from it:

```bash
sudo ./scripts/kernel_install.sh -n test-vm \
    -r 'https://dl.fedoraproject.org/pub/fedora/linux/development/rawhide/Everything/x86_64/os/'
```

**`-d|--dir <path>`** — a local directory of kernel rpms: the whole
directory is copied into the VM, the rpms of the chosen package family
are installed by dnf:

```bash
sudo ./scripts/kernel_install.sh -n test-vm -d ~/koji-kernel
```

**`-s|--src <path>`** — a kernel source directory (with a top level
Makefile): rsync'ed into the VM (without `.git` and build outputs),
then compiled and installed there. The build dependencies are installed
in the VM automatically, and the build runs in the background (log:
`/root/kernel-build.log` in the VM):

```bash
sudo ./scripts/kernel_install.sh -n test-vm -s ~/linux
```

`-p|--pkg <name>` selects the package for the koji/repo/dir ways
(`kernel` by default), e.g. `kernel-debug` for a debug kernel build, or
with a version: `kernel-7.4.0-0.rc7.53.fc46` (the version part is
ignored by the koji way).

| Option | Description |
|---|---|
| `--once` | Boot the new kernel only once (`grub2-reboot`), the old default kernel comes back on the next reboot — handy for testing an unknown kernel |
| `--no-reboot` | Only install, don't reboot |
| `--timeout <secs>` | How long to wait for the VM to come back after the reboot, `600` by default |

If the VM doesn't come back, check the kernel messages in the serial log
(`/var/log/gmv/<name>/dmesg.log` on the host).

## Running a test in a VM (scripts/test_run.sh)

The third step of the test flow, after `gmv -n <name>` and
`scripts/kernel_install.sh`: sync the test source tree into a running
VM, inject environment variables, run a test command there in the
background, watch it from the host and pull its log back:

```
sudo ./scripts/test_run.sh -n <name> <--cmd-file file | -- cmd [args...]>
    [-s <dir>] [--dst <dir>] [-e KEY=VAL ...] [--env-file file ...]
    [-L <dir>] [--network net] [--run-id id]
    [--timeout secs] [--poll secs] [-f] [--detach] [--continue-on-fail]
sudo ./scripts/test_run.sh -n <name> --attach <run_id|latest> [...]
sudo ./scripts/test_run.sh -n <name> --stop <run_id|latest> [--network net]
```

The command — or the non-empty, non-comment lines of `--cmd-file`, run
one by one with `[step N]` start/end headers (`--continue-on-fail`
keeps going after a failure and the first failure becomes the exit
code) — runs **detached** in the VM: its own process group (nohup +
setsid) under the persistent `/root/gmv-test/<run_id>/` directory (not
`/tmp`, so a VM crash or reboot does not lose the scene; a shut-off VM
can still be mined with `scripts/log_pull.sh`). The host script is only
a stateless watchdog: the remote run fully survives it, so you can
detach and re-attach freely. Everything after `--` is passed through
verbatim — option parsing stops there, so the options of the tested
command (e.g. `-- echo -n -e`) are never eaten.

| Option | Description |
|---|---|
| `-s`, `--src <dir>` | Host test directory, rsynced into the VM first (without `.git`) |
| `--dst <dir>` | Working directory in the VM, `/root/<basename of src>` by default (or `/root` without `-s`) |
| `-e`, `--env <KEY=VAL>` | Export into the test environment, repeatable, wins over `--env-file` |
| `--env-file <file>` | Host environment file to source in the VM, repeatable, merged in the given order |
| `-L`, `--log-dir <dir>` | Host directory to pull the run log into, `/var/log/gmv/<name>` by default |
| `--network <net>` | Network/bridge of a multi-nic VM to talk to, the `default` network is preferred |
| `--run-id <id>` | Id of the run, `<date>-<pid>` by default |
| `--timeout <secs>` | Watchdog timeout, `0` (default) waits forever |
| `--poll <secs>` | Watchdog poll interval, `15` by default |
| `-f`, `--follow` | Tail the remote `run.log` while watching |
| `--detach` | Launch and return at once, print the run id and the attach/stop hints |
| `--continue-on-fail` | Only with `--cmd-file`: run the remaining steps after a failure |
| `--attach <id\|latest>` | Watch an existing run (Ctrl+C detaches again) |
| `--stop <id\|latest>` | Kill the whole process group of an existing run |

The remote layout per run (the `latest` symlink always points at the
most recent one):

```
/root/gmv-test/
├── latest -> /root/gmv-test/<run_id>
└── <run_id>/
    ├── env.sh     # the merged environment, also exported as $ENV_FILE
    ├── run.sh     # the remote wrapper
    ├── pgid       # the process group id of the run
    ├── run.log    # stdout + stderr of the run
    └── status     # the final exit code, written atomically
```

The merged environment is exported with `set -a` and handed to the
test as `$ENV_FILE` (the file itself) — the exact mechanism `doltests`
reads for its multi-machine environment. The `--env-file` files are
merged first in the given order, then the `-e KEY=VAL` pairs (later
ones win):

```bash
sudo ./scripts/test_run.sh -n myvirt \
    --env-file ./common.env -e 'FSTYP=xfs' -e 'MKFS_OPTS=-m rmapbt=1' \
    -- ./check -g auto
```

**Detach / attach / stop.** `--detach` returns right after the launch
(exit `0`) with the run id and copy-pasteable hints. In the foreground
mode (and in `--attach`), pressing `Ctrl+C` only detaches the watcher —
exit code `130`, the remote run keeps going untouched. `--attach
<run_id|latest>` re-enters the watchdog at any time, also for a run
which already finished (it just pulls the log and returns the original
exit code). `--stop` sends TERM to the whole remote process group (the
test and every child of it), then KILL if it survives.

The log of the run is pulled back atomically to
`/var/log/gmv/<name>/test-<run_id>.log` (the `.gmv-log` marker rules of
the log directory section above apply: only a directory this script
created itself gets marked; a failed pull is a warning, not an error).

**Exit codes** (the contract for the upcoming `scripts/job_submit.sh`):

| Exit code | Meaning |
|---|---|
| `0` | The remote test passed, or `--detach` / `--stop` succeeded |
| `1` | A local error, or the remote test itself returned `1` |
| `2..123` | The remote test's own exit code |
| `124` | Watchdog timeout (the run keeps going, re-attach later) |
| `125` | The VM crashed or shut down during the test |
| `126` | The remote test process died without a status (OOM/SIGKILL/--stop) |
| `130` | Detached with `Ctrl+C` (the run keeps going) |

A remote exit code of `124` or above is passed through as-is and marked
in the summary output, so it can't be confused with the watchdog's own
codes.

## Submitting a job (scripts/job_submit.py)

The multi-machine scheduler: one JSON file describes the whole job (the
VMs, their roles, the kernel to install, the tests to run), and
`job_submit.py` drives it through the same primitives used by hand —
`scripts/kernel_install.sh` and `scripts/test_run.sh`:

```
sudo ./scripts/job_submit.py job.json [--job-id <id>]
```

The `job_id` defaults to `<job_name>-<date>-<pid>` (override with
`--job-id`; an existing archive directory is never overwritten). Four
stages:

1. validate the JSON and every referenced path, check that all VMs are
   running and reachable over the `network`, resolve every VM's IPv4
   on it, and archive the job config
2. install the kernels concurrently (a hard barrier: any failure
   aborts the whole job, the other in-flight installs finish normally)
3. run the tests: one worker per VM (tests of one VM in order, VMs in
   parallel), each test through `scripts/test_run.sh` with the merged
   environment
4. write the summary

Everything lands under `/var/log/gmv/jobs/<job_id>/`: the verbatim
`job.json` (the rerun recipe), `summary.json` (topology, kernel
versions, per-test exit codes and log paths), `test-<run_id>.log` per
test (the stdout/stderr of the `test_run.sh` watchdog itself: its
progress lines and warnings), and `stop-<run_id>.log` when fail_fast
stopped a run. The guest-side logs are pulled into the usual per-VM
directories: `/var/log/gmv/<vm>/test-<run_id>.log` holds the actual
stdout/stderr of the remote test command (run ids are
`<job_id>-<vm>-<n>`), and the kernel installs log to
`/var/log/gmv/<vm>/kernel-install-<job_id>.log`.

Minimal example (no kernel install, one test per VM):

```json
{
  "schema_version": 1,
  "job_name": "quick-test",
  "network": "default",
  "vms": [
    {"name": "vm1", "kernel": null,
     "tests": [{"name": "smoke", "cmd": ["./runtest", "tests/xfs/001"]}]}
  ]
}
```

The full field set: `fail_fast` (default `false`) — on a node-level
failure of one VM (exit codes `124`/`125`/`126`) stop the other VMs'
running tests; a normal test failure (`1..123`) never triggers it.
`defaults.kernel` (one of `way`: `koji`/`repo`/`dir`/`src`, plus
`source`, `pkg`, `once`, `no_reboot`, `timeout` — the same options as
`kernel_install.sh`) and `defaults.test` (`src`, `dst`, `timeout`,
`env`). Per-VM overrides: `kernel` (tri-state: omitted inherits
`defaults.kernel`, `null` skips the install, an object shallow-merges
field by field), `role` (`SERVER`/`CLIENT`/omitted), `env`, and the
ordered `tests` array (`name`, `cmd` as an argv list, optional `src`
/`dst`/`env`/`timeout` overrides; `"src": null` skips the sync but
keeps the working directory of `defaults.test.src`, unless `dst` is
given). The environment is merged `defaults.test.env` → topology →
`vms[i].env` → `tests[j].env`; in a job with roles, the
`SERVERS`/`CLIENTS` variables
(space-separated IPv4 addresses of the job network, the Beaker
convention `doltests` reads) are injected into every VM which has a
role. The test source is only synced for the first test of each
`(src, dst)` sequence.

The `network` field names the nic like `gmv`/`test_run.sh` do: a
libvirt network name (`default`) or a host bridge name (`br0`) — not
`bridge:<name>`. `kernel_install.sh` has no `--network` (it prefers
the VM's default-network address for the host→VM access), while the
tests run over the job network explicitly.

Exit codes: `0` if everything passed (including a job with no tests
and successful/omitted kernel installs), `1` for any failure; the
details are always in `summary.json`. All VMs must be running VMs of
this host's libvirt.

## Generating a job (scripts/job_generate.py)

Render a job JSON from the CLI alone, or from a base JSON plus CLI
overrides — or validate a hand-written one. A pure local tool, no
root needed, completely suite-agnostic:

```
./scripts/job_generate.py [--template FILE|NAME] [options]
./scripts/job_generate.py --validate job.json [--schema-only]
```

```
sudo ./scripts/job_submit.py out.json      # the hint printed with --out
```

Without `--template`, the job starts from a minimal skeleton
(`job_name` "job", `network` "default") and the VMs are built from
`--vm-name` (role-less), `--server` and `--client` — at least one VM
is required. `-- CMD ...` writes `tests=[{"name": "run", "cmd":
[...]}]` to every constructed VM:

```bash
./scripts/job_generate.py --server srv --client cli1 cli2 \
    -e FSTYP=nfs -e MKFS_OPTS='-m rmapbt=1' --src ./tests \
    -- ./runtest -t nfs:xfs tests/nfs
```

`--template` takes a local JSON file path (or a name looked up under
`job-templates/<name>.json`, a directory this repository does not
ship — maintain your own) and the per-role options REPLACE the
matching VM lists of the template; `-- CMD ...` then targets every
CLIENT VM when the template has CLIENT roles, all its VMs otherwise.

| Option | Meaning |
|---|---|
| `--out FILE` | Write the JSON to a file; without it the stdout carries the pure JSON (the submit hint only prints with `--out`, on stderr) |
| `--job-name`, `--network`, `--fail-fast` | The top-level fields |
| `--vm-name NAME ...` | Role-less VMs (pure CLI: built; template: replace the role-less list), repeatable |
| `--server NAME ...`, `--client NAME ...` | SERVER/CLIENT VMs (pure CLI: built; template: replace the role's list), repeatable |
| `--src`, `--dst`, `--timeout` | `defaults.test` fields (the block is only created when something sets it) |
| `-e KEY=VAL` | Into `defaults.test.env`, repeatable |
| `--kernel WAY SOURCE` + `--pkg`/`--once`/`--no-reboot`/`--kernel-timeout` | Build a `defaults.kernel` block |
| `-- CMD ...` | The test command (every constructed VM, or every CLIENT of a template which has CLIENT roles) |
| `--set PATH=VAL` | Deep override, strongest, repeatable: dot-separated path, integer segments index lists (out of range is an error), values under `*.env.*` stay raw strings, others are parsed as JSON literals when possible |

The generated JSON is self-checked against the schema (without the
host path existence checks, so it can be generated ahead of time).
`--validate` runs the full check including the host paths by default
(`--schema-only` skips them) and prints every problem with its field
path, exit `1` if any.

## Managing host bridges (scripts/bridge.sh)

libvirt has no command to create a host bridge, and the default NAT
network only reaches the host itself. To make VMs reachable from other
machines, create a host bridge over a physical nic with the standalone
tool (RHEL family only, via NetworkManager nmcli — a Debian variant
needs a different backend, not implemented yet):

```
sudo ./scripts/bridge.sh create <brN> [-i|--iface nic] [--ip addr/prefix] [--gw addr] [--dns addr] [--stp]
./scripts/bridge.sh show
sudo ./scripts/bridge.sh delete <brN> [--force]
```

`create brN` refuses to touch an existing bridge. With `-i <nic>` the
given nic is enslaved; without it the first usable **physical** nic is
picked automatically (real hardware, ethernet type, no master —
veth/vnet/wifi and other virtual devices are skipped). A nic can only
be enslaved once. Enslaving a nic which carries the default route
(e.g. the management nic on the first conversion) only prints a
warning — make sure the connection you run this from survives (the
console, another nic).

The nic's existing connection is taken over: it is brought down, its
autoconnect is turned off (so it never fights the slave after a
reboot), and a **static** ip config of it is inherited by the bridge
automatically when no `--ip` is given. Otherwise the bridge connection
uses DHCP, `--ip`/`--gw`/`--dns` configure a static address. STP is
off by default (`--stp` turns it on); the bridge MAC always comes
from the slave nic automatically, it is never set by hand.

```bash
sudo ./scripts/bridge.sh create br0 -i enp1s0    # bridge the wired nic
sudo ./scripts/bridge.sh create br1              # auto-pick the first free nic
sudo ./scripts/bridge.sh delete br1 --force      # br1 still has its slave
```

`delete` refuses a bridge which has enslaved nics or carries the host
default route, unless `--force` is given — deleting such a bridge
takes the network of the bridge down.

## Pulling logs out of a VM (scripts/log_pull.sh)

The rescue path for when the guest can't push its logs out by itself
(dead network, hung userspace, or the VM is already shut off): pull
guest files into the VM's log directory with libguestfs — no guest
cooperation is needed. The VM must be **shut off** (qemu holds a write
lock on the images of a running VM, which guestfs can't share); a hung
VM has to be destroyed to recover anyway, and its logs stay on disk:

```
sudo ./scripts/log_pull.sh [-d|--log-dir dir] <virt_name> <guest-file>...
```

The files land in `/var/log/gmv/<virt_name>/` by default (`-d`
overrides); several guest paths can be pulled in one run:

```bash
sudo ./scripts/log_pull.sh myvirt /var/log/messages
sudo ./scripts/log_pull.sh -d /data/myvirt-logs myvirt \
    /var/lib/xfstests/results /var/log/dmesg
```

Requires `guestfish` (libguestfs-tools); the btrfs preparation for
RHEL-family hosts (see Requirements) applies here as well.
