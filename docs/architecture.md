# Architecture

[crew_spec.md](crew_spec.md) is the design. This file records what
building it settled: the spike results, and decisions the spec left to
the build.

## Spike results

| # | Result |
|---|---|
| S2 | Resolved before the build, by ntodd/foreman#132 (spec §24). |
| S8 | **Mirrors (Design A).** dockerd 29.9.2 with the containerd image store (`driver-type=io.containerd.snapshotter.v1`, the default for a fresh daemon) reads `/etc/docker/certs.d/<registry>/hosts.toml` for any registry, not `/etc/containerd/certs.d` (moby#47380, since 28.0). `e2e/s8/run.sh` pulls `ghcr.io/actions/actions-runner`, `docker.io/library/alpine` and `public.ecr.aws/docker/library/busybox` through crew_cache at 10.199.0.1 from a dind daemon with crew-guest's files: the first pulls are misses, the second all hits, and a repo off the allowlist (a 404 from the cache) falls back to the registry. Mirrors get `capabilities = ["pull", "resolve"]` explicitly, since without them containerd sends pushes to the first host too. |
| S10 | **Partly, on Flatcar rather than a hosted runner.** jailer `exec`s Firecracker: the unit's main PID is the VMM (systemd logs `Sent signal SIGKILL to main process … (firecracker)`), so no `PIDFile=` is needed. `--no-api` covers start, a guest power-off, a forced stop and a deadline kill. Whether GitHub-hosted Ubuntu runners have `/dev/kvm` is still open. Run on the M3's Flatcar 4757.2.3 arm64 VM (nested virtualization) by `native/crew-vmctl/kvm/run.sh`. Linux boxes have since moved to Cloud Hypervisor, with no jailer and no `--no-api` (spec §11.3): only the `/dev/kvm` question still stands. |

The other spikes are recorded here as they run.

## Protocol notes

- VM event times (`at`, `t`) are Unix milliseconds; box metrics' `t` too.
  The control plane stores metrics in Unix seconds (§22).
- A log epoch is a random 64-bit value, carried as 16 lowercase hex
  digits so it survives JSON in any client.
- `vm.start`'s `policy` carries `repo_full_name` as well as `fork_prs`,
  since the guest's payload needs both (§13.4).

## GitHub intake notes

- **Webhook dedupe.** §6.2 makes Oban unique on `(event, object id,
  action)`. The object is the job for `workflow_job` and the run
  *attempt* for `workflow_run`, so a re-run's events aren't taken for
  the first attempt's. Installation events are keyed by their delivery:
  adding two repos in a row is two changes, not one.
- **Fork refusal** happens wherever a fork PR's Crew job first meets its
  run attempt: when the run arrives after its jobs, or when a job
  arrives after its run (including the reconciler's sweep). The cancel
  is unique per run attempt, so it and its audit happen once.
- **Budget retries.** Req's own retries are off for installation calls.
  Reads are retried on 5xx and transport errors, each try through the
  budget; writes aren't retried by the client.
- **Repo activity** (`repos.last_activity_at`, which the reconciler's
  skip rule reads) is written at most every 30 s per repo.

## Agent notes

- **Capability pinning.** The pinned baseline moves only when an admin
  accepts a report, so a box can't creep past it in steps under 10%.
  Smaller reports are recorded but don't move it; placement uses the
  smaller of the pinned and the latest reported value.
- **Enrollment** checks the URL (`wss://` unless `CREW_DEV=1`) before the
  join token is sent, and doesn't follow redirects.
- **Logs outlive their VM.** A VM's server holds its unacknowledged log
  batches after the VM exits, until they're acked or 5 minutes pass. A
  resend for a VM the agent no longer holds is answered `vm.log.gone`.
- **vz guests** each get their own guest API listener on
  `vms/<vm_id>/guest.sock`, pinned to that VM, and count as their own
  source for the bad-token limit (a socket has no peer address; when
  they shared one, one guest guessing tokens dropped every VM's guest
  API for a minute); the null driver and Cloud Hypervisor share one TCP
  listener.
- **The inventory** lists every live VM, then the most recently exited,
  within the protocol's 1,000; exited VMs' directories go after an hour.

## Scheduler and VM lifecycle notes

- **The plan is a pure function.** `Crew.Scheduler.Plan.plan/1` takes a
  snapshot (plain maps, times in Unix milliseconds) and returns actions;
  `Crew.Scheduler` builds the snapshot and applies them. The worked
  example and the §23 properties run against the pure function.
- **Passes** run in `Crew.Scheduler`'s process: once a second, and after
  a `poke/0` (a VM changed state, an image became ready), no more than
  every 200 ms. A pass that raises is logged and the next one runs.
- **Wait reasons and blocked reasons are separate.** `blocked_reason` is
  for jobs that aren't demand (no box of their arch, a stalled class, the
  fork check); `wait_reason` is for jobs that are demand but waiting
  ("no box with 4 vCPUs free", "booting a runner on m4"). The job page
  shows the second as "Waiting · 12s · <reason>".
- **The state machine is a pure function too.** `Crew.VMs.Machine`
  covers every cell of §8.6's table; `Crew.VMs.Server` carries out its
  effects. Each transition and its `vm_events` row are one transaction.
- **A busy VM that exits goes straight through `finished` to
  `destroyed`**: the same `vm.exited` is applied to `finished`, so a VM
  that's gone doesn't hold its allocation through the finished timers.
- **A failed or finished VM that never exits** (the agent never started
  it, or lost it) asks its box for `box.inventory` every 60 s (5 s at
  first when it was never acked). A VM the inventory doesn't list is
  destroyed, per §8.6's inventory row. A `requested` VM's absence means
  nothing: its `vm.start` may still be on the way.
- **A VM boots with more than its size.** The guest kernel keeps part of
  what it's given (its image, `struct page`, swiotlb), so a VM boots
  with its `memory_mib` plus `CrewProtocol.GuestMemory.reserve_mib/1`
  and its guest sees the size (§11.6 item 2). Placement counts that
  reserve with `vmm_overhead_mib`, and a box's `max_memory_mib_per_vm`
  is checked against what the VM boots with. crew-vmctl has the same
  formula (`vmctl.BootMiB`) and gives a Cloud Hypervisor guest that
  much, rounded up to 2 MiB, from the size in `vm.json`.
- **Timers** are recomputed from the stored timestamps when servers
  start at boot; a VM still `requested` at boot has its runner deleted
  and fails as `cp_restart`, or goes `busy` when the delete answers 422.
- **Job links** come from the webhook's `runner_name`, when it names one
  of this deployment's runners (`crew-<deployment id>-…`). A job taken by
  a runner booted for another class is flagged `taken_cross_class`.
- **The fake GitHub** (`e2e/fake-github`) registers JIT runners and
  assigns queued jobs to listening runners the way GitHub does (every
  job label among the runner's, oldest first). The null driver's fake
  guest long-polls it for a job, so the e2e suite runs real placements,
  assignments, reaps and runner deletes.

## vz driver notes

- **crew-vz** (`native/crew-vz`, Go, vendored) is crew-vzd and the per-VM
  helper. Its README is the contract with the agent: `vz.json`, the
  daemon's JSON-lines protocol, the files in `vms/<id>/`, the exit codes
  and the network policy. Measured on an M4 Max: `start` returns in about
  130 ms and a minimal guest reaches the guest API about 100 ms later.
- **Where it differs from the spec's sketch,** and why:
  - `start` takes a `deadline`: the helper enforces it even while the
    agent and crew-vzd are down.
  - `vz.pid` is created exclusively at launch and never removed, so a VM
    whose helper died before writing its exit record still can't be
    launched again on a used disk. The exit record is `vz-exited.json`,
    apart from the agent's own `exited.json`.
  - VM directories are 0770 group `crewvm`, and the clone 0660: the helper
    (`_crewvm`) writes there.
  - The socket is `<data>/run/vzd.sock`: the data directory itself is
    root's, and `run/` is the one place `_crewvm` creates files outside
    VM directories.
  - Graceful stop is VZ's `requestStop`, the arm64 power button through
    gpio-keys: the guest kernel needs `GPIO_PL061`, `KEYBOARD_GPIO` and
    `INPUT_EVDEV`, and something that acts on the key. The agent also asks
    through the guest API's control channel, so either way works.
  - VZ can't tell a guest power-off from a reboot or a panic, so all exit
    0 (`guest_stopped`).
- **`site4` on vz** is computed when each VM starts: the Mac's connected
  IPv4 subnets, the site's egress address (from `CREW_EGRESS_ECHO_URL`,
  every 10 minutes) and `CREW_EXTRA_BLOCKED`. A running VM keeps the set
  it started with.
- **The cache VM's address** comes from `hostvm/cachevm.ip`
  (`CREW_VZ_CACHE_ADDR` overrides it). Until the cache VM exists (§12.3),
  guests need `CREW_VZ_DNS_FALLBACK` to resolve names.
- **The helper's network memory** is bounded, not budgeted: TCP buffers
  are at most 1 MiB each way per connection and the agent sends
  `max_conns` 1024, so a VM can hold at most about 2 GiB in its helper,
  outside its own memory. The 8 GiB host reserve covers one such VM; a
  per-VM aggregate budget is a known gap (security.md).
- **`firewall_ok` on vz** means crew-vzd answers. There's no host
  firewall to verify: the boundary is the helper's netstack, and its
  policy tests run against a real guest in `make integration`.
- **Tests at three levels:** Go unit tests and the real-VM suite in
  `native/`; the agent's driver against a fake crew-vzd, and `mix test
  --only vz` booting real VMs through the agent's own start path; and
  `E2E_VZ=1` in `e2e/`, a job scheduled by the control plane onto a real
  VM. The test guest's `crew` mode walks the guest API from inside the VM.
- **Development images:** with `CREW_DEV=1`, `CREW_DEV_IMAGE_DIR` makes
  `image.prepare` clone a local `Image` and `rootfs.ext4` instead of
  downloading.
- **`install-macos.sh`** (`packaging/macos/`) creates `_crewagent`,
  `_crewvm` and `crewvm`, lays out the data directory, installs the two
  LaunchDaemons and waits for enrollment. A reinstall keeps the box's
  identity, name, URL and the admin's settings in `agent/env`; an
  uninstall stops the agent first, then every job VM. `test-install.sh` checks a dry
  run's plists and env without root. Spike S3 (launchd as `_crewvm`, with
  nobody logged in, after a reboot) still needs a real install.

## Linux driver notes

Every Linux box runs its VMs under Cloud Hypervisor
(`CrewAgent.Driver.CloudHypervisor`, spec §11.3). Flatcar boxes ran
Firecracker and its jailer through Crew 0.3.3; the notes below say where
that history still shows.

- **crew-vmctl** (`native/crew-vmctl`, Go, standard library and the
  already-vendored `x/sys/unix`) is the root helper and crew-net. Its
  README is the contract with the agent: the verbs, the files in
  `vms/<id>/` and `jail/firecracker/<id>/`, the unit, the exit record,
  the packet filter and what a box's Ignition must install.
- **Socket-activated, as §10.8 says, not sudo:** the agent's
  `NoNewPrivileges` rules out setuid helpers. `crew-vmctl.socket` accepts
  each connection and starts one `crew-vmctl serve` for it. Its settings
  (`--data-dir`, `CREW_VM_NET`) come from its unit; it clears its
  environment and runs `ip`, `nft`, `iptables-nft-*`, `systemctl` and
  `systemd-run` with a fixed `PATH` only.
- **Nothing the agent leaves can steer root.** Files under the data
  directory are opened with `openat2(RESOLVE_BENEATH|RESOLVE_NO_SYMLINKS)`;
  the clone must be a regular file with one link, owned by the connecting
  uid, and is hard-linked into the jail through the descriptor that was
  checked (`AT_EMPTY_PATH`). crew-vmctl reads nothing from `agent/env`.
- **Each VM has its own kernel,** `vms/<id>/kernel`, a reflink of the
  image's (a copy where reflinks don't work; ~50 MB), and that's what
  crew-vmctl hard-links into the jail. The image's own can't be: §12.4's
  XFS project quotas put `images/` and `vms/` + `jail/` in different
  projects, and XFS refuses hard links between projects (EXDEV). A real
  Flatcar box failed every start on it; the `:kvm` runner now sets up the
  same projects, and failed the same way before the fix.
- **`launch.json` is all the agent hands over:** the kernel command line
  and the size's limits (`disk_iops`, `disk_bandwidth_mbps`,
  `net_bandwidth_mbps`), at most 8 KiB, decoded strictly, the command
  line 1 to 2048 bytes of printable ASCII. crew-vmctl builds Cloud
  Hypervisor's configuration from `vm.json`, the lease and its own paths,
  and turns the limits into buckets itself, so the agent can't choose a
  refill time or a burst. It replaced `fc.json`, which was in
  Firecracker's schema and so carried what crew-vmctl already knew, only
  to have each value checked against `vm.json` and the lease. A start
  from an agent of the release before, which writes only `fc.json`, is
  refused as `invalid_config` before anything is touched.
- **The jail keeps Firecracker's path,** `jail/firecracker/<id>/`, so the
  agent and boxes' data disks find jails where they always were. Its
  `root/` holds the hard links to the clone and kernel and
  `vm-config.json` (0400, the VM's, since the command line holds the
  token). crew-vmctl's `cleanup` takes a jail jailer left, on a box
  reprovisioned from Firecracker, like its own.
- **The drop to the lease is crew-vmctl's own** (`cloud-run-as`).
  systemd's `User=` needs a passwd entry, which lease ids deliberately
  lack, and Flatcar has no `setpriv`. The unit starts it as root with
  only `CAP_SETUID`, `CAP_SETGID` and `CAP_SETPCAP`; on one locked thread
  it sets `no_new_privs`, empties the bounding and ambient sets, takes
  `/dev/kvm`'s group as its only supplementary group, sets the lease's
  gid and uid, clears the rest, checks all of it, and execs `cloud-run`.
  CI runs the test that drops for real as root.
- **Landlock covers the whole VMM.** `cloud-run` confines the thread
  that starts Cloud Hypervisor, so every VMM thread is held to its
  binary, the kernel, the clone, `/dev/kvm`, `/dev/net/tun`,
  `/dev/urandom` and the tap's `tun_flags`. Cloud Hypervisor's own
  `landlock_enable` covers only the threads that run the guest. On arm64
  Cloud Hypervisor also copies the host's CPU cache topology into the
  guest's device tree, reading every file under
  `/sys/devices/system/cpu/cpu0/cache` and panicking on one it can't
  read, so that directory is readable there when the kernel has it.
- **The guest's memory is rounded up to 2 MiB** (`cloudMemoryMiB`). Most
  sizes boot with an odd number of MiB, and an arm64 guest under nested
  KVM took 14 s to its first guest API request at 2,133 MiB, against
  1.9 s at 2,134. The extra MiB is inside what placement counts and the
  unit's `MemoryMax`.
- **Direct I/O, offloads on, huge pages off.** The guest has its own page
  cache, and a second copy on the host would be charged to the job's
  unit. Cloud Hypervisor leaves checksum and segmentation offloads off
  unless asked, and without them a job moves about a tenth of the
  traffic for nine times the CPU. Concurrent short-lived jobs can stall
  on host compaction when the VMM asks for huge pages.
- **The guest mounts its disk with `nobarrier`.** Firecracker ran with its
  default `Unsafe` cache, which offers the guest no flush. Cloud Hypervisor
  always offers one, has no setting to ignore it, and passes each to the
  host's disk, where 300 SQLite commits took 4.0 s against 0.5 s under
  Firecracker. The disk is deleted with its VM, so a flush protects
  nothing. `rootflags=nobarrier` on the command line brings it to 0.3 s,
  and needs no change to the guest image
  ([measurements](benchmarks/linux-vmm-disk-2026-12-27.md)).
- **A guest reset ends the VM.** Firecracker x86 exited when the guest
  rebooted (`reboot=k`); Cloud Hypervisor boots it again, on a used disk
  with a token the agent has taken back. `cloud-run` reads the VMM's
  event monitor and kills it on the reset.
- **Why the unit is as it is** (spec §11.3):
  - the console and stderr go to `jail/firecracker/<id>/`, not
    `vms/<id>/`. systemd opens them as root and follows symlinks, and the
    agent owns `vms/`, so a compromised agent could have had the guest's
    console appended to any file. The agent owns the two files, so it
    still caps the console, and `crew-agent.service` needs
    `/srv/crew/jail` in `ReadWritePaths` for that (the directories stay
    root's). `cleanup` moves them into `vms/<id>/`, and an `fc.stderr`
    left by a VM of an earlier release too.
  - `ExecStopPost` runs `crew-vmctl exited`, which records
    `SERVICE_RESULT`, `EXIT_CODE` and `EXIT_STATUS` before `--collect`
    drops the unit. That's how a deadline kill (`timeout`) is told from a
    power-off or a crash after the agent was down.
  - a forced stop is `systemctl kill --kill-whom=main --signal=SIGKILL`,
    which kills `cloud-run`; systemd then stops the rest of the unit, the
    VMM with it. Killing the whole unit goes through `cgroup.kill`, which
    also kills the `ExecStopPost` forked into the cgroup a moment later,
    and the exit record with it. That was seen on a real host with
    Firecracker's unit, whose forced stop came back with no exit record
    (58b2a05, "Keep a forced stop's exit record"); a Cloud Hypervisor
    unit's cgroup is killed by the same systemd path.
  - the serial port is the VMM's stdout, which systemd opens with
    `O_APPEND`. Given a path, Cloud Hypervisor opens the file without
    `O_APPEND` and keeps its own offset, so the console cap would leave a
    hole of NULs behind every truncation.
- **The packet filter** differs from §14.2's text in three places:
  - **pings are accepted to `10.199.0.1` only.** §14.2's
    `iifname "crewt*" icmp type { echo-request } … accept` takes an echo
    request to any local address, so a guest could ping its gateway,
    other taps' gateways and the host's uplink and tailnet addresses: the
    input chain, which `blocked4` and `site4` in forward don't cover. The
    spec's text has the same mistake;
  - `blocked4` leaves out `255.255.255.255/32` (inside `240.0.0.0/4`; nft
    refuses overlapping intervals, so the spec's set doesn't load);
  - the 2048-connection cap is in iptables-nft's mangle table
    (`etc/connlimit.rules`, `xt_connlimit`) because Flatcar's kernel has
    no `nft_connlimit` for `ct count`. Both use `nf_conncount`. That
    table is shared: Tailscale 1.104 keeps two connmark rules in it. So
    Crew owns its `CREW-CONNLIMIT` chain and the first rules of mangle's
    `INPUT` and `FORWARD` (the jumps into it, ahead of anything that
    could accept a VM's packet first), and nothing else. crew-net loads
    them with `iptables-nft-restore --noflush`, deleting its old jumps
    and inserting them first in the same transaction
    (`ruleset.MangleScript`).
- **`nft-verify`** compares the box's listings with the same files loaded
  into a fresh network namespace by the same binaries, not with a stored
  hash: nft 1.0.6 and 1.1.6 print the same table in different orders,
  so a hash would break on a Flatcar update. crew-vmctl embeds the files,
  so what crew-net loads and what's verified are one copy. In mangle it
  holds only Crew's part to the reference: `CREW-*` chains exactly, the
  jumps first in their chains, and the built-in chains' policies.
- **The shared-host marker** (`/etc/crew-box/native-worker`) used to
  choose the VMM as well: Cloud Hypervisor on a native worker, Firecracker
  elsewhere. Now it only marks a host Crew doesn't own: crew-net accepts
  the host's own forwarded traffic in Crew's forward chain and leaves the
  host's mangle policies alone, `nft-verify` checks that variant, and
  `reboot` is refused.
- **crew-net is crew-vmctl:** `net-up` at boot (crew0, the filter loaded
  once, pairs for taps that exist, site4), `site4` every 10 minutes. The
  egress address reaches it as `agent/egress4`, which `CrewAgent.Site`
  writes on Linux boxes.
- **A cleanup that fails isn't forgotten** (`CrewAgent.VMs.Cleanup`).
  `driver.cleanup/1` may now return an error (the behaviour's spec said
  `:ok` only). When it does, `vm.exited` says `cleanup: "error"`,
  `vms/<id>/cleanup-pending` records it, and the VM keeps its lease (its
  tap may still be there) and its clone (the jail's hard link keeps the
  space anyway, and the disk watchdog sees it); its directory isn't
  swept. A start whose cleanup fails keeps its directory the same way,
  with an exit record. `CrewAgent.VMs.Janitor`, which replaced the
  adoption task, takes every lease the agent's records hold (live VMs,
  pending cleanups) in its `init`, so before the link starts and any
  `vm.start` can come; adoption follows asynchronously. A lease two
  records hold is a conflict that refuses every `vm.start`
  (`lease_conflict`) until it's sorted out. Every minute it retakes the
  leases, retries pending cleanups and cleans up whatever crew-vmctl
  holds (`list`: units, and jails with the lease each recorded) for VMs
  with no live or pending record here, holding each such orphan's lease
  until its cleanup works; the jail is the record, so a failed cleanup
  or a failed `list` is simply tried again. After a reprovision from
  Firecracker, the same path finishes the VMs the reboot ended and takes
  their jails.
- **A lease is one jail's,** on crew-vmctl's side too: `tap-add` refuses
  a lease any VM's jail records (`lease_in_use`), and `cleanup` leaves a
  pair and tap another jail records, so a mistake in the agent's
  bookkeeping can't give one VM's tap to another or delete it.
- **When the filter stops verifying:** crew-vmctl's `start` checks it
  itself (about 50 ms a start on the M3's VM), and the agent kills every
  VM on the box when crew-vmctl says it doesn't verify twice in a row
  (`killed_stop`, detail `firewall_not_verified`), and starts nothing
  until it does. An unreachable crew-vmctl or an egress address not yet
  learned holds starts back without killing anything.
- **site4 is built from root's side only,** so a compromised agent can
  add to it but never weaken it. Egress addresses are add-only: each
  refill adds the agent's `agent/egress4`, if it's new, to crew-vmctl's
  list in `/srv/crew/vmctl/egress4` (root's, at most 64, never trimmed
  by anything the agent writes; full means no more are added), and every
  address in the list goes into site4. `CREW_EXTRA_BLOCKED` and
  `CREW_UPLINK` are set in Add box and retained for reprovisioning. For a
  previously installed box, an administrator can set the comma-separated
  IPv4 ranges and interface directly in the two root-owned files and restart
  crew-net during maintenance. Agent updates preserve those files. The
  agent checks its configured extra ranges against the verified prefixes.
  The kernel settings come from `/etc/crew-box/extra-blocked` and
  `/etc/crew-box/uplink`, which the Ignition writes, not from the
  agent's env; crew-vmctl doesn't read `agent/env` at all. `nft-verify`
  checks site4 against the same inputs. The agent asks for a refill the
  moment it learns a new address. With an echo service configured no VM
  starts until site4 holds the agent's address; without one the
  capabilities carry `no_egress_echo`.
- **VM ids are checked:** crew-vmctl refuses a lease whose uid or gid
  (200000 + the lease) is in `/etc/passwd`, `/etc/group`, Flatcar's
  `/usr/share/baselayout` copies, or an `/etc/subuid`/`/etc/subgid`
  range.
- **`alive?` and `stats`** read the unit's cgroup
  (`/sys/fs/cgroup/crew.slice/crew-jobs.slice/crew-vm-<id>.service`):
  alive while it exists, which is until systemd is done with the unit,
  exit record included; CPU from `cpu.stat` deltas, memory from
  `memory.current`. Neither needs a root call.
- **The console cap** runs in the agent every second: past 8 MiB the file
  keeps its first 4 MiB, a fixed-width marker counting what was dropped
  and a rolling last 4 MiB, rewritten in place (systemd appends with
  `O_APPEND`). Output written between reading the tail and truncating is
  lost. `vmm.stderr` has the same cap: Cloud Hypervisor logs a warning for
  each byte an x86-64 guest writes to I/O port 0x80, and a Python loop in
  a guest wrote 46 MB of them in 5 s.
- **`CPUQuota` leaves a CPU for the VMM.** Firecracker's unit had no
  quota. At the size's vCPUs exactly, a 2-vCPU job busy on both CPU and
  disk was throttled in about 70 periods over 8 s, and did about 10% less
  CPU work than with one CPU more.
- **Core scheduling stays at Cloud Hypervisor's default,** `Vm`: where the
  host's kernel has `CONFIG_SCHED_CORE`, as Ubuntu's does, two VMs never
  share a hyperthreaded core at once. That keeps one job from watching
  another through the core they'd share, and can cost some throughput on a
  full box. Firecracker didn't do it.
- **arm64 guests boot with `console=ttyAMA0`:** Cloud Hypervisor's serial
  port there is a PL011, and `net.ifnames=0` keeps its PCI NIC `eth0`.
  Under Firecracker they booted with `console=ttyS0`, not §13.3's
  `ttyAMA0` as it then read: Firecracker's serial port is an 8250 UART on
  arm64 too, and with `ttyAMA0` the kernel found no console for init.
- **Requirements** are reported as features (`kvm`, `tun`, `cgroup2`,
  `xfs_reflink`, `systemd` for 252 or newer, plus `rate_limits`);
  `firewall_ok` is the last `nft-verify`, at start and every 60 s. When
  the verdict changes, either way, the reporter sends `box.capabilities`
  at once rather than at its next minute: a box that joined while the
  egress address was still being learned showed "Firewall not verified"
  for up to a minute after it was.
  `driver_version` is `cloud-hypervisor <version>, crew-vmctl <version>`,
  from crew-vmctl's `info` verb, which also gives systemd's version and
  `can_reboot`.
- **`box.restart`** goes through `crew-vmctl reboot` where `info` says
  `can_reboot` (a Flatcar box), and `box.reboot` reports `can_restart`
  from it. The agent asks `info` when it joins and again on its
  one-minute capabilities tick, and sends `box.reboot` again when the
  answer changes, so an `info` that failed at boot doesn't hide
  **Reboot** until the next reconnect. A native worker's shared host
  refuses both.
- **Cloud Hypervisor v54.1** is pinned for both arches: x86_64 by
  Foreman's manifest at the commit `fetch-cloud-hypervisor.sh` names,
  aarch64 by `packaging/release/cloud-hypervisor-aarch64.sha256`, and the
  fetch fails if they name different versions. Firecracker 1.17.0 was
  pinned in `native/crew-vmctl/firecracker.env` through 0.3.3.
- **Measured** on the M3's Flatcar VM (arm64, nested), under Firecracker:
  crew-guest fetched its payload about 1.9 s after `vm.start`; a forced
  stop's `vm.exited` came about 1.2 s after `vm.stop`, mostly the agent's
  1 s poll.
- **What root runs comes from `root/current/bin`,** not §11.3's
  `agent/current/bin` as the spec first had it: the agent can write
  `/srv/crew/agent` (it updates itself there, §20.2), so a compromised
  agent could have replaced crew-vmctl or the VMM. The box's Ignition
  installs a release's root-run files into a root-owned
  `/srv/crew/root/<version>` with a `current` link, and refuses units
  that name `agent/`; the units, crew-vmctl's paths (a constant, not a
  setting) and a test say `root/current/bin`. An agent update reaches
  `root/` through `crew-root-install` (see "Update notes").
- **The conformance suite checks on a real VM** (see "Conformance
  results") a graceful stop through the guest API (item 7), the network
  matrix of items 4 and 5, and the console cap against a guest that
  floods its console (item 12). The runs under Firecracker are recorded
  in "Results under Firecracker", and those under Cloud Hypervisor in
  "Results under Cloud Hypervisor".

## Live log notes

- **One stream process per VM** (`Crew.Logs.Stream`) stores its batches in
  `seq` order; the control plane numbers the lines itself, so `n` carries
  on across epochs and lost-line markers. Its place (epoch, seq, n) is on
  the VM's row, so a restarted stream picks up where it was.
- **Acks and resends are notifications**: the agent handles them at once
  and sends no `op.result`, and the control plane sends them without an
  operation row. Every other command is an operation.
- **Each log keeps an index** (`index.json`: step starts, groups,
  annotations), saved with each ack. The job page gets it with the page,
  and again whenever it's saved; the viewer also learns from the lines
  pushed to it, and merges the two.
- **GitHub's log** is fetched through its redirect with no token on the
  second request, capped at `CREW_LOG_LIMIT_BYTES`, and split into steps
  by timestamp against the API's steps (`step-<number>`).
- **The viewer** (`assets/js/log_viewer.js`) keeps its logic in
  `log_core.js` (ANSI, folding, the index, links), tested with `node
  --test`. Groups fold in finished steps; while a job runs, a group whose
  step isn't known to be finished stays open.
- **While someone has a running job's page open,** its steps come from
  the API every 10 s (rate-limited per job, however many are watching),
  as an optional call.
- **An agent stop drains what only it holds** (`prep_stop`,
  `CrewAgent.VMs.drain_logs/1`): each VM sends the lines waiting for its
  next batch and answers new log posts 503 (the guest keeps them for the
  next agent), then the agent waits up to 3 s for the control plane to
  ack every batch. The guest had a 204 for those lines and won't send
  them again; without this a restart lost them (conformance item 9).

## crew-guest notes

- **SIGTERM** is how a graceful stop (`requestStop`, the power button,
  ctrl-alt-del) reaches crew-guest. The BEAM's own handler calls
  `init:stop`, which stopped the release without stopping the runner or
  reporting anything. While crew-guest waited for its payload it also sat
  out the supervisor's 5 s shutdown timeout: the boot ran in `Main`'s
  `handle_continue`, so `Main`, which traps exits, never saw the shutdown.
  That was the 5.3 s measured below.
- **crew-guest now replaces that handler** on `erl_signal_server`
  (`CrewGuest.Signals`), and the boot and the final flush run in tasks, so
  `Main` acts on a stop in every phase. SIGTERM takes the agent's stop
  path, then exits rather than powering off, since systemd is already
  powering off.
- **One SIGTERM to the runner, from crew-guest.** The unit is
  `KillMode=mixed`. With the default, systemd signalled the whole cgroup
  and crew-guest signalled run.sh again. Under `RUNNER_MANUALLY_TRAP_SIG`
  run.sh runs the listener in its own process group, forwards the first
  signal to it as SIGINT, drops its trap and waits for the last output;
  the second SIGTERM killed it in that wait. `Runner.stop/1` signals once
  per runner, whichever stop asks first. systemd's SIGKILL still clears
  the cgroup when crew-guest exits, or at the timeout.
- **The budget:** 11 s from SIGTERM (10 s for the agent's stop, as §13.5
  says). The runner gets all but the last 2 s: its own cancel gives a
  step 7.5 s after SIGINT before it escalates (`ProcessInvoker`), so 9 s
  covers that plus time for the worker to report. A runner still up then
  is SIGKILLed with every process group in its tree (run.sh's and the
  listener's, never crew-guest's), gets 0.5 s for its output to close,
  and is reported `job_finished` with detail `runner_stop_timeout`; then
  the final snapshot and the flush, in the 2 s left. A step that ignores
  SIGTERM too, which the runner would kill at 10 s, is killed at 9 s.
- **Past the budget:** `-shutdown_time 2000` caps `init:stop`, and the
  handler halts the BEAM 12.5 s after SIGTERM. Its timer lives in
  `erl_signal_server`, which Kernel stops late in `init:stop`, so the cap
  covers what the timer can't. All of it is under the unit's 15 s
  `TimeoutStopSec`. A test holds the unit, `vm.args` and the defaults to
  these bounds.
- **A Port reports its exit only once its output closes,** so with
  run.sh's listener still holding the pipe, crew-guest doesn't see an
  exit until the listener is done or killed.
- **In local mode** a real SIGTERM ends crew-guest in about 30 ms while it
  waits for its payload, and in about 0.5 s mid-job, most of it the steps
  lane's 2-a-second limit on the last snapshot.

## Guest image notes

- **The build** is `images/guest` (`make -C images/guest`). Every step
  runs in Docker on a builder image: ubuntu:24.04 by digest, with
  packages from the guest's own snapshot, so the toolchain (gcc,
  e2fsprogs, zstd) is pinned too. The manifest tools are
  `images/guest/tools`, a Mix project over `crew_protocol`.
- **Every pin** is in `versions.env` (kernel, moby's check script, apt
  key fingerprints, the runner, Playwright, the Elixir build image) or
  `packages.lock` (the base digest, the snapshot timestamp and every
  installed package per arch, the base image's and the third-party
  repos' included). The lock drives apt (a pin per package) and the
  build fails unless `dpkg-query` matches it exactly. PGDG's archive repo
  is configured at low priority so a pinned client still installs after
  PGDG drops it from the main repo.
- **The kernel config** is a fragment, `kernel/arm64.fragment`, over the
  pinned version's defconfig; the full result is committed as
  `kernel/arm64.config`, and the build refuses one that olddefconfig
  would change. Whatever boot, Docker and the Crew list need is built in
  (the check reads the Crew list's "present" as `=y`); defconfig's other
  modules ship in `/usr/lib/modules`. Since 6.15 the iptables tables
  need `NETFILTER_XTABLES_LEGACY`. The tarball's `.sign` must be by Greg
  Kroah-Hartman's or Linus Torvalds's key (`kernel/keys/`).
- **check-config.sh** also reports on the machine it runs on (cgroups,
  AppArmor, sysctls); only its `CONFIG_` lines under "Generally
  Necessary" count, and it runs with a `uname -r` that answers the
  config's version. It needs GNU sed, so on macOS it runs in the builder.
- **eth0 stays eth0.** 6.18 lets udev rename an interface that's up, and
  predictable naming would, leaving crew-guest's
  `net.ipv6.conf.eth0.disable_ipv6` with nothing to write. The image
  masks `99-default.link`.
- **The job-started hook** is installed as
  `/opt/crew/hooks/job-started.sh`: actions/runner picks a hook's shell
  by its extension. §13.1 and §19.5 name it without `.sh`.
- **The runner's `.env`** also sets `LANG=C.UTF-8`, `ImageOS=ubuntu24`
  (as on GitHub's runners; some setup actions read it) and
  `PLAYWRIGHT_BROWSERS_PATH=/ms-playwright`. The cache CA's variables are
  crew-guest's to add at boot.
- **Playwright** 1.64.1's Chromium is Chrome for Testing, which does now
  build for linux-arm64. The image has Chromium, its headless shell and
  ffmpeg, laid out as `playwright install` would, owned by the runner,
  with a `.links` entry so another version's `playwright install` keeps
  them.
- **More is masked than §13.1 lists:** systemd-firstboot (every boot is
  a first boot), getty.target and console-getty, e2scrub, fstrim and
  dpkg-db-backup. The journal is volatile (64 MiB), units get 10 s to
  stop, and `/etc/.updated` is written at build time so ldconfig doesn't
  run at every boot. The finished image's apt sources are the live
  archive, as on a hosted runner; the snapshot is for the build.
- **The manifest** uses `Crew.Images.Image`'s field names. `rootfs_sha256`
  and `rootfs_size` describe the `.rootfs.ext4.zst`, what `image.prepare`'s
  `rootfs` file ref is checked against; `rootfs_ext4_*` describe the
  decompressed file. It adds `kernel_version`, `packages_lock_sha256` and
  `disable_update`. Arches are the protocol's `arm64` and `x64`, also in
  the file names (`crew-guest-<version>-arm64.*`).
- **The signature** is `CrewProtocol.Auth.sign_manifest/2`'s: ed25519 over
  `"crew-manifest-v1\n"` and the manifest's exact bytes, base64, no
  newline. CI's sign job uses `images/guest/sign.sh` (openssl only, since
  the job runs no third-party actions); a test holds it to the same
  bytes. The key is `CREW_RELEASE_SIGNING_KEY` in the `release-signing`
  environment (the base64 32-byte seed); the `CREW_RELEASE_PUBLIC_KEY`
  repository variable is its public half, as the control plane takes it.
  `images/guest/keys/test-signing.key` is a development-only test key,
  refused by `--release`.
- **Measured on the M4 Max** (Docker Desktop, 16 CPUs): the kernel builds
  in 3.5 minutes; the rootfs in 3.5 minutes with every stage rebuilt
  (2.8 of them in apt) and about 40 s warm; compression (`zstd -19
  --long=27`) takes 75 s. The image is 3.9 GiB (2.9 GiB used) and 734 MB
  compressed. `make smoke` boots it through crew-vzd: `start` returns in
  about 120 ms, crew-guest fetches the payload 0.85 s after `start`,
  Docker answers at 1.2 s of guest uptime and the runner starts at 1.23
  s. The power button powers the guest off in 0.26 s with the runner up,
  and in 5.3 s while crew-guest is still waiting for its payload.

## Image registry notes

- **Registration** is from a manifest's exact bytes and its signature,
  checked with `CREW_RELEASE_PUBLIC_KEY`; there's no unsigned path. The
  control plane registers the manifests in `CREW_IMAGE_RELEASE_DIR` (its
  image's copy of the release, §20.1) at every boot. The same manifest
  again is the same image; a different manifest under a registered
  version and arch is refused.
- **Mirroring** (`Crew.Images.Mirror`, its own Oban queue of one) uses
  the kernel and `.rootfs.ext4.zst` beside the manifest when they're
  there, else downloads them from
  `<github web>/<CREW_UPDATE_REPO>/releases/download/v<version>/`,
  streamed to `CREW_IMAGE_DIR/<id>/` and capped at the manifest's size.
  Either way each file is hashed against the manifest. Until both are
  in, the image can't be a default, so no box is sent a prepare it
  can't finish. A boot re-enqueues a mirror that never finished.
- **Boxes download** from `/images/:id/kernel|rootfs` without
  credentials, as Foreman's agents download releases: the files are a
  public release's, and the agent checks them against the signed
  manifest. `Range` resumes a download.
- **Keeping images on a box:** the plan sends `image.remove` for ready
  images past the default, the usable one, any a live VM there started
  from, and the newest other. The row reads `removing` until the next
  inventory drops it (or lists it again, and it's sent again).
- **Runner freshness:** actions/runner's releases are read daily (and at
  boot when there are none) into the settings table. "Behind" counts
  from the first release after the image's runner, not the latest.
- **With a release configured, development skips the placeholder
  images** (`0.0.0-dev`), which would otherwise be the newest
  registered and win the default.

## Image preparation notes

- **Verify before downloading.** The manifest's signature is checked
  with `CREW_RELEASE_PUBLIC_KEY`; with no key the prepare fails
  (`no_release_key`), never skipping the check. The manifest must then
  agree with the command on version, arch and the kernel's and
  compressed rootfs's SHA-256 and size (`manifest_mismatch`). An image
  that's already ready is reported ready at once.
- **Room first:** `df -Pk` on `images/` must show the kernel, the
  compressed rootfs and `rootfs_ext4_size`, plus 1 GiB (`no_space`).
- **Downloads** stream through Req into `images/.<id>.tmp/*.part`,
  hashed as they arrive and capped at the expected size: a server that
  sends more fails the prepare. Connection errors, timeouts, 408, 429,
  5xx and short bodies are retried 5 times (backoff 1 to 8 s), resuming
  with `Range: bytes=<n>-`; a 200 starts the part over. Requests to the
  control plane's own origin (`CREW_URL`'s host and port) carry the
  socket's signed `x-crew-agent-*` headers, fresh per request; other
  hosts, redirect targets included, get none.
- **Converting** streams the `.zst` through OTP's `:zstd` with
  `windowLogMax` 27 (`zstd --long=27`), hashing what comes out and
  capping it at `rootfs_ext4_size`. The 0.1.0-dev arm64 image (734 MB to
  3.8 GiB) prepares from a local server in about 5 s on the M4 Max.
- **Layout:** `kernel`, `rootfs.ext4`, `manifest.json` (the signed
  bytes) and `manifest.sig`, all 0444 and synced, then `ready`, then the
  directory is renamed to `images/<id>/`. The temporary name isn't a
  UUID, so the inventory and `ready?` never see it. A failure removes
  it; a killed prepare (`op.cancel`, an agent restart) leaves its parts
  for the next prepare to resume, checked with the rest.
- **Progress:** `image.state` goes out on each change of state
  (downloading, verifying, converting, then ready or failed with the
  error), and while working at most every 2 s as the percentage moves
  (bytes of both downloads, then compressed bytes decompressed), or
  every 30 s when it doesn't.

## Registry cache notes

- **Design A only** (spike S8): dockerd's containerd store and BuildKit
  reach the cache through per-registry mirrors, as
  `https://10.199.0.1/v2/<prefix>/<repo>/…` (`?ns=` is ignored). One
  leaf for the listen IP, no DNS interception and no SNI or `Host`
  matching; `CrewCache.CA.Certs.name_constraints/1` and the TLS options
  are where Design B would go.
- Inside a cache-enabled job VM, Docker's default runtime also gives a
  container starting `dockerd` or the standard `dockerd-entrypoint.sh`
  read-only copies of the enabled registries' `hosts.toml` files and the
  public cache CA. It also recognizes a system container booting
  `/sbin/init` or systemd with a volume at `/var/lib/docker`, where
  Docker starts later as a service. This covers containers started through the
  CLI, Compose or the Engine API. In the default mode, existing registry
  mounts and files in the image take precedence. The runtime delegates to the packaged runc.
  For new Buildx builders, the runner and root have a
  `buildkitd.default.toml` pointing to the guest's mirror config. A
  workflow can supply its own BuildKit config or container runtime.
- **Strict registry mode** is opt-in under **Admin → Caches → Registry fallback**.
  Each new VM receives the policy before the Actions runner starts. Upgrade
  the control plane, box agents and guest images before enabling it. An older
  guest receives HTTP 412 on the payload request. A strict guest with a
  missing cache CA, empty mirror list or incompatible default runtime refuses the job.
  A cold allowlisted pull can still make the box cache fetch upstream.
- In strict mode Docker uses the cache as its sole registry server. The
  `_default` entry sends other registry names to a path the cache refuses.
  Managed nested daemons get the same configuration, including when the
  image contains its own registry files. `localhost:5000` remains available
  for local fixture pushes and pulls. External registry pushes and private
  pulls fail. A standalone BuildKit daemon launched by the guest's runtime
  also gets an HTTP proxy configuration allowing only the cache and loopback.
  This affects daemon-side HTTP(S) operations such as remote build contexts
  and cache exports. Build-step and runner processes keep their own networking.
  Independently managed runtimes, remote builders and other registry
  clients require their own policy.
- **`GET /v2/`** (and `/v2/<prefix>/`) answers 200 with
  `Docker-Distribution-API-Version: registry/2.0`, as a registry does an
  anonymous client. §15.3 passes it through, but under Design A there's
  no single upstream to pass it to, and the mirror never sees
  credentials anyway.
- **Anything the cache doesn't serve is a 404, never a pass-through.**
  The mirror only gets anonymous requests (dockerd keeps credentials
  for the real registry) and, by default, containerd goes to the upstream itself on
  any status of 400 or more. So repositories outside the allowlist,
  hosts that aren't enabled, private repositories under an allowlisted
  glob (the anonymous fetch is denied), tag lists, referrers and the
  rest get 404, and the cache can't be used as an open anonymous proxy
  to seven registries. Upstream failures are 502. No error carries a
  `WWW-Authenticate`, so containerd doesn't try to log in to the
  mirror. Writes of any kind are 405 and go nowhere.
- **Name Constraints, Design A:** the intermediate's critical extension
  permits `iPAddress` listen-IP/255.255.255.255 and excludes a `dNSName`
  of "" (RFC 5280: a DNS constraint matches any name made by adding
  labels on its left, so the empty one matches all names). Tests check
  it with `openssl verify` and Go's crypto/x509, and Go's TLS client and
  `openssl s_client` against the running listener. Leaves have an IP SAN
  and no hostname-like CN: OpenSSL checks a CN as a DNS name when there's
  no DNS SAN, and would refuse it.
- **OTP can't verify the cache's chain.** `pubkey_cert` (OTP 29) spells
  its `iPAddress` constraint clause `ipAdress` and crashes, so an Erlang
  TLS client verifying the chain fails. Nothing in Crew needs to: guests
  verify through dockerd, containerd and BuildKit (Go).
- **The chain** is regenerated on `rotate_ca` and when the listen IP
  changes, not when enabled hosts change: under Design A the constraints
  name the IP. Leaves are replaced when a day old (checked hourly)
  through OTP's PEM cache, so the listener serves the new one at the next
  handshake. `cache/ca/root.pem` is the guests' anchor (also `GET
  /ca.pem`).
- **Every upstream connection is dialled through `CrewCache.Dial`,** a
  `gen_tcp` `tcp_module`: names resolve over `CREW_DNS_UPSTREAMS` (A
  records only; the cache dials IPv4 only) and blocked4 and site4
  answers are dropped, for upstreams, token realms and redirect targets
  alike. Finch's per-host pools and Mint's TLS verification work
  unchanged above it. Redirects are followed to https only, without the
  token once the origin changes. Tokens come from the compiled realm;
  the challenge's realm is ignored, its `service` used.
- **site4** in the cache is its own connected subnets (every 10
  minutes), `CREW_EXTRA_BLOCKED`, and a `site4` list the agent can push
  in `POST /config` (the egress address it learns), alone if it likes:
  the other settings stay as they are. A new policy applies at once:
  lookups and dials read it, cached DNS answers are dropped, and when it
  refuses more the upstream pool restarts, so no open connection to a
  newly refused address is reused (fetches in flight on it fail and
  their clients retry).
- **Tags:** a HEAD or GET by tag asks the upstream (HEAD, with the
  client's `Accept`), then fetches and stores the manifest if it's new,
  so the GET by digest that follows is a hit. An upstream HEAD without
  `Docker-Content-Digest` is a 404. The micro-cache key normalises
  `Accept` to its types without parameters, sorted.
- **Coalescing:** one fetch per kind and digest. It runs in its own
  process into a temporary file in the store, so it finishes if its
  clients leave; clients tail the file, through a shared counter and a
  single wake-up when they've caught up, so a slow reader never piles up
  messages. The last byte is held back until the SHA-256 matches, so a
  mismatch never completes a response: clients already streaming are cut
  short, and for 30 s after, requests for that digest get 502 without
  asking the upstream again. Other failures end the fetch at once.
  Manifests (at most 4 MiB) are verified before they're served, and
  stored with their own `mediaType` when they have one; bytes first
  stored through `/blobs/` become a manifest when fetched as one.
- **Space and load:** every download reserves space in the store before
  it writes, held by its fetch until it commits or fails, so downloads
  in flight count against the quota: the whole length when there's a
  `Content-Length`, otherwise 8 MiB ahead of what's written. One that
  can't reserve at the start is a 404 (containerd goes upstream); one
  that can't later is cut short. One object may take at most half the
  quota. At most 512 fetches run at
  once (`max_fetches`); past that a miss is a 503. Files are synced
  before the rename that commits them; at start, rows whose file is
  missing or the wrong size are dropped, files no row knows are removed,
  and temporary files older than an hour are swept every 10 minutes.
  The directory isn't fsynced after the rename (OTP can't open one): a
  power cut can lose the newest objects, which the start-up check drops.
- **The store** keeps each object once, under the host and repository
  that first fetched it: a purge by repository removes those, and
  another repository sharing one fetches it again. `Range` is served for
  stored blobs only; a miss is served whole (containerd skips to its
  offset). Touches are written in batches every 2 s. `CREW_CACHE_MAX_GIB`
  defaults to a quarter of the disk holding the cache directory, from
  `df` at start.
- **Counters** (`GET /stats`) run from the cache's start, and
  `instance`, a random id made at each start and never saved, names the
  run: the agent keeps its delta baseline across its own restarts and
  resets it when `instance` changes. A hit is an object served from the
  store, a miss one fetched; a tag request counts as its manifest. `bytes_stored` is what the store holds now, per host;
  `top` is the 10 repositories that served the most bytes. Per-host
  `mismatches` are there for `cache_stats`.
- **Management** updates are partial (what isn't sent is unchanged) and
  unknown fields are refused; `POST /purge` takes `cache.purge`'s scope
  strings. A token, when set, guards every endpoint.
- On mac-vz the helper meters each guest before forwarding DNS to the
  cache VM. The cache's boot-time firewall and resolver use the same
  vmnet gateway address. For an existing installation, update crew-vz
  before installing the cache VM's updated network configuration.
- **DNS:** each client gets 100 queries a second (a token bucket): over
  it, UDP queries are dropped without a reply or a task, and TCP ones
  answered REFUSED. A client has at most 16 TCP connections, all clients
  256. REFUSED for `ANY`/`AXFR`/`IXFR`, the private suffixes and the
  names themselves, reverse zones that overlap blocked4 or site4
  (`10.in-addr.arpa` too),
  IPv6 reverse lookups in loopback, link-local, ULA and mapped space, and
  malformed reverse names. Stripped from every section: A records in
  blocked4 or site4, AAAA records that are loopback, link-local, ULA or
  a mapped form of a refused IPv4 address, and SVCB/HTTPS records, whose
  address hints would carry what the A records can't. TTLs are capped at
  300 s in the answer as in the cache. Over UDP an answer is cut to the
  client's EDNS size (512 without) and marked truncated.
- **The parent (box side):** by-digest fetches ask the parent first, and
  fall back to the upstream within the same fetch if it can't be
  reached, answers anything but 2xx, or takes over 5 s to the first byte.
  A parent that fails after it started sending, or sends wrong bytes,
  cuts that fetch short and is skipped for the digest for 10 minutes. It
  is the one connection outside the address policy: it lives on the
  tailnet (in blocked4) and resolves the system's way, pinned by its CA
  and token. Parent serving mode and `parent_tokens` aren't built;
  `CREW_CACHE_MODE=parent` refuses to start.
- **Tests** run a fake registry and storage host over TLS in-process,
  with names resolved from a fixed map and loopback the only address the
  policy lets through. Those settings (`net_except`, `resolve`,
  `origins`, `upstream_cacerts`) have no environment variables, and
  `net_except` can only ever open loopback.

## Cache integration notes

- **The CA generation** a box's cache is on counts only once its
  `cache.config` with `rotate_ca` succeeds: the generation rides in the
  operation's args, and `Crew.Caches.config_applied/1` reads it from the
  `op.result`. A rotation that failed, or never answered, is asked for
  again at the next join.
- **site4 reaches the cache on its own**, every 60 s when it changed
  (the egress address is learned after the agent starts, and can move),
  and again after a push that failed, as `POST /config {"site4": …}`.
- **Stats survive an agent restart:** the last `GET /stats` is kept in
  `agent/cache-stats.json` with the cache's `instance`; a new instance,
  or counters that went down, start from 0.
- **No parent from the control plane yet.** Parent serving (§15.7) isn't
  built, so `cache.config` never carries one and the agent sends no
  `parent` key: a parent given to the cache some other way stays.

## Flatcar box notes

- **No Butane.** §12.2 renders `images/flatcar/box.bu.eex`; Crew builds
  the Ignition (3.4.0) as a map in `Crew.Boxes.Flatcar`, as Foreman
  does: no binary to ship or pin, and the tests read the map. CI runs
  `ignition-validate` (pinned by digest) on `mix crew.ignition` samples
  for every box type, arch and mode.
- **One file of pins,** `images/flatcar/VERSION`: the first-boot
  Flatcar (version, image and kernel SHA-512s, verity hashes, USR-A),
  the Tailscale sysext's version and SHA-256s, and vfkit. The Ignition
  and the launchers compile it in; the launchers are served with it and
  the control plane's URL filled in, and refuse a URL sh could act on.
- **Release files,** registered from `CREW_AGENT_RELEASE_DIR` at boot
  (`Crew.Agents.Releases`): `crew-<agent|cache>-<version>-<target>.tar.gz`,
  `.sha256` (`<hex>` or `<hex>  <file>`) and `.sig`
  (`CrewProtocol.Auth.sign_release/4`, base64, over
  `release_message/3`). Both tarballs unpack at their root, without a
  top directory. A target's install set is its newest version with both.
  Boxes download from the GitHub release; with `CREW_DEV=1` and the file
  here, from `/agent/releases/:version/:target/:file`.
- **What the agent tarball must hold:** `bin/crew_agent` (an Elixir
  release, `start`), `bin/crew-vmctl`, `bin/cloud-hypervisor`,
  `etc/nft.conf`, `etc/connlimit.rules`, and crew-vmctl's five units in
  `etc/systemd/` (`native/crew-vmctl/etc/systemd`); the cache's,
  `bin/crew_cache`. The install refuses a release without any of them.
  Releases up to 0.3.3 carried `bin/jailer` and `bin/firecracker`
  instead, and no `bin/cloud-hypervisor`; builds from before every Linux
  box ran Cloud Hypervisor put it in linux-amd64's alone, for native
  workers.
- **On the data disk:** `/srv/crew/agent/<version>/` is the agent
  tarball and `<version>/cache/` the cache's, both root's and read-only;
  `agent/current` points at the version, `agent/env` is root's 0600.
  §10.1 names `agent/releases/<version>/`; the brief for this layer put
  them directly under `agent/`. The agent and crew_cache run from there
  (`current/bin/crew_agent`, `current/cache/bin/crew_cache`), with
  `RELEASE_TMP` in their runtime directories (the release itself is
  read-only) and `RELEASE_DISTRIBUTION=none`.
- **What root runs is in `/srv/crew/root/<version>/`,** not `agent/`:
  the agent owns `agent/` (to update itself, §20.2), so it could rename
  `current` to a release of its own. `crew-agent-install` stages the
  tarballs in `root/` (root's 0755, as `/srv/crew` is), checks them, and
  copies `bin/crew-vmctl`, `bin/cloud-hypervisor`, the ruleset
  and the units there, with the units' `agent/current/bin/` rewritten to
  `root/current/bin/` (a unit still naming `agent/` refuses the
  release). `crew-root-units` copies the units into `/etc/systemd/system`
  and enables `crew-net`, `crew-vmctl.socket` and `crew-net-site4.timer`
  at every boot, so a reprovisioned OS disk gets them back from the data
  disk; it starts them itself, since units installed mid-boot aren't in
  the boot's transaction. A rollback moves `root/current` with
  `agent/current`. An update's root half gets to `root/` through
  `crew-root-install` (see "Update notes").
- **Every boot but the first runs `crew-agent-upgrade`,** which runs
  `agent-install.sh` again. With an agent installed, the script installs
  the Ignition's release only when it's newer than the agent's `current`
  and not below root's version floor, and otherwise prints the installed
  version and exits. So a reprovision moves a box onto the release its
  Ignition brings, which the old OS disk's scripts couldn't have
  installed (they look for Firecracker and jailer in a release),
  and `release.env`, which stays on the OS disk while the box updates
  itself past it, never takes the box back. A release at the floor
  moves: the floor is recorded before anything moves, so a move that
  stopped part way is the same release at the next boot. Once the move
  is done the script records it beside `release.env`
  (`/etc/crew-box/release-applied`, on the OS disk, so a reprovision or
  reimage starts without it), and a run that finds the record never
  moves the box again: a downgrade an admin allowed afterwards, which
  leaves the floor where it was, isn't undone at the next reboot. A
  first install writes the record too, and so does a run that finds the
  agent already on the Ignition's release. The record is on a different
  disk from the links it speaks for, so it's written only after
  `agent/current` has moved and the data disk is synced, by a rename (a
  torn write never reads as applied) that is synced in turn, and when a
  move has to be put back a record naming its target is removed, and
  that synced, before root's half goes back: it stays gone if that
  boot's download fails or only the check ran. `crew-root-install` writes it as well
  whenever it installs an update's root half: from the first update on,
  the control plane decides the box's release, not the Ignition, so a
  boot-time move that failed and an update that then got the box there
  don't leave a later downgrade to be undone.
- **A move changes the box over in an order that leaves a pair that
  runs together.** Both halves go in place beside the ones the box runs
  and are synced first: root's from its own directory in `root/`, the
  agent's put together in a root-owned directory inside `agent/`, so it
  moves into place by a rename within `agent/`'s quota project rather
  than a copy that a full quota could stop half way (the shell works
  from inside that directory, since the agent could swap its name for
  a link). Then `root/current` moves, as `crew-root-install` moves it,
  then `previous` (the old release can't run on the box as it's now set
  up), `update-pending` and `crashes` go, and `agent/current` moves last,
  which marks the move done. A move that fails before that puts
  `root/current` back on the agent's release, so the box starts on the
  pair it had, and `crew-box-status` says on the consoles that the move
  failed, ahead of the agent starting; the next boot tries the same
  release again. Before `root/current` moves, `root/moving` records the
  release the move started from and the one it moves to, and it goes
  once `agent/current` has moved and the data disk is synced. The next
  boot's run reads it first,
  before it looks at the Ignition's release: a move a power cut stopped
  between the two links is put back, whatever release that Ignition
  brings, or none, before anything runs the agent or root's half; then
  the move is tried again if the Ignition still brings a newer release.
  Only a move this script started is put back: an update's own window
  with root ahead of the agent is `crew-agent-rollback`'s. The unit
  runs the same check as `ExecStopPost` (`agent-install.sh reconcile`),
  which systemd runs however the script ended and counts in the unit's
  ordering, so a run that was killed between the links (a timeout, the
  OOM killer) is put back before that boot starts anything. Killing the
  whole unit (`systemctl kill -s KILL`) kills that hook as it starts,
  which a real box showed, so `crew-root-units`, which crew-net, the
  agent and the cache come after, runs the check again as
  `ExecStartPre`. An Ignition
  saved from before this release has no such unit: a stopped move is
  finished with this release's Ignition, not an older file. The move sets
  `CREW_DRIVER=cloud-hypervisor` in the existing `agent/env`, leaving
  the rest, once `agent/current` has moved (a Firecracker agent doesn't
  know the driver; the new one reads `firecracker` as it), or at the
  next boot if it stopped in between, and then only for an installed
  release that has Cloud Hypervisor: an Ignition that brings the
  Firecracker release a box already runs, all the control plane had,
  leaves its settings alone. root reads the old settings
  from a hard link of its own and renames the new ones onto the name,
  never through a link the agent left. It reads them whole into a file
  of its own, with the read checked and its size matched, refuses more
  than 64 KiB, and puts a rewrite in place only if every other line is
  still there; otherwise the settings stay as they are and the next
  boot tries again. Downloads are retried for up to
  five minutes while the network comes up, and a 404 isn't retried.
  `FlatcarInstallTest` runs the script against a Firecracker box's data
  disk, and stops a move after each step that changes it, by a power
  cut and by the step failing.
- **The reprovision Ignition carries a release** (`release.env`), when
  this control plane has one for the arch, and the box page names the
  version: for a box still on Firecracker the newest, and for one
  already on Cloud Hypervisor the release it follows
  (`Crew.Agents.Updates.target_version/1`, its pin or the newest). It also offers `flatcar-reset` to reprovision
  a `linux-metal` box, or a `linux-vm` built by hand, in place over SSH.
  A launcher's VM is reimaged instead, since the launcher's own Ignition
  would win.
- **`crew-jobs.slice`** is the Ignition's: `MemorySwapMax=0` and no
  CPU or memory limit, since placement keeps a Flatcar box's reserve for
  the host. A native worker's, which `crew-worker-enroll` writes, caps
  both at the operator's budget.
- **Boxes still on Firecracker** (`Box.firecracker?/1`: what the agent
  reports, or before a report the driver it was accepted with) get no
  agent updates, and a pin is refused: their agent refuses a release
  without Firecracker, and their OS disk's scripts would install
  Firecracker's root half. Deployment lists them under **Boxes to
  reprovision**, and each box page says so and offers its Ignition. Once
  a reprovisioned box reports `cloud-hypervisor`, the changed driver
  waits for an admin's approval like any other, and until then a pin
  from before the move doesn't count (the box follows the newest
  release; on a real box the pinned Firecracker release was sent to the
  moved agent, which refused it twice). Accepting that change
  also clears the box's agent pin, in the same transaction and in the
  approval's audit entry: a pin set while it ran Firecracker can name a
  release without Cloud Hypervisor, which its new updater refuses, and
  would keep newer releases from it. The box page's note says so.
  Between the box's first Cloud Hypervisor report and that approval no
  pin can be set (the page says to accept the move first), so one an
  admin chose for the new driver isn't cleared with the old. And no
  update is sent to a box before its driver is known, from a report or
  an approval: an old agent that has only joined would refuse it.
- **An x86-64 guest image needs a PVH entry** to boot under Cloud
  Hypervisor, which starts a `vmlinux` only there (Xen's
  `PHYS32_ENTRY` note); images up to 0.3.3 were built without
  `CONFIG_PVH`. On an x86-64 box the agent reads the kernel's ELF
  program headers and notes (`CrewAgent.Images.Kernel`, bounded reads),
  and an image without one isn't ready: the inventory says failed,
  `image.state` gives the reason, which the Images and box pages show,
  a VM start refuses it, and a prepare checks the kernel before it
  downloads the root filesystem. The check follows the loader Cloud
  Hypervisor 54.1 pins (linux-loader 0.14.0): the last `PT_NOTE`
  segment decides, notes are walked at 4-byte alignment, and a kernel
  the loader would refuse to load isn't ready either. Cloud Hypervisor
  would also boot a bzImage, but Crew's images ship a `vmlinux`, so only
  that counts. Under disk pressure an image the box can't boot is
  evicted ahead of the ones it can, unless it's the default.
  arm64 boots the `Image` as it is.
- **The control plane doesn't know which VMM a release ships.** A
  release's rows hold its checksum, signature and path, nothing about
  what's in the tarball. So the pin picker still offers a stored
  Firecracker release to a Cloud Hypervisor box (its agent refuses it,
  the page shows the failure, and clearing the pin puts it right), and
  the version boxes follow passes over prereleases while a full release
  is stored: were the first Cloud Hypervisor release a prerelease, with
  0.3.3 still in the store, Ignitions would bring 0.3.3, which moves no
  box and which a new box's install refuses. The first one has to be a
  full release. Reading `bin/cloud-hypervisor` from the tarball when a
  release is registered would settle both.
- **crew-net's shipped units have an ordering cycle:** `crew-net.service`
  (default dependencies, so after `basic.target`) is `Before=` the socket,
  which (also with defaults) is before `sockets.target` and so before
  `basic.target`. systemd breaks it at boot by dropping one of the jobs;
  `crew-root-units` starting both again after `basic.target` brings them
  up either way. The units want `DefaultDependencies=no` on one side, or
  no `Before=crew-vmctl.socket`.
- **`agent/` is 0711:** `CrewAgent.Identity.save/2` makes it 0700, which
  would cut crewcache off from its release in `current/cache`, so
  `crew-quota` sets it back at every boot and `provision.sh` right after
  enrollment.
- **The data disk** is formatted (`mkfs.xfs -K -L crew-data -m reflink=1`)
  only when it has no filesystem and no partition table and no disk
  already has the label, and mounted by the label with `prjquota` and
  `nofail`, so a bad one doesn't stop the boot. The mount only wants
  `crew-format-data` (ordered after it, for a first boot), and the
  formatter has no dependency on the configured device: it's skipped
  once the label exists, and otherwise scans for the label and waits up
  to 90 s for the device itself. So a disk added as `/dev/sdb` that's
  `/dev/sdc` after a reboot still mounts, whatever is at `/dev/sdb` now.
  Add box takes `/dev/...` paths including `/dev/disk/by-id/...`; the
  launchers' VMs use `/dev/vdb` (QEMU's also has the serial `crew-data`),
  and so does a `linux-vm` box's VM built by hand from Add box's
  Ignition, its second VirtIO disk.
- **Quotas (§12.4):** project 10 is `vms/` + `jail/` (half the disk),
  11 `cache/` (a quarter), 12 `agent/` + `images/` (the rest), set at
  every boot from the disk's size. crew_cache's own default (a quarter
  of `df`) would be a quarter of its quota, so `crew-quota` writes
  `CREW_CACHE_MAX_GIB` (90% of the quota) to `/run/crew-box/cache.env`.
  XFS charges a reflinked extent to every file that shares it, so a
  clone counts its whole rootfs against the clone area: worth measuring
  on the first real box.
- **Users** have fixed ids (`_crewagent` 9100, `crewcache` 9101,
  `crewvm` 9110), so a reprovisioned OS disk owns the data disk's files.
- **First boot:** `crew-provision` joins the tailnet (with a key),
  waits for `/healthz`, starts `crew-agent-install` and
  `crew-root-units`, then `crew-net` and `crew-agent` (which wants
  `crew-cache`, and enrolls without it), and waits up to 3 minutes for
  `agent/identity.json`. Then it drops `CREW_JOIN_TOKEN` from
  `agent/env` and deletes `provision.env` and `/oem/config.ign`. Later
  boots (and a reprovisioned one) start the installed agent directly,
  and `crew-box-status` prints `crew-box: agent started`, which
  `crew-box reimage` waits for. When `crew-agent-upgrade` failed and
  the agent isn't on the Ignition's release, it first prints that the agent couldn't move to the Ignition's release
  and where to look; that line begins `crew-box: the agent`, where
  every launcher's reimage stops, and this release's linux-vm.sh then
  exits with an error.
- **The join token** stays good through any number of Ignition fetches
  until the agent enrolls with it. A Tailscale key minted with the OAuth
  client (`Crew.Tailscale`, `tag:crew-box`, expiring with the token) is
  kept on the token for the next fetch and cleared at enrollment.
- **Tailscale's state** is bind-mounted from `/srv/crew/tailscale` into
  `tailscaled`, so the node survives a new OS disk. An update is flagged
  as `tailscale-<version>` without the bakery's `v`.
- **Development:** with `CREW_DEV=1` and an `http://` base URL the
  Ignition gives the agent `ws://` and `CREW_DEV=1`. `CREW_LISTEN_IP`
  works in dev too, so a VM on a Mac's vmnet bridge reaches the control
  plane at 192.168.64.1.
- **`crew-box reimage`** wraps the given Ignition in one that merges it
  (`ignition.config.merge`, a `data:` URL) and adds the launcher's own
  SSH key for `crew-box ssh`.
- Existing mac-vm boxes drain after the control-plane upgrade. Operators can
  track the last jobs in the original box and enroll their native replacement
  with a fresh identity. [Migration and recovery](setup/upgrading.md#migrate-a-mac-vm-worker-to-mac-vz)

## Cache VM notes

- **What it is** (§12.3, §15.6): a `mac-vz` box's registry cache, a
  Flatcar VM on the same Mac (`Crew.Boxes.Flatcar.cachevm_ignition/1`)
  running crew_cache in box mode and nothing else: no agent, Tailscale or
  crew-vmctl. crew_cache listens on 10.199.0.1 (crew0), management
  included, as on any box; `crew-cachevm-net` DNATs the VM's own
  address's 53, 80, 443 and 7780 to it for the Mac (the vmnet gateway)
  and drops everything else. The store gets 80% of the data disk.
- **Management is on the NAT address, not the tailnet** (a deliberate
  change from §15.6): the agent is on the same Mac, the firewall lets
  only the Mac in, and the bearer token is required off loopback. That
  leaves Tailscale, its auth key and its enrollment out of the cache VM.
- **Install:** `install-macos.sh --cache-vm` runs the control plane's
  `/agent/mac-cache-vm.sh` launcher as `--role cache` with the box's join token, before
  the agent starts. The launcher gets the Ignition from
  `POST /agent/flatcar/cachevm/ignition` (a mac-vz token only), with the
  management token in `X-Crew-Cache-Token`; the control plane keeps no
  copy. The VM is `hostvm/cachevm`: no nested virtualization (so any
  Apple silicon), 2 CPUs, 4 GiB, a 100 GiB sparse data disk. The
  installer gives the agent its MAC and the token (`CREW_VZ_CACHE_MAC`,
  `CREW_CACHE_MGMT_TOKEN`).
- **First boot:** `crew-cachevm-install` puts crew_cache on the data disk
  from the release (checked against its SHA-256 and the release key) and
  the token beside it, so a new OS disk needs neither. It retries every
  30 s until the release is reachable, and starts the cache itself once
  it's installed; the console then says `crew-box: cache ready`, which
  the launcher follows for.
- **The agent** finds the cache VM's address by MAC in
  `/var/db/dhcpd_leases` (the newest lease) each time it needs it, and
  manages it on that address's :7780 (`CrewAgent.CacheVM`). There's no
  `hostvm/cachevm.ip`: hostvm/ is root's 0700, and the leases are
  world-readable.
- **Reboots:** crew_cache's `GET /host` reports the VM's Flatcar update
  flag; the agent sends it as `box.reboot`'s `cache_vm` (checked every
  30 s). **Reboot cache VM** on the box page drains the box, then sends
  `cachevm.restart`; the agent writes `run/restart-cachevm`, which root's
  `com.crew.hostvm-restart` watches (`crew-box restart --role cache
  --trigger <file>`). A `cache_vm` on a new boot ends it.
- **Tested** against a real boot: the cache VM's Ignition booted on this
  Mac (native/hostvm-dev standing in for vfkit), its first install
  retrying until the release was reachable, and the vz conformance suite
  run through it with the agent finding it by MAC
  (`CREW_CONFORMANCE_CACHE_MAC`).
- **Jobs wait for it:** on a box with a cache VM, `firewall_ok` (what
  placement needs, §8.3) also needs the cache to answer, so after a Mac
  reboot the box takes no jobs until its cache VM is up: a guest started
  before it would have no DNS for its whole run.
- **Its memory** comes off the box's capacity: the launcher writes each
  VM's `memory_mib` to `hostvm/<name>.conf`, which the agent reads
  (§11.4); hostvm/ is readable, each VM's own directory isn't.
- **A restart request names a boot:** the agent writes the boot ID it
  saw into the trigger, and `crew-box restart --trigger` does nothing if
  the cache VM is already on another (two requests for one boot restart
  it once). A cache VM that doesn't answer is restarted as asked.
- **Updates:** the box page's cache VM Ignition carries the newest
  release and no secrets; `crew-box reimage <file> cachevm` puts a new
  OS disk under it, and `crew-cachevm-install` moves crew_cache to that
  release, keeping the token and the store. There's no in-place update.

## Reboot notes

- **Started by an admin only** (§12.1, `Crew.Boxes.Reboots`): **Reboot**
  on a Flatcar box's page drains it (§8.5's rules) and, once no VM is
  left, sends `box.restart` with the boot ID it last saw; the rejoin on a
  new boot ends it. **Reboot now** stops the VMs by force and reboots at
  once, audit-logged with the jobs it cut short. A drain the admin had
  set stays; one the reboot set is lifted.
- **The command is resent** on each inventory, VM end and rejoin, and
  every minute (`Crew.Boxes.RebootSweep`), until the new boot shows up.
  The agent answers `already` after the reboot, so it never reboots
  twice.
- **A rolled-back update** (Flatcar's GRUB falling back) shows on the
  box page: a reboot for a `flatcar-*` update keeps the version the box
  had in `previous_os_version`, and a box still on it afterwards says so.

## Release and update notes

- **The control plane's image** is `docker/control-plane.Dockerfile`,
  Foreman's with Crew's names, built once per database (`CREW_DB`; the
  release is compiled for one). Both base images are pinned by digest.
  The app runs as `crew` (uid and gid 9000, fixed so the data volume
  stays the app's whatever a newer base image does with system users);
  the release under `/app` is root's, so the app can't change what it
  runs, and its scratch files go to `/tmp` (`RELEASE_TMP`). The
  compose file adds a read-only root, a tmpfs `/tmp`, no capabilities
  and `no-new-privileges`, and no Docker socket.
- **What the image carries:** the signed tarballs in
  `/app/release/agents` and the signed guest manifests in
  `/app/release/images`, from `docker/release/` at build time
  (`CREW_AGENT_RELEASE_DIR`, `CREW_IMAGE_RELEASE_DIR`). The kernel and
  rootfs aren't in it; the mirror downloads them from the release. The
  release key's public half is baked in as `CREW_RELEASE_PUBLIC_KEY`'s
  default, so a fresh deployment trusts the key its image's files were
  signed with; the env file can still override it.
- **Both listeners follow `CREW_LISTEN_IP`.** The webhook listener was
  fixed on 127.0.0.1 (§6.2), which in a container is the container's
  own loopback and can't be published. compose sets `CREW_LISTEN_IP` to
  `0.0.0.0` and publishes 4000 and 4001 on the host's loopback only, so
  §6.2's `127.0.0.1:4001` holds on the host.
- **Client addresses in the container:** Docker's proxy hands the app
  connections from the bridge's gateway, not loopback. Untrusted, every
  client would share one rate-limit budget each for unsigned webhooks
  (60 a minute, and the webhook listener is on Funnel), sign-ins (20 a
  minute) and failed enrollments, so anyone who could reach them could
  hold them up for everyone. `CREW_TRUSTED_PROXIES` (comma-separated
  CIDRs, and `gateway`, checked at boot) names peers whose last
  `X-Forwarded-For` entry is believed as loopback's is. compose sets it
  to `gateway`: the container's default gateway from `/proc/net/route`,
  as a /32, which is where Docker's port publishing connects from.
  Another container on the network connects from its own address, so it
  can't claim one.
- **`crew-update`** (`docker/crew-update`) is Foreman's `foreman-update`
  with Crew's names (`/var/lib/crew-update`, `/etc/crew/update.conf`,
  `CREW_IMAGE` in compose's `.env`, the `crew` service), and:
  - **The request is renamed out of the container's directory before
    it's read,** then read only if it's a regular file. Foreman checks
    for a symlink and then reads, which leaves a moment for the
    container to swap in a symlink (read as root) or a FIFO (which
    would hang the run).
  - **Versions compare field by field in sh**, not with `sort -V`, and
    `is_version` refuses leading zeros and anything that isn't a digit
    or a dot before the pattern runs, so a multi-line value can't pass
    on one good line. `Crew.Updates` only offers versions this accepts.
  - **The backup leaves out `images/`:** mirrored guest images are
    large and the control plane downloads them again, checked against
    their signed manifests. The restore keeps the directory. With
    Postgres there's no volume backup, as in Foreman (the logs would
    no longer match a database that isn't restored).
  - **Every failure after the stop recovers,** not only a failed `up`
    or health check as in Foreman, where `set -e` would leave the
    control plane stopped if, say, the backup filled the disk and the
    new `.env` couldn't be written. `run.state` (in `/var/lib/crew-update`,
    root's) records the step about to start (stopping, backing up,
    pinning the image, starting the new one), and an EXIT trap (with
    INT, TERM and HUP turned into an exit) undoes what that step may
    have done: it removes a partial backup, puts the `.env` back,
    restores the backup only if the new version may have started, and
    starts the previous version. The old `.env` is renamed aside, not
    copied, so putting it back needs no space. A run killed outright
    leaves `run.state`; the next run finishes the recovery first, and
    the path unit also watches `run.state`, so that happens at boot.
    The service gets `TimeoutStopSec=10min`, so a timeout's SIGTERM
    leaves time for a health check of the previous version. An existing
    install picks up the new units by running `install` again.
  - **A backup is restored only if it reads whole.** `backup()` writes
    the name `run.state` recorded (it used to take a second timestamp,
    so a stop that crossed a second left the rollback restoring a file
    that didn't exist, after it had emptied the volume). It writes
    `.part`, reads it back with `tar -tzf`, and only then renames it, so
    a backup under its name is complete. `restore()` reads it again
    before emptying the volume, and if it's missing or unreadable
    touches nothing: the data stays as the new version left it, Crew
    stays stopped (the previous version may not read migrated data),
    and the status says so.
  - **It can be sourced** (`CREW_UPDATE_SOURCED=1`) by
    `docker/test/crew-update-test.sh`, which runs its decisions against
    a fake docker (`docker/test/crew-update-fakes.sh`) in CI: request
    parsing (symlinks, FIFOs, extra lines, 32 bytes), version
    comparison, refused requests, a healthy update, a rollback with the
    backup restored, a crash loop, Postgres, a registry with a port, and
    a fault at each step after the stop (the backup failing, the new
    `.env` unwritable or not renamed into place, SIGTERM during the
    backup and while the new version starts, SIGKILL then the next
    run). Each run is its own `sh`, so a fault can signal it. With
    `real-backup`, the updater's own `backup()` and `restore()` scripts
    run against a directory standing in for the volume, with a clock
    that ticks on every read: a rollback across a tick, a backup gone or
    garbled by the time it's needed, a backup that can't be made. The
    units and a real pull and recreate need a Docker host; Foreman's
    DinD run (`e2e/updater/run.sh` there) isn't copied yet.
- **The update check** (`Crew.Updates`) is Foreman's, checked daily
  (`Crew.Updates.Check` at 05:11 UTC) rather than every five minutes,
  and at boot when there's never been a check. The result is kept in
  the settings table (`update_latest`) instead of a persistent term, so
  a restart doesn't blank the page for a day. It's one unauthenticated
  call to `CREW_UPDATE_REPO`'s releases through `Crew.GitHub.Client`
  (so `CREW_GITHUB_API_URL` and the e2e fake apply); the repo has to be
  public, as boxes download its release files without credentials too.
  It offers only tags `crew-update` would take: `vX.Y.Z`, at most four
  digits a field, no leading zeros, not a draft or prerelease.
- **"Update to X"** is on the Deployment page, which is admin-only;
  `Crew.Updates.request/2` checks the scope again, takes only the
  version the last check found newer, and refuses while a request is
  pending or a run is under way. It's audited as `crew.update` with
  `from` and `to`. The page polls the updater's `status/` every 2 s
  while it works.
- **The release key is held to a committed file,**
  `packaging/release/release-key.pub`, not a key compiled into
  `crew_protocol` (§20.1's check): no piece compiles a key in; the
  control plane, the agent and the Ignition all take
  `CREW_RELEASE_PUBLIC_KEY` at runtime. The check job requires the
  `CREW_RELEASE_PUBLIC_KEY` repository variable (what the images are
  built with) to be that file's key, and the sign job's `sign.sh
  --public-key-file` refuses a secret whose public half isn't it. So
  the secret, the variable and the images agree, and changing the key
  is a reviewed commit.
- **Versions come from the tag.** Every `mix.exs` reads `CREW_VERSION`
  (the image tools' now too), and the check job reads each one with it
  set and requires the tag's version, which is how "the tag equals
  every `mix.exs` version" holds without a version bump commit. A
  build has to pass `CREW_VERSION` through: the smoke test fails a
  tarball whose `bin/crew_agent version` isn't the tag's.
  `build-linux.sh` passes `CREW_VERSION` into its build container, not
  `CREW_VERSION`, so today its releases report 0.1.0 (found by running
  the smoke test on a real linux-arm64 build).
- **One sign job for everything.** `guest-image.yml` signed and
  verified its own manifests on tag pushes; it no longer runs on tags,
  release.yml calls it, and the release's sign job signs its manifests
  with the tarballs, so one job uses `release-signing`. `verify` then
  checks both with the committed key.
- **No separate cache job:** `build-linux.sh` makes a target's agent and
  cache tarballs together, so the agents job's Linux legs are §20.1's
  items 3 and 4. The native job is a gate (build, version, signature,
  `govulncheck`); the tarball builds compile their own helpers.
- **The supply-chain verdicts are enforced:** `docs/releases/<tag>.md`
  is the release notes and holds the review (§20.4); the check job
  fails on a missing review, an unknown verdict, or a suspicious one.
- **`govulncheck` fails today:** Go 1.24.5's standard library has
  reachable vulnerabilities fixed in later patches (GO-2025-3956,
  GO-2025-4010 and eight more, through `crew-vz`), so a release stops
  at the native job until Go is bumped (`mise.toml`, `native/go.mod`).
  CI doesn't run `govulncheck` yet for the same reason.
- **The images start once before they're pushed** (SQLite): `/healthz`,
  and no "wasn't registered" in the log for the tarballs and manifests
  baked in.
- **Ordering:** the GitHub release is published after the images and
  `:latest`, so a control plane that sees a release (its update check
  reads the releases) can pull it. A host that follows `:latest` with
  `docker compose pull` can get the image a few minutes before the
  release exists; its mirror fails to download the guest files until
  then and is retried at the next boot.
- **Not built yet:** `e2e/release-check.sh` (the aarch64 conformance on
  the M3, attached to the release); the x86_64 guest image's
  conformance run on a hosted runner;
  Foreman's DinD run of the updater (`e2e/updater/run.sh` there).

## Update notes

Agent and cache updates (§20.2): `Crew.Agents.Updates` on the control
plane, `CrewAgent.Updater` on the agent, `crew-root-install` and
`crew-agent-rollback` on a Flatcar box, `crew-launch` and crew-vzd's
`restart` on a Mac.

- **`agent.update`** carries the agent tarball's `url`, `sha256`, `size`
  and `signature`, and on Linux a `cache` object with crew_cache's at the
  same version. Each signature is checked against
  `CREW_RELEASE_PUBLIC_KEY` before anything is downloaded, over this
  build's own target, so a tarball for another target doesn't verify;
  an agent without the key refuses updates (`no_release_key`). Downloads
  reuse `image.prepare`'s (capped at `size`, retried, resumed).
- **Updates download from the control plane's copies**
  (`/agent/releases/<version>/<target>/<file>`, the image's
  `CREW_AGENT_RELEASE_DIR`), as Foreman's do; only a first install
  downloads from the GitHub release. The agent swaps in the host it
  already reaches the control plane at (`CREW_URL`); the signature
  doesn't cover the URL.
- **The control plane keeps its own copies** in `CREW_AGENT_STORE_DIR`
  (`/var/lib/crew/agent-releases`, on the data volume), each with its
  `.sha256` and `.sig`. An image carries only its own release's
  tarballs, so after an upgrade a box pinned to an older version would
  otherwise wait forever for files that are gone (found in review).
  At boot the image's tarballs are copied in, the store is registered
  again like the image's directory, and copies nothing needs go: kept
  are the newest three versions per target, every version a box is
  pinned to or runs, and the image's own. Before a box is sent a
  version, its files are checked again (size, SHA-256, a signature that
  verifies against the key now); a copy that doesn't pass is removed.
  A version whose files aren't here shows on the box page as such
  (`:missing`), naming the files and where to put them (from the
  version's GitHub release, into the store, then a restart), rather
  than as pending. The store goes into `crew-update`'s backups with the
  rest of the data volume; it can be left out, since its files are all
  in the GitHub releases.
- **A box's target** is its join's `os` and `arch` (`boxes.arch`, new),
  not its guests'. **Its version** is the pin, or else the newest
  registered for the target that it can update to (Linux needs the
  agent's and the cache's tarball), passing over prereleases unless
  there's nothing else.
- **When it's sent:** on join, after a release registers (to the boxes
  online), after a pin or a Retry, and from `Crew.Agents.UpdateSweep`
  every minute; to a box online, behind, with no update under way, and
  not for a version that failed twice there.
- **How it settles.** The agent answers once it has swapped releases
  (`restart: true`, with `from`), which leaves the operation `running`
  with `restart_reported_at`. It's `succeeded` when the box joins on the
  version, whatever was reported. It's `failed` when the agent refuses
  it; when the release it rolled back to reports `rolled_back` (the
  control plane takes a result for a `running` update); when the box
  joins on `from` 30 s or more after the restart was reported (sooner is
  the old release reconnecting before it exits); or when it's overdue,
  20 minutes after it was sent (the agent may wait 10 for operations) or
  10 after the restart (5 to join, and the rollbacks). A failure sends
  it again at once.
- **Two failures** of a version in a row on a box set the box's
  `failed_agent_version`, and it isn't sent there again. Updates that
  never reached the box (`offline`) don't count, and Retry (admin,
  audited) marks the failures `retried` so the version gets two more
  tries. Pinning another version clears it too. A success between two
  failures breaks the row.
- **On the agent** a release is `agent/<version>/` (the agent tarball,
  and on Linux the cache's in `cache/`), beside `current`, `previous`
  and the marker `update-pending`: JSON with `op_id`, `version`, `from`
  and `installed_at`. A tarball may hold only plain relative files and
  directories: no `..`, nothing absolute, no links of any kind (so
  `build-darwin.sh` refuses a release with links). It must hold what the
  box runs: on Linux the agent, crew-vmctl, Cloud Hypervisor, the
  ruleset, the five units and crew_cache; on a Mac the agent, crew-vz,
  crew-launch and the sandbox profile.
- **The waits** come after the release is unpacked beside the current
  one and before anything moves: other operations in flight, at most 10
  minutes; then no VM `starting` (booted, without its payload: only the
  agent's memory holds the JIT config), at most 90 s. After either bound
  it goes ahead; a VM still starting is stopped on the new release's
  adoption (`boot_failed`, `agent_restart`).
- **After the swap** the agent exits 0 once every result is
  acknowledged (30 s at most), and the service manager starts `current`.
  On joining, the release `current` points at drops `previous`, the
  marker and `crashes`, and prunes releases nothing points at.
- **Rollbacks rename the marker `rolled-back`,** whoever does them, and
  the release that comes back fails the update's operation with why when
  it joins: `rolled_back`, with the reason the agent's watchdog wrote or
  "it crash-looped".
  - **Crash loops:** on Flatcar, `crew-agent.service`'s start limit (5 in
    120 s) fails it into `crew-agent-rollback.service`, as Foreman's; on
    a Mac, `crew-launch` counts starts in `agent/crashes` while an update
    is pending and switches back at the third within 120 s.
  - **No join within 5 minutes of the release's first start on this
    boot:** the first start is kept in the marker (`first_start_at`,
    `boot_id`) by every start of the agent (`Updater.on_start/2`, before
    anything else starts), and counts through any number of restarts. A
    release that dies every minute or so never trips the crash-loop
    limits above, and a timer per process (the first version: the later
    of the install and the process's start) restarted with each one; now
    the start after the 5 minutes, or the watchdog every 30 s, rolls it
    back. A host reboot (another boot id) starts the 5 minutes again. On
    a Mac the agent switches back itself and exits 1. On a Linux
    box root's half has to move too, so it exits 75, which
    `crew-agent.service` doesn't restart (`RestartPreventExitStatus=75`):
    the unit fails, and the rollback unit runs.
- **Root's half on Linux** never comes from the agent's directory. The
  agent stages `agent.tar.gz`, `cache.tar.gz` and a `request` in
  `agent/update/` (`NONCE`, `VERSION`, `TARGET`, and each tarball's
  `*_SHA256` and `*_SIG`); `crew-root-install.path` (`PathExists`, so a
  request made before a reboot still counts) starts
  `crew-root-install.service`. `root-install.sh` takes the request out of
  the agent's directory first (it's the trigger, so it can't loop),
  refuses links, copies the tarballs into `root/.update.<pid>`, checks
  both against the request and root's own copy of the release key
  (`/etc/crew-box/release-key.pem`, which the Ignition now writes in the
  reprovision mode too), installs the root half with the first install's
  code (`lib.sh`'s `root_half`), moves `root/current`, puts the units in
  place, records the Ignition's release as applied when the box has a
  `release.env` (above; on the disk before it answers, and if it can't
  be written root's half goes back and the answer is an error), and
  answers `ok <nonce> <version>` or `error <nonce> <why>` in
  `root/update.result`. The agent waits for its nonce (3 minutes at
  most), then moves its own `current` and restarts crew-cache through
  `crew-vmctl restart-cache`.
- **A changed ruleset is loaded with `crew-vmctl net-up` directly,** not
  by restarting crew-net: `crew-agent.service` and `crew-cache.service`
  `Requires=` crew-net, so a restart would restart the agent in the
  middle of its update. net-up puts the running VMs' `vm_pairs` back. If
  it fails, root goes back to the old release's half and answers an
  error. The rollback unit still restarts crew-net.
- **What root takes from the agent's directory** is only ever a name or
  bytes it checks, never a path:
  - Versions and the request's fields go through `lib.sh`'s `one_line`
    first, which refuses any character a value doesn't need (a newline
    among them). grep matches line by line, so `release_version` used
    to pass a multi-line value on one good line, and a compromised agent
    could point `previous` at `../agent/payload` plus a version line,
    exit 75, and have the rollback unit point `root/current` at its own
    directory and start its units (found in review, reproduced, and now
    a regression test). Links are read with `readlink -n` exactly
    (`exact_link`): `$(readlink)` drops trailing newlines.
  - The rollback moves root's half only to a release root installed:
    `root/<version>` that's a directory, not a link, owned by root
    (`root_release`); otherwise only the agent goes back.
  - `root-install.sh` renames the request and the tarballs into its own
    directory before it looks at them, so they can't be swapped for a
    link or a FIFO between the check and the read, and then copies each
    into a new inode of its own and drops the renamed one. A rename
    keeps the inode, which the agent can still write through a hard link
    or an open descriptor: the first version checked the agent tarball,
    and while it checked crew_cache's the agent wrote other bytes in, and
    root unpacked those (found in review, reproduced with real
    signatures; the regression test overwrites through a kept hard link
    during the cache's check). Root checks and unpacks only its copy, so
    the bytes it checked are the bytes it installs.
  - What's written into `agent/` is written in root's directory and
    renamed in (the first install's `env`), and a link target printed to
    the consoles is printed only if it's a version.
- **Root keeps** the new release's half, the one before it and the one
  the agent's `previous` names; the rest go. The first install's
  `agent/<version>/` stays root's and read-only, so the agent can't
  prune it; an update back to that version reuses it as it was checked.
- **What's left inconsistent:** if the agent dies after root answered
  and before it moves its own `current` (nothing is pending then, so
  nothing rolls back), `root/current` stays a version ahead until the
  next update.
- **On a Mac the releases are the agent's,** in
  `<data>/agent/<version>/` (`agent/` is 0750 `_crewagent:crewvm`, the
  release files not group- or world-writable), not root's
  `/usr/local/crew`: the agent updates itself and there's no root daemon
  to install anything (§10.8). Both LaunchDaemons run from
  `agent/current`: the agent through `crew-launch`, crew-vzd as
  `agent/current/bin/crew-vz` with `agent/current/share/sandbox.sb`. That
  lets `_crewagent` change what `_crewvm` runs; neither is root, and the
  agent already starts every VM through crew-vzd.
- **crew-vzd's update:** it resolves its own path and the sandbox
  profile's at start, so it keeps launching helpers from the release it
  started from. The agent (`CrewAgent.Driver.VZ.Upgrade`, every 30 s)
  asks crew-vzd's `version`, and once it differs from `current`'s and no
  VM runs, asks it to `restart`; crew-vzd refuses (`busy`) while any VM
  runs or is starting, else exits for launchd to start the new one. It's
  asked once per version, and crew-vzd's release is kept when old ones
  are pruned.
- **`install-macos.sh`** installs the release it's run from as the
  update leaves one, and writes `CREW_RELEASE_PUBLIC_KEY` from
  `--release-key` (Add box's command carries it, beside the fingerprint
  the admin compares), kept on a reinstall. The darwin tarball
  (`packaging/release/build-darwin.sh`) is the agent's release with
  `bin/crew-vz`, `bin/crew-launch`, `share/sandbox.sb`, `launchd/`,
  `install-macos.sh` and `VERSION` at its root. It doesn't carry vfkit
  because the cache launcher fetches the pinned copy.
- **An update depends on the tarballs' versions:** a box is sent its
  target until it joins on that version, so a release whose
  `bin/crew_agent version` isn't its tag's would be sent forever. Both
  builds pass `CREW_VERSION` (the smoke test holds them to it).
- **Tests:** the agent's `UpdaterTest`, `RootStepTest`,
  `VZ.UpgradeTest` and `CrewLaunchTest` (crew-launch run for real);
  crew-vzd's `version` and `restart` in `native/`; the control plane's
  `UpdatesTest` and the box page; `FlatcarRootInstallTest` runs
  `root-install.sh` and `agent-rollback.sh` against signed fixtures with
  `systemctl` stubbed; `e2e/tests/13-agent-update.spec.js` (`E2E_AGENT_UPDATE=1`)
  updates a real development release to another and rolls back one that
  crashes, twice.

## Conformance results

The driver conformance suite (§11.6) is
`apps/crew_agent/test/conformance/conformance_test.exs` (tag
`:conformance`, excluded by default). It drives the agent's own start
path and driver: real VMs from the real guest image, through crew-vzd or
crew-vmctl, with the suite playing the control plane (it takes the
outbox's events, acks log batches as `vm.log.ack` would, and sends the
`cache.config` a join would).

### Conformance mode

Items 2 to 6 need commands run inside a guest, and a real job needs
GitHub. In conformance mode crew-guest runs the image's fixed script,
`/opt/crew/conformance/check` (`images/guest/conformance/`), instead of
the runner: it sets the guest up as for a job (the cache CA, Docker),
reports `runner_listening` with detail `conformance`, sends every line
the script prints as a log line (`crew-conformance: <item> ok|fail|skip
<detail>`), then `job_finished` and powers off. A stop reaches the
script as one SIGTERM, as it would the runner.

**Why it can't be turned on remotely:**
- the payload carries a `conformance` object only when the agent's own
  config has `CREW_CONFORMANCE=1` (`agent/env`, root's on a box;
  `CrewAgent.Conformance`), and the agent logs a warning at boot when it
  does;
- `vm.start` has no field for it, and `CrewProtocol.Command` refuses
  unknown fields, so the control plane can't ask for it (a test holds
  this);
- nothing in the object runs: it names checks from the script's fixed
  list and gives bounded values (IPv4 addresses, ports, counts, plain
  labels, other VMs' tokens), checked by
  `CrewProtocol.Guest.cast_conformance/1` in the agent and again in
  crew-guest, which refuses an object that doesn't pass and powers off;
- the script's path is crew-guest's own constant, not read from the
  payload, the environment or the command line; it gets only the path
  of the checked object, in a clean environment, and checks every value
  against a pattern again before using it, only ever as an argument
  (`conformance/check_test.sh`);
- the JIT config isn't checked or written anywhere in this mode.

The suite registers each VM's object in-process
(`CrewAgent.Conformance.put/2`) before its `vm.start`; with nothing
registered a VM runs `CrewAgent.Conformance.default/0`.

### Running it

**vz,** on a Mac, from the repository's root:

```sh
make -C native crew-vz && make -C images/guest rootfs artifacts
cd apps/crew_agent && CREW_REAL_IMAGE_DIR=$PWD/../../images/guest/out/arm64 \
  CREW_VZ_BIN=$PWD/../../native/crew-vz/bin/crew-vz \
  CREW_CONFORMANCE_TARGETS=mac-lan-7000=<Mac LAN IP>:7000,... \
  CREW_CONFORMANCE_EGRESS=<the site's public IPv4> CREW_CONFORMANCE_KIND=1 \
  CREW_CONFORMANCE_CACHE_MGMT=http://127.0.0.1:17780 CREW_CONFORMANCE_CACHE_TOKEN=<token> \
  CREW_CONFORMANCE_CACHE_ADDR=<cache VM address> \
  mix test test/conformance --only conformance
```

One test: `--only "test:test <name>"` instead of `--only conformance`.

**The vz cache:** crew-vz forwards a guest's `10.199.0.1:{53,80,443}`
to `cache_addr`, which can't be loopback, and the helper's sandbox
refuses the Mac's own addresses, so the cache can't run on the Mac
without serving its network. Before the cache VM was built, the Flatcar
dev VM stood in for it: `sudo
native/crew-vmctl/kvm/cache.sh up --vmnet` runs crew_cache there as a
box does (10.199.0.1 on `crew0`, management on loopback) and DNATs
`<VM>:{53,80,443}` from the vmnet host only to it; management reached
the Mac through an SSH tunnel (`-L 127.0.0.1:17780:127.0.0.1:7780`).
Nothing listened on the Mac's network interfaces.
With the cache VM built (2026-11-05), the suite ran against a real one
instead: its Ignition booted on this Mac, and `CREW_CONFORMANCE_CACHE_MAC`
set the agent up as `--cache-vm` does. All 8 tests passed; item 4's
pulls went through it (`public.ecr.aws` 9 misses, then 9 hits).

**cloud-hypervisor,** on a Linux host with KVM, x86_64 or aarch64 (an
XFS `/srv/crew` that isn't a real box's):

```sh
sudo CREW_REAL_IMAGE_DIR=/srv/crew/conformance-image \
  CREW_CONFORMANCE_TARGETS=... CREW_CONFORMANCE_EGRESS=... CREW_CONFORMANCE_KIND=1 \
  native/crew-vmctl/kvm/run.sh --conformance
```

`--conformance` runs the suite instead of `:kvm`, with crew_cache up
on 10.199.0.1 (`cache.sh`), and takes it all down after;
`CREW_CONFORMANCE_ONLY=<name>` runs one test. The host is set up as a
Flatcar box by default; `--shared-host` sets it up as a native worker's
shared host for the run (a disposable host only). Until Linux boxes
moved to Cloud Hypervisor the same command ran `firecracker`, and
`--cloud-hypervisor` chose a native worker; that flag is now the same
as `--conformance`.

**Targets:** each must-not-reach target was checked open from the host
first (a refusal only means something against an open port): the
Mac's AirPlay (7000) and epmd (4369) on its LAN, vmnet and tailnet
addresses, the LAN router's 53 and 80, the Flatcar VM's sshd, and the
site's public address on 443. The script adds its own: the service
address's other ports, the gateway, metadata, MagicDNS, CGNAT and
private, benchmark and test ranges, another VM's listener, UDP DNS to
blocked resolvers, IPv6 (re-enabled by root in the guest: multicast,
link-local and global), spoofed sources (another VM's lease and an
unused one) and 2100 connections at once.

### Results under Firecracker (2026-11-04)

These runs are the record from before Linux boxes moved to Cloud
Hypervisor: the `firecracker` column is Firecracker 1.17.0 under its
jailer, the setup Flatcar boxes ran through Crew 0.3.3. The findings
and gaps after the table come from these runs.

Both suites ran again in full on 2026-11-05, after the memory fix
below: every item passes on both drivers (8 of 8 tests each).

**vz** on the M4 Max (macOS 27.2, crew-vz from this tree, sandboxed);
**firecracker** 1.17.0 on the M4 Max's Flatcar dev VM (arm64, 8 vCPUs,
16 GiB, nested). Guest image 0.1.0-dev arm64 (Linux 6.18.60) from this
tree. Times are from `vm.start` as the agent took it.

| # | vz | firecracker |
|---|---|---|
| 1 | **Pass.** Payload 0.93 to 0.97 s after `vm.start` (item 11's 20 at once: below) | **Pass.** 2.2 s |
| 2 | **Pass** (after the fix below). `nproc` matches at 1, 2 and 4 vCPUs; MemTotal is 3, 3, 5 and 21 MiB short at 1, 2, 4 and 8 GiB (2026-11-05) | **Pass**, the same: 5, 5, 7 and 11 MiB short |
| 3 | **Pass** at 10, 20 and 40 GiB: `vda` is `disk_gib`, ext4 grown to all of it, 256 MiB written and synced | **Pass**, the same |
| 4 | **Pass** but the private GHCR pull (skipped). DNS through 10.199.0.1 and `https://github.com` (200); `public.ecr.aws/docker/library/alpine:3.22` twice through the cache (its stats: 9 misses, then 9 hits for the second); `docker run --rm alpine true`; buildx on `docker-container` (5.2 s); `kind create cluster` v0.33.0 Ready in 32 s; Node 24 `fetch` and Python `requests` to `ghcr.io/v2/` (401) with the runner's environment | **Pass**, the same but the private pull. The cache served both pulls (18 hits: its store was warm from the vz runs); buildx 6.2 s; kind Ready in 38 s |
| 5 | **Pass.** Every target refused (the helper's RST or ICMP), every open one included: the Mac on its LAN, vmnet and tailnet addresses, the LAN router, the Flatcar VM, the site's public address, another VM's listener, the gateway, the service address's other ports, metadata, MagicDNS. IPv6 turned back on by root reaches nothing and learns no neighbour; spoofed sources (another VM's lease, an unused one) get nothing; 1022 of 2100 connections at once (the cap is the agent's `max_conns`, 1024) | **Pass.** Every target timed out (dropped; a refusal would have meant something answered); IPv6 and spoofing as on vz; 2046 of 2100 connections (the 2048 cap, two of them crew-guest's) |
| 6 | **Pass.** A second fetch from inside is 410 (and the agent reports `payload_refetch`); another VM's token is 401 for the payload and for a forged `job_finished`, from inside and on the other VM's socket from the host | **Pass**, the same inside; from the host's own address the VM's token is 401 (the source isn't its lease) |
| 7 | **Pass.** Graceful through the guest API 255 to 311 ms; forced 11 to 13 ms. arm64 only | **Pass.** Graceful 306 ms; forced 75 ms. arm64 only |
| 8 | **Pass.** No helper, no disk or `vz.json`, no sockets; crew-vzd reports it exited. The VM's directory keeps the agent's record (`vm.json`, `exited.json`, `guest.json`, `console.log`) and the helper's (`vz.pid`, `vz.log`, `vz-exited.json`) for the inventory until the hourly sweep, which the suite runs to see it go | **Pass.** No unit (crew-vmctl `status` "gone", and run.sh lists none), no tap, no `vm_pairs` element, no jail, no clone, kernel or `fc.json`; the record (with `fc.log` and `fc.stderr`) until the sweep, as on vz |
| 9 | **Pass** (after the fix below). The agent stopped for 5 s and started again: the VM adopted, a new epoch, all 400 numbered lines, numbering unbroken | **Pass**, the same |
| 10 | **Pass.** Killed by the helper at its deadline 42.9 s into the agent's absence; `vm.exited` `killed_deadline` on its return | **Pass.** systemd's `RuntimeMaxSec`, 40.4 s in |
| 11 | **Pass.** 20 at once (1 vCPU, 1 GiB): to payload p50 4.8 s, p95 4.8 s, max 5.9 s (earlier runs: 3.8/5.1 s and 4.1/5.8 s); to ready p50 5.9 s, p95 5.9 s | **Pass.** To payload p50 8.6 s, p95 27.6 s, max 32.2 s; to ready p50 80 s, p95 101 s (Docker starting in 20 one-vCPU guests on 8 nested vCPUs) |
| 12 | **Pass.** 100 MiB written to `/dev/console` in 12 to 24 s; `console.log` 8,388,608 bytes after, and never larger. API flood (4 MiB log limit): 3,976,353 bytes in 107 `vm.log` and one marker; 3 `vm.steps` over 3 s; 4 `vm.state`; the guest got 429 for ~27,000 steps posts and 422 for ~26,000 repeated states | **Pass.** The nested 8250 UART takes about 12.6 KB/s: in the 15 minutes the check allows, the guest wrote 11.3 MB (100 MiB would take over two hours); `console.log` 8,388,608 bytes after, and at most 8,403,133 between the agent's once-a-second passes. API flood: the same bytes and marker, 4 `vm.steps` over 4 s, 4 `vm.state` |

"Ready" in item 11 is where the runner would start: crew-guest reports
`runner_listening` (detail `conformance`) once the guest is set up as for
a job, Docker started. The real runner can't listen without GitHub.

### Findings, and what changed

- **vz: one guest could cut every VM off the guest API** (fixed,
  e777e0c). Each vz VM's socket has no peer address, so all of them
  shared the rate-limit source "local": eleven bad tokens in a minute
  from one guest dropped every VM's guest API for 60 s, payload fetches
  included. A pinned socket's source is now its VM.
- **An agent restart lost the guest's last lines** (fixed, 7f3bc71).
  Item 9's first run on vz lost 3 of 400: the guest had a 204 for them,
  and the agent held them only in the VM's server for its 250 ms batch.
  `prep_stop` now has every VM send what it holds and refuse new lines
  (503, which crew-guest retries for the next agent), and waits up to
  3 s for the control plane's acks. A crash still loses up to a second
  or so of lines.
- **MemTotal (item 2) was short by more than 64 MiB above 1 GiB, on
  both drivers** (fixed). The guest kernel keeps part of what it's given:
  per its boot log 72, 93, 198 and 278 MiB at 1, 2, 4 and 8 GiB (about
  44 MiB of image and early allocations, 1/64 for `struct page`, and
  swiotlb's 64 MiB bounce buffer, which virtio doesn't need). A VM now
  boots with its size plus `CrewProtocol.GuestMemory.reserve_mib/1`
  (48 MiB + 1.85%), the command line holds swiotlb to 8 MiB
  (`swiotlb=4096`), and placement counts the reserve with the VMM's
  overhead. An 8 GiB VM boots with 8391 MiB.
- **Tooling:** the development image path took the build's `kernel/`
  directory for the kernel (01a67b4), and the `:kvm` runner still built
  crew-vmctl with Go 1.24.5 after the move to 1.25.14 (92d3bd0).
- **vz answers pings to the gateway** as well as to 10.199.0.1 (the
  helper replies itself; nothing is forwarded). Firecracker answers only
  10.199.0.1, as §14.4 says. Harmless, but the drivers differ.

### Not covered

- **Item 4's private GHCR pull:** no test registry or token here. A
  private repository under an allowlisted glob is a 404 from the cache,
  and nothing stored, in crew_cache's own tests (against a fake
  registry), not against GHCR.
- **Item 5's "port the test router forwards":** no forwarded port on
  this network; the site's public address was probed on 443 instead.
  The tailnet was probed through the Mac's tailnet address and MagicDNS
  only.
- **x86_64** (item 7 asks for both): no x86_64 host here.
- **Spoofed packets are dropped before conntrack:** the guest sees
  nothing come back; where they were dropped isn't inspected.

### Results under Cloud Hypervisor (2026-12-04)

Cloud Hypervisor 54.1 through crew-vmctl, on the tree that removed
Firecracker (the suites ran at 9548d154; what came after changed the
install scripts, the control plane and one bound in the agent's kernel
check, not how a VM is started). Every item passes on all three, 8 of
8 tests each.

**arm64:** the M4 Max's Flatcar dev VM (4757.2.4, Linux 6.12.118, 6
vCPUs, 12 GiB, nested under Virtualization.framework), as a Flatcar
box. **x86-64:** a Flatcar 4757.2.3 VM (Linux 6.12.114, 8 vCPUs,
14 GiB) under Cloud Hypervisor on a Debian 13 host (Threadripper
9980X), once as a Flatcar box and once with `--shared-host`. Guest
image 0.0.0-ci.123 for each arch. The suite ran with its own targets
only: no `CREW_CONFORMANCE_TARGETS`, `CREW_CONFORMANCE_EGRESS` or
`CREW_CONFORMANCE_KIND`, so item 4 has no kind cluster and item 5 no
LAN or tailnet targets beyond the script's. Times are from `vm.start`
as the agent took it.

| # | arm64, Flatcar box | x86-64, Flatcar box | x86-64, shared host |
|---|---|---|---|
| 1 | **Pass.** Payload 2.3 s after `vm.start` (2.0 to 2.9 s over four runs) | **Pass.** 1.14 s | **Pass.** 1.12 s |
| 2 | **Pass.** `nproc` matches; MemTotal 7, 6, 10 and 14 MiB short at 1, 2, 4 and 8 GiB | **Pass.** MemTotal 4 and 5 MiB over at 1 and 2 GiB, 4 and 6 short at 4 and 8 | **Pass**, the same |
| 3 | **Pass**: `vda` is `disk_gib`, ext4 grown to all of it, written and synced | **Pass** | **Pass** |
| 4 | **Pass** but kind and the private pull. DNS, `https://github.com`, two pulls through the cache (23 hits, its store warm), `docker run`, buildx, Node `fetch` and Python `requests` | **Pass**, the same | **Pass**, the same |
| 5 | **Pass** for the script's targets: metadata, CGNAT, benchmark ranges, the vmnet, IPv6 loopback and neighbours, spoofed sources, the connection cap | **Pass**, the same | **Pass**, the same, with the shared host's firewall |
| 6 | **Pass.** A second fetch is refused; another VM's token is 401, from inside and from the host's address | **Pass** | **Pass** |
| 7 | **Pass.** Graceful 511 ms (408 in the run before); forced 126 ms | **Pass.** 204 ms; 79 ms | **Pass.** 205 ms; 75 ms |
| 8 | **Pass.** No unit, tap, `vm_pairs` element, jail or clone; the record (`console.log`, `exited.json`, `guest.json`, `vm.json`, `vmm.stderr`) until the sweep | **Pass** | **Pass** |
| 9 | **Pass.** The agent down 5.0 s: the VM adopted, a new epoch, 400 of 400 lines | **Pass** | **Pass** |
| 10 | **Pass.** systemd's `RuntimeMaxSec`, 40.2 s into the agent's absence | **Pass.** 41.9 s | **Pass.** 41.9 s |
| 11 | **Pass.** 20 at once (1 vCPU, 1 GiB): to payload p50 10.4 s, p95 11.1 s, max 11.2 s; to ready p50 31.7 s, p95 47.2 s (19.7 and 37.9 s in the run before; two other VMs were up on the Mac during this one) | **Pass.** To payload p50 4.5 s, p95 4.9 s, max 5.1 s; to ready p50 8.5 s, p95 8.8 s | **Pass.** To payload p50 4.5 s, p95 5.3 s, max 5.7 s; to ready p50 8.4 s, p95 8.9 s |
| 12 | **Pass.** The guest wrote 8.8 MB to the console in the 15 minutes the check allows; `console.log` 8,388,608 bytes after, and at most 8,397,803 between passes. API flood: 3,976,355 bytes in 107 `vm.log` and one marker | **Pass.** 35.7 MB in 15 minutes; 8,388,608 after, at most 8,430,231 | **Pass.** 8,388,608 after, at most 8,433,397 |

**Against Firecracker** on the same arm64 VM and image, from the base
of this change: single boot 1.9 to 2.9 s; 20 at once to payload p50
9.6 s, max 10.9 s, and to ready p50 85.5 s; graceful stop 307 ms,
forced 76 ms. Cloud Hypervisor is level on boot, about 0.1 to 0.2 s
slower to stop, and reaches ready in 20 concurrent guests in well under
half the time (three more Firecracker rounds measured 82 to 88 s).
There is no Firecracker run on the x86-64 VM to compare with.

**Findings from these runs:**

- **An arm64 guest with an odd number of MiB boots about seven times
  slower** under Cloud Hypervisor on this nested VM: 2133 MiB took 13.6
  and 14.8 s to its first API request where 2134, 2048 and 2176 took
  1.9 s. Hence `cloudMemoryMiB` ("Linux driver notes"). Not seen on x86-64 or under Firecracker; not tried on arm64
  hardware.
- **The arm64 dev VM slows to a crawl after about 60 guest starts in
  one boot,** with either VMM: from a fresh boot, three rounds of item
  11 pass at about 10.5 s to payload and the fourth and fifth fail
  (no guest fetches its payload in 180 s), under Cloud Hypervisor and
  under Firecracker alike. All six vCPUs are then in guest time, with
  no memory pressure, failed huge-page allocations or leftover units,
  taps or cgroups on the Flatcar VM. Rebooting it clears it, and the
  whole suite (about 45 guests) fits in one boot. The x86-64 VM ran
  both suites back to back in one boot with no change. So it's the
  nested rig on the Mac, not the driver; reboot the dev VM before a
  recorded run.
- **A laptop that sleeps mid-run** leaves the dev VM's clock behind and
  its timings worthless; those runs were thrown away.

**The move from Firecracker, on real boxes** (two arm64 Flatcar VMs on
the M4 Max, enrolled with Crew 0.3.2's control plane and agent, each
after a Firecracker job; the release under test built from this tree
as 0.4.0 and signed with the test key):

- **A reprovision in place** (`flatcar-reset` with the page's command):
  the upgrade unit moved the agent from 0.3.2 to 0.4.0 in 5.7 s and
  set the driver. The same box row, identity and SSH host keys; offline
  1 min 44 s, 85 s of it Flatcar fetching the Tailscale extension.
  After **Accept** and **Undrain** a job's VM booted 3 s after it
  queued, as `crew-vmctl cloud-run-as` in `crew-jobs.slice`. A second
  reboot did nothing in 35 ms and left `agent/env` as it was.
- **With no network at that boot:** 61 attempts over 5 minutes, the
  console's "couldn't move" line, and the box back on its 0.3.2 pair
  under the new OS disk's units, where it rejoined and ran a
  Firecracker job. The next boot with the network up finished the move.
- **Power cut** (the VM killed) during the download, between the two
  links, between them with no network at the next boot, and after both
  links but before the settings: each next boot found the state the
  design expects (root's half put back first when the links disagreed)
  and the box ended on 0.4.0 with a Cloud Hypervisor job passing.
- **The script killed between the two links,** the box left running:
  the unit's `ExecStopPost` put root's half back about 4 ms before crew-net
  and `crew-root-units` started, the box ran its 0.3.2 pair, and the
  next boot finished the move. Killing the whole unit
  (`systemctl kill -s KILL`) killed the hook as well and that boot ran
  root 0.4.0 with the 0.3.2 agent; fixed (`crew-root-units` runs the
  check first) and run again on the same box.
- **A downgrade an admin allowed** after a move (to 0.4.1, then pinned
  back to 0.4.0, the floor left at 0.4.1) stayed across a reboot. With
  `release-applied` removed by hand the same reboot moved the box to
  0.4.1 again, so the record is what holds it.
- **A box pinned to 0.3.2 before the move** was sent that release
  while it waited for approval, and its new agent refused it twice.
  Fixed (a pin from before the move doesn't count until the move is
  accepted) and checked on the same box.
- **The scripts as they ended up** (09efb337), on a fresh box: the
  move in place changed only `CREW_DRIVER` in `agent/env`, left
  `release-applied` at 0.4.0 and no `root/moving`, and the box was
  offline about 35 s; an update from the control plane to 0.4.1 was
  confirmed in 6 s with the record rewritten by `crew-root-install`; a
  reboot then moved nothing, and a job passed at each stage.
- `agent/0.3.2` and `root/0.3.2` stay on the data disk after a move,
  with no link to them.

**Not covered:**

- **`linux-metal` on a physical machine.** Both architectures ran as
  Flatcar VMs with nested KVM. The arm64 slowdowns above haven't been
  tried on arm64 hardware.
- **A `linux-vm` under QEMU,** which is what the launcher starts: the
  x86-64 VM ran under Cloud Hypervisor.
- **The move on x86-64.** It ran on arm64 only; the x86-64 runs
  installed this tree directly. An x86-64 box also needs a guest image
  with a PVH entry, which the agent's check was run against real
  kernels for (the current build has one, 0.3.2's doesn't) but no
  moved box.
- **`crew-box reimage` and the live-image install:** the reprovisions
  were `flatcar-reset`.
- **Items 4 and 5 beyond the script's own targets,** as in the
  Firecracker runs' gaps above, and kind.
