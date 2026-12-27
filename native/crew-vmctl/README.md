# crew-vmctl

A Linux box's root helper (spec §10.8, §11.3, §14.2). The agent runs as
`_crewagent` with `NoNewPrivileges`, serving the guest API to hostile
guests, so it holds no root powers. Everything that needs root goes
through crew-vmctl's fixed verbs: starting and stopping VM units, taps,
`vm_pairs`, verifying the packet filter, rebooting the box, restarting
crew-cache. It's also crew-net, which sets up the box's network at boot,
and the first process of every VM's unit, which drops to the VM's ids
and starts Cloud Hypervisor.

The agent's side is `CrewAgent.Driver.CloudHypervisor`
(`apps/crew_agent/lib/crew_agent/driver/cloud_hypervisor.ex`). This file
is the contract between them.

## Build and test

```sh
cd native
make crew-vmctl   # crew-vmctl/bin/linux-{amd64,arm64}/crew-vmctl, static
make test vet     # unit tests; the verbs' logic runs against a fake host
```

- One Go module with crew-vz, every dependency vendored, built with
  `GOFLAGS=-mod=vendor GOPROXY=off`. crew-vmctl uses the standard library
  and `golang.org/x/sys/unix` (already vendored for crew-vz).
- The Linux-only parts (`vmctl/*_linux.go`) build only for Linux; on
  macOS the verbs' logic still builds and its tests run.
- CI's `vmctl` job checks `etc/nft.conf` and `etc/connlimit.rules` with
  the kernel and runs the tests on amd64 and arm64, and as root the three
  that drop to a lease's ids for real, lay out a VM's jail with its
  owners and modes, and clean up a jail Firecracker's jailer left.
- Cloud Hypervisor is pinned in `packaging/release/`
  (`fetch-cloud-hypervisor.sh`; `docs/releasing.md` has the bump).
- The real-VM tests are the agent's `:kvm` suite, run on a Linux host
  with KVM by `kvm/run.sh` (below).

## Running it

crew-vmctl is socket-activated, not called through sudo: the agent's
`NoNewPrivileges=yes` rules out setuid helpers, and a socket keeps the
interface to one JSON request with no argv, environment or file
descriptors from the agent.

| Unit | Does |
|---|---|
| `crew-vmctl.socket` | `/run/crew/vmctl.sock`, 0660 `root:_crewagent`, `Accept=yes` |
| `crew-vmctl@.service` | One `crew-vmctl serve` per connection, as root, the connection on stdin and stdout. Sets `CREW_VM_NET`. |
| `crew-net.service` | Oneshot at boot: `crew-vmctl net-up` |
| `crew-net-site4.timer`, `crew-net-site4.service` | `crew-vmctl site4` every 10 minutes |

They're in `etc/systemd/`, shipped in the agent tarball's `etc/systemd/`;
the box's Ignition installs them into `/etc/systemd/system`. Every unit
runs `/srv/crew/root/current/bin/crew-vmctl`, and VMs run
`cloud-hypervisor` from the same `bin/`: `root/<version>/` is installed
by root from the release, and `root/current` links to the one in use,
all root's. Never `agent/current/bin`: the agent can write `agent/` (it
updates itself there). The `root` prefix is a constant under the data
directory, not a setting.

crew-vmctl's settings come from its units, never from the agent:
`--data-dir` (default `/srv/crew`) and `CREW_VM_NET` (default
`10.200.0.0/16`, a /16 to /28 in private space; it must match the
agent's, and `nft.conf` names `10.200.0.0/16`). It clears its
environment at start, and runs `ip`, `nft`, `iptables-nft-*`,
`systemctl` and `systemd-run` with only `PATH=/usr/sbin:/usr/bin:/sbin:/bin`.

Every box runs its VMs under Cloud Hypervisor. `/etc/crew-box/native-worker`
(root's; `crew-worker-enroll` writes it) marks a **shared host**, a
Debian or Ubuntu machine Crew runs on beside other workloads: crew-net
accepts the host's own forwarded traffic in Crew's forward chain and
leaves the host's `mangle` policies to it, `nft-verify` checks it that
way, and `reboot` is refused. A Flatcar box has no marker: the ruleset
and `mangle` table are Crew's alone, and Crew may reboot it.

## Protocol

One JSON object per connection, on one line, at most 4 KiB; one JSON
line back. Unknown fields, a missing or extra argument, or a second
object are refused.

```json
{"verb": "start", "vm_id": "0195f3a2-7c4e-7b1a-9f00-0123456789ab"}
{"ok": true, "vm": {"vm_id": "…", "state": "active", "sub_state": "running", "pid": 4242}}
{"ok": false, "error": "invalid_config", "detail": "launch.json: cmdline must be printable ASCII"}
```

`vm_id` and `boot_id` are lowercase UUIDs. `lease_index` is 1 to the VM
range's capacity less one (16,383 for a /16). `force` is a boolean.

| Verb | Arguments | Does |
|---|---|---|
| `start` | `vm_id` | Reads `vms/<vm_id>/vm.json` and `launch.json`, checks them (below), builds Cloud Hypervisor's configuration, checks the packet filter itself (as `nft-verify`, refilling a short `site4` once), lays out the jail and runs the VM's unit, answering once the unit is ready (Cloud Hypervisor has booted the VM) or has failed. Refused (`already_launched`) if the unit is live or the jail directory exists: a VM is launched once. Refused (`nft_mismatch`, `site4_not_ready`) if the filter doesn't verify, whatever the agent last saw. |
| `stop` | `vm_id`, `force` | `systemctl kill --kill-whom=main --signal=SIGKILL` (force) or `systemctl stop --no-block` the unit. `not_found` if it isn't running. The force kills the unit's main process, `crew-vmctl cloud-run`, and systemd then stops the rest of the unit, the VMM with it. Not the whole cgroup at once: systemd kills a cgroup through `cgroup.kill`, which also kills the `ExecStopPost` forked into it a moment later, and the exit record with it. |
| `status` | `vm_id` | The unit's `ActiveState` (`gone` once systemd has dropped it), `SubState`, main PID, and the exit record once there is one. |
| `list` | | Every `crew-vm-*` unit systemd knows (`vms`), and every VM with a jail directory (`jails`: `{vm_id, lease_index}`, the lease `start` recorded), live or not: what `cleanup` would still remove. The agent cleans up any it has no live or pending record of, at start and every minute, and holds their leases until it has. |
| `tap-add` / `tap-del` | `lease_index` (and `vm_id` to delete) | `crewt<n>`, owned by uid and gid 200000 + n, with `<gateway>/30`, `disable_ipv6=1` and `rp_filter=1` (set before the link is up). `tap-add` makes a leftover tap again, but refuses (`lease_in_use`) a lease any VM's jail records: a lease is one jail's until that VM's cleanup, whatever the agent's bookkeeping says. `cleanup` likewise leaves a pair and tap another jail records, and `tap-del` and `pair-del` refuse (`lease_in_use`) a lease the jail of a VM other than `vm_id` records. |
| `pair-add` / `pair-del` | `lease_index` (and `vm_id` to delete) | `crewt<n> . <guest>` in `inet crew`'s `vm_pairs`. Deleting one that's gone is fine. |
| `nft-verify` | | Compares the loaded rules with the shipped ones (below): `nft_mismatch` on any difference. Then checks that `site4` holds everything crew-net puts there (more is fine): `site4_not_ready` if not. Answers `site4: {egress, prefixes}`, the egress address in it if crew-vmctl knows one. It only looks. |
| `site4` | | Refills `site4` now, as crew-net's timer does. The agent asks when it learns a new egress address. |
| `reboot` | `boot_id`, `force` | `already: true` if the box is on another boot. Without `force`, `busy` while any `crew-vm-*` unit is live. Then `systemd-run --on-active=5 systemctl reboot`. Refused (`bad_request`) on a shared host, whose reboots are its operator's. |
| `cleanup` | `vm_id` | SIGKILLs a live unit and waits for it, removes the pair and tap of the lease recorded at start, moves `console.log` and `vmm.stderr` (or an earlier release's `fc.stderr`) into `vms/<vm_id>/` and removes the jail directory. Idempotent; fine for a VM that never started, and for a jail Firecracker's jailer left on a box reprovisioned onto Cloud Hypervisor. |
| `restart-cache` | | `systemctl restart --no-block crew-cache.service` (§20.2). |
| `info` | | crew-vmctl's version, Cloud Hypervisor's (`cloud-hypervisor --version`, as `cloud-hypervisor`) and systemd's, for `driver_version` and the systemd ≥ 252 check; and `can_reboot`, false on a shared host, where `reboot` is refused, so the agent offers `box.restart` only where it's true. |

Error codes: `bad_request`, `unknown_verb`, `invalid_config`,
`already_launched`, `not_found`, `busy`, `nft_mismatch`,
`site4_not_ready`, `id_in_use`, `lease_in_use`, `failed`.

Other commands aren't verbs, since no socket request reaches them:
`crew-vmctl cloud-run-as` and `cloud-run` (a VM's unit, below),
`crew-vmctl exited <vm_id>` (the unit's `ExecStopPost`) and
`crew-vmctl nft-reference` (run by `nft-verify` in a new network
namespace).

## What `start` checks and lays out

The agent writes, in `vms/<vm_id>/`:

- `vm.json`: crew-vmctl reads `vm_id` (must be this one), `image.id` (a
  UUID), `size.vcpus` (1 or even, up to 32), `size.memory_mib` (1024 to
  1 TiB), `deadline` (in the future, within 7 days) and `lease_index`.
  The rest is the agent's and ignored.
- `launch.json`: what crew-vmctl can't know itself, and nothing else:

  ```json
  {"cmdline": "console=ttyS0 … crew.token=…",
   "limits": {"disk_iops": 3000, "disk_bandwidth_mbps": 800, "net_bandwidth_mbps": 1000}}
  ```

  At most 8 KiB, decoded strictly: an unknown field, or anything after
  the object, is refused. `cmdline` is 1 to 2048 bytes of printable
  ASCII (no control characters, no newline). `limits` are the size's
  (§7.1), each optional: `disk_iops` 1 to 1,000,000,
  `disk_bandwidth_mbps` and `net_bandwidth_mbps` 1 to 100,000, the
  protocol's bounds. The command line holds the guest's token, so it
  travels in a file the agent writes 0640 rather than in the request.
- `rootfs.ext4`: the clone. A regular file with one link, owned by the
  agent (the connecting uid), on the jail's filesystem.
- `kernel`: the agent's copy of the image's kernel (a reflink where the
  filesystem can make one, else a copy). A regular file with one link,
  owned by the agent, world-readable and not group- or world-writable.
  Not the image's own: with §12.4's XFS project quotas, `images/` and
  `vms/` + `jail/` are different projects, and XFS refuses a hard link
  between projects (EXDEV), which is how the kernel gets into the jail.

Files under the data directory are opened with
`openat2(RESOLVE_BENEATH|RESOLVE_NO_SYMLINKS)`, so a symlink anywhere in
`vms/` or `images/` is refused rather than followed.

Before it lays anything out, `start` (and `tap-add`) checks the VM's
uid and gid, 200000 + the lease: a user's uid or primary gid or a
group's gid in `/etc/passwd`, `/etc/group` or Flatcar's
`/usr/share/baselayout/{passwd,group}`, or an id inside a range in
`/etc/subuid` or `/etc/subgid`, is refused (`id_in_use`), and so is a
box whose `/etc/passwd` or `/etc/group` can't be read.

crew-vmctl then lays out `jail/firecracker/<vm_id>/`, the layout
Firecracker's jailer had, kept so the agent and boxes' data disks find
jails where they always were. Every directory in it is root's, 0755, and
stays so.

| Path | What |
|---|---|
| `root/` | What the VMM is given, bound read-only into its unit |
| `root/rootfs.ext4` | A hard link to the clone, which is given to the VM's uid and gid, 0600 |
| `root/kernel` | A hard link to the VM's copy of the kernel |
| `root/vm-config.json` | Cloud Hypervisor's configuration, the body of its `vm.create`, built by `start` (below). 0400, the VM's: its command line holds the guest's token. |
| `lease` | The lease index, for `cleanup` and `list` |
| `console.log`, `vmm.stderr` | Empty, 0640, owned by the agent, which caps the console (§11.3). `vmm.stderr` gets Cloud Hypervisor's and `cloud-run`'s stderr. |
| `exited.json` | The exit record, once the unit ends |

## The unit

```
systemd-run --unit=crew-vm-<vm_id> --collect --slice=crew-jobs.slice \
  -p Type=notify -p NotifyAccess=main -p TimeoutStartSec=30 -p TimeoutStopSec=5 \
  -p KillMode=control-group \
  -p MemoryMax=<boot MiB + overhead + 64>M -p MemorySwapMax=0 \
  -p CPUQuota=<(vcpus + 1) × 100>% -p RuntimeMaxSec=<deadline − now> -p TasksMax=1024 \
  -p OOMScoreAdjust=500 \
  -p NoNewPrivileges=yes -p "CapabilityBoundingSet=CAP_SETUID CAP_SETGID CAP_SETPCAP" \
  -p PrivateTmp=yes -p ProtectSystem=strict -p ProtectHome=yes \
  -p ProtectControlGroups=yes -p ProtectKernelModules=yes -p ProtectKernelTunables=yes \
  -p UMask=0077 -p DevicePolicy=closed -p "DeviceAllow=/dev/kvm rw" -p "DeviceAllow=/dev/net/tun rw" \
  -p "TemporaryFileSystem=/srv/crew:ro /run:ro" \
  -p "BindReadOnlyPaths=<bin>/crew-vmctl <bin>/cloud-hypervisor <jail>/root -/run/systemd/notify" \
  -p "BindPaths=<jail> <jail>/root/rootfs.ext4" \
  -p RestrictAddressFamilies=AF_UNIX -p RestrictNamespaces=yes -p ProtectProc=invisible \
  -p StandardOutput=append:<jail>/console.log \
  -p StandardError=append:<jail>/vmm.stderr \
  -p "ExecStopPost=<bin>/crew-vmctl exited <vm_id>" \
  -- <bin>/crew-vmctl cloud-run-as <200000 + lease> <200000 + lease> <vm_id>
```

`<bin>` is `/srv/crew/root/current/bin` and `<jail>` is
`/srv/crew/jail/firecracker/<vm_id>`. The overhead is what placement
counts for a VM beyond its boot memory (`CloudOverheadMiB`: 48 MiB, the
agent's `vmm_overhead_mib`, and 0.5% of the boot size for the host's
page tables). On a native worker `crew-jobs.slice` holds the units'
sum to the worker's budget.

The unit's command runs in two steps:

1. **`crew-vmctl cloud-run-as <uid> <gid> <vm_id>`**, as root with only
   `CAP_SETUID`, `CAP_SETGID` and `CAP_SETPCAP`. It takes only a lease's
   ids (200001 to 216383, in plain decimal), and on one locked thread
   sets `no_new_privs`, empties the bounding and ambient sets, becomes
   the lease's uid and gid with `/dev/kvm`'s group as its only
   supplementary group (refused if that's root's), clears every
   capability set and checks all of it before it execs `cloud-run`.
   systemd's `User=` would need a passwd entry, which lease ids
   deliberately lack, and Flatcar has no `setpriv`.
2. **`crew-vmctl cloud-run <vm_id>`**, as the lease, never as root. It
   reads `root/vm-config.json`, which it sends as it is, and the tap of
   the lease `start` recorded in the jail directory, for its Landlock
   rules. It starts `cloud-hypervisor --api-socket fd=3 --event-monitor
   fd=4` from a thread Landlock confines to the files the VMM needs:
   itself, the kernel, the clone, `/dev/kvm`, `/dev/net/tun`,
   `/dev/urandom`, the tap's `tun_flags`, and on arm64 the host's CPU
   cache topology. Without Landlock there's no VM. The configuration
   goes over the private API socket (`vm.create`, `vm.boot`), so the
   guest's token, on the command line, is never in `ps`, the unit's
   properties or the journal. Once `vm.boot` has answered it tells
   systemd `READY=1`.

`root/vm-config.json` is built from `vm.json`, the lease and the paths
crew-vmctl makes; only the command line and the limits come from
`launch.json`. It gives the VM `root/kernel` and the command line, boot
and maximum vCPUs both the size's, its boot memory (`BootMiB`) rounded
up to 2 MiB (`cloudMemoryMiB`) without transparent huge pages,
`root/rootfs.ext4` raw with direct I/O, the lease's tap with its MAC and
checksum and segmentation offloads on, Cloud Hypervisor's own Landlock
with the tap's `tun_flags`, a serial port on the VMM's stdout (which the
unit appends to `console.log`) and no virtio console. Each limit is a
token bucket of one second's worth refilled every second (Mbit/s as
125,000 bytes): the disk's bandwidth and IOPS on the disk, the network's
on the interface, in both directions. `cloud_test.go` pins the whole of
it for one VM (`cloudBody`).

A guest that reboots, or panics (`panic=1` reboots it), ends its VM:
Cloud Hypervisor would boot it again on its used disk, with a token the
agent has already taken back, so `cloud-run` kills the VMM when its
event monitor reports the reset, and exits 0. Otherwise it exits with
the VMM's status, or 128 plus the signal that ended it; 1 for a failure
of its own.

Three of the unit's rules, which §11.3 states too, and why:

- **The console and stderr are in the jail directory,** not
  `vms/<vm_id>/`. systemd (root) opens them, following symlinks; the
  agent owns `vms/`, so a compromised agent could have pointed
  `console.log` at any file on the box and had the guest's console
  appended to it. Only root can change the jail directory. The agent
  owns the two files, so it can still truncate the console, and
  `cleanup` moves them into `vms/<vm_id>/`.
- **`ExecStopPost` runs `crew-vmctl exited`,** which writes
  `exited.json` from `SERVICE_RESULT`, `EXIT_CODE` and `EXIT_STATUS`
  before `--collect` forgets the unit. That's how the agent tells a
  deadline kill (`timeout`) from a guest power-off (`success`, exit 0)
  or a crash, even when it was down at the time. The jail directory is
  bound read-write for it; it's root's, so nothing else in the unit can
  create a file there.
- **The unit sees nothing of the data directory** but its two binaries
  and its own jail directory, whose `root/` is read-only but for the
  clone. Of the devices it can open `/dev/kvm` and `/dev/net/tun`, which
  it allows, and the standard pseudo-devices `DevicePolicy=closed` admits
  besides (`/dev/null`, `/dev/zero`, `/dev/full`, `/dev/random` and
  `/dev/urandom`); within that, `cloud-run`'s Landlock rules leave the
  VMM `/dev/kvm`, `/dev/net/tun` and `/dev/urandom`.

The exit record:

```json
{"service_result": "timeout", "exit_code": "killed", "exit_status": "TERM", "code": 143, "at": 1800003600}
```

`code` is the exit status, or 128 plus the signal.

## crew-net

`crew-vmctl net-up` (crew-net.service, once at boot):

1. the uplink: `/etc/crew-box/uplink` (root's; the Ignition writes
   `CREW_UPLINK` there), else the default route's
   interface. Not `lo`, `crew*`, `tailscale*` or `docker*`.
2. `crew0`, a dummy interface with `10.199.0.1/32`;
3. `etc/nft.conf` with `define UPLINK = "<uplink>"`, in one transaction
   that replaces `inet crew`;
4. `etc/connlimit.rules` through `iptables-nft-restore`, which replaces
   the `ip mangle` table;
5. `/run/crew/uplink`, for `nft-verify`;
6. `vm_pairs` again for any `crewt*` tap that exists (crew-net restarted
   while VMs run);
7. site4.

`crew-vmctl site4` (every 10 minutes, and the `site4` verb) flushes and
refills `site4` in one nft transaction. Everything in it comes from
root's side, so the agent can add to it but never take anything out:

- the uplink's connected subnets;
- **every egress address crew-vmctl has seen.** Each refill reads the
  agent's `agent/egress4`, and a valid IPv4 address it hasn't seen is
  added to its own list, `/srv/crew/vmctl/egress4` (root's, on the data
  disk). Nothing is ever removed from that list by anything the agent
  writes: another address, garbage or no file leaves it as it is. It
  holds at most 64; when it's full a new address isn't added (logged),
  rather than the oldest dropped, since an agent adding addresses could
  otherwise push the real one out. An admin deletes the file to start
  over.
- **`/etc/crew-box/extra-blocked`**: the box's `CREW_EXTRA_BLOCKED`, which
  its Ignition writes, root's, 0644; CIDRs by commas or lines, `#`
  comments. Not the agent's env.

A prefix inside another is left out, since nft refuses overlapping
intervals. `nft-verify` holds the loaded set to the same root-side
inputs, and reports the egress addresses in it. crew-vmctl reads nothing
from `agent/env`.

A refill takes an exclusive lock (`flock` on `/srv/crew/vmctl/egress4.lock`,
root's) for the update of the addresses seen and the load of site4, so
the agent's `site4` and crew-net's timer can overlap without one dropping
an address the other just added, and the list is written through a
temporary file of the writer's own.

## The packet filter and `nft-verify`

`etc/nft.conf` is §14.2's ruleset with three changes:

- **Pings are accepted to `10.199.0.1` only.** §14.2's rule accepts an
  echo request to any address on the host, so a guest could ping its
  gateway, other VMs' gateways and the host's uplink and tailnet
  addresses: that's the input chain, which `blocked4` and `site4` (in
  forward) don't cover. A test holds every accepting input rule to the
  service address.
- `blocked4` leaves out `255.255.255.255/32`, which `240.0.0.0/4`
  covers. nft refuses overlapping intervals in a set without
  `auto-merge`, so the spec's set doesn't load.
- **The 2048-connection cap isn't in it.** `ct count` needs
  `nft_connlimit`, and Flatcar's kernel is built without it
  (`CONFIG_NFT_CONNLIMIT` is not set in 4757.2.3). Flatcar has
  `xt_connlimit` and `nft_compat`, so the cap is
  `etc/connlimit.rules`: the same per-source count (both use
  `nf_conncount`) for new connections from `crewt*`, on input and
  forward, in the `ip mangle` table, which Crew owns on a box.

crew-vmctl embeds both files, so what crew-net loads and what
`nft-verify` checks are one copy. The tests' listings
(`ruleset/testdata/`) are recorded from them by
`ruleset/testdata/record.sh`, with the files' hash in `rules.sha256`; a
test fails when the files change and the listings weren't recorded
again.

`nft-verify` loads them into a new network namespace (`crew-vmctl
nft-reference`), lists that with `nft -j list table inet crew` and
`iptables-nft-save -t mangle`, and compares the box's listings with
those. The same binaries print both, so the comparison doesn't depend
on how a given nft version prints a ruleset (1.0.6 and 1.1.6 order
objects differently). Objects are matched by kind and name and rules by
position in their chain; handles, counters and the elements of
`vm_pairs` and `site4` are ignored. Anything else is a mismatch: a rule,
an order, a policy, a priority, a `blocked4` range, an extra chain or
set, the cap's limit. `site4`'s elements are checked separately: it must
hold everything crew-net puts there.

**When it doesn't verify:**

- `start` runs the same check itself, so no VM starts on a box whose
  filter is off, whatever the agent last saw. That costs every start the
  check: on the M3's Flatcar VM `nft-verify` takes 46 to 55 ms (most of
  it the reference load in a fresh namespace). Twenty starts at once
  load twenty reference rulesets, in parallel, in their own namespaces.
- The agent checks every 60 s (and when a start finds the last verdict
  bad). A filter crew-vmctl says doesn't verify, twice in a row, gets
  every VM on the box killed (`killed_stop`, detail
  `firewall_not_verified`), and no VM starts until a check passes again.
  A crew-vmctl the agent can't reach refuses starts but kills nothing
  (stops go through it too), and nor does an egress address the agent
  hasn't learned yet: neither says the filter is off.

## Real VMs: the `:kvm` suite

`apps/crew_agent/test/crew_agent/cloud_hypervisor_kvm_test.exs` (tag
`:kvm`, excluded by default) boots the guest image through the agent's
own start path, crew-vmctl's socket, a systemd unit and Cloud
Hypervisor:

- the host meets §11.3's requirements and the packet filter verifies;
- a VM boots and crew-guest fetches its payload from `10.199.0.1:7777`;
  with the example JIT config crew-guest then refuses to start the runner
  and powers off, a clean exit (status 0);
- a forced stop's `vm.exited` is `killed_stop`, status 137, within a
  couple of seconds; the jail is root's, and the clone in it the VM's
  uid's;
- with its pair deleted the VM never reaches the guest API (`vm_pairs`
  fails closed), and with its server gone (the agent away) systemd's
  `RuntimeMaxSec` kills it at the deadline; adoption reports
  `killed_deadline`;
- with an echo service configured, starts wait until site4 holds the
  egress address, which is loaded the moment the agent records it;
- a rule added by hand: crew-vmctl's own `start` refuses, the agent's
  next check kills the running VM (`firewall_not_verified`) and refuses
  starts, and both recover once the rule is gone;
- a cleanup crew-vmctl can't do (its socket out of reach) keeps the VM's
  record, lease and jail until a retry works; a jail with no record is
  reconciled away;
- after each, nothing is left: no unit, tap, jail or clone.

`kvm/run.sh` runs it on a Linux host with KVM, from a checkout:

```sh
sudo CREW_REAL_IMAGE_DIR=/srv/crew/kvm-image native/crew-vmctl/kvm/run.sh   # --keep to leave it set up
```

- `CREW_REAL_IMAGE_DIR` holds `Image` (arm64) or `kernel`, and
  `rootfs.ext4`. Put it on `/srv/crew`'s filesystem (not in `agent/`,
  `root/`, `vms/`, `images/` or `jail/`) and it's reflinked rather than
  copied.
- `/srv/crew` must be an XFS with reflink, and not a real box's: the
  script refuses an `agent/` or `root/` it didn't make.
- It fetches and checks the pinned Cloud Hypervisor for the host's arch
  (`packaging/release/fetch-cloud-hypervisor.sh`), builds crew-vmctl,
  installs both into `root/kvm-test` with `root/current` linking to it,
  sets up §12.4's XFS project quotas as a box's Ignition does (`vms/` and
  `jail/` in project 10, `agent/` and `images/` in 12; it remounts
  `/srv/crew` with `prjquota` first if it isn't, since XFS turns quotas
  on only at mount), so a hard link across projects fails here as it
  does on a box,
  checks the units with `systemd-analyze verify` in one boot transaction
  (a target that wants them with `sockets.target` and `basic.target`;
  any output fails the run, so an ordering cycle between them does),
  and installs the units (runtime units in `/run/systemd/system`,
  with the socket's group root, since the tests run as root), starts
  crew-net and the socket, runs the suite, checks the host for anything
  left (units, taps, `vm_pairs` elements, jails) and takes it all down.
- `--conformance` (or `--cloud-hypervisor`, the same) runs the
  conformance suite instead, on x86_64 or aarch64.
- The host is a Flatcar box by default: no marker, so the Crew-only
  ruleset, and `reboot` allowed. `--shared-host` writes
  `/etc/crew-box/native-worker` for the run, as on a native worker: the
  host keeps its forwarding and `mangle` policies, and `reboot` is
  refused. It wants a disposable host (no `/etc/crew-box`, no Crew
  tables, links or units) and refuses `--keep`.
- With `go` and `mix` on PATH it uses them. Otherwise (Flatcar) it runs
  the pinned `golang` and `hexpm/elixir` images through a dockerd of its
  own (a transient unit, no iptables rules, no bridge), stopped at the
  end; the agent's container has the host's network, cgroups, `/srv/crew`
  and `/run/crew`. Caches are in `/var/lib/crew-kvm`.

## What a box needs (the Ignition)

- **Users:** `_crewagent` (the agent; its group owns the socket), and
  nothing for VMs: their uids and gids are 200000 + lease, with no
  passwd entries. The range 200001 to 216383 must be reserved: no user,
  group or subordinate id range in it, or crew-vmctl refuses the leases
  that collide.
- **Directories:** `/srv/crew` root's 0755, `/srv/crew/jail` root's 0755
  (crew-vmctl makes it if it's missing, and refuses one anyone else can
  write); `/srv/crew/root/<version>/{bin,etc}` and the `root/current`
  link, root's, from the release; `/srv/crew/vmctl` crew-vmctl's own
  state, root's (it makes it); `agent/`, `vms/`, `images/` the agent's.
- **The packet filter's settings, root's, 0644** (absent means none or
  the default):
  - `/etc/crew-box/extra-blocked`: `CREW_EXTRA_BLOCKED`'s CIDRs, by
    commas or lines;
  - `/etc/crew-box/uplink`: `CREW_UPLINK`, one interface name; without
    it the default route's interface is the uplink.
- **Units:** the four in `etc/systemd/`, enabled: `crew-net.service`,
  `crew-vmctl.socket`, `crew-net-site4.timer`; and `crew-jobs.slice`
  (the Ignition's, or `crew-worker-enroll`'s on a shared host), under
  which the agent reads each VM's cgroup, `crew.slice/crew-jobs.slice/`.
- **crew-agent.service:** `ReadWritePaths=` gets `/srv/crew/jail` as well
  as §10.8's three, so the agent can truncate the console files it owns
  there (the directories stay root's), and `After=crew-net.service
  crew-vmctl.socket`.
- **Kernel and tools:** `/dev/kvm` (owned by a group other than root's),
  `/dev/net/tun`, cgroup v2, Landlock, `nf_tables` with `nft_compat` and
  `xt_connlimit`, `nft`, `iptables-nft`, `ip`, systemd 252 or newer, XFS
  with reflink at `/srv/crew`, `net.ipv4.ip_forward=1`, openat2 (Linux
  5.6).
