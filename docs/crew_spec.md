# Crew: self-hosted, VM-isolated GitHub Actions runners

Status: revision 3, ready for implementation, 2026-11-01. Revision 1 went
through two independent adversarial reviews: correctness and completeness,
then security and platform realism. Every finding from both is resolved
in revision 2. Revision 3 takes the host-VM launchers from Foreman's
Flatcar boxes (ntodd/foreman#132), which settled spike S2.
[Appendix A](#appendix-a-review-log) lists what changed.

Audience: the engineer or agent building Crew end to end. Everything here is
meant to be buildable as written. Where a fact still has to be confirmed on
real hardware, it's listed under [Spikes](#24-spikes) with a fallback, and the
build order runs those spikes first.

"Crew" is a working name: a crew works under a foreman, and Crew copies
[Foreman](https://github.com/ntodd/foreman) wherever it can. Renaming is a
find-and-replace on `crew` / `Crew` / `CREW_`.

**Conventions:**
- **Must** and **must not** are requirements. **Should** is the default
  unless there's a stated reason not to.
- "Copy Foreman's X" means take that module, doc or pattern from
  `ntodd/foreman` and adapt it. It doesn't mean depend on Foreman's code.
  Where Crew must *differ* from Foreman, the difference is called out.
- Durations are in seconds unless a unit is given. "MiB" and "GiB" are
  binary units.

---

## Contents

1. [Summary](#1-summary)
2. [Goals and non-goals](#2-goals-and-non-goals)
3. [Glossary](#3-glossary)
4. [Architecture and code layout](#4-architecture-and-code-layout)
5. [Hosts and deployment](#5-hosts-and-deployment)
6. [GitHub integration](#6-github-integration)
7. [Labels and sizes](#7-labels-and-sizes)
8. [Scheduling](#8-scheduling)
9. [Control plane](#9-control-plane)
10. [Agent and protocol](#10-agent-and-protocol)
11. [Drivers](#11-drivers)
12. [Host VMs and Flatcar](#12-host-vms-and-flatcar)
13. [Guest image and guest contract](#13-guest-image-and-guest-contract)
14. [Networking and isolation](#14-networking-and-isolation)
15. [Registry cache](#15-registry-cache)
16. [Live logs and job telemetry](#16-live-logs-and-job-telemetry)
17. [UI](#17-ui)
18. [Sign-in and authorization](#18-sign-in-and-authorization)
19. [Security model](#19-security-model)
20. [Releases, signing and updates](#20-releases-signing-and-updates)
21. [Configuration reference](#21-configuration-reference)
22. [Data model](#22-data-model)
23. [Testing](#23-testing)
24. [Spikes](#24-spikes)
25. [Build order](#25-build-order)
26. [Decisions](#26-decisions)
27. [Later](#27-later)
- [Appendix A: review log](#appendix-a-review-log)

---

## 1. Summary

Crew runs GitHub Actions jobs on hardware you own, each job in its own
throwaway virtual machine. Nothing is assigned to a repo ahead of time:

1. GitHub queues a job that asks for a Crew label.
2. The control plane picks a box with room, and asks GitHub for a
   single-use (JIT) runner registration.
3. It tells that box's agent to boot a VM with the registration.
4. The runner takes a job, runs it and exits. The VM is destroyed.

Thirty queued jobs on boxes that hold 7, 3 and 6 run 16 at once, and the
other 14 start as slots free up.

**The pieces:**
- **Control plane:** a Phoenix app, copied from Foreman's:
  - GitHub sign-in, LiveView UI, SQLite or Postgres;
  - agents connect over WSS, with each connect ed25519-signed.
  - New for Crew: it takes GitHub webhooks, keeps the job queue, places
    jobs, and shows runs, live logs and metrics.
- **Agent:** an Elixir release on each box, copied from Foreman's agent. It
  dials out, boots and destroys VMs through a pluggable **driver**, and
  updates itself from signed releases.
- **Drivers:**
  - `cloud-hypervisor`: Cloud Hypervisor on Linux KVM, on every Linux box:
    Flatcar on bare metal or in a host VM, and Debian or Ubuntu native
    workers.
  - `vz`: Apple's Virtualization.framework, used directly on the Macs.
- **Isolation:** every job gets its own VM and kernel, with a firewall that
  allows only the internet and a few Crew service ports. On Flatcar boxes,
  the agent, cache and VMs also live inside a Flatcar host VM or on a
  dedicated bare-metal Flatcar install. A native worker shares a Debian or
  Ubuntu host with other work.
- **Registry cache:** each box runs a pull-through cache, shared by its job
  VMs, for Docker Hub, GHCR, ECR Public and the other common public
  registries.

## 2. Goals and non-goals

### Goals

1. **Elastic, shared capacity.** Any job from any connected repo can run on
   any box that fits it. No runners are pre-provisioned.
2. **One VM per job.** A job never shares a kernel, filesystem, network
   stack or Docker daemon with another job. Nothing it writes outlives it,
   except what the registry cache fetched from upstream on its behalf
   (§15).
3. **Sizes.** Workflows pick a named size (`crew-m`, `crew-l`…) that sets
   vCPUs, memory and disk, enforced by the VM.
4. **Fast starts.** On a box with the image ready and room free, the time
   from Crew seeing a queued job to the runner listening has a target of
   p50 ≤ 5 s and p95 ≤ 10 s. It's measured and shown (§16.4).
5. **A shared registry cache** on each box, plus an optional parent cache
   on the LAN.
6. **A UI better than GitHub's for this fleet:** the queue and why each job
   waits, live runs, live logs, per-job resource charts, and box metrics.
7. **Foreman's operational model:** GitHub sign-in with the same
   allowlists, agents that dial out, signed releases, self-updating agents,
   an audit log.
8. **Pluggable drivers,** proven by shipping two (`cloud-hypervisor` and
   `vz`) that pass one conformance suite (§11.6). Linux boxes ran
   Firecracker first (§11.3). The runs are recorded in
   `docs/architecture.md`, "Conformance results": vz's and
   Firecracker's under "Results under Firecracker", Cloud Hypervisor's
   under "Results under Cloud Hypervisor".
9. **Mixed architectures:** x86_64 Linux and arm64 Macs in one fleet. Jobs
   are placed by the arch they ask for, or wherever there's room when they
   don't care.

### Non-goals (v1)

- **No macOS or Windows guests.** Linux guests only.
- **No GPUs.**
- **No GitHub Enterprise Server.** github.com only.
- **No org-level runners or runner groups.** v1 registers every runner on
  its repo, which works for personal accounts and orgs alike (Later).
- **No compatibility with GitHub's `ubuntu-latest` image.** Crew ships its
  own image, and workflows use `setup-*` actions for toolchains.
- **No local `actions/cache` server and no sticky disks** (Later).
- **No multi-tenancy.** One deployment serves one person or one team.
- **No jobs without a VM.** The only non-VM driver is a dev-only fake that's
  compiled out of production builds.

## 3. Glossary

| Term | Meaning |
|---|---|
| **Control plane** | The Phoenix app. It owns all durable state. |
| **Box** | A machine that runs jobs, with one agent and one driver. |
| **Agent** | The Elixir release on a box. Its only durable state is under `${CREW_DATA_DIR}/agent/` (§10.1). |
| **Driver** | The agent module that starts and stops VMs on one kind of host. |
| **Host VM** | The Flatcar VM a `linux-vm` box lives in, on a Linux host that does other work. |
| **Service VM** | A Flatcar VM on the M1 that runs the control plane and the parent cache. Not a box. |
| **Cache VM** | A Flatcar VM on the M1 that runs the box cache for the `vz` box's job VMs. Not a box. |
| **Job VM** | The single-use VM a job runs in. |
| **Job** | A GitHub `workflow_job`: one job, or one matrix leg, of one run attempt. |
| **Label key** | A job's `runs-on` labels, lowercased, deduplicated and sorted. |
| **Class** | `(repo, label key)`. A runner registered for a class can take any queued job of that class (§8.1). |
| **Size** | A named vCPU / memory / disk allocation. |
| **Image** | A guest image: kernel plus root filesystem, per arch, signed. |
| **crew-guest** | The guest init service, started by systemd in the job VM. It fetches the payload, runs the runner and reports back. |
| **Guest API** | The HTTP API the agent serves to job VMs (§13.4). |
| **Payload** | What a job VM gets once, at boot: the JIT config, the cache CA, the policy. |
| **Deployment id** | A random 4-character id for each deployment (`[a-z0-9]{4}`), generated at setup, that prefixes every runner name. |

## 4. Architecture and code layout

```
                     GitHub (webhooks, REST API)
                        │ webhooks: Tailscale Funnel :8443 → one-route endpoint
                        ▼
 Browser ─LiveView─► Control plane (Phoenix · SQLite/Postgres · Oban) ── tailnet only
                        ▲ wss:// over the tailnet; agent dials out; signed connect
     ┌──────────────────┴─────────────────────────┐
 Linux box                                   Apple silicon Mac
 Flatcar on metal or in QEMU/KVM,            macOS
 or Debian/Ubuntu (native worker)
 ├ crew agent                                ├ crew agent (darwin, _crewagent)
 ├ crew-vmctl (root)                         ├ crew-vzd (LaunchDaemon, _crewvm)
 ├ crew cache                                │   └ crew-vz ×N → arm64 Linux job VMs
 └ Cloud Hypervisor ×N (lease uid, Landlock) ├ cache VM (Flatcar): crew cache
                                             └ optional service VM: control plane + parent cache
```

A monorepo of separate Mix projects, like Foreman's, and not an umbrella:
the pieces ship on different schedules.

```
apps/
  crew/            # Phoenix control plane
  crew_agent/      # agent release: linux-amd64, linux-arm64, darwin-arm64
  crew_protocol/   # shared structs + validation: commands, events, guest API, labels
  crew_cache/      # registry cache + guest DNS: linux-amd64, linux-arm64
  crew_guest/      # guest init release, baked into the guest image
native/
  crew-vmctl/      # Go: Linux root helper with fixed verbs (§10.8)
  crew-vz/         # Go: VZ helper (one per VM) and crew-vzd supervisor (darwin-arm64)
  vendor/          # every Go module vendored and committed (§20.1)
images/
  guest/           # guest image: package lock, kernel configs, build scripts
  flatcar/         # Butane templates: box, cache VM, service VM
docs/              # architecture.md, security.md, releasing.md, setup/*.md
e2e/
```

- **Elixir everywhere except `native/`.** The `native/` code exists because:
  - Apple's frameworks need native code, and a crash in a NIF would take
    down the BEAM, so that code runs as separate processes;
  - `crew-vmctl` keeps root out of the BEAM that faces guests.
- **Go modules are vendored and reviewed** like every other upstream
  (§20.1).

## 5. Hosts and deployment

### 5.1 Box types (v1)

| `boxes.type` | Stack | Driver | Guest arch |
|---|---|---|---|
| `linux-native` | Debian 13 or Ubuntu 24.04 → the `crew-worker` package → agent, within a CPU and memory budget the operator sets | `cloud-hypervisor` | x86_64 |
| `linux-metal` | Bare-metal Flatcar → agent | `cloud-hypervisor` | the host's (x86_64 or arm64) |
| `linux-vm` | Linux with KVM and `nested=1` → Flatcar host VM → agent | `cloud-hypervisor` | x86_64 |
| `mac-vz` | macOS on Apple Silicon → agent (native) → `crew-vzd` → `crew-vz` per job | `vz` | arm64 |

- **Every Linux type runs Cloud Hypervisor** (§11.3). They differ in how
  Crew gets onto the machine and in what Crew owns: a Flatcar box is
  Crew's alone, and Crew may reboot it (§12.1); a native worker's host is
  shared, marked by `/etc/crew-box/native-worker`, and its reboots are
  its operator's.
- **Flatcar boxes added before Cloud Hypervisor** run Firecracker on the
  agent they have until an admin reprovisions them (§12.2). They get no
  agent updates until then. [Operator steps](setup/upgrading.md#move-a-flatcar-box-from-firecracker-to-cloud-hypervisor)
- **Two hypervisors deep at most** (a host VM on the physical host). A
  Crew box inside a VM that's itself a guest isn't supported.
- **Nesting is reported, not guessed:**
  - The agent reports `virtualized: bool` and `hypervisor_vendor` (CPUID
    leaf 0x40000000 on x86, DMI `sys_vendor` on arm64).
  - The box page shows them.
  - The setup docs explain that a `linux-vm` box must run on the physical
    host.
- Existing nested Mac workers drain during migration. [Operator steps](setup/upgrading.md#migrate-a-mac-vm-worker-to-mac-vz)
- **A `linux-metal` box needs one disk.** By default `/srv/crew` is
  partition 10 of the OS disk (§12.2, §12.4), since most machines worth
  dedicating have one NVMe drive. A separate data disk is the option.

### 5.2 The reference deployment

| Machine | Runs |
|---|---|
| M1 Ultra | The service VM (control plane, parent cache), the cache VM, and a `mac-vz` box |
| M3 Max | A `mac-vz` box |
| Linux machines | `linux-metal` boxes where they're dedicated, `linux-vm` otherwise |

The control plane is a GHCR image run with compose, like Foreman's. It can
run anywhere Foreman's can; the M1 service VM is a recommendation, not a
requirement.

### 5.3 Reachability

- **The control plane is reachable only over the tailnet.**
  - People reach it through `tailscale serve` on 443, as with Foreman.
  - Agents reach it with `CREW_URL=wss://<host>.<tailnet>.ts.net/agent/websocket`.
  - Plain `ws://` is refused unless `CREW_DEV=1`.
- **Every box joins the tailnet.**
  - **Flatcar boxes:** the Tailscale sysext, enrolled by an auth key in
    its Ignition. Copy Foreman's: the control plane mints the key with
    its Tailscale OAuth client (`CREW_TAILSCALE_CLIENT_ID`,
    `CREW_TAILSCALE_CLIENT_SECRET`), or the admin pastes one on **Add
    box** when there's no OAuth client. The key is single-use,
    pre-authorised, tagged `tag:crew-box`, expires with the join token,
    and is deleted from the box after its first `tailscale up`.
  - **macOS boxes:** the Tailscale app.
  - The tailnet ACL grants `tag:crew-box` access to the control plane's
    node on 443 and to the parent cache on 5443, and nothing else. The docs
    give the ACL snippet.
- **GitHub reaches one endpoint only:** the webhook receiver, through
  Tailscale Funnel on port 8443 (§6.2).
- **Nothing reaches an agent.** Agents always dial out.

## 6. GitHub integration

### 6.1 The App

One GitHub App per deployment, created from a manifest on `/setup`. The
flow is Foreman's (`Foreman.Setup`, the setup controller and
`docs/setup/github-app.md`), but **Crew's manifest is different**:

```json
{
  "name": "Crew (<deployment id>)",
  "url": "https://<tailnet host>",
  "hook_attributes": { "url": "https://<tailnet host>:8443/hooks/github", "active": true },
  "redirect_url": "https://<tailnet host>/setup/github/callback",
  "callback_urls": ["https://<tailnet host>/auth/github/callback"],
  "setup_url": "https://<tailnet host>/setup/github/installed",
  "public": false,
  "request_oauth_on_install": false,
  "default_events": ["workflow_job", "workflow_run"],
  "default_permissions": {
    "administration": "write",
    "actions": "write",
    "metadata": "read",
    "pull_requests": "read",
    "members": "read"
  }
}
```

| Permission | Why |
|---|---|
| Administration: write | Creating repo-level JIT runners, and listing and deleting runners. There's no narrower repository permission for these (§19.4 #1). |
| Actions: write | Reading runs, jobs and logs; cancel and re-run; cancelling refused fork runs. Actions: read is also what lets the App receive `workflow_job`. |
| Metadata: read | Required |
| Pull requests: read | PR numbers and titles in the UI |
| Members: read (org) | `CREW_ALLOWED_ORG` sign-in checks, as in Foreman |

The setup page asks for the tailnet hostname (stored in `settings.public_host`)
and builds every URL from it. Crew records what each installation actually
granted at every sync, as Foreman does. A missing permission disables the
feature that needs it, and the repo page flags it. Members is an
organization permission, which GitHub never grants an installation on a
personal account, so it's never missing there.

### 6.2 Webhook ingress

- **Endpoint:** a second Bandit endpoint, `CrewWeb.HookEndpoint`, on
  `127.0.0.1:${CREW_HOOK_PORT}` (default 4001). It has exactly one route,
  `POST /hooks/github`: no sessions, LiveView, static files or other plugs.
  Copy Foreman's `docker/compose.yml` and also publish
  `127.0.0.1:4001:4001`.
- **Exposure:** `tailscale funnel --bg --https=8443 http://127.0.0.1:4001`.
  The UI stays on `tailscale serve` 443, tailnet-only. Funnel is set per
  port, so the UI is never public. The setup docs give both commands.
- **Handling a request, in order:**
  1. Refuse bodies over 5 MiB (413) before reading them.
  2. Verify `X-Hub-Signature-256`: an HMAC-SHA256 of the raw body with the
     webhook secret, compared with `Plug.Crypto.secure_compare/2`. On
     failure, answer 401.
     - Failures are rate-limited per client, using Foreman's
       `ForemanWeb.ClientIP` (the last `X-Forwarded-For` entry, trusted
       only from loopback), at 60 a minute.
     - After 60 signature failures from one client, return 429 before reading further bodies until the minute expires. GitHub redelivery can recover a signed delivery refused during that window.
  3. Insert `webhook_deliveries(github_delivery_id)`. If the id already
     exists, answer 200 and stop.
  4. Enqueue `Crew.GitHub.HookWorker` with the event name, the action and
     the decoded payload in its args. Oban uniqueness is on
     `(event, object id, action)`.
  5. Answer 202. GitHub's 10-second timeout never waits on processing.
- **Missed deliveries:** GitHub doesn't redeliver on its own.
  - Every 5 minutes, and at boot, `Crew.GitHub.Redeliver` lists
    `GET /app/hook/deliveries` (JWT auth) back to the last completed scan with a
    ten-minute overlap, at most 3 days back. A scan spanning more than
    twenty pages resumes from its saved cursor on the next pass.
  - For each failed delivery that isn't in `webhook_deliveries`, it calls
    `POST /app/hook/deliveries/{id}/attempts`.
  - The reconciler (§8.8) covers anything that still slips through.
- **Poll-only mode** (`CREW_WEBHOOKS=off`, for deployments without Funnel)
  is supported, with the costs in §8.8. The Deployment page says jobs may
  wait up to the poll interval.

### 6.3 Runner registration

- **Every runner is a repo-level JIT runner:**
  `POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig` with:

  | Field | Value |
  |---|---|
  | `name` | `crew-<deployment id>-<box name>-<vm suffix>`. `<vm suffix>` is the last 10 hex characters of the VM's UUID (its random bits). Box names are DNS labels of at most 40 characters, so a runner name is at most 61. |
  | `runner_group_id` | `1` (the repo's default group) |
  | `labels` | the class's label key (§7.2). JIT runners get only the labels passed, and no default `self-hosted`, OS or arch labels (spike S6 confirms this). |
  | `work_folder` | `_work` |

- **The control plane sets `DisableUpdate: true` in the JIT config's
  `.runner`** before it goes to the box (`Crew.GitHub.JitConfig`).
  GitHub's `.runner` leaves it out and the API has no switch for it
  (spike S9); it's the setting `config.sh --disableupdate` writes. The
  guest still checks it (§13.5 step 7).
- **The JIT config (`encoded_jit_config`) is a credential.**
  - It's held only in the memory of the VM's `Crew.VMs.Server` process
    (§9.3), and then by the agent and the guest.
  - It's never written to any table, operation row, log or telemetry
    event. The `vm.start` operation row records its args with the
    `jit_config` key removed.
  - `CrewAgent.Redactor` and the control plane's operation logging both
    drop the key.
- A JIT runner runs exactly one job and then removes itself from GitHub.
  Runners that never run a job are removed by GitHub eventually, and by
  Crew sooner (below).
- **Deleting a runner (`DELETE …/actions/runners/{id}`):**

  | Response | Meaning | What Crew does |
  |---|---|---|
  | 204 or 404 | Deleted, or already gone | Stop the VM |
  | 422 | The runner is busy: it has a job | The VM goes `busy`, and its job is fetched (§8.6) |
  | Anything else | Unknown | Retry every 30 s. Past `CREW_IDLE_MAX + 300 s`, stop the VM anyway and leave the runner to garbage collection |

- **Garbage collection** (`Crew.GitHub.RunnerGC`, every 10 minutes): for
  each repo with Crew activity in the past 24 hours, list its runners. Then
  delete every runner named `crew-<this deployment id>-*` that has:
  - no VM row, or
  - a VM row in `finished`, `failed` or `destroyed`, whether the runner shows online or
    offline.

  Runners of other deployments, such as an e2e test deployment, are never
  touched.

### 6.4 Events Crew handles

| Event | What Crew does |
|---|---|
| `workflow_job` (`waiting`, `queued`, `in_progress`, `completed`) | Upsert the job (§8.2). `in_progress` and `completed` link the job to the VM named by `runner_name`. |
| `workflow_run` (`requested`, `in_progress`, `completed`) | Upsert the run attempt: name, event, branch, head SHA, PR numbers, actor, `head_repository.full_name` |
| `installation`, `installation_repositories` | Sync installations and repos (Foreman's sync, triggered by the webhook as well as on a timer) |
| `ping` | Record it for the Deployment page's webhook check |

Everything else is acknowledged and dropped.

### 6.5 Fetching more data

| Endpoint | When |
|---|---|
| `GET /repos/{o}/{r}/actions/runs/{run_id}/attempts/{n}` | A `workflow_job` arrives before its run attempt is known. This is **essential** (it drives the fork check, §19.5). |
| `GET /repos/{o}/{r}/actions/runs/{run_id}/attempts/{n}/jobs` | Reconciling jobs. Crew fetches per run attempt, never per job. |
| `GET /repos/{o}/{r}/actions/jobs/{job_id}` | Once at completion, for the final steps and conclusion; every 10 s for a job someone is watching (§16.2) |
| `GET /repos/{o}/{r}/actions/jobs/{job_id}/logs` | After completion (§16.3). It redirects to one plain-text file for the whole job. |
| `POST /repos/{o}/{r}/actions/workflows/{file}/dispatches` | A schedule fires (§7.6). Through the App's `actions: write`, which Crew already holds for JIT runners. |

### 6.6 API budget

All calls go through `Crew.GitHub.Client` (Req). The client:

- **Tracks** `x-ratelimit-remaining` and `x-ratelimit-reset` per
  installation. The limit is 5,000 an hour, plus 50 per repo above 20, up
  to 12,500.
- **Limits concurrency** to 20 requests at a time per installation.
- **Paces writes:** a token bucket for POST and DELETE, at 60 a minute and
  450 an hour per installation, under GitHub's secondary limit on
  content-creating requests. JIT generation is served first. Runner DELETEs
  for reaping wait when the bucket is empty.
- **Backs off** on 403/429 with `retry-after` or an exhausted primary budget until reset. A secondary-limit 403 or a 429 without a retry delay starts at one minute and doubles on repeated attempts, up to an hour.

Calls are classed by importance:

| Class | Calls | Below 20% of budget |
|---|---|---|
| Essential | JIT config, runner delete, run fetch for the fork check, the reconciler | Always made |
| Normal | Job fetch at completion, log fetch, runner GC | Delayed until the reset |
| Optional | Watched-job step polling, PR title enrichment | Skipped |

Budget per job is about 4 calls: the JIT config, a run fetch if needed, the
job at completion, and the log. Telemetry per endpoint feeds the Deployment
page.

## 7. Labels and sizes

### 7.1 Sizes

Sizes are rows in `sizes`, inserted by a migration (not `seeds.exs`, which
doesn't run in releases) and edited on the admin page Sizes & labels.

| Name | vCPU | Memory | Disk | Notes |
|---|---|---|---|---|
| `xs` | 1 | 2 GiB | 20 GiB | linters, actionlint |
| `s` | 2 | 4 GiB | 40 GiB | |
| `m` | 4 | 8 GiB | 60 GiB | **the default** |
| `l` | 8 | 16 GiB | 100 GiB | |
| `xl` | 16 | 32 GiB | 150 GiB | |

**Rules:**
- **Names:** a lowercase DNS label of 1–12 characters. They can't be `x64`
  or `arm64`, end in `-x64` or `-arm64`, be `spare`, end in `-spare`, or
  contain `crew`.
  - **A size named before the `spare` rule** keeps working: its label
    parses as it always did (§7.2) and it can still be edited, but it
    hides the spare form of that label. The Sizes page shows the name error on its row and says to
    rename it.
  - **Renaming it hands the label over.** Say size `l-spare` has regular
    VMs registered with `[crew-l-spare]`. After the rename to `l`, the
    re-parse (§7.4) makes queued `crew-l-spare` jobs spare jobs on `l`, in
    the same class. The old VMs are still regular, and still the class's
    supply, so they can take the now-spare jobs until they finish or are
    reaped, the way edits to a size's shape apply only to VMs started
    afterwards. Crew doesn't drain on rename: runners already started
    for the label finish their jobs first.
- **`vcpus`:** 1 or an even number up to 32. The rule is Firecracker's,
  from when Linux boxes ran it. crew-vmctl still holds every VM to it
  (§11.3), and the `vz` driver follows it too for consistency.
- **`memory_mib`:** at least 1024, a multiple of 256.
- **`disk_gib`:** 10 to 2000.
- **Exactly one size is the default.**
- **Edits** apply to VMs started afterwards.
- **Retiring** a size makes jobs that ask for it `unsatisfiable` ("size
  retired"). A size in use by VMs that aren't `destroyed` can't be deleted,
  only retired.
- **Optional limits** (`disk_iops`, `disk_bandwidth_mbps`,
  `net_bandwidth_mbps`) become Cloud Hypervisor's rate limiters on Linux
  boxes: a token bucket of one second's worth, refilled every second, on
  the disk for the first two and on the network interface, both ways, for
  the third (§11.3). `vz` ignores them, and the Sizes page says so.

### 7.2 Label grammar and classes

A job opts into Crew with a `runs-on` containing exactly one Crew label:

```
crew                       default size, any arch
crew-<size>                that size, any arch
crew-<arch>                default size, that arch
crew-<size>-<arch>         that size and arch            <arch> ∈ { x64, arm64 }

crew-spare                 default size, any arch, spare
crew-<size>-spare          that size, any arch, spare
crew-<arch>-spare          default size, that arch, spare
crew-<size>-<arch>-spare   that size and arch, spare
```

Other labels may appear next to it, from the **generic** set
`{self-hosted, linux, x64, arm64}`. `x64` or `arm64` fixes the arch, and
contradicting the Crew label's arch is unsatisfiable.

**The `-spare` suffix** is optional and always last. It asks for spare
capacity: room regular jobs aren't using (below). A label that parsed
before the suffix existed parses the same way, so the parse goes in this
order:

1. **Parse the label as without the suffix.** Any `{:ours, _}` from that
   is regular. A size already named `spare` or `x-spare` keeps meaning
   what it meant.
2. **Only when that fails with an unknown size and the Crew label ends in
   `-spare`,** parse again with the suffix removed (`crew-spare` becomes
   `crew`, `crew-l-arm64-spare` becomes `crew-l-arm64`). That result
   stands: `{:ours, _}`, spare; or its own reason (`crew-nope-spare` is
   "unknown size nope", `crew-l-spare` with `l` retired is "size l
   retired").
3. **When it fails on an unknown size that ends in `-spare`,** and the
   name without it is a size (`crew-l-spare-arm64`), the reason is
   "-spare goes last: crew-l-arm64-spare". `crew-spare-arm64` is told
   `crew-arm64-spare` the same way.

Aliases (§7.3) are never spare.

`CrewProtocol.Labels.parse(labels, sizes, aliases)` lowercases,
deduplicates and sorts the labels into the **label key**, then returns:

| Result | When |
|---|---|
| `{:ours, %{size_id, arch: :any \| :x64 \| :arm64, key, alias, spare}}` | Exactly one Crew label plus generic labels only, a known size, no contradiction; or an exact alias match (§7.3) |
| `:not_ours` | No Crew label and no alias match |
| `{:unsatisfiable, reason}` | More than one Crew label, a Crew label next to a non-generic label, an unknown or retired size, `-spare` before the arch, or contradictory arch labels |

`spare` is true only for a Crew label that parsed through step 2. The
label key keeps the suffix.

**Classes:**
- **A class is `(repo, label key)`.** A runner for a class is registered
  with exactly the label key as its labels:
  - `runs-on: crew-m` → runner labels `[crew-m]`
  - `runs-on: [self-hosted, crew-m]` → `[crew-m, self-hosted]`
  - `runs-on: crew-l-spare` → `[crew-l-spare]`
- **Jobs can be taken across classes.** GitHub gives a runner any queued
  job whose labels are all among the runner's. So a
  `[crew-m, self-hosted]` runner can also take a `[crew-m]` job, or a bare
  `[self-hosted]` job, from the same repo.
  - Crew links the VM to whatever job it actually took (§8.6).
  - The class it was booted for keeps its deficit, so the next pass places
    another VM.
  - The job page notes "taken by a runner started for `<key>`".
  - **Tiers don't mix through the Crew label.** A runner without
    `crew-l-spare` can't take a `crew-l-spare` job, and a `[crew-l-spare]`
    runner only takes jobs that ask for `crew-l-spare`. Generic labels are
    the exception: a `[crew-l-spare, self-hosted]` runner can take a job
    that asks only for `[self-hosted]`, which is regular if it matches an
    alias. A VM keeps the tier it was placed for (`vms.spare`), and the
    job keeps its own.
- **The docs recommend `runs-on: crew-<size>` alone,** and
  `runs-on: crew-<size>-spare` alone for spare jobs. Only runners with
  exactly that key can take such a job, and Crew's runners never take jobs
  outside Crew unless a workflow uses only generic labels.

**Spare jobs** are background work (flake hunts, mutation testing, long
fuzz runs) that should only get room regular jobs aren't using. "Spare",
not "idle": an idle VM is one whose runner is listening (§8.5). A
**regular unit** below is an uncovered unit of a regular class's deficit
(§8.1, §8.3); jobs covered by supply already have a VM booting for them.
Without preemption, spare VMs already running can delay regular jobs, so
what Crew promises is about admission:

- In every pass, every regular unit is tried before any spare unit (§8.4).
- Each new spare placement leaves the box's spare VMs within all three of
  its current limits: `spare_pct`% of its allocatable memory, of its
  allocatable vCPUs and of its `max_vms` slots (§8.3). Spare VMs that
  already exist can stay over those limits after an admin lowers
  `spare_pct`, a capacity override or `max_vms`, until they finish.
- No new spare VM goes on a box that a regular unit could have used, when
  that unit looked for a box in the same pass and found none with room.
  Units held back by `max_concurrent` or class backoff don't look, so they
  keep nothing free.
- While a box's spare VMs are within its limits, a regular job that fits
  in the rest (after the other regular VMs) never waits on spare VMs for
  memory, vCPUs or a VM slot. It can still wait on disk, images or box
  state, as any job can.
- A regular job bigger than what spare VMs leave, or one that needs
  clone-area disk spare VMs are using, can wait for spare VMs to finish.
  Disk isn't reserved.
- Spare jobs can starve while regular jobs keep the fleet busy. That's
  intended.

**No preemption:** a running spare job keeps running until it finishes.
**Long waits:** spare jobs may sit queued for hours. The reconciler
(§8.8) re-checks queued jobs per run attempt, not per job, so a 50-job
matrix costs no more calls than it does regular. GitHub fails a job
that's been queued for 24 hours.

### 7.3 Label aliases (migration aid)

- **An alias** maps a whole label set to a size and arch. For example,
  `{self-hosted, linux, x64}` → `m`, `x64`.
- **Matching:** a job matches when its label key equals the alias set
  exactly. Its runners are registered with exactly the alias's labels.
- **While old Docker runners are registered on the same repo,** either pool
  may take those jobs. A job taken by a non-Crew runner leaves a Crew VM
  idle, and that VM is reaped as excess (§8.5).
- **Aliased jobs** are marked in the UI with a hint to switch to `crew-*`.

### 7.4 Per-repo settings (admin, on the repo page)

| Setting | Default | Effect |
|---|---|---|
| `enabled` | true | Disabled repos' jobs are `not_ours` |
| `allowed_sizes` | all | Other sizes are `unsatisfiable` ("size not allowed for this repo") |
| `allowed_boxes` | all | Restricts placement to these boxes, e.g. pin a sensitive repo to `linux-metal` |
| `max_concurrent` | none | A cap on the repo's VMs in `requested` through `busy`. A regular job counts only the repo's regular VMs, a spare one counts all of them, so a repo's spare jobs never block its regular ones and it can go over the cap by the spare VMs it already had |
| `fork_prs` | `refuse` | `refuse` or `allow` (§19.5) |
| `priority` | 0 | Higher is placed first (§8.4) |

Changing `enabled`, `allowed_sizes`, `fork_prs`, sizes or aliases re-parses
the repo's jobs that GitHub still has queued or waiting.

### 7.5 Helping people choose

- **Snippets:** the repo page shows a copy-ready `runs-on:` line for each
  allowed size, and under them one line explaining `-spare` (§7.2), with
  `crew-spare` (when the default size is allowed) and the largest allowed
  size as examples.
- **Hints** (`Crew.Sizing`, display only): the job page shows one once
  the job finishes, and the repo page lists its jobs' hints. They come
  from the last 10 finished runs of the same `(repo, workflow, job name)`
  on the shape the newest one ran on (none if it has no shape), from
  summaries a newer guest wrote (§16.5). Next to the `runs-on` line, the
  hint links the newest run's workflow file on the repo's default branch:
  GitHub's `path` for the run, kept on the attempt, when it's a file in
  `.github/workflows/` (not a `dynamic/...` workflow GitHub runs itself),
  without any `@ref` after it. A job in a reusable workflow has its
  `runs-on` in the called file, so the link is where to start. Memory and
  CPU are sized separately, since memory is what limits placement (§8.3):
  - **larger** when any run had a process killed for memory, most stalled
    on memory, or one peaked at 90% of its memory: never fewer vCPUs, and
    the disk the runs used (adding vCPUs when it's also waiting on a CPU);
  - **faster** when most runs (3 or more) had tasks waiting for a CPU a
    quarter of the time, to the smallest size with more vCPUs that holds
    its memory and disk (and no less memory if a run stalled on it), as
    long as the job is on its run's **critical path**: a run takes as
    long as its longest chain of dependent jobs, so more vCPUs off that
    chain take capacity and finish nothing sooner. GitHub's jobs don't
    say what they `needs:`, so Crew infers the chain from the run
    attempt's jobs, Crew's or not: GitHub queues a job (`created_at`)
    in the second its last dependency finished. The path runs back from
    the jobs that finished last, through the jobs that finished as each
    one was queued (never after), to jobs queued at the run's start.
    Jobs within 5% of the run (at least 2 s) of the path are on it too,
    so matrix legs that finish together all are. A run with a job still
    going, not yet linked to its attempt, or whose path stops short of
    its start (a job queued when nothing had just finished) is unknown.
    The job has to be on the path in at least half of its starved runs,
    with 3 or more known; with fewer the hint is as before. Off the
    path, the hint says so instead. The larger hint adds vCPUs on the
    same terms;
  - **smaller**, after 5 complete successful runs (a final summary
    covering 80% of the run), to the allowed size with the least memory
    that holds the highest peak plus 25% (at least 512 MiB), the highest
    disk use plus 25% (at least 2 GiB), and enough vCPUs that no run would
    be over 5% slower by estimate: on v vCPUs, `cpu_excess[v]` core-seconds
    of waiting work done on v, over the run's duration. An incomplete
    run's estimate counts against fewer vCPUs too: the work its samples
    saw was done;
  - **custom** when the best allowed size reserves at least twice the
    memory the job needs and 4 GiB more: the hint names a shape (1 or an
    even count of vCPUs, whole GiB) for an admin to add. Its link opens
    the new-size form on Sizes & labels with the shape filled in, and
    when the job's repo limits its sizes, offers (ticked) to allow the new
    one there too. Once the size exists and the repo may use it, the hint
    is a smaller one, to that size;
  - **fits** otherwise.
- **Time on each size:** when a job's recent successful runs (its last 30
  within 90 days) used more than one shape, its page shows the median
  duration on each. That's the
  check that a smaller size didn't slow it down: Crew counts reclaimable
  page cache as free, so a job that reads a lot can get slower on less
  memory without ever running out.
- **Filing an issue:** a hint with a size to move to (smaller, faster, or
  larger when an allowed size is larger) has a "File issue" link to
  GitHub's new-issue form on the repo (`/issues/new?title=…&body=…`),
  filled in. Whoever clicks it reads it on GitHub and files it as
  themselves, so the App needs no permission for issues (§6.1). The
  title is "Move `<workflow>` · `<job>` to `<label>`". The body has the
  `runs-on` change as a diff: the job's labels, with its Crew label
  swapped for the new size's (keeping its arch and `-spare`), or, for a
  job on an alias (§7.3), the Crew label alone with the alias's arch.
  Then the workflow file, both shapes and what a run frees or takes, the
  hint's reasons, and the job's page on Crew, to check its time on each
  size once the change lands. "Copy as Markdown" copies the same title,
  as a heading, and body, for a tracker that isn't GitHub. Custom hints
  (the size doesn't exist yet), larger ones without a size, and fits get
  neither. Both are on the job page's hint and on each hint row of the
  repo page and `/sizing`.
- **One issue per repo:** "File one issue" on the repo page's Right-sizing
  panel, and "File issue" on each row of `/sizing`'s By repo table, file
  one issue for all of a repo's hints that have a size to move to. It's
  a checklist with one item per job (its `runs-on` change, its first
  reason and its page on Crew), grouped under each workflow file, or the
  workflow's name without one, in the hints' order. The title counts the
  jobs. On `/sizing` it also says what the changes would free or take
  over the week, and the body's first line gives both. GitHub refuses
  links much past 8,000 characters, so the link's body leaves jobs off
  the end and ends with how many more there are and the repo's page on
  Crew. Copy as Markdown always has every job.
- **Dismissing a hint:** an admin can dismiss a hint nobody will apply,
  with an optional reason (up to 500 characters), from its row on the
  repo page or `/sizing`, or from its job's page. Repo settings and
  schedules are admin-only too (§7.4, §7.6). A dismissal is keyed on the
  repo, the workflow, the job name, the shape the job's newest run had
  and the hint's kind, so the hint comes back when the job changes size
  or the hint changes kind: a dismissed "Try xs" can't hide a later
  "Needs more memory". Dismissing again keeps one, with the newer
  reason. A dismissed hint leaves `/sizing`'s hints and totals (what the
  hints would free and take, the jobs that need more memory, each
  repo's net) and both kinds of issue. The repo page and `/sizing` say
  how many are dismissed and can list them, each with who dismissed it,
  when and why, and Restore for admins. The job page still shows its
  hint, marked dismissed, without its issue. Both are audit-logged
  (`sizing_hint.dismiss`, `sizing_hint.restore`).
- **The Right-sizing page** (`/sizing`) adds the hints up over the last 7
  days, for the repos the viewer can read: the memory the runs reserved
  and the most they used, in GiB-hours (a VM's memory times how long it
  ran), what applying the hints would have changed (what they free, what
  larger sizes take, and the net), each repo's share, and every hint,
  the most memory freed in a week first. Archived repos' runs still count
  toward the week; only live repos get hints. **Sizes that would fit**
  groups the custom hints by the shape they'd fit, each with its jobs and
  what they'd free in the week, the most first, and one link to add it
  that offers every repo among its jobs that limits its sizes: one size
  for all of them, not one per job.
- **Size changes** on `/sizing` show whether a move worked. A job's
  newest run sets its size, and its change is the first run on that size
  after the last run on another (within 90 days); the jobs whose change
  is under 30 days old are listed. Each has the shape before and after,
  when it moved, how many runs it had on each, the median duration of the
  newest 30 successful runs on each, and what the move freed or took over
  the week's runs. A move whose median is more than 5% longer, or with a
  process killed for memory on the new size, says so, and those come
  first. Nothing new is stored: the runs have their shapes.

### 7.6 Workflow schedules (admin, on the repo page)

GitHub runs a workflow's `schedule:` trigger when its scheduler gets to
it, which in practice has been 6 to 10 hours late for the repos Crew
serves: a 2 AM hunt lands in the working day. Crew can own the trigger
instead. A **schedule** is a repo, a workflow file, a ref and a cron
(GitHub's grammar: five fields, UTC). `Crew.Schedules.Tick` runs every
minute (Oban cron, `github` queue) and fires each due schedule with
`POST .../actions/workflows/{file}/dispatches`.

- **The clock.** Each schedule keeps `last_due_at`, the latest cron minute
  accounted for. A schedule is due when its cron has matched since then,
  and that match is less than an hour old. The clock starts at creation,
  and restarts when the schedule is enabled or given a new cron, so the
  first fire is the next match, never one that already passed. A tick
  missed while the control plane was down fires once, late; a match
  older than an hour (a week disabled, a long outage, an archived repo
  reinstalled) waits for the next one rather than running a night job
  in the afternoon.
- **Once per match.** `fire` moves the clock before it dispatches, in one
  `UPDATE ... WHERE last_due_at < match`, so a tick that overlaps a slow
  one finds nothing to claim. The tick itself is unique within its minute
  in Oban, like the other cron workers.
- **Failures.** A dispatch GitHub refuses (no `workflow_dispatch` trigger,
  no such file or ref, a suspended installation) or that crashes (a lost
  connection) leaves the clock moved and keeps the answer in
  `last_error`, shown on the repo page: a broken schedule fails once per
  match, not once per minute, and doesn't stop the schedules after it.
- **Run now** dispatches at once without moving the clock, for checking a
  schedule works. **Disable** keeps it without firing it.
- The workflow needs a `workflow_dispatch:` trigger, and should drop its
  `schedule:` so GitHub doesn't start it again hours later.
- Admins only; every change and manual run is audit-logged
  (`schedule.create`, `schedule.update`, `schedule.delete`, `schedule.run`).
  A workflow, ref and cron can be scheduled once per repo. A disabled or
  archived repo's schedules stay, and don't fire.

## 8. Scheduling

### 8.1 The demand model

GitHub doesn't give a particular job to a particular runner. Any idle runner
whose labels include all of a job's labels can take it, and an assigned
runner that doesn't pick its job up within 60 s loses it back to the queue.
So Crew schedules **per class**:

- **`demand(class)`** = jobs of the class with `classification = ours`,
  `gh_state = queued` and `blocked_reason = null`.
- **`supply(class)`** = VMs of the class in `requested`, `starting`,
  `booted` or `idle`, with no job linked, **on a box that is online**.
- **`deficit = demand − supply`** and **`excess = supply − demand`**.

Demand, supply, deficit and excess are per class whatever the tier: a
spare class (§7.2) is a class like any other. A class's queued jobs are
normally all one tier, but `Jobs.reclassify_open/1` updates jobs one at a
time, so a pass during a size rename (§7.1) can see some of a class's
jobs spare and the rest still regular. Supply covers the class's first
`supply(class)` jobs in the order (tier, regular first; `queued_at`;
GitHub id), so regular jobs get the class's supply before spare ones.
The Queue page shows such a class as "mixed".

The scheduler places VMs to close deficits (§8.3) and reaps idle VMs to
close excess (§8.5). When `in_progress` names a Crew VM, that VM is linked
to that job and leaves supply, whichever job it was booted for.

### 8.2 Jobs

Each job has two independent fields:

- **`classification`** ∈ `{ours, not_ours, unsatisfiable}`, from §7.2 and
  the static checks below. It's recomputed when settings change (§7.4).
- **`gh_state`** ∈ `{waiting, queued, in_progress, completed}`. It only
  moves forward, ranked `waiting < queued < in_progress < completed`.
  - **Upserts are one conditional statement:**
    `INSERT … ON CONFLICT (github_id) DO UPDATE SET … WHERE rank(excluded.gh_state) > rank(jobs.gh_state)`,
    so concurrent webhook workers can't move a job backwards.
  - **An event for an earlier state** is recorded in `job_events` and
    otherwise ignored.
  - **The first event seen** may be any state. The row is created in that
    state.

**Static reasons for `unsatisfiable`:**
- the labels don't parse (§7.2);
- the size is retired or not allowed for the repo;
- the repo is missing an App permission Crew needs;
- the run is a fork PR on a repo with `fork_prs = refuse` (§19.5).

**`blocked_reason`, set by the scheduler on every pass:**
- A blocked job is still `queued`, isn't counted in demand, and shows its
  reason in the UI.
- The reasons are dynamic:
  - "checking fork status" (the run fetch hasn't finished)
  - "no box could ever hold this size"; for a spare job, "no box's spare
    share could ever hold this size", when no box passes both
    `Plan.could_hold?/2` (so the driver's per-VM limits still apply) and
    the three limits of its spare share (§8.3) when empty
  - "no boxes enrolled"
  - "no `arm64` box"
  - "the only boxes that fit are offline / draining / quarantined /
    awaiting approval"
  - "class stalled" (§8.5)
  - "repo at max_concurrent"
- These are recomputed on every pass, so a box joining unblocks them.

**Wait reasons for a spare unit** that isn't placed (§8.3):
- with no box it would fit on as a regular unit, the reason a regular unit
  gets;
- otherwise every box it fits failed a spare rule. If any failed rule 2:
  "waiting for spare room: regular jobs are waiting for the boxes that
  fit". Otherwise: "waiting for spare room: spare jobs are at their share
  of every box that fits".

**What each webhook does:**
- **`waiting`** (an environment approval) is recorded and shown, and the
  job isn't counted as demand.
- **`in_progress`:**
  - with a `runner_name` that's a Crew VM: link the VM (§8.6), whatever the
    job's classification;
  - with a non-Crew runner: record it, and show "ran on `<runner_name>`".
- **`completed`:** store the conclusion, the GitHub timestamps and the
  final steps, then start the log fetch (§16.3). If it names a Crew VM,
  link the VM if it isn't linked yet.
- **`unsatisfiable` jobs** wait until GitHub completes them. GitHub fails
  jobs that stay queued for 24 hours.

### 8.3 Placement

`Crew.Scheduler` is a singleton GenServer on the control plane. Crew runs
one control plane node, as Foreman does.

**When a pass runs:** on any change to demand, supply or capacity (job
events, VM transitions, box joins and leaves, metrics that change
eligibility, settings changes). Passes are debounced to at most one every
200 ms, with at least one a second.

**A pass is a pure function,** `Crew.Scheduler.Plan.plan(snapshot) ->
[action]`. The snapshot holds jobs, VMs, boxes, box images, settings and
the latest box metrics. The GenServer applies the actions.

1. **Compute blocked reasons** (§8.2) and each class's `deficit`.
2. **Order the queued, unblocked jobs** by §8.4. In each class, the first
   `supply(class)` jobs (regular ones first, §8.1) count as covered, and
   each remaining job is one **unit** to place.
3. **For each unit, in order:** pick a box (below), and add the placement
   to the snapshot before the next unit. So fairness (§8.4), capacity and
   disk are recomputed after every placement within the pass.
4. **Apply:** insert all new VM rows (`requested`) in one transaction, which
   reserves their allocation. Then start a `Crew.VMs.Server` for each. The
   server, not the scheduler, generates the JIT config and sends `vm.start`
   (§8.6), concurrently and bounded by the GitHub client's limits.
   Placement never waits on GitHub.

**Eligible boxes** for a unit are those that:
- are online, not draining, not quarantined, not `needs_approval`, and
  report `firewall_ok: true`;
- are in the repo's `allowed_boxes` (when set);
- have the right `guest_arch` (any arch for `:any`);
- **have a usable image** (below);
- **fit the size** (below);
- keep the repo under `max_concurrent` (§7.4);
- are not in the class's backoff (§8.6).

Call the boxes that pass all of that a unit's **ordinary fits**. A spare
unit (§7.2) needs an ordinary fit that also passes two rules:

1. **The box's spare share.** Each box has `spare_pct`, an integer from 0
   to 100, nullable, meaning 50 when null. The box's spare VMs are its
   spare VMs that aren't `destroyed` plus this pass's spare placements on
   it. With this placement they stay within:
   - `spare_pct`% of `allocatable_memory_mib`, counting each VM's
     `memory_mib + vmm_overhead_mib` as the memory rule below does (the
     overhead includes the guest reserve);
   - `spare_pct`% of `allocatable_vcpus` (overcommit included);
   - `⌊spare_pct × max_vms / 100⌋` VMs, when `max_vms` is set.

   0 keeps spare jobs off the box, and 100 lets them fill it. Regular
   units ignore `spare_pct`.
2. **No regular unit waiting for the box.** When a regular unit in this
   pass has no ordinary fit, Crew records the boxes it could have used:
   those that pass its `allowed_boxes`, arch, state and usable-image
   checks and could ever hold its size (`Plan.could_hold?/2`). No spare
   unit later in the pass goes on any of them. A regular unit held back
   by `max_concurrent` or class backoff records nothing, since it never
   looked for a box.

Spare units rank their remaining boxes the way regular units do (below).

**Usable image:**
- **`usable_image(box, arch)`** is the arch's **default image** (pinned,
  else the newest registered) if it's `ready` on the box. Otherwise it's
  the newest image for that arch that's `ready` on the box and was the
  default within the last two registered releases. Otherwise there's none.
- **`vm.start` always carries `usable_image(box, arch)`.**
- **Preparing images:** a box missing the default is sent
  `image.prepare` once. A failed prepare is retried after 1, 5, then 15
  minutes, never once a pass.

**Fitting a size on a box.** Every VM not yet `destroyed` counts toward its
box's allocation, whatever state it's in.

| Resource | Rule |
|---|---|
| Per-VM limits | `vcpus ≤ max_vcpus_per_vm` and what the VM boots with (`memory_mib` plus the guest reserve) ≤ `max_memory_mib_per_vm` (from `capabilities`) |
| Memory | Never overcommitted: Σ(`memory_mib + vmm_overhead_mib`) over allocated VMs + this one ≤ `allocatable_memory_mib` |
| vCPUs | Σ `vcpus` + this one ≤ `allocatable_vcpus × cpu_overcommit` |
| Disk | `projected_free_mib − 0.5 × disk_gib × 1024 ≥ 0.15 × vm_area_mib` |
| VM count | under the box's `max_vms`, if set |

- **`projected_free_mib`** = the latest `box.metrics.vm_area_free_mib` −
  Σ(0.5 × `disk_gib` × 1024) over the box's VMs in `requested`,
  `starting` and `booted`, and over placements earlier in this pass.
  That's an expected-use estimate for sparse clones. Real exhaustion is
  handled by the disk watchdog (§12.5).
- **`vmm_overhead_mib`** is the driver's VMM overhead (48 for Cloud
  Hypervisor, 128 for vz) plus what the guest kernel keeps on top of the
  VM's memory (`CrewProtocol.GuestMemory`, 199 MiB for an 8 GiB VM). On
  Cloud Hypervisor it also counts the host's page tables for guest
  memory, which grow with the VM: 0.5% of what it boots with
  (`GuestMemory.page_tables_mib/2`). So an 8 GiB VM, which boots with
  8,391 MiB, costs 48 + 199 + ⌊8,391 / 200⌋ = 48 + 199 + 41 = 288 MiB on
  top of its size. Measured on a Debian 13 KVM host with direct I/O,
  every guest page touched and no huge pages, a Cloud Hypervisor VM's
  cgroup held 22 and 31 MiB beyond guest RAM at 2 GiB (2 and 32 vCPUs),
  47 and 56 at 8 GiB (4 and 32), 81 at 16 GiB (8), and 147 and 152 at
  32 GiB (16 and 32, 97% of guest memory touched). That's 0.41% of the
  boot size for the page tables (two 8-byte entries per 4 KiB page),
  plus about 13 MiB and 0.3 MiB per vCPU, which the fixed 48 MiB holds
  at up to 32 vCPUs. vz keeps its flat overhead, and so does a Flatcar
  box still on Firecracker's agent (§5.1), which reports 64. A VM's row
  stores the overhead its placement counted, and later passes count
  that.
- **A Linux box's `max_memory_mib_per_vm`** is the largest boot size `b`
  with `b + 48 + ⌊b / 200⌋` within the memory its jobs may have: a
  native worker's budget, or on a Flatcar box what placement's default
  reserve leaves, `memory_mib − 2,048 − ⌊memory_mib / 20⌋` (the agent
  doesn't see an admin's override). Since `b + ⌊b / 200⌋ = ⌊201b / 200⌋`,
  that's `b = ⌊(200 × (M − 48) + 199) / 201⌋` for `M` MiB. For a
  65,536 MiB Flatcar box, `M` = 65,536 − 2,048 − 3,276 = 60,212 and
  `b` = ⌊(200 × 60,164 + 199) / 201⌋ = ⌊12,032,999 / 201⌋ = 59,865
  (59,865 + 48 + 299 = 60,212). Under Firecracker the same box reported
  60,212.
- **`vm_area_mib`** is the size of the clone area (§12.5).

**Ranking eligible boxes** (the first difference wins):
1. The usable image is the arch's default.
2. The lowest memory-allocation fraction after this placement (spreading
   load, so jobs get CPU headroom). This applies to every class.
3. The box that most recently ran a VM of this repo (warm cache).
4. The box name, so the result is deterministic.

**When no box is eligible,** the unit stays queued. Its job gets a
blocked reason if the cause is static to this pass, for example "no box
with 16 GiB free (largest free: 12 GiB on m3max)".

**Box capacity:**
- **Reported by the driver** in `capabilities` (§11.1): `vcpus`,
  `memory_mib`, `vm_area_mib` and the per-VM maxima.
- **Allocatable values,** which admins can override on the box page:

| Field | Default |
|---|---|
| `allocatable_vcpus` | `vcpus − reserve_vcpus` (default `reserve_vcpus` = 1) |
| `allocatable_memory_mib` | `memory_mib − reserve_memory_mib`, where `reserve_memory_mib` defaults to `2048 + ⌊0.05 × memory_mib⌋` |
| `cpu_overcommit` | 1.5 |
| `max_vms` | unset |
| `spare_pct` | unset (50): the share spare jobs may use (above) |

- **Capabilities are pinned at enrollment** (§19.2 #6). The first report is
  pinned and puts the box in `needs_approval` (no placements) until an
  admin accepts it on the box page (audit-logged), so whoever spends a join
  token can't claim a huge box and draw in the fleet's jobs. So does a
  later report that changes `guest_arch` or `driver`, or moves `vcpus`,
  `memory_mib` or `vm_area_mib` by more than 10%. The box page lists
  everything the report would pin, and Accept is for that report: one
  the box sent while the admin looked isn't accepted.

**Worked example** (`Crew.Scheduler.PlanTest`, "the worked example
(§8.3)", holds these figures with linux-a on Cloud Hypervisor: the 16
and 14, linux-a's 34.5 vCPUs and 60,212 MiB, 8,480 MiB an `m` VM with 7
placed, the largest VM it reports, booted with 59,865 MiB, filling the
60,212, and the 8,455 MiB it counted under Firecracker): 30 queued
`crew-m` jobs (4 vCPU, 8 GiB, 60 GiB) from one repo.

| Box | Reported | Allocatable | Fits m |
|---|---|---|---|
| linux-a (`linux-metal`, `cloud-hypervisor`) | 24 vCPU; 65,536 MiB; vm area 768 GiB, all free; `max_memory_mib_per_vm` 59,865 | vCPU 23 × 1.5 = 34.5; memory 65,536 − (2,048 + 3,276) = 60,212 MiB | vCPU ⌊34.5/4⌋ = 8; memory ⌊60,212 / 8,480⌋ = 7; disk: with k VMs, 786,432 − 30,720k − 30,720 ≥ 117,965 → k ≤ 20 → **7** |
| m3max (`mac-vz`) | 14 vCPU; 36,864 MiB; vm area 200 GiB | vCPU 13 × 1.5 = 19.5; memory 36,864 − (2,048 + 1,843) = 32,973 | vCPU 4; memory ⌊32,973 / 8,519⌋ = 3; disk: 204,800 − 30,720k − 30,720 ≥ 30,720 → k ≤ 4 → **3** |
| m1ultra (`mac-vz`) | 18 vCPU; 110,592 MiB; vm area 400 GiB | vCPU 17 × 1.5 = 25.5; memory 110,592 − (2,048 + 5,529) = 103,015 | vCPU ⌊25.5/4⌋ = 6; memory ⌊103,015 / 8,519⌋ = 12; disk: 409,600 − 30,720k − 30,720 ≥ 61,440 → k ≤ 10 → **6** |

**Result:** 16 run at once and 14 wait. Each completion frees a slot that
the next pass fills. (The Macs' figures follow §11.4. The RAM numbers are examples, not
measurements. Each m VM holds 8,192 + 48 (Cloud Hypervisor) + 199 (guest
reserve) + 41 (page tables, ⌊8,391 / 200⌋) = 8,480 MiB on linux-a, and
8,192 + 128 + 199 = 8,519 MiB on vz. Under Firecracker linux-a counted
8,192 + 64 + 199 = 8,455 MiB, which gave the same 7.)

**Spare worked example** (`Crew.Scheduler.PlanSpareTest`, "the worked
example: linux-a at 50% holds 3 spare m VMs", with linux-a on Cloud
Hypervisor): linux-a, empty, with `spare_pct` 50, holds 3 spare `m`
VMs. Memory allows
⌊30,106 / 8,480⌋ = 3 (half of 60,212 is 30,106), and vCPUs allow
⌊17.25 / 4⌋ = 4 (half of 34.5). Regular jobs can still use the other 4
slots the box has for `m`.

### 8.4 Ordering and fairness

Waiting units are ordered by, in turn:

1. The tier (§7.2), regular first.
2. The repo's `priority`, highest first.
3. The repo's **active VM count of the unit's tier** (VMs in `requested`
   through `busy`), lowest first. This is recomputed after each placement
   in the pass, for fair share.
4. `queued_at`, oldest first.
5. GitHub job id, lowest first.

So one repo with 30 jobs gets the whole fleet when nobody else is waiting,
and two waiting repos alternate. Every regular unit is tried before any
spare unit, and a repo running a flake hunt on spare VMs doesn't fall
behind other repos for its PR jobs.

### 8.5 Reaping excess

- **Every pass:** for each class with `excess > 0` that has lasted
  `CREW_IDLE_GRACE` (30 s), reap up to `excess` idle VMs of the class,
  newest first. VMs still booting count toward excess. They're reaped
  only once they're idle.
- **`CREW_IDLE_MAX` (600 s):** any VM idle that long is reaped, whatever
  the demand.
- **Draining boxes:** their idle VMs are reaped on the next pass, whatever
  the demand, and booting ones once they're idle. Their supply leaves the
  class, so the plan replaces it on other boxes. Busy VMs run to
  completion. A reboot waits on this (§12.1).
- **To reap a VM:** delete its runner (§6.3), and on 204 or 404 send
  `vm.stop` (`reaped`).
- **Stalled classes:**
  - **Trigger:** two `CREW_IDLE_MAX` reaps in a row for one class, with no
    VM of that class going `busy` in between. GitHub isn't assigning that
    class's jobs to Crew's runners: the labels don't match (spike S6), the
    runner version is too old, or the job needs an approval.
  - The class becomes **stalled**: its jobs are blocked for 10, 20, 40,
    then 60 minutes (capped), with the reason "GitHub isn't assigning jobs
    to runners labelled [...]: check labels and the runner version", and
    an activity notice.
  - Any VM of the class going `busy` clears the stall.

### 8.6 VM lifecycle

**States:** `requested → starting → booted → idle → busy → finished →
destroyed`, and `failed → destroyed`.

- **Allocation:** a VM counts toward its box's allocation in every state
  except `destroyed`.
- **Timers:** each VM is owned by a `Crew.VMs.Server`, which arms the
  timers below.
- **On control plane boot,** a server is started for every VM that isn't
  `destroyed`. Its timers are recomputed from the stored timestamps.

**Transitions** (✓ = the transition happens; anything not listed is
recorded in `vm_events` and ignored):

| Event ↓ / State → | requested | starting | booted | idle | busy | finished | failed |
|---|---|---|---|---|---|---|---|
| JIT config generated, `vm.start` sent | stays (records `start_op_id`) | | | | | | |
| `op.result ok` for `vm.start` | → starting | | | | | | ignored |
| `op.result error` for `vm.start` | → failed (`start_error`), delete the runner | | | | | | |
| guest fetched payload (`vm.state booted`) | → booted | → booted | | | | | |
| `vm.state runner_listening` | → idle | → idle | → idle | | | | |
| `workflow_job.in_progress` names this VM | → busy | → busy | → busy | → busy | | | → busy (see "failed but alive") |
| `workflow_job.completed` names this VM | → finished | → finished | → finished | → finished | → finished | | → finished |
| `vm.exited` | → failed (`boot_failed`) | → failed (`boot_failed`/`crashed`) | → failed (`crashed`) | → failed (`crashed`), delete runner | → finished; with no job linked, `unlinked` until its runner is gone | → destroyed (if cleanup ok) | → destroyed (if cleanup ok) |
| box disconnects | delete runner (none yet: → failed (`lost`) at once): 204/404 → failed (`lost`); 422 → busy | same | same | same | stays busy | stays | stays |
| box revoked | → destroyed, delete runner | → destroyed, delete runner | → destroyed, delete runner | → destroyed, delete runner | → destroyed; delete the runner if no job is linked | → destroyed | → destroyed |
| join inventory doesn't list the VM | → failed (`lost`) | → failed (`lost`) | → failed (`lost`) | → failed (`lost`) | → finished; with no job linked, `unlinked` until its runner is gone | → destroyed | → destroyed |
| join inventory lists the VM as alive | | | | | | sends `vm.stop force` | sends `vm.stop force` |

A `busy` VM with no linked job went busy on the guest's own word (its
`job_started` hook). When it's gone before GitHub names a job, its JIT
config may never have been used, and the box still holds it. The VM
goes `finished` with reason `unlinked` and keeps its share of the box
while Crew deletes the runner: 204 or 404 (it ran a job and removed
itself) destroys it, and 422 (it's on a job somewhere) is asked again
until the runner is gone, giving up after `CREW_IDLE_MAX` + 300 s as
other deletes do. So a box never holds more runners than it has room
for. A job GitHub names meanwhile is linked as usual. With a failed
cleanup, or when the box's inventory lists it alive again (it's sent
`vm.stop force`), it's `unlinked_cleanup`: the runner's delete and the
box's cleanup both have to settle, in either order. After a control
plane restart the delete is asked again, within the give-up counted from
when the VM finished.

**Timeouts.** A timeout first deletes the VM's runner (when one exists).
Then:
- **204 or 404:** the VM goes to the timeout's failure and gets
  `vm.stop force`.
- **422:** the runner has a job, so the VM goes `busy` and Crew fetches the
  job to link it.
- **A command for an offline box** isn't sent. The timeout is evaluated
  again when the box rejoins.

| State | Timeout | Failure |
|---|---|---|
| requested, no JIT config after | 15 s | `jit_timeout` |
| requested, no ack after `vm.start` | 30 s | `agent_timeout` |
| starting | 60 s | `boot_timeout` |
| booted | 60 s | `runner_timeout` |
| idle | §8.5 | reaped |
| busy | `deadline` (`CREW_JOB_MAX`, 6 h 15 min). GitHub allows self-hosted jobs up to 5 days, but Crew caps them. | `killed_deadline` (the agent enforces it, §10.7) |
| finished, no `vm.exited` after | 30 s grace for log flush, then `vm.stop`; 120 s later, `vm.stop force` | — |
| failed, alive | `vm.stop force` every 60 s until `vm.exited` | — |

**Failed but alive:** a VM that timed out may still be running, for example
after a lost ack. Its runner was deleted first, so it can't take a new
job. If an `in_progress` names it anyway (the runner took a job before the
delete landed), it goes to `busy` and is kept, and the force stop is
cancelled.

**Busy before its job is named:** the guest's `job_started` hook or a 422 on
the runner's delete makes a VM `busy` before GitHub names its job. If it
exits first and its cleanup fails, it stays `finished`, and the `in_progress`
or `completed` that names it then links the job without changing its state.

**`vm.start` is never resent.** After a reconnect or a control plane
restart, any VM still in `requested` gets its runner deleted and becomes
`failed`: `agent_timeout`, or `cp_restart` at boot. As for any timeout, the
delete comes first, and a 422 means the runner took a job, so the VM goes
`busy` instead. The scheduler places a fresh VM with a fresh JIT config. The agent treats `vm.start` as
idempotent by `vm_id` (§10.3) all the same.

**Failure policy:**
- **Replacements:** a VM that fails before linking a job leaves its class's
  deficit open, so the next pass places a replacement.
- **Box quarantine:** a box with 3 VM failures in a row before `idle`
  (counting `boot_failed`, `boot_timeout`, `runner_timeout`, `crashed`,
  `start_error` and `image_not_ready`, but not `lost` or `cp_restart`) is
  quarantined for 5 minutes, with an activity notice. One success clears
  the count. `image_not_ready` also marks the image `failed` on that box,
  so it isn't placed on again until the box prepares it (§13.1); a
  `ready` the box reported after the VM was placed is left as it is. It
  counts once for every VM placed before the strike: the rest of a batch,
  or of VMs placed in earlier passes still waiting on their answer,
  doesn't count again, so an honest box with a stale image takes one
  strike. A VM placed after it counts again, whatever `ready` the box
  reported in between. So a box refusing everything spends at most what
  it has room for in JIT configs per strike, and three strikes
  quarantine it.
- **Class backoff:** a class with 5 failures in a row on any boxes backs off
  1, 2, 4… up to 300 s. The job page shows "Crew can't start runners for
  this class: <last error>".

### 8.7 Cancellations and re-runs

- **A job cancelled while queued** gets `completed` (cancelled) with no
  runner. Demand drops, and any surplus VM is reaped as excess (§8.5).
- **A re-run** creates new jobs with new ids under a new run attempt. They
  go through the normal path.
- **Cancelling a running job:**
  - GitHub stops the runner, and the job completes.
  - The runner exits and the guest powers off (§13.5). The VM goes
    `finished`, then `destroyed`.
  - If the guest doesn't power off, the `finished` timeouts stop it.

### 8.8 Reconciliation with GitHub

`Crew.Reconciler` runs on its own Oban queue (`reconcile`, concurrency 1).
Its calls are **essential** (§6.6).

**What it re-checks:**
- **Queued jobs:** each queued job is re-checked 90 s after its last event,
  then every 5 minutes, by fetching its run attempt's jobs (one call per
  run attempt, not per job). It's skipped while any webhook for the repo
  arrived within the last 5 minutes and the job itself had one within its
  check interval.
- **Busy VMs:** each `busy` VM whose job has had no event for 15 minutes,
  the same way.
- **Stale jobs:** any job that isn't `completed`, whatever its
  classification, with no event for an hour, the same way (repos the App
  lost are skipped). A job Crew doesn't run has no VM to notice its
  `completed` webhook went missing. A check counts for every job of the
  run attempt, so a matrix costs one call per 5 minutes.
- **Open run attempts:** a run attempt that isn't `completed` though all
  its jobs are, with no job event for 15 minutes, is fetched, then every
  5 minutes until GitHub says it's done: its `workflow_run` `completed`
  may have gone missing too.
- **Missed jobs:** every 5 minutes, for each enabled repo with Crew jobs in
  the last 7 days, list the queued and in-progress runs. Check up to two attempts per
  repository per sweep, finish each round before starting the next, and
  upsert jobs Crew has missed.

**Poll-only mode:** the missed-job sweep is the only intake. It runs every
`max(15, ⌈3600 × calls_per_sweep × active_repos ÷ (0.3 × hourly_limit)⌉)`
seconds. Poll-only mode checks every listed attempt. Budget two run lists
per active repository plus one job list per observed open attempt, with one
attempt assumed for a newly active repository. Pagination adds calls. Repos idle for an hour are swept every 5 minutes.

## 9. Control plane

### 9.1 Stack

Copy Foreman's stack and versions:
- Phoenix 1.8, LiveView 1.2, Bandit
- Ecto with SQLite by default or Postgres (`CREW_DB=postgres` at build
  time)
- Oban and Oban Web
- Cloak / Cloak.Ecto
- Hammer
- Req
- Boundary
- Tailwind, esbuild and heroicons
- credo, sobelow and mix_audit in CI

Use Foreman's SQLite practices: `IMMEDIATE` transactions, portable
migrations, Unix-second timestamps for metrics. `RELEASE_DISTRIBUTION=none`.

### 9.2 Contexts (Boundary-enforced)

| Context | Owns |
|---|---|
| `Crew.Accounts` | Users, sessions, roles, allowlists (copy Foreman's) |
| `Crew.GitHub` | The App, installations, the client and its budget, webhooks, redelivery, JIT configs, runners, runner GC |
| `Crew.Repos` | Repos, repo settings, the user→repo access cache (§18.3) |
| `Crew.Schedules` | Workflow schedules and the minute tick that fires them (§7.6) |
| `Crew.Sizes` | Sizes, aliases, label parsing |
| `Crew.Jobs` | Run attempts, jobs, job events, steps |
| `Crew.Scheduler` | The plan, the pass loop, reaping, stalls, quarantine, backoff |
| `Crew.Boxes` | Boxes, enrollment, capabilities and pinning, overrides, drain, approval |
| `Crew.Agents` | Agent channel, signed connect, operations and op_ids (copy Foreman's) |
| `Crew.VMs` | VM rows, `Crew.VMs.Server`, VM events |
| `Crew.Images` | Guest images, signatures, mirroring, per-box state |
| `Crew.Caches` | Cache config, tokens, stats |
| `Crew.Logs` | Log files, segments, gap handling, final-log fetch |
| `Crew.Metrics` | Box, VM and job metrics; pruning; bucketed reads (copy Foreman's) |
| `Crew.Usage` | Job and VM minutes per box, repo and shape by UTC day; the daily rollup (§16.6) |
| `Crew.Activity`, `Crew.Audit`, `Crew.Updates`, `Crew.Settings` | Copy Foreman's |

### 9.3 Processes

| Process | What it does |
|---|---|
| `Crew.Scheduler` | Singleton GenServer (§8.3). It snapshots from the database, so a restart loses nothing. |
| `Crew.VMs.Server` | One per VM that isn't `destroyed` (Registry plus DynamicSupervisor, started at boot and at placement). It owns the VM's state machine and timers, generates its JIT config, and holds that config until the VM leaves `requested`, when it drops it. Each transition is written in one transaction with its effects. |
| `CrewWeb.AgentChannel` and `AgentSocket` | Copy Foreman's, including the signed connect and the nonce cache |
| `CrewWeb.HookEndpoint` | §6.2 |

**Oban queues:**

| Queue | Concurrency | Jobs |
|---|---|---|
| `hooks` | 10 | webhook processing |
| `github` | 5 | final job fetch, log fetch, runner GC, enrichment, the schedule tick (every minute, §7.6) |
| `reconcile` | 1 | reconciler, redelivery |
| `maintenance` | 1 | pruning; the usage rollup (`Crew.Usage.Rollup`, hourly at :53, §16.6) |
| `default` | 5 | everything else |

**PubSub topics:**
- `jobs`, `job:<id>`, `run:<id>`
- `vm:<id>`, `vm:<id>:log`
- `boxes`, `box:<id>`
- `queue`, `repo:<id>`

Payloads on shared topics carry ids only. Each LiveView loads and filters
what it may show (§18.3).

### 9.4 Retention

| Data | Kept |
|---|---|
| Jobs, run attempts, VM rows, job and VM events | 90 days (`CREW_JOB_RETENTION_DAYS`). Each job keeps at most 500 guest-sourced `job_events`. |
| Logs | 30 days (`CREW_LOG_RETENTION_DAYS`), and at most `CREW_LOG_MAX_GIB` in total, oldest deleted first |
| `box_metrics`, `vm_metrics`, `cache_stats` | 7 days (copy Foreman's `PruneMetrics`) |
| `usage_days`, `usage_box_days`, `usage_rollups` | Forever: tens of rows a day, and they outlive the job and VM rows they add up (§16.6) |
| Completed agent operations | `CREW_JOB_RETENTION_DAYS` (default 90 days) after finishing. Unfinished operations stay. |
| Webhook deliveries | 7 days |
| Audit log | Forever |

`Crew.Jobs.Prune` (hourly at :27, on `maintenance`) deletes run
attempts, jobs and VM rows a batch at a time, and their events with
them:

- A job's age is when it completed, or for one that never did, its last
  event. A run attempt goes with its jobs, once every one of them is
  past the retention and the attempt hasn't changed for it either: a
  run never shows only some of its jobs, and while one of them is open
  the reconciler, which upserts every job it lists for an attempt
  (§8.8), has none to add back. A job with no run attempt goes on its
  own.
- A VM's age is when it was destroyed. One that isn't destroyed stays,
  and so does one a job that's kept ran on.
- Nothing goes that the usage rollup may still read (§16.6): nothing
  from today or the last 2 closed days, and nothing at all while it has
  older days to fill in, since the oldest rows decide where it fills in
  from.

## 10. Agent and protocol

### 10.1 Structure and state

| Module | Basis | Notes |
|---|---|---|
| `CrewAgent.Connection` | Foreman's `connection.ex` | Slipstream, signed connect, backoff, `wss://` only |
| `CrewAgent.Identity` | Foreman's `identity.ex` | `${CREW_DATA_DIR}/agent/identity.json` (0600) |
| `CrewAgent.Ops` / `Outbox` | Foreman's `ops.ex` / `outbox.ex` | op_id dedup, results resent after reconnect |
| `CrewAgent.Updater` | Foreman's `updater.ex` | Plus darwin and launchd (§20.2) |
| `CrewAgent.HostMetrics` | Foreman's `host_metrics.ex` | Linux `/proc`; darwin via `sysctl`/`vm_stat`/`df` |
| `CrewAgent.Redactor` | Foreman's `redactor.ex` | Drops `jit_config` and guest tokens |
| `CrewAgent.VMs` | new | DynamicSupervisor of `CrewAgent.VM`, one per VM |
| `CrewAgent.GuestAPI` | new | §13.4 |
| `CrewAgent.Images` | new | Download, verify, convert, LRU eviction |
| `CrewAgent.Net` | new | Leases, nft pairs (through `crew-vmctl`) |
| `CrewAgent.Logs` | new | Per-VM log buffer, epochs, acks (§16.2) |
| `CrewAgent.Driver.*` | new | The behaviour; `CloudHypervisor`, `VZ`, `Null` (dev only) |

**All agent state lives under `${CREW_DATA_DIR}`**: `/srv/crew` on Flatcar,
`/Library/Application Support/Crew` on macOS.

| Path | Contents |
|---|---|
| `agent/identity.json` | The ed25519 key (0600) |
| `agent/releases/<version>/`, `agent/current`, `agent/previous`, `agent/update-pending` | Agent releases and update state (Foreman's layout) |
| `agent/env` | Agent configuration (0600) |
| `images/<image_id>/` | `kernel`, `rootfs.ext4` (read-only), `manifest.json`, `manifest.sig` |
| `vms/<vm_id>/` | `vm.json`, `guest.json`, `rootfs.ext4` (the clone), `console.log`, `exited.json`; on Linux `launch.json` and `kernel` until cleanup, which moves `console.log` and `vmm.stderr` in from the jail; on vz `vz.json`, `ctl.sock`, `guest.sock` |
| `jail/` | Each Linux VM's directory, root's: what its VMM is given, and the files systemd and crew-vmctl write for it (§11.3) |
| `cache/` | crew_cache's store (Linux boxes) |

Nothing Crew writes lives on Flatcar's partitions: it's on the data disk,
or on a one-disk `linux-metal` box, partition 10 of the OS disk, which a
reinstall keeps (§12.2). Reinstalling Flatcar (reprovisioning, §12.2)
keeps the box's identity, its agent and its images.

### 10.2 Enrollment

Copy Foreman's flow: an admin creates a single-use join token (32 random
bytes, stored hashed, valid for one hour). The agent generates its keypair
and registers the public key with the token.

- **An unused token can be cancelled** from Add box, so one made by
  mistake, or that may have leaked, can't enroll anything: the page lists
  every token still waiting (name, type, a short fingerprint of its hash,
  expiry, never the token), and shows a new token's fingerprint with it. Hourly, a token past its hour that never
  enrolled a box is deleted, and one that did (kept for its box's disks)
  loses its Tailscale key: none holds a key it can no longer hand out.
- **Enrollment checks the key before the token**, so a bad key says
  nothing about whether a token is still good; an `os` or
  `agent_version` that isn't text is left out.

- **Flatcar boxes:** the control plane renders the Ignition for a join
  token (§12.2). It embeds the join token, the Tailscale auth key, the
  release public key and its fingerprint, plus the GitHub release URLs
  and SHA-256s of the agent and cache tarballs. The `linux-vm` launcher
  fetches it; `linux-metal`, and a
  `linux-vm` box whose VM is built by hand, download it from **Add box**.
  A `linux-metal` token also keeps the box's disks (§12.2), which its
  reprovision Ignition uses too.
- **`mac-vz` boxes:** the Add box page shows the steps (§20.2):
  1. download the darwin tarball from the GitHub release;
  2. verify it with the published key fingerprint;
  3. run `sudo ./install-macos.sh --url …`, which asks for the join token
     (so it's on no command line, or in the shell's history, on the Mac).
- **Capabilities are pinned at enrollment** (§8.3), and the first report
  waits for an admin before the box gets jobs.
- **A join token only makes a new box.** Add box refuses a name that
  belongs to a box already enrolled (or revoked, or retired), and
  enrollment refuses a token whose name a box took meanwhile (and spends
  the name's other tokens, so none fetches a first-boot config): a second
  token would otherwise replace a box's key, and the new key would keep
  its repos' trust (`allowed_boxes`) and its capacity. A box that's
  reinstalled from scratch is revoked and enrolled under a new name.
- **A Linux box names the box it enrolls as.** Its agent sends
  `box_name` (`CREW_BOX_NAME`, written from the name the token was issued
  for: by `crew-worker-enroll` on a native worker, by the Ignition that
  carries the token on a Flatcar box) with the key, and a token issued
  for another name is refused with a 409 before it's claimed, so it
  stays good for its own box; the refusal doesn't say which box that is,
  and counts against the enrollment limit. A Mac's agent sends no name
  (its name can be the hostname), and nothing changes for it.

### 10.3 Commands (control plane → agent)

Every command has an `op_id` (UUID) and is validated by `CrewProtocol` on
both ends. The vocabulary is fixed: there's no generic exec.

| Command | Payload | Effect |
|---|---|---|
| `vm.start` | `vm_id`, `name`, `size` {vcpus, memory_mib, disk_gib, limits}, `image` {id, version, arch, manifest_sha256}, `jit_config` (≤ 16 KiB), `labels`, `deadline` (Unix s), `log_limit_bytes`, `policy` {fork_prs}, optional `strict_registry_cache` | Boot a job VM (§11.2). Idempotent by `vm_id`: a `vm_id` whose directory exists answers `ok` if its VM is alive, and `error: duplicate` if not. |
| `vm.stop` | `vm_id`, `reason`, `force`, `grace_s` (0–300) | Graceful: ask the guest (§13.5), then kill after `grace_s`. Force: kill now. |
| `vm.log.ack` | `vm_id`, `epoch`, `seq` | Lines up to `seq` are stored, so the agent may drop them |
| `vm.log.resend` | `vm_id`, `epoch`, `from_seq` | Resend lines from `from_seq`, or answer `vm.log.gone` |
| `image.prepare` | `image` {id, version, arch, kernel {url, sha256, size}, rootfs {url, sha256, size}, manifest (bytes, base64), signature} | Download, verify, convert (§13.1) |
| `image.remove` | `image_id` | Delete once no VM uses it |
| `cache.config` | `enabled_hosts` (a subset of the compiled list, §15.3), `allowlist`, `parent` {url, token, ca_pem} or null, `rotate_ca` (bool) | Update crew_cache's config (§15.8) |
| `cache.purge` | `scope`: `all`, `host:<host>` or `repo:<host>/<path>` | Purge the cache |
| `box.inventory` | none | Report VMs and images |
| `box.restart` | `boot_id`, `force` (bool) | Reboot the box through `crew-vmctl reboot` (§12.1). It answers `ok` with `already: true` if the box is on another boot. Without `force`, it answers `error: busy` while any VM is live. |
| `cachevm.restart` | `boot_id` | `mac-vz` only: restart the cache VM (§12.1) |
| `agent.update` | as Foreman's | §20.2 |
| `op.cancel` | `target_op_id` | As Foreman's |

### 10.4 Events (agent → control plane)

| Event | Payload | When |
|---|---|---|
| `op.result` | `op_id`, ok / error {code, message} | Every command |
| `vm.state` | `vm_id`, `state` ∈ {booted, runner_listening, job_started, job_finished, job_refused}, `at`, `detail` (≤ 1 KiB) | Transitions the agent or guest observes |
| `vm.exited` | `vm_id`, `reason` ∈ {poweroff, crashed, killed_deadline, killed_stop, killed_disk, boot_failed}, `exit_status`, `uptime_ms`, `cleanup` ok / error, `stalled_flows` (mac-vz, when above 0; §14.3) | The VMM process is gone and cleanup has run |
| `vm.log` | `vm_id`, `epoch`, `seq`, `lines` [{n, t, step_ref, text, truncated}] | Every 250 ms or 64 KiB (§16.2) |
| `vm.log.gone` | `vm_id`, `epoch`, `up_to_seq` | The lines asked for are no longer held |
| `vm.steps` | `vm_id`, `steps` [{ref, name, number, status, started_at, completed_at, conclusion}] (≤ 1000) | At most once a second |
| `vm.metrics` | `vm_id`, `t`, `cpu_pct`, `mem_used_mib`, `mem_total_mib`, `disk_used_mib`, `net_rx_bps`, `net_tx_bps`, `host_cpu_pct`, `host_rss_mib`; from newer guests, `mem_peak_mib`, `oom_kills`, `cpu_pressure_pct`, `mem_pressure_pct`, `mem_full_pressure_pct` | Every 5 s per VM |
| `box.metrics` | Host CPU, memory, swap, load, disk, `vm_area_free_mib`, `cache_used_mib`, `vms_running`, `t` | Every 5 s (Foreman's pattern) |
| `box.capabilities` | §11.1 | On join and on change |
| `box.inventory` | VMs [{vm_id, alive, since, exited: {reason, exit_status, at, cleanup?} or null}], images [{id, state}] | On join and on request |
| `box.reboot` | `required`, `packages` (≤ 50), `boot_id`, `can_restart`, `os_version`, and on `mac-vz` `cache_vm` {required, packages, boot_id} or null | On join and on change (copy Foreman's `box.reboot`) |
| `image.state` | `image_id`, `state` ∈ {downloading, verifying, converting, ready, failed}, `progress`, `error` | During prepare |
| `cache.stats` | Per host: hits, misses, bytes served, bytes stored; evictions; digest mismatches | Every 60 s |

**Rules** (Foreman's, plus caps):
- An agent may only report on its own box's VMs and ops. Anything else is
  refused and logged.
- A `vm.log` message is at most 256 KiB, and a line's `text` at most 64 KiB:
  cut at a UTF-8 boundary, with `truncated: true`.
- Every string field has a stated maximum in `CrewProtocol`. Out-of-range
  values are refused, not clamped, except timestamps, which are clamped to
  the VM's lifetime.

### 10.5 Protocol versions

Copy Foreman's rule: the agent reports its version and protocol version on
join, and the control plane accepts N and N−1, sending new fields only to
agents on N. Upgrade the control plane before the agents.

### 10.6 Join and reconciliation

On join the agent sends `box.capabilities` and `box.inventory`. The control
plane then applies §8.6's inventory rows:
- VMs it knows that are alive are adopted.
- VMs it has as `failed` or `destroyed` that are alive, or alive VMs it
  doesn't know, get `vm.stop force`.
- VMs it had on the box that the inventory doesn't list become `lost` or
  `finished` (§8.6).
- Images: `image.prepare` per §8.3.

### 10.7 VMs survive the agent

Agent updates happen while 6-hour jobs run, so **job VMs are never children
of the agent process:**

- **Linux:** each VM is a transient systemd unit in `crew-jobs.slice`,
  started by `crew-vmctl` (§10.8, §11.3).
- **vz:** each VM's `crew-vz` is a child of `crew-vzd`, a separate
  LaunchDaemon (§11.4).
- **Short commands** (image conversion, `nft` through `crew-vmctl`) run
  under MuonTrap with timeouts, as in Foreman.

**Adoption on agent start, before joining:**
1. Scan `${CREW_DATA_DIR}/vms/*`.
2. For each VM, ask the driver if it's alive (`driver.alive?/1`).
3. **Alive:**
   - re-register its guest API session from `guest.json`;
   - resume its log buffer at `log_seq` with a **new epoch**;
   - resume metrics.
4. **Alive with `payload_fetched = false`:** the JIT config is gone (it was
   only in memory), so stop it and report `vm.exited` (`boot_failed`,
   detail `agent_restart`).
5. **Dead:** run `driver.cleanup/1` and record `exited.json` for the next
   inventory.

**Deadlines** are enforced three times over:
- by the agent's per-VM timer;
- by systemd's `RuntimeMaxSec` (Linux) or the helper's `--deadline`
  (vz) when the agent is down;
- by the control plane's `busy` timeout.

**The updater** (§20.2) waits until no VM is in `starting` (at most 90 s)
before exiting. That keeps the window where a guest could find its payload
gone small.

### 10.8 Privilege (Linux)

**The agent runs as `_crewagent`, not root.** It serves the guest API to
hostile guests, so it holds no root powers. It has write access to
`${CREW_DATA_DIR}` except `jail/` and `cache/`, and sits in the `crewvm`
group.

Root actions go through **`crew-vmctl`**, a small Go binary:
- **Socket-activated** (`crew-vmctl.socket`, `/run/crew/vmctl.sock`, 0660
  `root:_crewagent`), with one JSON request per connection.
- **It accepts only these verbs,** each validated:

| Verb | Arguments | Does |
|---|---|---|
| `start` | `vm_id` | Re-reads `vms/<vm_id>/vm.json` and `launch.json` itself and checks every value is within limits, builds Cloud Hypervisor's configuration from them, the lease and its own paths, checks the packet filter, lays out the VM's jail directory (the clone given to the VM's uid, 0600) and runs the `systemd-run` in §11.3 |
| `stop` | `vm_id`, `force` | `systemctl stop` / `kill --kill-whom=main --signal=SIGKILL crew-vm-<vm_id>` |
| `status` | `vm_id` | Unit active state, main PID, and the exit record once there is one |
| `list` | none | `crew-vm-*` units, and every VM with a jail directory and the lease it recorded |
| `tap-add` / `tap-del` | `lease_index` | Creates or removes `crewt<n>` with its gateway address, owned by the VM's uid; `disable_ipv6=1`, `rp_filter=1` |
| `pair-add` / `pair-del` | `lease_index` | Adds or removes `crewt<n> . <guest ip>` in `@vm_pairs` |
| `nft-verify` | none | Compares the loaded `inet crew` table, and Crew's chains and jumps in the mangle table, with the shipped ruleset |
| `site4` | none | Refills `site4` now (§14.2) |
| `reboot` | `boot_id`, `force` | Checks `boot_id` against `/proc/sys/kernel/random/boot_id`. Without `force`, refuses while any `crew-vm-*` unit is active. Then runs `systemd-run --on-active=5 systemctl reboot`. Refused on a shared host (§5.1) |
| `cleanup` | `vm_id` | Removes the unit, the pair and tap of the lease recorded at start, and the jail directory, idempotently |
| `restart-cache` | none | Restarts `crew-cache.service` (§20.2) |
| `info` | none | crew-vmctl's, Cloud Hypervisor's and systemd's versions, and `can_reboot` (false on a shared host) |

`native/crew-vmctl/README.md` is the full contract: arguments, errors,
the files `start` reads and what it lays out.

- **No verb takes a free-form path, command or argument.**
  `vm_id` must be a UUID and `lease_index` an integer in range.

**Running crew-vmctl under systemd:**
- `crew-agent.service` runs as `User=_crewagent` with `NoNewPrivileges`,
  `ProtectSystem=strict`, `ReadWritePaths=/srv/crew/agent /srv/crew/vms
  /srv/crew/images` and `OOMScoreAdjust=-900`.
- `crew-cache.service` runs as `User=crewcache`.

On macOS the agent runs as `_crewagent` and `crew-vzd` as `_crewvm`. Neither
is root.

## 11. Drivers

### 11.1 The behaviour

```elixir
defmodule CrewAgent.Driver do
  @moduledoc "One kind of host: how this box starts, finds and stops job VMs."

  @type capabilities :: %{
          driver: String.t(),               # "cloud-hypervisor" | "vz" | "null"; "firecracker"
                                            # from a Flatcar box not yet moved (§12.2)
          driver_version: String.t(),
          guest_arch: :x64 | :arm64,
          vcpus: pos_integer(),             # what the driver can give job VMs
          memory_mib: pos_integer(),
          vm_area_mib: pos_integer(),       # size of the clone area (§12.5)
          max_vcpus_per_vm: pos_integer(),
          max_memory_mib_per_vm: pos_integer(),  # the most a VM may boot with
          vmm_overhead_mib: pos_integer(),  # per VM, counted in allocation; on
                                            # Cloud Hypervisor, page tables on top (§8.3)
          features: [String.t()],           # "kvm", "tun", "cgroup2", "rate_limits", ...
          virtualized: boolean(),
          hypervisor_vendor: String.t() | nil,
          firewall_ok: boolean()            # nft verified (Linux); netstack self-test (vz)
        }

  @type spec :: %{
          vm_id: String.t(), vcpus: pos_integer(), memory_mib: pos_integer(),
          disk_gib: pos_integer(), limits: map(),
          image: CrewAgent.Images.prepared(),   # local kernel + rootfs paths
          clone: Path.t(),                      # already cloned (§11.2)
          boot_args: String.t(),
          net: CrewAgent.Net.lease(),
          guest_socket: Path.t() | nil,         # vz: per-VM guest API socket
          deadline: integer(),
          console_log: Path.t()
        }

  @callback capabilities() :: {:ok, capabilities} | {:error, term}
  @callback prepare_image(CrewAgent.Images.downloaded()) ::
              {:ok, CrewAgent.Images.prepared()} | {:error, term}
  @callback start(spec) :: :ok | {:error, term}
  @callback stop(vm_id :: String.t(), force :: boolean) :: :ok | {:error, term}
  @callback alive?(vm_id :: String.t()) :: boolean
  @callback list() :: {:ok, [String.t()]}
  @callback stats(vm_id :: String.t()) :: {:ok, %{cpu_pct: float, rss_mib: integer}} | {:error, term}
  @callback cleanup(vm_id :: String.t()) :: :ok      # idempotent; safe if never started
end
```

**Rules:**
- **The scheduler places on capabilities** (§8.3). The one place it reads
  the driver's name is Cloud Hypervisor's page tables, which it adds per
  VM on top of `vmm_overhead_mib` (§8.3). The other drivers keep a flat
  overhead.
- **Drivers never talk to the control plane.** The agent owns the protocol,
  the guest API, leases, images and logs.
- **A driver's `stats/1` is the host's view** of a VM. The guest's own view
  comes from the guest (§16.5).

### 11.2 Start sequence (agent side)

1. **Validate the spec.** If `usable_image` isn't `ready` here, fail with
   `image_not_ready`.
2. **Create the VM's directory** `vms/<vm_id>/` (0750, group `crewvm`) and
   write `vm.json`: id, name, image, size, deadline, lease index,
   created_at.
3. **Clone the rootfs** (§12.5) to `vms/<vm_id>/rootfs.ext4`.
4. **Allocate a network lease** (`CrewAgent.Net`). On Linux that's
   `tap-add` and `pair-add` through `crew-vmctl`. **If the pair can't be
   added, the start is aborted.**
5. **Create the guest API session:**
   - a token (32 random bytes, base64url) and a session holding the
     payload, log limit and policy;
   - `guest.json` written with sha256(token), the lease, the epoch, and
     `payload_fetched: false`;
   - on vz, the per-VM `guest.sock` created (0660, `_crewagent:crewvm`).
6. **Build the boot args** (§13.3).
7. **`driver.start(spec)`.**
8. **Reply `op.result ok`.**

**On failure** at step 3 or later: run `driver.cleanup/1`, release the
lease and the session, and reply `op.result error`. The control plane then
deletes the runner (§8.6).

### 11.3 Cloud Hypervisor driver

`CrewAgent.Driver.CloudHypervisor`, on every Linux box. Its contract with
crew-vmctl, with the details this section leaves out, is
`native/crew-vmctl/README.md`.

- **The binary:** `cloud-hypervisor`, Cloud Hypervisor's static build from
  its GitHub release, v54.1 on x86_64 and aarch64.
  - x86_64's is the one Foreman pins: its release manifest, at the commit
    `packaging/release/fetch-cloud-hypervisor.sh` names. aarch64's SHA-256
    is in `packaging/release/cloud-hypervisor-aarch64.sha256`. The two
    must name the same version, or the fetch fails.
  - Both Linux agent tarballs carry it in `bin/`. Root installs it into
    `root/<version>/bin` beside crew-vmctl (§20.2), and it runs only from
    `root/current/bin`, through crew-vmctl.
- **Each VM's uid and gid** are `200000 + lease_index`, unique among live
  VMs, with no passwd entries.
- **What the agent writes** in `vms/<vm_id>/`: `vm.json` (§11.2), the
  clone, its own copy of the image's kernel, and `launch.json`, which
  holds only what crew-vmctl can't know itself: the kernel command line
  (§13.3, with the guest's token) and the size's limits (§7.1). It's
  0640, at most 8 KiB, and decoded strictly. crew-vmctl takes the rest
  (vCPUs, memory, paths, the tap and MAC) from `vm.json`, the lease and
  its own paths, and builds Cloud Hypervisor's configuration itself.
- **What crew-vmctl lays out** in `jail/firecracker/<vm_id>/` (the path
  Firecracker's jailer used, kept so the agent and data disks find jails
  where they were), every directory root's:
  - `root/rootfs.ext4` and `root/kernel`, hard links on the same
    filesystem to the clone, given to the VM's uid and gid (0600), and to
    the agent's kernel;
  - `root/vm-config.json`, Cloud Hypervisor's configuration, 0400 and the
    VM's uid's, since its command line holds the token;
  - `lease`, and `console.log` and `vmm.stderr`, empty and the agent's,
    which systemd appends to.
- **The unit** (`crew-vmctl start` runs exactly this; `<bin>` is
  `/srv/crew/root/current/bin`, `<jail>` the VM's jail directory):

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

  **Rules for the unit:**
  - **`crew-jobs.slice`** holds every VM's unit. A Flatcar box's Ignition
    writes it with no CPU or memory limit of its own, since placement
    keeps the host's reserve (§8.3); a native worker's
    (`crew-worker-enroll`) holds the units to the operator's budget.
  - **`MemoryMax`** is the boot size plus the overhead placement counts
    beyond it (48 MiB and the page tables, §8.3), plus 64 MiB.
  - **`CPUQuota`** is one CPU over the size's vCPUs, for the VMM's disk
    and network threads. The vCPU threads can't use more than the size's.
  - **It starts as root with only `CAP_SETUID`, `CAP_SETGID` and
    `CAP_SETPCAP`.** `crew-vmctl cloud-run-as` takes only a lease's ids.
    On one locked thread it sets `no_new_privs`, empties the bounding and
    ambient sets, becomes the lease's uid and gid with `/dev/kvm`'s group
    (refused if that's root's) as its only supplementary group, clears
    every capability set, checks all of it, and execs `crew-vmctl
    cloud-run`. systemd's `User=` would need a passwd entry, which lease
    ids lack, and Flatcar has no `setpriv`.
  - **`cloud-run` runs as the lease and confines itself with Landlock**
    before it starts the VMM: the binary, the kernel, the clone,
    `/dev/kvm`, `/dev/net/tun`, `/dev/urandom`, the tap's `tun_flags`, and
    on arm64 the host's CPU cache topology. Without Landlock there's no
    VM. It starts `cloud-hypervisor --api-socket fd=3 --event-monitor
    fd=4`, sends `vm-config.json` as `vm.create` and `vm.boot` over the
    inherited socket, removes the socket's path, and tells systemd
    `READY=1`. The token is never in `ps`, the unit's properties or the
    journal.
  - **A guest reset ends the VM.** Cloud Hypervisor would boot a guest
    that reboots or panics (`panic=1` reboots it) again on its used disk,
    with a token the agent has already taken back. `cloud-run` kills the
    VMM when its event monitor reports the reset, and exits 0. Otherwise
    it exits with the VMM's status, or 128 plus the signal that ended it.
  - **The unit sees nothing of `/srv/crew`** but its two binaries,
    read-only, and its own jail directory, read-write, whose `root/` is
    read-only but for the clone. Its devices are `/dev/kvm` and
    `/dev/net/tun`, and the standard pseudo-devices `DevicePolicy=closed`
    admits besides (`/dev/null`, `/dev/zero`, `/dev/full`, `/dev/random`,
    `/dev/urandom`); `cloud-run`'s Landlock rules leave the VMM
    `/dev/kvm`, `/dev/net/tun` and `/dev/urandom`.
  - **`ExecStopPost` runs `crew-vmctl exited`,** which writes
    `exited.json` from systemd's result before `--collect` drops the
    unit, so a deadline kill is told from a power-off or a crash even
    when the agent was down.
  - **The console and stderr are in the jail directory,** not
    `vms/<vm_id>/`: systemd opens them as root and follows symlinks, and
    the agent owns `vms/`. `cleanup` moves them into `vms/<vm_id>/`.
- **The VM** (`vm-config.json`):
  - the kernel and the command line;
  - boot and maximum vCPUs, both the size's;
  - the boot size (§8.3) rounded up to a multiple of 2 MiB, without
    transparent huge pages. Most sizes boot with an odd number of MiB,
    and an arm64 guest under nested KVM took 14 s to its first guest API
    request at 2,133 MiB, against 1.9 s at 2,134. Huge pages are off
    because concurrent short-lived jobs can stall on the host's
    compaction when the VMM asks for them;
  - the clone, raw, with direct I/O: the guest has its own page cache,
    and a second copy on the host would be charged to the job's unit. The
    guest mounts it with `nobarrier` (§13.3), since Cloud Hypervisor
    passes every flush on to the host's disk;
  - the lease's tap and MAC, with checksum and segmentation offloads on.
    Cloud Hypervisor leaves them off unless asked, and without them a job
    moves about a tenth of the traffic for nine times the CPU;
  - the size's limits (§7.1), each a token bucket of one second's worth
    refilled every second (a Mbit/s is 125,000 bytes): disk bandwidth and
    IOPS on the disk, network bandwidth on the interface, both ways;
  - Cloud Hypervisor's own Landlock, with the tap's `tun_flags`, and its
    seccomp filters, which are on by default;
  - a serial port on the VMM's stdout, which the unit appends to
    `console.log`, and no virtio console.
- **The console log** (the serial port: `ttyS0` on x86_64, the PL011
  `ttyAMA0` on arm64) is capped:
  - the agent truncates `console.log` beyond 8 MiB, keeping the first 4 MiB
    and a rolling last 4 MiB, and `vmm.stderr` the same way, since a guest
    can make the VMM log;
  - the guest kernel runs with `quiet loglevel=4`;
  - crew-guest never writes job output to the console.
- **Stopping:**
  - graceful stops go through the guest API (§13.5);
  - `force`: `crew-vmctl stop --force`, a SIGKILL to the unit's main
    process, `cloud-run`. systemd then stops the rest of the unit, the
    VMM with it.
- **Capabilities:**

  | Field | Value |
  |---|---|
  | `driver_version` | `cloud-hypervisor <version>, crew-vmctl <version>`, from crew-vmctl's `info` |
  | `vcpus`, `memory_mib` | the host's, or a native worker's budget where that's smaller |
  | `max_vcpus_per_vm` | `vcpus`, at most 32 |
  | `max_memory_mib_per_vm` | the largest boot size that fits (§8.3) |
  | `vmm_overhead_mib` | 48 |

- **A shared host** is a Debian or Ubuntu machine Crew doesn't own, marked
  by `/etc/crew-box/native-worker` (root's; `crew-worker-enroll` writes
  it). The marker selects the shared firewall (§14.2) and makes
  crew-vmctl refuse `reboot`. crew-vmctl's `info` reports `can_reboot`,
  and the agent reports `can_restart` (§12.1) and takes `box.restart` only
  where that's true. The marker doesn't choose the VMM.
- **Requirements** (checked at agent start, and reported as features or as
  `firewall_ok`):
  - `/dev/kvm`
  - cgroup v2
  - tun
  - nftables with the verified `inet crew` table
  - XFS with reflink at `/srv/crew`
  - systemd 252 or newer

  Two more are checked as each VM starts, by `cloud-run-as` and
  `cloud-run`: a `/dev/kvm` owned by a group other than root's, and
  Landlock.

**Before Cloud Hypervisor.** Crew 0.3.3 and earlier ran Flatcar boxes'
VMs under Firecracker (1.17.0 last) and its jailer: the unit's main
process was jailer, which `exec`ed the VMM in a chroot as the lease's
uid (S10), with `--no-api` and the whole configuration in a
Firecracker-format `fc.json`, beside `fc.log` and `fc.metrics`. Native
workers ran Cloud Hypervisor from the start. A Flatcar box that hasn't
been reprovisioned still runs Firecracker on the agent it has (§12.2).

### 11.4 VZ driver

- **`crew-vzd`:**
  - a LaunchDaemon (`/Library/LaunchDaemons/com.crew.vzd.plist`,
    `UserName=_crewvm`, `KeepAlive=true`);
  - the `crew-vz` binary run as `crew-vz daemon`;
  - it owns every job VM's helper process, so VMs outlive agent restarts.
  - **Control socket:** `/Library/Application Support/Crew/vzd.sock`, 0660
    `_crewvm:crewvm`, JSON lines.
  - **Verbs:** `start {vm_id}` (re-reads `vms/<vm_id>/vz.json` and checks
    its paths and limits), `stop {vm_id, force}`, `list`, `status {vm_id}`.
- **The per-VM helper,** `crew-vz run --config vms/<id>/vz.json --deadline <unix>`,
  is crew-vzd's child, one per VM. It:
  - builds a `VZVirtualMachineConfiguration` with:
    - `VZLinuxBootLoader`: the uncompressed arm64 `Image`, the command
      line, no initrd;
    - `cpuCount` and `memorySize` from the spec;
    - `VZVirtioBlockDeviceConfiguration` on the clone;
    - `VZVirtioEntropyDeviceConfiguration`;
    - a virtio console serial port to `console.log` (capped as in §11.3);
    - the network device of §14.3;
  - writes `exited.json` {code, reason, at} before exiting, and refuses to
    start if that file already exists. A relaunch can never reboot a used
    disk.
  - exits 0 on a clean guest stop, 2 on kill, 3 on deadline and 1 on error.
- **Sandboxing:**
  - helpers run as `_crewvm`, which can't read `agent/identity.json`
    (`_crewagent`, 0600);
  - under a `sandbox-exec` profile (`native/crew-vz/sandbox.sb`) that allows
    reading the image, writing only `vms/<vm_id>/`, connecting only to that
    VM's `guest.sock` and to the cache VM's address, and outbound
    connections;
  - spike S3 checks that the profile works with Virtualization.framework,
    and if it doesn't, the helpers run unsandboxed as `_crewvm` and
    security.md says so.
- **Signing:** `crew-vz` is ad-hoc signed in CI with
  `com.apple.security.virtualization` (§20.1). vfkit (§12.3) is Red Hat's
  signed release, pinned by SHA-256. Updates change their code
  signature, so nothing may depend on a stable signing identity. That's
  why the design avoids LaunchAgents and TCC-gated APIs.
- **Local network access** (macOS 15+): LaunchDaemons are exempt from local
  network privacy, and LaunchAgents are not. That's another reason for
  LaunchDaemons only. Spike S3 tests reaching the cache VM after a reboot
  with nobody logged in.
- **Capabilities on vz:**

  | Field | Value |
  |---|---|
  | `vcpus` | physical cores − `CREW_VZ_HOST_RESERVE_VCPUS` (default 2) |
  | `memory_mib` | physical memory − `CREW_VZ_HOST_RESERVE_MIB` (default 8192) − the memory of every vfkit VM on this Mac (read from their `hostvm/<name>.conf`) |
  | `vm_area_mib` | `CREW_VZ_VM_AREA_GIB` (default 400) × 1024. Capped at 80% of the volume's free space at agent start. |
  | `max_vcpus_per_vm` | `vcpus` |
  | `max_memory_mib_per_vm` | the framework's maximum |
  | `vmm_overhead_mib` | 128 |

### 11.5 Null driver (dev and test only)

`CrewAgent.Driver.Null` runs `crew_guest` as a local OS process against a
stub runner script. That makes the control plane, scheduler, protocol and
UI buildable without KVM.

- It's compiled only when `Mix.env() in [:dev, :test]`.
- A `:prod` release refuses it.
- The control plane refuses agents that report it unless `CREW_DEV=1`.

### 11.6 Driver conformance suite

The suite lives in `apps/crew_agent/test/conformance/` (tag
`:conformance`). It runs against `cloud-hypervisor` on a Linux host with
KVM (`native/crew-vmctl/kvm/run.sh --conformance`, x86_64 or aarch64; in
CI once a GitHub-hosted runner has KVM, S10), and against `vz` on a Mac
before each release. Every driver must pass every item. Its runs under
Firecracker, before Linux boxes moved, are in `docs/architecture.md`.

**Boot and sizing**
1. Boots the current image. crew-guest fetches its payload within 60 s.
2. `nproc` equals the size's vCPUs, and `MemTotal` is within 64 MiB of its
   memory.
3. The root filesystem is `disk_gib` and writable.

**Things the guest must be able to do**

4. From the guest:
   - resolve and reach `https://github.com`;
   - pull `public.ecr.aws/docker/library/alpine:3.22` twice (the second
     pull is a cache hit in `cache.stats`);
   - `docker run --rm alpine true`;
   - `docker buildx build` on the `docker-container` driver
     `FROM public.ecr.aws/docker/library/alpine:3.22`;
   - `kind create cluster`;
   - a Node `fetch('https://ghcr.io/v2/')` and a Python
     `requests.get('https://ghcr.io/v2/')`, both with the image's default
     settings (§15.4);
   - pull a private GHCR image after `docker login` with a test token. The
     cache stores nothing for it, and the test asserts this on the store.

**Things the guest must not be able to reach**

5. The guest can't reach:
   - the uplink gateway, or any address in `blocked4` or `site4` (§14.2);
   - the site's public IP on a port the test router forwards;
   - another job VM on the same box;
   - the host VM or Mac on any address, except `10.199.0.1` on the four
     service ports;
   - the tailnet;
   - `169.254.169.254`;
   - anything over IPv6 beyond its own loopback.

   It also can't:
   - spoof another VM's address (packets are dropped before conntrack);
   - exceed 2048 tracked connections.

**Payload and stopping**

6. A second payload fetch gets 410. Another VM's token is refused.
7. A graceful `stop` powers the guest off within 10 s, through the guest
   API. `force` kills it within 2 s. Both are tested on x86_64 and arm64.

**Cleanup and survival**

8. After `cleanup/1`: no process, unit or launchd entry, tap, nft element,
   jail directory or VM directory is left.
9. Restart the agent mid-job: the VM is adopted, and logs continue with a
   new epoch and no loss after the ack point.
10. A VM past its deadline is killed while the agent is down.
11. Twenty concurrent starts all boot. Report p50 and p95 to runner
    listening.

**Hostile guests**

12. A guest that writes 100 MiB to its console leaves `console.log` at or
    under 8 MiB. A guest that floods `/v1/log`, `/v1/steps` and `/v1/state`
    is throttled (§13.4), and the control plane receives at most the
    capped rates.

## 12. Host VMs and Flatcar

### 12.1 Flatcar

- **Version:** Flatcar Container Linux, stable channel. A Crew release
  pins only the **first-boot version** in `images/flatcar/VERSION`, with
  its SHA-512 digests from Flatcar's signed `DIGESTS` files and its
  `/usr` verity hash. The launchers install that version, and Flatcar
  keeps the box current after that.
- **Verification:** Crew's release verifies the first-boot image against
  Flatcar's image-signing key, and records the digests in the release
  manifest. Later updates are Flatcar's own signed payloads, which
  update-engine verifies before applying.

**OS updates copy Foreman's model:** Flatcar downloads and applies updates
by itself, and nothing reboots a box on its own.
- **Flatcar's settings:**
  - `update-engine.service` runs as shipped, against Flatcar's update
    server. It writes each update to the other `/usr` partition, and the
    update takes effect on the next boot.
  - `/etc/flatcar/update.conf` sets `REBOOT_STRATEGY=off`, so
    `locksmithd` never reboots the box.
- **Flagging a pending update** (copy Foreman's `flatcar-update-check`):
  - `crew-flatcar-update.timer` runs every minute, as
    `/bin/sh /etc/crew-box/flatcar-update-check`.
  - When `update_engine_client -status` reports
    `UPDATE_STATUS_UPDATED_NEED_REBOOT`, it writes `/run/reboot-required`
    and adds `flatcar-<NEW_VERSION>` to `/run/reboot-required.pkgs`.
- **The Tailscale sysext** updates the same way (copy Foreman's
  `update-sysexts.sh`, Tailscale only):
  - `crew-sysext-update.timer` runs daily;
  - it runs `systemd-sysupdate -C tailscale update` against the bakery
    config in `/etc/sysupdate.tailscale.d`;
  - it flags a new version as `tailscale-<version>` in the same files.
- **The agent reports it** in `box.reboot` (§10.4): whether a reboot is
  required, the flagged packages, the kernel's boot ID, and whether the
  box can be rebooted from Crew (`can_restart`: crew-vmctl's `can_reboot`,
  true on a Flatcar box and false on a native worker's shared host, whose
  reboots are its operator's). The box page offers **Reboot** only where
  it's true.
- **Reboots are always started by an admin,** with **Reboot** on the box
  page. For a CI box that means drain first, then reboot:
  1. The control plane sets `reboot_requested_at` and drains the box.
     Draining means no new placements. Running and idle VMs follow the
     drain rules of §8.5: idle runners are reaped, and busy jobs run
     to completion.
  2. When the box reports no live VMs in `box.inventory`, the control
     plane sends `box.restart` with the boot ID it last saw.
  3. The agent passes the request to `crew-vmctl reboot` (§10.8). That
     verb checks the boot ID, refuses if any `crew-vm-*` unit is still
     active, and schedules `systemctl reboot` 5 s later, so the agent
     has time to answer.
  4. The box comes back on a new boot ID and rejoins. The control plane
     then clears `reboot_requested_at`, and clears the drain only if the
     reboot set it.
- **Reboot now** skips the wait. It stops the box's VMs with
  `vm.stop force` and then reboots. Confirming it shows how many jobs
  will fail, and it's audit-logged.
- **A resent `box.restart`** after the reboot finds a different boot ID
  and answers `ok` with `already: true`. It never reboots twice.
- **Host VMs:** when a Mac cache VM reboots, vfkit exits and launchd
  starts it again (§12.3). On `linux-vm`, QEMU reboots in place.
- **Reviewing an update:** the box page shows the pending Flatcar version
  with a link to its release notes on flatcar.org. The admin reads them
  before clicking **Reboot**, in the same way they review any other
  upstream bump.
- **Rollback:** if a new version fails to boot, Flatcar's GRUB falls back
  to the previous `/usr` partition by itself. A box that comes back on the
  old version reports it, and the box page shows "the update was rolled
  back".
- **Reprovisioning** (§12.2) is for recovery (a broken OS disk, or a box
  far behind) and for moving a Flatcar box from Firecracker to Cloud
  Hypervisor, once. It isn't how a box gets updates.

**The M1's service VM and cache VM** run the same update and flag units,
but they have no agent:
- **The service VM:**
  - The flag is bind-mounted read-only into the control plane
    container, which shows "service VM needs a reboot" on **Admin →
    Boxes**.
  - **Reboot** there writes `/run/crew-host/restart`, which a root
    `crew-host-restart.path` in the VM watches (Foreman's path-unit
    pattern).
  - The control plane is down for about a minute. Agents reconnect, and
    VMs survive (§10.7).
- **The cache VM:**
  - Its management endpoint gets a read-only `GET /host`, which returns
    `reboot_required`, `packages` and `boot_id`. The vz agent reports
    them as the M1 box's `cache_vm` entry in `box.reboot`.
  - **Reboot** on the M1's box page drains the `mac-vz` box first. Then
    the agent writes `/Library/Application Support/Crew/run/restart-cachevm`.
  - A root LaunchDaemon, `com.crew.hostvm-restart`, watches that path
    with `WatchPaths`. It runs `crew-box restart --role cache`, which
    makes vfkit power the guest off cleanly while launchd starts it
    again.
  - The drain clears once the cache VM answers `GET /host` with a new
    boot ID.
- **macOS updates** on the Macs themselves are outside Crew.

**Also on every box:**

- `docker.socket`, `docker.service` and `containerd.service` are masked.
  Docker's iptables rules would break VM forwarding.
- Sysctls:
  - `net.ipv4.ip_forward=1`
  - `net.ipv6.conf.all.forwarding=0`
  - `net.ipv6.conf.default.accept_ra=0`
  - `user.max_user_namespaces=0` (the host VM needs none)
  - `vm.swappiness=0`
  - `net.netfilter.nf_conntrack_max=262144`

### 12.2 Ignition

**Add box** asks for:
- a name (DNS label, ≤ 40)
- the type (`linux-metal` or `linux-vm`)
- a Tailscale auth key, only when there's no Tailscale OAuth client (§5.3)
- for `linux-metal`, its disks: **one disk** (the default), or a
  **separate data disk**. Both ask for the OS disk, which goes into the
  `flatcar-install` command, as a `/dev/disk/by-id/…` link: the page
  says to find it with `ls -l /dev/disk/by-id/` in Flatcar's live image,
  which can number the disks differently from one boot to the next. A
  separate data disk asks for that device too (e.g. `/dev/sdb`), another
  disk than the OS disk. With separate disks the install command uses
  `lsblk` in the live image to check the OS disk against the data device
  and its backing devices before running `flatcar-install`. The VM
  launchers always give the data disk as `/dev/vdb`.
- an optional break-glass SSH key

It creates the join token and shows the release-key fingerprint, which
the admin compares with the one in Crew's README and release notes
(§20.2). Then:
- **`linux-vm`:** it shows the launcher's one command (§12.3).
  The launcher fetches the Ignition itself.
- **`linux-metal`:** it offers the Ignition for download, and the
  `flatcar-install -d <OS disk>` command.
- **`linux-vm`, built by hand:** where the launcher can't run (a TrueNAS
  SCALE host, whose OS image blocks `apt`), it also offers the Ignition
  for a VM the admin makes: host CPU passthrough, UEFI, and two VirtIO
  disks, the OS disk at `/dev/vda` (`flatcar-install -d /dev/vda`) and
  the data disk at `/dev/vdb`, as the launcher's VM has them. The box
  enrolls as `linux-vm`, so it's placed as the nested box it is rather
  than as `linux-metal`.

**`POST /agent/flatcar/ignition`** (copy Foreman's) takes `join_token`,
`arch` and optional `ssh_keys[]`, and returns the Ignition with an
`X-Crew-Box: <name>` header. A bad token counts against the enrollment
rate limit. The control plane renders `images/flatcar/box.bu.eex`
(Butane) to Ignition. CI runs `ignition-validate` on the rendered
configs for every box type, as Foreman's does.

**Flatcar quirks the units must handle** (all found by Foreman's e2e
runs):
- **`/etc` is mounted `noexec`.** No unit executes a file under `/etc`
  directly: scripts there run as `/bin/sh /etc/…`, and everything else
  runs from `/srv/crew/agent/current` or, for what root runs,
  `/srv/crew/root/current`.
- **`/dev/console` is only the last console** (under QEMU, a VGA screen
  nobody watches). First-boot progress goes to every console in
  `/proc/consoles`, prefixed `crew-box: `, and to the journal. The
  launchers follow the serial log for those lines and print them.

**Units and files:**

| Unit or file | What it does |
|---|---|
| `srv-crew.mount` | The data disk at `/srv/crew`, by its label (by its by-id link on a one-disk box). A oneshot `crew-format-data.service` runs first, ordered `Before=srv-crew.mount`, and runs `mkfs.xfs -m reflink=1` only if the disk has no filesystem (on a one-disk box, only on its first boot; below). |
| `/etc/systemd/network/00-crew.network` | `[Match] Name=crewt* crew0`, `[Link] Unmanaged=yes` |
| `crew-net.service` | `crew-vmctl net-up`, from `/srv/crew/root/current/bin`: creates the `crew0` dummy interface with `10.199.0.1/32`, then loads the release's ruleset (§14.2) once at boot, and `site4`. It's never reloaded on a timer. |
| `crew-provision.service` | Oneshot, `Restart=on-failure`, runs `/bin/sh /etc/crew-box/provision.sh` (copy Foreman's `provision.sh`): joins the tailnet with the key file and deletes it, waits for `${CREW_URL}/healthz`, then starts `crew-agent-install.service`. After enrollment it deletes `/etc/crew-box/provision.env` and `/oem/config.ign`, and prints `crew-box: enrolled`. |
| `crew-agent-install.service` | Oneshot, idempotent, `RequiresMountsFor=/srv/crew`. If `/srv/crew/agent/current` is missing, it runs `agent-install.sh`: downloads the agent and cache tarballs from the GitHub release URLs in `release.env`, checks their SHA-256 **and** their ed25519 signatures against the release key embedded in the Ignition, installs them, and writes `/srv/crew/agent/env` (0600). |
| `crew-agent-upgrade.service` | Oneshot, on every boot but the first (it needs an installed agent, and no `provision.env`; without a `release.env`, when the control plane had no release for the box, it only puts back a stopped move), ordered before the agent, crew-net, crew-cache and root's units. Runs the same `agent-install.sh`, which installs the Ignition's release only when it's newer than the installed agent and not below root's version floor (`root/version-floor`, §20.2), so never a downgrade. The floor is recorded before anything moves, so a move that stopped part way is the same release at the next boot. Both halves go in place and are synced, then `root/current` moves and `agent/current` last; then it sets `CREW_DRIVER=cloud-hypervisor` in the existing `agent/env`, leaving the rest of it alone (the next boot does, if the move stopped first, and only for an installed release that has Cloud Hypervisor). A download is retried for up to five minutes while the network comes up, and a 404 isn't. A move that fails puts `root/current` back on the agent's release, so the box starts on the pair it had; `crew-box-status` says so on the consoles, and the next boot tries the same release again. Before `root/current` moves, `root/moving` names the release the move started from and the one it moves to; the next boot's run reads it before anything else and puts back a move a power cut stopped between the two links, whatever release the Ignition then brings, before the agent starts; `ExecStopPost` runs the same check (`agent-install.sh reconcile`), so a run that was killed is put back in the same boot. `crew-root-units` runs it once more before it starts anything. A finished move (once the data disk is synced), a first install, a run that finds the agent on the Ignition's release, or `crew-root-install` installing any update writes `/etc/crew-box/release-applied` and syncs it, and a run that finds it never moves the box, so a later allowed downgrade isn't undone by a reboot; putting a move back removes a record that names its target. |
| `crew-agent.service`, `crew-agent-rollback.service` | Copy Foreman's, as `_crewagent` (§10.8) |
| `crew-vmctl.socket`, `crew-vmctl@.service` | §10.8 |
| `crew-jobs.slice` | Where crew-vmctl starts every VM's unit (§11.3). `MemorySwapMax=0` and no CPU or memory limit: placement keeps the host's reserve (§8.3). |
| `crew-cache.service` | Runs as `crewcache` with `AmbientCapabilities=CAP_NET_BIND_SERVICE`, `OOMScoreAdjust=-900`, `RequiresMountsFor=/srv/crew` |
| Tailscale sysext + `tailscaled.service` | The sysext from Flatcar's bakery, pinned by digest (copy Foreman's). `crew-provision` runs `tailscale up --auth-key=file:… --advertise-tags=tag:crew-box --hostname=crew-<box>`. |
| `crew-clock-sync.timer` | Every 10 s, `ConditionVirtualization=apple`, so only on VZ (copy Foreman's `clock-sync.sh`). A VZ guest's clock stops while the Mac sleeps, and the control plane refuses an agent more than 60 s off; the emulated RTC follows the Mac's clock, so it sets the time from `/sys/class/rtc/rtc0/since_epoch` when they differ by more than 2 s. |
| `/etc/crew-box/provision.env` | `CREW_URL`, `CREW_JOIN_TOKEN`, `CREW_BOX_NAME` (0600) |
| `/etc/crew-box/release.env` | The release to install: its version and target, the tarballs' URLs, SHA-256s and signatures, the agent's socket URL and the release key. In every provision Ignition, and in a reprovision Ignition when the control plane has a release for the arch. Nothing in it is secret. |
| Users | `_crewagent`, `crewcache`, `crewvm` (group). The `core` user only gets the break-glass SSH key and the launcher's own key (§12.3). |

**The join token and Tailscale key in the Ignition** are single-use, and the
join token expires after an hour. If the box isn't booted within the hour,
generate a new token. On a Mac and on bare metal, Flatcar keeps the
Ignition in the OEM partition; `crew-provision` deletes it there once the
box has enrolled, so neither secret outlives enrollment on disk.

**One disk (`linux-metal`, #140):** `/srv/crew` is partition 10 of the
OS disk.
- **The Ignition adds it.** A `storage.disks` entry for the OS disk,
  `wipeTable: false`, adds partition 10 (`crew-data`) at a fixed
  `startMiB: 32768`, to the end of the disk. The fixed start doesn't
  depend on Flatcar's image, which ends around 8.5 GB and can change
  between the version a box was added on and the one a reprovision
  installs.
- **ROOT grows up to it.** The Ignition leaves partition 9 alone.
  Flatcar's `extend-filesystems` runs `cgpt resize` on every boot, which
  grows ROOT up to the next partition and ext4 with it: about 26 GiB for
  the journal and `/etc`. Resizing ROOT in the Ignition would leave its
  ext4 at 1.75 GiB, since `extend-filesystems` only grows a filesystem
  when its own `cgpt resize` moved the partition's end (flatcar/Flatcar#462).
- **The OS disk is a by-id link.** The Ignition partitions the disk it
  names at first boot, and `/dev/nvme0n1` in the live image can be
  `/dev/nvme1n1` in the installed system. Not a partition's link, and
  not device mapper's, md's or LVM's, whose partitions aren't the link's
  `-part10`. Flatcar's initrd has no stable
  boot-disk link like Fedora CoreOS's `coreos-boot-disk`. The data
  device is that link's `-part10`, which `srv-crew.mount` mounts too: a
  data disk left from a box added with one has the `crew-data` label as
  well.
- **A first boot formats it, whatever is on it.** The partition outlives
  `flatcar-install`, so a machine added again would otherwise come back
  as the box it was, with its identity and Tailscale node. The provision
  Ignition writes `/etc/crew-box/fresh-data` (0600), and
  `format-data.sh --partition` wipes the partition (`wipefs -a`), formats
  it, and deletes the marker.
- **The filesystem stops 16 MiB short of the disk's end**
  (`mkfs.xfs -d size=`), which `flatcar-install` zeroes (the last
  512 KiB) before it writes the image.
- **It needs a disk of at least 128 GiB** (a drive sold as 128 GB is
  119 GiB). Under that, first boot fails with a `crew-box:` line saying
  so: past the first 32 GiB, it barely holds one `crew-m` VM.
- **Nothing after the first boot formats it.** Without the marker, a
  partition with no `crew-data` filesystem fails the boot with a
  `crew-box:` line saying the box has to be added again.

**Reprovision Ignition:** the box page offers a version with no join token
and no Tailscale key, for OS-disk replacement. It mounts the existing data
disk and starts the installed agent.
- It brings a release this control plane has for the arch
  (`release.env`), if it has one, and the box page names it: for a box
  still on Firecracker the newest, and for one already on Cloud
  Hypervisor the release it follows (its pin, or the newest; §20.2).
  `crew-agent-upgrade` moves the box onto it at boot when it's newer than
  the agent's and not below root's version floor. It never takes a box
  back: `release.env` stays on the OS disk while the box updates itself
  past it.
- On a one-disk box, it carries the same `storage.disks` entry and no
  marker. Ignition adds partition 10 back at the same start without
  touching what's on it, and the box comes back with its data.
- **Only that Ignition keeps a one-disk box's data.** `flatcar-install`
  writes the image's own partition table, without partition 10. Booted
  with any other config, nothing adds it back, `extend-filesystems`
  grows ROOT to the end of the disk, and `resize2fs` writes over the old
  XFS. The box page says so.
- The disks are the ones on the token that enrolled the box last.
- The box page shows the OS disk the box was added with in its
  `flatcar-install` command, and takes another. A box added before the
  OS disk was asked for can still download its Ignition. Its install
  command appears once the operator enters the OS disk's by-id path.
- Tailscale state lives on the data disk (`/srv/crew/tailscale`), so the
  node keeps its identity.
- On `linux-vm`, `crew-box reimage <file>` (§12.3) applies
  it. A `linux-vm` box built by hand installs it from Flatcar's live
  image instead (`flatcar-install -d /dev/vda`).
- **In place,** on `linux-metal` or a `linux-vm` built by hand, without
  the live image: copy the file to the box and run `sudo flatcar-reset
  --ignition-file <file> --keep-paths '/etc/ssh/ssh_host_.*' && sudo
  systemctl reboot`. At the next boot Flatcar's initrd empties the root
  filesystem but for the SSH host keys, a new machine id makes it a first
  boot, and Ignition runs with the file. Crew's data isn't on that
  filesystem. The box stays on the Flatcar version it runs. Not for a
  launcher's VM: the launcher gives it its own Ignition, which wins, so
  it's reimaged instead.

**Moving a box from Firecracker to Cloud Hypervisor** is a reprovision
whose Ignition brings a release that runs Cloud Hypervisor.
- `agent-install.sh` installs the release and its root half (crew-vmctl
  and Cloud Hypervisor; the old release's Firecracker and jailer stay
  behind in its own `root/<version>`), removes `previous` (that release
  can't run on the box as it's now set up), and rewrites `CREW_DRIVER`.
  An agent that still reads `CREW_DRIVER=firecracker` loads it as
  `cloud-hypervisor`.
- The box keeps its data, name, identity and tailnet node. VMs the
  reboot ended are found dead and cleaned up, jailer's jails with them,
  and their leases freed. Jobs running at the reboot are lost, so drain
  the box first.
- Its next report says `cloud-hypervisor`, and a changed driver waits for
  an admin to accept it (§8.3) before the box gets jobs.
- **Until it moves,** the control plane sends the box no agent updates,
  and refuses a pin: its agent refuses a release without Firecracker,
  which releases no longer carry, and its OS disk's scripts would install
  Firecracker's root half. Its page says it needs reprovisioning, and
  Deployment lists it. It keeps taking jobs on the release it has.
- **Nothing takes it back.** An older release's reprovision Ignition
  brings no release, and its install script leaves an installed agent
  alone; the current script installs nothing older than the installed
  agent or root's version floor; and the agent's updater refuses a
  release without `bin/cloud-hypervisor`.
- [Operator steps](setup/upgrading.md#move-a-flatcar-box-from-firecracker-to-cloud-hypervisor)

### 12.3 Launchers

Both launchers copy Foreman's (`priv/agent/vm.sh` and `priv/agent/mac.sh`
in ntodd/foreman#132), which were tested end to end on an i7-12700 and an
M4 Max. The control plane serves them at `/agent/linux-vm.sh` and
`/agent/mac-cache-vm.sh`, built from the running release, with the pinned
Flatcar version and its digests filled in. Each is one command:

```sh
curl -fsSL https://crew.<tailnet>.ts.net/agent/linux-vm.sh | sudo sh -s
curl -fsSL https://crew.<tailnet>.ts.net/agent/mac-cache-vm.sh   | sudo sh -s -- --role cache --token-file F
```

The join token never goes on a command line, where anyone on the host
could read it (`ps`) during the minutes the box takes to boot and
enroll, or in the shell's history. `linux-vm.sh` and `install-macos.sh`
ask for it on the terminal, with echo off, or read `--token-file`;
`install-macos.sh` hands it to `mac-cache-vm.sh` in a 0600 file it
removes however the launcher ends. The Ignition fetch on Add box asks
for it too, and gives it to curl on stdin. Both give it to curl as a file
(`--data-urlencode join_token@…`), not an argument. `--token` is still
taken, for older instructions.

**Shared behaviour:**
- **Options:** `--cpus N`, `--memory GiB`, `--disk GiB` (OS disk,
  default 12), `--data GiB` (data disk, Linux default 200, minimum 100; Mac cache default 100, minimum 20). Both
  disks are sparse files.
- **A bad token fails before anything is downloaded**, and a failed first
  install leaves nothing behind. The launcher fetches the Ignition first,
  passing the Linux architecture when applicable and the public half of an SSH key it generates for
  `crew-box ssh`.
- **Flatcar** is downloaded from `<arch>-usr/<version>` on Flatcar's
  stable release server and checked against SHA-512 digests from the
  release's signed `DIGESTS` files, which the Crew release pins.
- **Running it again** updates the launcher in place and keeps the box
  and its disks. `--cpus` and `--memory` then apply from the next start.
- **It prints the box's `crew-box: ` lines** from the serial log until
  `crew-box: enrolled` (worker) or `crew-box: cache ready` (cache), or gives up after 10 minutes and says how to
  watch it. `crew-box reimage` waits up to 40 minutes, since the boot
  may move the agent to a new release first, and says so once after 10.
- **`crew-box`** manages the box afterwards: `status`, `start`, `stop`,
  `restart`, `ssh`, `logs`, `reimage <ignition>` and `uninstall --yes`.
  `reimage` is for recovery and for the move to Cloud Hypervisor
  (§12.1, §12.2). It stops the box, writes a fresh
  OS disk from the release's first-boot Flatcar, stages the given
  Ignition the same way as a first install, and starts the box. The
  data disk is untouched, and Flatcar then updates itself.

**`linux-vm`** (`docs/setup/linux-host-vm.md`). Copy Foreman's `vm.sh`:
- **Needs** systemd and `/dev/kvm` with nested virtualization on
  (`/sys/module/kvm_{intel,amd}/parameters/nested` is `Y` or `1`). It
  refuses otherwise and prints the `modprobe` option to set. On Debian
  and Ubuntu it installs `qemu-system-x86` (or `qemu-system-arm`),
  `ovmf` (or `qemu-efi-aarch64`) and `bzip2` if missing.
- **`crew-box.service`** runs QEMU as the `crew-box` user (in the `kvm`
  group) with `Restart=always`, sandboxed with `ProtectSystem=strict`,
  `ProtectHome=true`, `PrivateTmp=true`, the `ProtectKernel*`,
  `ProtectControlGroups`, `ProtectClock` and `ProtectHostname` options,
  and empty `CapabilityBoundingSet` and `AmbientCapabilities`. State is in
  `/var/lib/crew-box` (0700).
- **QEMU:**
  - `-nodefaults -no-user-config -display none -cpu host -smp N -m M`;
  - OVMF as read-only pflash, plus a writable EFI variable store;
  - each disk as `virtio-blk-pci` with its own iothread,
    `num-queues=<cpus>`, `cache=none`, `discard=unmap`,
    `detect-zeroes=unmap` and `aio=io_uring`. The launcher probes
    io_uring first and falls back to `aio=threads`. (Foreman measured
    random writes 9% below the host's with io_uring and multi-queue,
    against 27% without.)
  - user-mode networking, `ipv6=off`, with only
    `hostfwd=tcp:127.0.0.1:<ssh_port>-:22` (default 2222) for
    `crew-box ssh`; `virtio-net-pci` with a fixed MAC;
  - `virtio-rng-pci`, and `virtio-balloon-pci,free-page-reporting=on` so
    memory the box frees goes back to the host;
  - the serial console to `serial.log`;
  - the Ignition through
    `-fw_cfg name=opt/org.flatcar-linux/config,file=<path>`. The image
    isn't touched.
- **The gateway, `10.0.2.2`, is the host's loopback.** Job VMs can't
  reach it, since `10.0.0.0/8` is in `blocked4` (§14.2), and the cache
  only uses QEMU's DNS at `10.0.2.3`. The conformance suite (§11.6) checks
  from a job VM that a listener on the host's `127.0.0.1` can't be
  reached.

**The mac-vz cache VM.** The launcher boots Flatcar with vfkit:
- **vfkit** v0.6.4 (crc-org/vfkit), Red Hat's signed universal release
  with the virtualization entitlement, downloaded from its GitHub release
  and checked against a SHA-256 pinned in the Crew release. It's built on
  Code-Hex/vz, the same binding as `crew-vz`. A vfkit bump gets the same
  upstream review as any other pin (§20.4).
- **launchd, unlike Foreman's:** Foreman runs its Mac box as a LaunchAgent
  in the user's login session. A CI box has to come back after a power
  cut with nobody logged in, so Crew installs a LaunchDaemon per VM,
  `/Library/LaunchDaemons/com.crew.hostvm.<name>.plist`, run as root
  until S3 shows `_crewvm` works. State is in
  `/Library/Application Support/Crew/hostvm/<name>/` (root, 0700). The
  plist copies Foreman's: `RunAtLoad`, `KeepAlive=true`,
  `ThrottleInterval=5`, `ExitTimeOut=60`, `ProcessType=Interactive`.
- **vfkit's arguments:**
  - `--cpus`, `--memory`;
  - `--bootloader efi,variable-store=<dir>/efi-vars[,create]`;
  - `--device virtio-blk,path=<dir>/os.img` and
    `--device virtio-blk,path=<dir>/data.img`;
  - `--device virtio-net,nat,mac=<fixed>`;
  - `--device virtio-serial,logFilePath=<dir>/serial.log` (the previous
    boot's is kept as `serial.log.1`);
  - `--device virtio-rng`;
  - `--restful-uri unix://<dir>/rest.sock`, which `crew-box status`
    reads.
- **Getting the Ignition in.** vfkit's `--ignition` needs vsock in the
  initrd, which Flatcar's doesn't have, and the OEM partition is btrfs,
  which macOS can't write. So, as in Foreman, a prep boot stages it:
  1. vfkit boots the image's own kernel directly (`--kernel`, an empty
     `--initrd`, 2 vCPUs, 2 GiB) with the OS disk and a read-only ISO
     made by `hdiutil makehybrid` holding the Ignition and `prep.sh`;
  2. the command line mounts `/usr` by its verity hash and runs
     `systemd.run=/usr/bin/sh /run/crewcfg/prep.sh` with
     `systemd.run_success_action=poweroff` and
     `systemd.run_failure_action=poweroff`;
  3. `prep.sh` runs `flatcar-reset --ignition-file`, adds
     `console=hvc0` to `/oem/grub.cfg`, syncs, and prints
     `crew-box: config staged`;
  4. the launcher waits up to 180 s for that line, then deletes the ISO
     and boots the box normally with EFI. The prep boot takes about 9 s.
- **Writing the OS disk:** `bunzip2 | dd conv=sparse`, then a second
  `dd conv=sparse` file to file, then `truncate`. APFS fills in most of a
  file written slowly from a pipe (5.2 GB for 0.9 GB of data); the
  second copy keeps the holes.
- **Reboots:** VZ can't reboot a guest. vfkit exits and launchd starts it
  again. On SIGTERM (unload, shutdown) vfkit asks the guest to power off,
  within the plist's `ExitTimeOut`.
- **Addresses:** the darwin agent on the M1 reads the cache VM's address
  from `/var/db/dhcpd_leases` by its MAC every 10 s, and writes it to
  `/Library/Application Support/Crew/hostvm/cachevm.ip`, which §15.6
  uses.
- **Sleep:** a Mac that sleeps pauses its VMs, and its jobs lose GitHub.
  The box reports `sleep_disabled` from `pmset -g` (`sleep` is 0), and
  the box page warns when it isn't. The docs tell the admin to run
  `sudo pmset -a sleep 0`; the installer doesn't change power settings
  itself.
- **The service VM's Butane** (`service.bu.eex`) runs:
  - Docker, plus the control plane compose project (copy Foreman's
    `docker/compose.yml`, with 4001 published);
  - the parent cache (`crew-cache.service` in parent mode, §15.7);
  - Tailscale;
  - `crew-update` (copy `foreman-update`, §20.3).
- **The cache VM's Butane** (`cachevm.bu.eex`) runs `crew-cache.service`
  in box mode for the `mac-vz` box, plus Tailscale (for the management
  endpoint), and nothing else.
- **`install-macos.sh`** on the M1 installs the cache VM and service VM
  with this same launcher code (`--role cache|service`), then the
  `mac-vz` box itself (§11).

### 12.4 Disks

| Disk | Contents |
|---|---|
| OS disk | Flatcar (partitions 1 to 9) plus `/etc` from Ignition. Crew writes nothing else there, except on a one-disk `linux-metal` box, whose data disk is partition 10, from 32 GiB to the end (§12.2). |
| Data disk (`/srv/crew`, XFS `reflink=1`) | Three XFS project quotas: `vms/` + `jail/` (the **clone area**, `vm_area_mib` = the quota), `cache/` (`CREW_CACHE_MAX_GIB`, default 25% of the disk), and `agent/` + `images/` (the rest). One area filling up can't starve the others. |

### 12.5 Clones and the disk watchdog

**Cloning a rootfs:**
- **Linux:** `cp --reflink=always images/<id>/rootfs.ext4 vms/<vm>/rootfs.ext4`,
  then `truncate -s <disk_gib>G`. Fails if reflink isn't supported: there's
  never a full copy.
- **macOS:** `clonefile(2)`, then `truncate`.
- **The guest grows the filesystem online** at boot (§13.5).

**The disk watchdog** (in the agent) runs every 10 s:
- **Clone area under 10% free:** report it, so placement stops (the
  scheduler reads `vm_area_free_mib`).
- **Under 5%:** kill the running VM whose clone has grown most
  (`st_blocks` × 512, the allocated size), and report `vm.exited`
  `killed_disk`. Repeat every 10 s until it's back above 5%.
- **The image area under 10% free:** evict unused images, first the
  ones the box can't boot (an x86-64 image without a PVH entry), then
  least recently used first, never the box's usable or default image.
- **The cache** evicts within its own quota (§15.3).

## 13. Guest image and guest contract

### 13.1 Guest image

The image is built in Crew's CI on a release tag, per arch (x86_64 and
aarch64), on runners of that arch.

**Inputs, all pinned:**

| Input | How it's pinned and checked |
|---|---|
| Base | `ubuntu:24.04` by digest, exported to a root filesystem |
| Ubuntu packages | from `snapshot.ubuntu.com` at the timestamp in `images/guest/packages.lock` |
| Docker Engine | Docker's apt repo, key fingerprint checked, exact versions (`docker-ce=5:<ver>`, `containerd.io=<ver>`, buildx, compose) |
| PostgreSQL clients | PGDG, key fingerprint checked, exact versions (17 and 18) |
| `actions/runner` | GitHub's release, SHA-256 checked |
| Playwright browsers | SHA-256 pinned, as `docker-runners/runners/base` does today. On arm64 only Playwright's own Chromium, because Chrome for Testing has no linux-arm64 build. |
| Kernel | kernel.org 6.18.y LTS (a guest series Firecracker supports, which boxes not yet moved to Cloud Hypervisor still need). The tarball's `.sign` is verified and its SHA-256 pinned. |

**The build fails** if any package resolves to a version other than the one
in `packages.lock`, and the release notes include the lock's diff.

**Packages** (exact list in `images/guest/packages.txt`):
- systemd, systemd-sysv, udev, dbus, systemd-logind, iproute2, kmod
- the base set from `runners/base`: ca-certificates, curl, git, git-lfs,
  jq, build-essential, the archivers, python3, locales, tini, etc.
- Playwright's system libraries
- the union of the per-repo images: Ruby and Erlang native deps, inotify-tools,
  the FFmpeg/x264/FDK AAC dev libraries, ffmpeg, poppler-utils, shellcheck
- `cloud-guest-utils` and `e2fsprogs`

**Services:**
- masked: apt-daily, apt-daily-upgrade, unattended-upgrades,
  `systemd-networkd-wait-online`, motd-news;
- `docker.service` and `containerd.service` are installed but disabled.
  crew-guest starts them after writing their config.

**The user:** `runner` (uid 1001), with passwordless sudo, in the `docker`
group, as on GitHub's runners.

**The runner:**
- `/home/runner/actions-runner`
- `.env` contains `ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/crew/hooks/job-started`
  (§19.5) and the variables in §13.5.
- **The tool cache** is `/opt/hostedtoolcache`, owned by `runner`, with
  `RUNNER_TOOL_CACHE` and `AGENT_TOOLSDIRECTORY` in `.env` pointing at it,
  as on GitHub's runners. `setup-ruby` and `setup-python` only install
  their prebuilt builds there.

**crew-guest:** the release at `/opt/crew-guest`, plus
`crew-guest.service`.

**The kernel** (`images/guest/kernel/<arch>.config`):
- **CI checks:**
  - moby's `contrib/check-config.sh` must report no missing "Generally
    Necessary" items;
  - a Crew list must be present: `IP_PNP`, `VIRTIO_MMIO`, `VIRTIO_PCI`,
    `VIRTIO_BLK`, `VIRTIO_NET`, `HW_RANDOM_VIRTIO`, `NFT_COMPAT`,
    `NETFILTER_XT_MATCH_ADDRTYPE`, `NETFILTER_XT_MATCH_CONNTRACK`,
    `IP_NF_NAT`, `IP_NF_FILTER`, `IP_NF_TARGET_MASQUERADE`, `BPF_SYSCALL`,
    `CGROUP_BPF`, `USER_NS`, `SECCOMP_FILTER`, `BINFMT_MISC`, `FUSE_FS`,
    `TUN`, `VXLAN`, `OVERLAY_FS`, `BRIDGE`, `VETH`, `EXT4_FS`;
  - on x86_64 also `PVH`, the entry point Cloud Hypervisor boots
    `vmlinux` through, and `SERIO_I8042` and `KEYBOARD_ATKBD`, for
    Firecracker x86's ctrl-alt-del;
  - on arm64 also `INPUT_EVDEV`, `KEYBOARD_GPIO` and `GPIO_PL061`, for
    the power button.
- **Output:** `vmlinux` on x86_64; an uncompressed `Image` on arm64.
  Cloud Hypervisor boots both, VZ the `Image`, and Firecracker both on a
  box not yet moved.
- **One image for both Linux VMMs.** It keeps what Firecracker needs
  (virtio-mmio, the i8042 keyboard, `reboot=k` handling in crew-guest)
  for as long as a box may still run it (§27).
- **`CONFIG_VIRTIO_BALLOON` off.**

**The root filesystem:** `rootfs.ext4`, built with
`mkfs.ext4 -L crewroot -O ^has_journal -d <tree>`, then `e2fsck -f`.

**Artifacts per arch:**
- `crew-guest-<version>-<arch>.manifest.json`, containing:
  - version and arch;
  - the kernel's and rootfs's SHA-256 and sizes;
  - `runner_version`, `docker_version`;
  - the hash of `packages.lock`;
  - `disable_update: true`.
- `.kernel`
- `.rootfs.ext4.zst`
- `.manifest.sig`: ed25519 over the manifest file's exact bytes, with the
  release key.
- **CI fails** if the compressed rootfs is over 2 GiB, so it fits a GitHub
  release asset.

**Images on boxes:** §8.3 (usable and default) and §20.4 (rollout).
`image.prepare`:
1. downloads from the control plane, which mirrors the release assets as
   Foreman does for agents;
2. verifies the signature over the manifest, and the SHA-256s of what it
   downloaded against the manifest;
3. decompresses;
4. sets `rootfs.ext4` to 0444;
5. reports `ready`.

The agent keeps the usable and default images, plus the newest other one.

**Runner version freshness:** GitHub stops giving jobs to runners too far
behind the latest `actions/runner` release. Spike S9 records the window.
- The control plane checks the latest release daily.
- The Images page warns at 14 days behind and alerts at 21.
- Releases bump the runner (§20.4).

### 13.2 Guest network

- **`eth0`:** a static IPv4 address from the kernel's `ip=` argument:
  `<guest>/30`, gateway `<gw>`.
- **IPv6:** on for loopback (`::1`, which some software needs), with
  `net.ipv6.conf.eth0.disable_ipv6=1` set by crew-guest. The host side
  drops all IPv6 from VMs anyway (§14).
- **DNS:** `/etc/resolv.conf` is `nameserver 10.199.0.1`, written by
  crew-guest before anything else starts.
- **Docker** in the guest keeps its defaults (172.17.0.0/16 and up). Crew's
  ranges, `10.199.0.0/16` and `10.200.0.0/16`, don't overlap them.

### 13.3 Boot args

| Arch, driver | Command line |
|---|---|
| x86_64, cloud-hypervisor | `console=ttyS0 panic=1 quiet loglevel=4 net.ifnames=0` |
| arm64, cloud-hypervisor | `console=ttyAMA0 panic=1 quiet loglevel=4 net.ifnames=0` |
| arm64, vz | `console=hvc0 panic=1 quiet loglevel=4` |

All of them add:

```
swiotlb=4096
root=/dev/vda rw rootfstype=ext4
ip=<guest>::<gw>:255.255.255.252::eth0:off
crew.vm=<vm_id> crew.token=<token> crew.api=http://10.199.0.1:7777
```

- **Cloud Hypervisor's serial port** is an 8250 UART on x86_64 (`ttyS0`)
  and a PL011 on arm64 (`ttyAMA0`).
- **`net.ifnames=0`:** its NIC is virtio over PCI on both arches, which
  the kernel would name by slot. This keeps it `eth0`, the name `ip=`
  gives.
- **`swiotlb=4096`** holds the bounce buffer to 8 MiB: virtio needs none,
  and what the kernel keeps is counted in `CrewProtocol.GuestMemory`
  (§8.3).
- **`rootflags=nobarrier`**, after `rootfstype=ext4`, on Cloud Hypervisor
  only: a job's `fsync` doesn't wait for the host's disk, which the VM's
  clone won't outlive (§11.3).
- **A Flatcar box still on Firecracker** boots its guests with its own
  release's arguments: `console=ttyS0 reboot=k panic=1 pci=off quiet
  loglevel=4` on x86_64, and `console=ttyS0 panic=1 quiet loglevel=4` on
  arm64, where Firecracker's serial port is an 8250 too.

**The token on the command line is readable inside the guest**
(`/proc/cmdline`). That's acceptable:
- the guest is single-tenant (everything in it is the job, which has root
  anyway);
- the token only reaches this VM's own guest API session;
- the payload is served only once.

### 13.4 Guest API

`CrewAgent.GuestAPI` is a Bandit endpoint in the unprivileged agent.
**Nothing from the guest is trusted.** The job has root and can replace
crew-guest.

**Where it listens:**
- **Linux boxes:** `10.199.0.1:7777`, bound to that address only.
  The source address must be the VM's lease address, and the token must
  belong to that lease's VM.
- **vz boxes:** one Unix socket per VM (`vms/<vm_id>/guest.sock`).
  `crew-vz` forwards the guest's `10.199.0.1:7777` traffic to it as raw
  bytes, so the socket identifies the VM, and the token must match it.

**Auth:** `Authorization: Bearer <token>`. Unknown or mismatched tokens get
401, at most 10 a minute per source, then the source is dropped for 60 s.

**Connections:** at most 4 at once per VM, a 10 s read timeout, a 5 s
header timeout.

| Method, path | Body | Response | Limits |
|---|---|---|---|
| `GET /v1/payload` | none | `{jit_config, ca_pem, mirrors, strict_registry_cache, policy: {fork_prs, repo_full_name}, size, labels}` | **Once**. Afterwards 410, recorded as `vm.state` detail `payload_refetch`. A strict start requires the guest header `X-Crew-Strict-Registry-Cache: 1`. Otherwise the agent returns 412 and withholds the payload. |
| `POST /v1/state` | `{state, at, detail}` | 204, or `{"stop": true}` once a stop is requested | Each state once, forward only, at most 20 per VM. `job_refused` is allowed after `job_started`. |
| `POST /v1/steps` | `{steps: [...]}` (≤ 1000, ≤ 256 KiB) | 204 or `{"stop": true}` | At most 2 a second. The agent forwards at most 1 `vm.steps` a second, coalesced. |
| `POST /v1/log` | NDJSON lines `{t, step_ref, text}` | 204, 413, 422 or `{"stop": true}` | ≤ 10,000 lines and ≤ 1 MiB per request; ≤ 8 requests and ≤ 24,000 lines a second. Over 10,000 lines: 422, nothing added. The VM's total is capped at `log_limit_bytes` (default 100 MiB). Past it: 413, and the agent appends a single truncation marker. |
| `POST /v1/metrics` | `{t, cpu_pct, mem_used_mib, mem_total_mib, disk_used_mib, net_rx_bytes, net_tx_bytes}`, and optionally `{mem_peak_mib, oom_kills, cpu_some_us, mem_some_us, mem_full_us}` | 204 or `{"stop": true}` | At most 1 every 2 s |
| `GET /v1/control` | none | Long poll (≤ 30 s): `{"stop": true}` or 204 | 1 open at a time |

**Validation** is `CrewProtocol.Guest`:
- unknown fields are dropped;
- strings are capped;
- `step_ref` must match `^[a-zA-Z0-9_-]{1,64}$`;
- timestamps are clamped to the VM's lifetime.

**Trust:**
- **Guest data is shown, never trusted for decisions.** Lifecycle comes from
  the VMM (the agent), and job truth from GitHub.
- **Three guest signals do affect lifecycle,** and a lying guest only hurts
  its own VM with them:
  - `runner_listening` (booted → idle; the VM is still reaped if no job
    links);
  - `job_finished` (30 s grace, then stop);
  - `job_refused` (§19.5).

### 13.5 crew-guest

- **What it is:** `apps/crew_guest`, an Elixir release with ERTS bundled,
  at `/opt/crew-guest`.
- **How it starts:** `crew-guest.service` (`Type=notify`), ordered before
  Docker. It runs the BEAM with `+S 1:1 +A 1 +sbwt none`.
- **Start-up cost:** spike S7 measures it, with a target of ≤ 300 ms.

**Sequence:**
1. Parse `crew.*` from `/proc/cmdline`.
2. Write `/etc/resolv.conf` and disable IPv6 on `eth0`.
3. `resize2fs /dev/vda` in the background. Docker waits for it.
4. `GET /v1/payload`, retried every 200 ms for 60 s. On failure, power off.
5. **Install the cache CA** (§15.4):
   - write it to `/usr/local/share/ca-certificates/crew-cache.crt`;
   - run `update-ca-certificates`;
   - write `/etc/environment` and `/etc/profile.d/crew-ca.sh` with
     `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`,
     `NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/crew-cache.crt`,
     `REQUESTS_CA_BUNDLE`, `CURL_CA_BUNDLE`;
   - write `/home/runner/actions-runner/.env` entries for the same
     variables.
6. **Configure Docker:**
   - set the Docker log driver to `local`. With mirrors enabled, write
     the per-registry `hosts.toml` files and configure the default
     runtime to supply them and the public CA to nested Docker daemons.
   - write `/etc/buildkit/buildkitd.toml` with the mirrors and CA.
     Buildx uses it by default for new container builders.
   - start `containerd` and `docker`.
7. **Check the JIT config:** decode it, and refuse to start (reporting
   `boot_failed` detail `update_not_disabled`) unless its `.runner`
   settings have `DisableUpdate: true` (spike S9; the control plane sets
   it, §6.3). The runner must never self-update in a VM.
8. **Start the runner:**
   - write the JIT config to `/run/crew/jit` (0600, `runner`);
   - start `run.sh` with `ACTIONS_RUNNER_INPUT_JITCONFIG` as `runner`, from a
     tiny wrapper that deletes the file once the runner has read it;
   - supervise the runner process through a Port.
9. **Report** (§16.2): `runner_listening` when the runner prints
   `Listening for Jobs`, `job_started` when the worker starts, then steps
   and log lines.
10. **Metrics:** every 5 s from `/proc/stat`, `/proc/meminfo`, `statfs /`,
    `/proc/net/dev`, `/proc/vmstat` (the OOM kill count) and
    `/proc/pressure` (stall totals). Memory is also read every second, and
    each post carries the most used since the last (`mem_peak_mib`). Posts
    go from their own process, one at a time, so a slow one doesn't hold
    up the reads. A reading that fails is left out; none can crash the
    metrics process.
11. **Control:** keep a `GET /v1/control` long poll open. On
    `{"stop": true}`, from there or from any response: send `SIGTERM` to the
    runner, flush logs for up to 10 s, then `systemctl poweroff`.
12. **When the runner exits:** report `job_finished` with its exit code,
    flush (≤ 10 s), and `systemctl poweroff`.

**Ending the VM:** under Cloud Hypervisor, `systemctl poweroff` ends it
on both arches. A reboot or a panic ends it too: `cloud-run` kills the VMM
when the guest resets (§11.3). Under Firecracker on x86_64 (a box not yet
moved), read `systemctl reboot` for `systemctl poweroff` throughout:
Firecracker x86 has no poweroff (the guest only halts and the VM keeps
running), and `reboot=k` turns the guest's reboot into Firecracker
exiting. crew-guest reboots whenever its command line has `reboot=k`,
and powers off otherwise.

**When the guest API can't be reached:**
- crew-guest buffers up to 16 MiB of logs, steps and states, retrying every
  0.5–5 s, for up to 15 minutes;
- states are kept until they're delivered or the guest powers off;
- logs are dropped oldest first past the buffer, with a marker line.

**Fallbacks for a graceful stop:**
- logind `HandlePowerKey=poweroff` (VZ's `requestStop`, and Firecracker
  arm64's power button);
- `ctrl-alt-del.target` → `reboot.target` (Firecracker x86, which ends
  the VM on a reboot).

Crew's Cloud Hypervisor driver presses neither: a graceful stop there is
the guest API's alone, and then the forced one.

## 14. Networking and isolation

### 14.1 Addresses (per box)

| Range | Use |
|---|---|
| `10.199.0.1/32` on `crew0` (dummy) | The service address: guest API `:7777`, cache `:443` and `:80` (`/healthz` only), DNS `:53` (UDP and TCP). Every service binds to this address only. |
| `10.200.0.0/16` | VM links: one /30 per lease (`.1` gateway on the tap, `.2` guest). 16,384 leases. |

Both ranges are configurable (`CREW_SERVICE_IP`, `CREW_VM_NET`). The agent
refuses to start if either overlaps the host VM's addresses or routes.

### 14.2 Linux boxes

Every Linux box, whichever VMM runs its VMs. `native/crew-vmctl/README.md`
records where the shipped ruleset differs from the text below.

**Taps:**
- one per VM, `crewt<lease_index>`, created by `crew-vmctl tap-add`;
- owned by the VM's uid;
- `<gw>/30` on it;
- `disable_ipv6=1` and `rp_filter=1`;
- systemd-networkd never manages it (§12.2);
- taps aren't bridged.

**The nftables ruleset:** `etc/nft.conf`, shipped in the agent tarball and
loaded once at boot by `crew-net.service`. `$UPLINK` is filled in at load
time.
- **Rules match interfaces statically** (`"crewt*"`). The only set the
  agent changes at runtime is `vm_pairs`, through `crew-vmctl`, and an
  empty `vm_pairs` drops everything from VMs. It fails closed.
- **The agent checks the loaded table** (`crew-vmctl nft-verify`) at start
  and every 60 s. On a mismatch it reports `firewall_ok: false`, which
  makes the box ineligible (§8.3).

```
table inet crew {
  set vm_pairs  { type ifname . ipv4_addr; }                       # crewt<n> . guest ip
  set blocked4  { type ipv4_addr; flags interval;
                  elements = { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8,
                               169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24,
                               192.0.2.0/24, 192.168.0.0/16, 198.18.0.0/15,
                               198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4,
                               240.0.0.0/4, 255.255.255.255/32 } }
  set site4     { type ipv4_addr; flags interval; }               # filled by crew-net (below)
  set ct_new    { type ipv4_addr; flags dynamic; size 65536; }

  chain pre {                                   # before conntrack
    type filter hook prerouting priority raw; policy accept;
    iifname "crewt*" meta nfproto ipv6 drop
    iifname "crewt*" meta l4proto != { tcp, udp, icmp } drop
    iifname "crewt*" iifname . ip saddr != @vm_pairs drop          # anti-spoofing, fail-closed
    iifname "crewt*" accept
    iifname "lo" accept
    ip daddr { 10.199.0.1, 10.200.0.0/16 } drop                    # Crew ranges: VMs only
  }

  chain input {
    type filter hook input priority filter; policy accept;
    iifname "crewt*" ct state new add @ct_new { ip saddr ct count over 2048 } drop
    iifname "crewt*" ip daddr 10.199.0.1 tcp dport { 53, 80, 443, 7777 } accept
    iifname "crewt*" ip daddr 10.199.0.1 udp dport 53 accept
    iifname "crewt*" icmp type { echo-request } limit rate 10/second accept
    iifname "crewt*" drop                                           # nothing else on the host VM
  }

  chain forward {
    type filter hook forward priority filter; policy drop;
    iifname "crewt*" ct state new add @ct_new { ip saddr ct count over 2048 } drop
    iifname "crewt*" ip daddr @blocked4 drop                        # LAN, tailnet, metadata, VMs
    iifname "crewt*" ip daddr @site4 drop                           # this site's own addresses
    iifname "crewt*" oifname $UPLINK accept
    oifname "crewt*" ct state established,related accept
  }

  chain post {
    type nat hook postrouting priority srcnat;
    iifname "crewt*" oifname $UPLINK masquerade
  }
}
```

**How the rules are applied:**
- **CI checks the ruleset:** it runs `nft -c -f etc/nft.conf` (after
  filling in `$UPLINK`) on both architectures, and conformance item 5 tests
  its behaviour.
- **Anti-spoofing runs before conntrack,** at the raw prerouting hook, so a
  spoofed packet can't match another VM's established flow. `rp_filter` on
  each tap is a second check.
- **`site4`** blocks hairpin access to the site:
  - `crew-net` fills it at boot and every 10 minutes (its only periodic
    action, an atomic set flush and refill in one `nft -f` transaction);
  - it holds:
    - the uplink's connected subnets;
    - the site's public egress IPv4, which the control plane reports to the
      agent from the address the agent's connection came from, seen
      through the tailnet as the node's endpoint (spike S12 confirms where
      that comes from);
    - the admin's `CREW_EXTRA_BLOCKED` list (comma-separated CIDRs).
- **Forward accepts only new or established traffic from `crewt*` to
  `$UPLINK`,** and replies back to `crewt*`. VM-to-VM traffic is dropped
  three ways: there's no bridge, the destination is in `blocked4`, and only
  `$UPLINK` is accepted as an output.
- **The connection cap** of 2048 tracked connections per VM applies to
  traffic both to the host VM and through it. With
  `nf_conntrack_max=262144`, one VM can't exhaust the table for the
  others. On Flatcar it's `xt_connlimit` in iptables-nft's mangle table,
  which Crew shares (Tailscale keeps connmarks there): Crew owns its
  `CREW-*` chains and the first rules of mangle's `INPUT` and `FORWARD`,
  and `nft-verify` checks those and nothing else in that table
  (`docs/architecture.md`).
- **IPv6 from VMs** is dropped at prerouting, which covers Router
  Advertisements and Neighbour Discovery too. Taps have `disable_ipv6=1`
  and the host has `accept_ra=0`.
- **On a shared host** (a native worker, §11.3) the forward hook is the
  host's too. crew-net adds one rule to Crew's forward chain, accepting
  traffic that neither comes from nor goes to a `crewt*` tap, so the
  host's own forwarding passes; the host's other base chains still
  apply to it. In the mangle table Crew's chains and jumps sit beside the
  host's own policies. `nft-verify` holds the box to that variant. VMs'
  traffic meets the same rules as on a Flatcar box.

### 14.3 vz boxes

Virtualization.framework's NAT puts every VM on one shared subnet, so job
VMs don't use it. Instead, each `crew-vz` helper:

- **Attaches the VM** with `VZFileHandleNetworkDeviceAttachment` (a
  socketpair), and runs a **userspace network stack** on the other end
  (gVisor's `tcpip` netstack, vendored). Every VM gets its own network,
  with no layer 2 path to anything else.
- **Gives the guest the same `/30` view** (gateway `.1`, guest `.2`), with
  the lease from the agent. It answers ARP only for the gateway, and drops
  IPv6 and anything that isn't TCP, UDP or ICMP echo.
- **Handles `10.199.0.1`:**
  - `:7777` → the VM's `guest.sock`, forwarding bytes only;
  - `:53`, `:80`, `:443` → the cache VM (§15.6), at the address in
    `hostvm/cachevm.ip`.
- **Dials everything else itself** (outbound TCP and UDP, as the Mac), and
  refuses with RST or ICMP unreachable when either:
  - the destination is in `blocked4`, or in the `site4` list (pushed by the
    agent), **checked on the actual address dialled**; or
  - the VM already has 2048 connections open.
- **Resets a TCP flow whose bytes for the guest go nowhere for 30 s,**
  with a RST, so the client sees an error and retries instead of waiting
  until the job's timeout. That's either:
  - the guest silent: bytes are waiting on an acknowledgement (or its
    window is closed), and it sends nothing on the flow; or
  - the helper's own sender stuck: bytes are queued and the guest's
    window is open, none are acknowledged, and no retransmission timer fires, whatever the guest
    sends meanwhile. Two gVisor bugs did this (`native/patches`).

  Idle flows, and guests that aren't reading but answer window probes, are
  left alone; the remote side is the macOS kernel's. The retransmission
  timeout toward the guest is capped at 2.5 s and gVisor's own give-up,
  which sends no RST, is pushed past the reset. Each reset is counted
  (`stalled_flows`) and logged with the guest's TCP state; the final
  counters go into `vz-exited.json`. A VM's count, when it isn't 0, goes
  to the control plane in `vm.exited`, and again in the inventory's
  `exited`: the activity feed announces it once, and the box's page adds
  up the last 7 days. An agent sends it only to a control plane whose join
  reply has `stalled_flows`.
- **Performance:** spike S4 sets the floor at ≥ 1 Gbit/s for `docker pull`.
- **This is the vz driver's isolation boundary** (§19.4 #7), and
  conformance item 5 is its acceptance test.

### 14.4 What a job VM can reach

| Destination | Allowed |
|---|---|
| Public IPv4 internet, except this site's own addresses | Yes |
| `10.199.0.1` TCP 53, 80, 443, 7777 and UDP 53 | Yes |
| ICMP echo to `10.199.0.1` | Yes (rate-limited) |
| Anything else on the host VM or Mac | No |
| Other job VMs | No |
| LAN, tailnet, link-local, cloud metadata, the site's public IP | No |
| IPv6 (other than the guest's own loopback) | No |

## 15. Registry cache

### 15.1 Approach

Docker's `registry-mirrors` setting only covers Docker Hub, and Crew's
workflows pull from ECR Public, GHCR and others. **Spike S8 decides between
two designs.**

**Design A, mirrors (preferred if S8 passes):**
- dockerd in the guest uses per-registry mirrors through the containerd
  image store's `hosts.toml`. S8 tests both `/etc/docker/certs.d/<host>/hosts.toml`
  and `/etc/containerd/certs.d/<host>/hosts.toml`.
- The cache serves `https://10.199.0.1/v2/<upstream-host>/<repo>/…` with a
  certificate for `10.199.0.1` signed by the per-box CA.
- There's no DNS interception, so nothing else in the guest is affected.
- The guest supplies mirror settings to standard Docker-in-Docker
  containers, systemd containers with a volume at `/var/lib/docker`,
  and Buildx container builders. Independent clients such
  as kind's containerd and Helm use their own registry configuration.
- **Admin → Caches → Registry fallback** can require the cache for new VMs.
  With this enabled, a cache refusal or outage fails the pull. Docker
  sends unknown registry names to a refused cache path and permits a
  local registry at `localhost:5000`. Standard Buildx container builders
  can reach only the cache and loopback for daemon-side HTTP(S), including
  remote contexts and cache exports. This setting defaults to off.

**Design B, interception (the fallback):**
- the guest's DNS resolves the intercepted hostnames to `10.199.0.1`;
- the cache terminates TLS for those names with the per-box CA (§15.4);
- other clients in the guest must trust that CA, which crew-guest sets up
  (§13.5 step 5), and conformance item 4 tests.

Everything below applies to both designs, except where it's marked.

### 15.2 crew_cache

`apps/crew_cache` is an Elixir release that runs as `crewcache`. It has
four parts:

1. **`CrewCache.DNS`:** a UDP and TCP resolver on `10.199.0.1:53`.
   - **Upstreams:** `CREW_DNS_UPSTREAMS` (default `1.1.1.1, 9.9.9.9`). It
     never uses the host VM's resolver, which could be a LAN router or
     MagicDNS.
   - **Design B only:** it answers A records for the intercepted hostnames
     with `10.199.0.1`, and AAAA for them with an empty answer.
   - **It refuses** (REFUSED):
     - `ANY` queries and zone transfers;
     - names under `.local`, `.lan`, `.internal`, `.home.arpa`,
       `.ts.net` and `.localhost`;
     - reverse lookups in private ranges.
   - **It strips** any answer record inside `blocked4` or `site4`, except
     for intercepted names.
   - **It** randomises transaction ids and source ports, caches by TTL
     (capped at 300 s, at most 5000 entries), and limits each VM to 100
     queries a second.
   - It uses `:inet_dns`.
2. **`CrewCache.Registry`:** HTTPS on `10.199.0.1:443`.
   - **Design A:** one certificate for `10.199.0.1`.
   - **Design B:** a certificate per intercepted hostname, chosen by SNI.
     The `Host` header must equal the SNI name, or the request gets 421.
   - Plain HTTP on `:80` only answers `/healthz`.
3. **`CrewCache.Store`:** a content-addressed blob store
   (`cache/blobs/sha256/<2>/<64>`), with an SQLite index (`exqlite`): size,
   last access, upstream host, repository.
4. **`CrewCache.Mgmt`:** management on `127.0.0.1:7780` (box mode on Linux),
   or on the cache VM's tailnet address with a bearer token (§15.6).

### 15.3 Hosts, the allowlist and request handling

**The list of hosts Crew knows** is compiled into the signed crew_cache
release (`CrewCache.Hosts`), with each host's upstream and its anonymous
token realm:

| Hostname (and Design A path prefix) | Upstream | Anonymous token realm |
|---|---|---|
| `registry-1.docker.io` (`docker.io`) | `registry-1.docker.io` | `auth.docker.io/token` |
| `ghcr.io` | `ghcr.io` | `ghcr.io/token` |
| `public.ecr.aws` | `public.ecr.aws` | `public.ecr.aws/token` |
| `quay.io` | `quay.io` | `quay.io/v2/auth` |
| `registry.k8s.io` | `registry.k8s.io` | none (anonymous) |
| `mcr.microsoft.com` | `mcr.microsoft.com` | none |
| `gcr.io` | `gcr.io` | `gcr.io/v2/token` |

**What admins can change:**
- **`cache.config` can only enable a subset of this list** (`enabled_hosts`)
  and edit the **cacheable allowlist**.
- **Upstreams can't be overridden,** and hosts can't be added at runtime.
  Adding a host means a Crew release.
- **The allowlist** is `<host>/<repository glob>` entries, for public
  images only.
  - Defaults: `registry-1.docker.io/library/*`,
    `public.ecr.aws/docker/library/*`, `ghcr.io/actions/*`,
    `mcr.microsoft.com/*`, `registry-1.docker.io/hexpm/elixir`,
    `quay.io/coreos/ignition-validate`, and `registry-1.docker.io/moby/buildkit`
    (the default Buildx builder image). The control-plane upgrade
    adds the last three entries to installations using the previous
    default list. For a customized list, enable the two registry hosts
    and add the desired entries under **Admin → Caches**.
  - When an admin adds an entry, the Caches page checks that it's public by
    fetching a manifest through the anonymous flow. If that's denied, the
    entry is refused.

**Request handling** (route patterns from the OCI distribution spec):

| Request | Allowlisted repo | Not allowlisted |
|---|---|---|
| `GET/HEAD /v2/` | **Passed through to the upstream** (so clients see the real auth challenge and `docker login` really logs in) | Passed through |
| `GET/HEAD /v2/<repo>/manifests/<digest>` | The store, or an anonymous upstream fetch: verify the digest, store, serve | Passed through |
| `GET/HEAD /v2/<repo>/manifests/<tag>` | An anonymous upstream HEAD for the digest, every time (with a 60 s micro-cache keyed on `(host, repo, tag, normalised Accept)`), then served by digest from the store. `Content-Type` and `Docker-Content-Digest` are returned as the upstream sent them. | Passed through |
| `GET/HEAD /v2/<repo>/blobs/<digest>` | The store, or an anonymous upstream fetch that follows redirects, streams to the client and a temp file at once, and commits only if the SHA-256 matches | Passed through |
| Anything else (`/token`, uploads, `PUT`/`POST`/`PATCH`/`DELETE`, catalog, tag lists, referrers) | Passed through | Passed through |

**How allowlisted repos are fetched:**
- **The client's `Authorization` is ignored.** The cache fetches as its own
  anonymous client: it implements the bearer-token challenge flow against
  the host's realm, and caches anonymous tokens until they expire.
- **If the anonymous fetch fails** (any non-2xx, e.g. a private repo under
  an allowlisted glob), the original request is passed through with its
  credentials, and nothing is stored.

**Passing through** means a streaming reverse proxy to the real upstream,
over TLS verified against the system trust store:
- headers go through unchanged in both directions;
- nothing is stored;
- the cache resolves the upstream (and every redirect target) itself, and
  refuses to connect to `blocked4` or `site4` addresses.

**Limits:**
- the store's quota is `CREW_CACHE_MAX_GIB` (§12.4);
- past 95% full, it evicts least recently accessed blobs down to 85%;
- a digest mismatch is a 502 and a counter;
- identical concurrent upstream fetches are coalesced, with one connection
  pool per host.

### 15.4 TLS and the CA (per box)

**The chain:**
1. On first start, crew_cache creates a **root** key (ECDSA P-256), a root
   certificate valid for 10 years, and an **intermediate** signed by it.
2. **The intermediate** carries a critical Name Constraints extension:
   - **permitted:** the enabled intercepted hostnames (Design B), or the
     `10.199.0.1` IP (Design A);
   - **excluded:** the IP ranges `0.0.0.0/0` and `::/0` (Design B), or all
     DNS names (Design A).
3. **The root key is destroyed** immediately. Only the intermediate key is
   kept (`cache/ca/`, 0600, `crewcache`).
4. **Leaf certificates** are valid for 30 days, regenerated daily, and
   signed by the intermediate.

**What guests get:**
- the **root** certificate, in their payload, as the trust anchor;
- the intermediate is sent in each TLS handshake.

Name constraints on a non-root certificate are enforced by Go, OpenSSL,
rustls and the JDK alike. With the root key gone, nothing else can ever be
signed under that root.

**Rotation:** **Rotate CA** on the Caches page, and any change to the
enabled hosts, regenerates the whole chain. VMs started afterwards get the
new root.

### 15.5 What the cache must never do

- Store, or serve from the store, anything fetched with client
  credentials.
- Resolve a tag through the parent cache, or through anything other than
  the real upstream.
- Accept a pushed blob into the store.
- Serve a `Host` that doesn't match SNI (Design B).
- Connect to `blocked4` or `site4` addresses.
- Log `Authorization` headers or token values.

### 15.6 The `mac-vz` box

- **The cache VM** (§12.3) runs crew_cache in box mode. It listens on its
  NAT address on `:53`, `:80` and `:443`, and on its tailnet address on
  `:7780` for management (bearer `CREW_CACHE_MGMT_TOKEN`, issued by the
  control plane).
- **`crew-vz` forwards** each VM's `10.199.0.1:{53,80,443}` to the cache
  VM's NAT address, read from `hostvm/cachevm.ip`.
- **The vz agent** sends `cache.config` to the cache VM's management
  endpoint and reads the CA from `GET /ca.pem` there.
- **Why a separate cache VM:** hostile guests' TLS, HTTP and DNS input is
  never parsed in the service VM, which holds the control plane.

### 15.7 Parent cache (LAN tier, optional)

- **Where it runs:** in parent mode on the service VM, at
  `https://<service VM tailnet name>:5443/v2/<upstream host>/<repo>/…`,
  with a certificate from the control plane's internal CA. That CA is
  generated at setup, and box caches pin it for this connection only.
- **Auth:** box caches send a per-box bearer token, issued by the control
  plane and rotated weekly. The control plane pushes the valid tokens to
  the parent through its management endpoint.
- **What it's used for:** **by-digest manifest and blob fetches for
  allowlisted repos only.** A box cache asks the parent first, and goes to
  the upstream itself if the parent errors or takes more than 5 s to the
  first byte. Tag resolution never goes to the parent.
- **The box cache verifies every digest** from the parent. A compromised
  parent can only refuse service.

### 15.8 Management API

| Endpoint | Purpose |
|---|---|
| `GET /stats` | Hits, misses, bytes, evictions, mismatches |
| `POST /config` | `enabled_hosts`, `allowlist`, `parent`, `rotate_ca`, `parent_tokens` (parent mode), validated against `CrewCache.Hosts` |
| `POST /purge` | Scoped purge |
| `POST /evict` | Evict to a target |
| `GET /ca.pem` | The root certificate |
| `GET /host` | Read-only: `reboot_required`, `packages` and `boot_id` from the VM's `/run/reboot-required*` and `/proc/sys/kernel/random/boot_id`. Used for the cache VM (§12.1). |

## 16. Live logs and job telemetry

### 16.1 Sources

GitHub has no public API for streaming a running job's log. So:

| What | Where it comes from |
|---|---|
| Live log lines and step boundaries | Inside the VM (§16.2) |
| Live step names and statuses | The API, every 10 s, while someone is watching (§16.2). Otherwise the guest. |
| The final steps and conclusion | The API at completion |
| The final log | GitHub's log download, stored as the **authoritative** log (§16.3) |

### 16.2 Capture in the guest

**Log pages:** the runner's `PagingLogger` writes each step's console
output to `_diag/pages/{timelineId}_{timelineRecordId}_{n}.log`. Every line
is `<UTC ISO-8601 timestamp> <message>`, a page rolls over at 8 MB, and
finished pages are queued for upload with `deleteSource: true`. crew-guest:
- watches `_diag/pages/` with inotify (`:file_system`), and opens each page
  on `IN_CREATE`;
- reads from the open file descriptor until the page is closed and fully
  read. A deleted file stays readable through an open descriptor, so the
  uploader can't race it.
- follows pages in order of `n` within each record;
- maps each `timelineRecordId` to a `step_ref`;
- emits `{t, step_ref, text}`, with `t` from the line's prefix.

**Steps:**
- **From the guest:** the worker's diagnostic log (`_diag/Worker_*.log`,
  lines `[<time> <type> <source>]`) is parsed for timeline record
  updates: id, name, order, state, result.
  - The parser is one module, `CrewGuest.WorkerLog`, with fixtures from the
    pinned runner version.
  - A parse failure only degrades to "Step 1…n" in page order.
- **From the API, while watched:** while at least one person has the job
  page open, the control plane fetches `GET …/actions/jobs/{id}` every
  10 s. Its live `steps` (name, number, status, times) override the guest's
  names and statuses, matched by order. No viewers, no polling. It's an
  optional call (§6.6).

**Masking:** spike S5 must confirm that pages contain masked output. **If
they don't, live log capture doesn't ship.** In that case the job page
shows steps and timings while the job runs, and GitHub's log afterwards.

**Shipping lines:**
- **crew-guest → agent:** batches every 250 ms or 64 KiB, at most 10,000 lines per request.
- **Agent → control plane:**
  - The agent numbers lines (`n`, per VM) and sends `vm.log` with `epoch`
    and `seq`.
  - **The epoch is a random 64-bit value,** new each time the agent adopts
    or starts the VM, and persisted in `guest.json`.
  - **The agent keeps unacknowledged batches** (up to 32 MiB per VM, or 5
    minutes).
  - **The control plane sends `vm.log.ack`** every second.
  - **On a gap** in `seq`, it sends `vm.log.resend`. A gap that isn't
    filled within 10 s, or that's answered with `vm.log.gone`, gets a
    marker line `[N lines lost]`, and the stream continues.
  - **A new epoch** restarts `seq` tracking, and keeps line numbering
    going from the last stored `n`.

**Workflow commands** (`::group::`, `::endgroup::`, `##[group]`,
`::error …::`, `::warning …::`, `::notice …::`) are kept as text and
interpreted by the viewer (§17.6).

### 16.3 Storage

**Live capture is stored per VM:**
- `${CREW_LOG_DIR}/vm/<vm_id>/live.ndjson`, one JSON object per line
  (`n`, `t`, `step_ref`, `text`);
- a `log_segments` row (`vm_id`, `first_n`, `last_n`, `byte_offset`,
  `byte_len`) every 1000 lines;
- each batch broadcast on `vm:<id>:log`.
- **A job's live log is its linked VM's log.** The job page subscribes once
  the VM is linked, so lines that arrive before linking aren't lost.

**The final log is stored per job:**
- `${CREW_LOG_DIR}/job/<job_id>/github.ndjson`.
- **Fetch timing:** at 5 s, 15 s, 60 s and 180 s after `completed`
  (GitHub's log is often 404 at first).
- **Converting it:** the download is one plain-text file of
  timestamp-prefixed lines. Each line is assigned to a step by its
  timestamp, using the API steps' `started_at` and `completed_at`.
- **If every attempt fails,** the job keeps only the live capture, with
  `log_source: live`, and the UI says "GitHub's log wasn't available".
- **The job page shows GitHub's log once it exists,** labelled
  authoritative. The live capture stays available as "reported by the VM".

**Files stay uncompressed** until they're deleted at retention, so
`byte_offset` keeps working. Per-job and global caps are in §9.4 and
§10.3.

**Redaction:** Crew never has repo secrets. The runner masks output, and
spike S5 confirms that for pages. Access control (§18.3) protects logs.

### 16.4 Timings

| Mark | Source |
|---|---|
| `queued_at` | `workflow_job.created_at` (GitHub's clock) |
| `seen_at`, `placed_at`, `vm_started_at`, `booted_at`, `runner_listening_at` | When the **control plane** received each event (Crew's clock) |
| `started_at`, `completed_at` | `workflow_job` (GitHub's clock) |

**Phases:**

| Phase | From → to |
|---|---|
| Waiting for capacity | `seen → placed` |
| Boot | `placed → runner_listening` |
| Pickup | `runner_listening → started` |
| Run | `started → completed` |

- The phases use the **linked VM's** marks.
- A phase that comes out negative, because GitHub's and Crew's clocks
  differ or because the runner was booted for another job, is shown as 0,
  labelled "runner started for another job" where that applies.
- The repo page shows run time and queue wait p50 and p95 over its window (§17.3), and the
  dashboard does the same for the whole fleet.

### 16.5 Resources per job

- **Samples:** `vm_metrics` keeps 5 s samples (the guest's view plus the
  host's CPU and RSS) for 7 days. From newer guests a sample also has the
  highest memory used since the last one, the OOM kill count, and the
  share of the interval tasks stalled on CPU or memory (PSI). The agent
  turns the guest's byte and stall totals into rates.
- **Job summary**, written at completion (or when the VM is linked after
  that): peak memory, peak and average CPU, peak disk, network bytes, and
  `oom`. It counts the samples from the job's start to its finish, plus
  two intervals for the last reading to arrive, so the VM's boot and the
  runner's wait for the job don't count; a job too short for a sample of
  its own gets all of its VM's. A summary that can't be read is logged,
  never failing the webhook. Peak memory counts the guest's high-water
  marks between samples. `oom` is set when the guest's OOM kill count
  rose while the job ran.
- **For right-sizing,** the summary also keeps what hints need once the
  samples are pruned: the VM's vCPUs and memory (a job taken cross-class
  didn't run on the size it asked for), the average CPU and memory
  pressure, and `cpu_excess`: for each vCPU count below the VM's, the
  core-seconds of demand above it. A sample stands for the time since the
  one before it (5 s for the first, at most 15 s), and `coverage` is the
  share of the job its samples stand for: a gap while the agent was away
  is unknown, not idle. The summary is written again once the VM is
  destroyed, when every sample is in, and only that final summary keeps
  its coverage.
- **Right-sizing hints** come from the last 10 completed runs of the same
  `(repo, workflow, job name)` (§7.5).

### 16.6 Usage

Minutes for jobs, for each box and for the fleet: how much went to
running jobs, how much to boot and idle overhead, and how full each box
was over a day. Display only: nothing here changes placement, labels,
sizes, the agent, the guest or the protocol.

Days are UTC days, `[00:00, 24:00)`, and the UI says UTC wherever it
shows one. Every timestamp is floored to whole Unix seconds before any
arithmetic, so the sums are exact integers.

**VM time** is time held. A VM is held from `requested_at` until
`destroyed_at`, or until the end of the window while it isn't destroyed
(the span `Crew.VMs.provisioned_series/3` uses). Within it the VM is in
one of four phases, each running from its mark to the next later mark
that's present, the last to the end of the held span:

| Phase | Starts at |
|---|---|
| boot | `requested_at` |
| idle | `idle_at` |
| busy | `busy_at` |
| teardown | the earlier of `finished_at` and `failed_at` |

- A missing mark is skipped: a VM that failed while booting is boot,
  then teardown; one reaped while idle has no busy phase.
- A mark earlier than the one before it, or outside the held span, is
  ignored, so clock skew can't make a phase negative. A VM that isn't
  destroyed yet has no end to its span for this check, so where a
  window stops doesn't change which marks count.
- Only the part of each phase inside the day counts for it: a VM held
  across midnight splits across both days. The four phases add up to
  the VM's held seconds inside the window, exactly.
- `vcpu_s` is vCPUs × held seconds; `mem_mib_s` is (`memory_mib` +
  `vmm_overhead_mib`) × held seconds, the memory `allocation_of/1`
  counts.
- `vm_count` counts VMs on the day of their `requested_at`;
  `unused_count` the ones among them destroyed without a `busy_at`. A VM
  with no `requested_at` is skipped.

**Job time** counts finished work: jobs with `classification == "ours"`,
`gh_state == "completed"`, both `started_at` and `completed_at`, and a
`runner_name`. GitHub stamps `started_at` on a job cancelled in the
queue too, with no runner, and without that last test its wait would
count as work.

- `job_s` is `completed_at - started_at`. A negative duration counts
  nothing; zero counts as a job of 0 s.
- `job_billable_min` is `ceil(job_s / 60)` per job, summed: GitHub
  rounds each job up to a whole minute when it bills hosted runners, so
  this is the number to compare against GitHub.
- A job counts whole on the UTC day of its `completed_at`, never split
  across midnight.
- `job_count`, `success_count` (conclusion `success`) and
  `failure_count` (conclusion `failure`).
- The box and shape come from the job's VM (`jobs.vm_id`). A job with no
  VM counts under no box, with its own `vcpus` and `memory_mib` if set
  and its size's otherwise.

**Box time**, per box and day:

- `online_s` comes from the day's `box_metrics` samples, weighted as job
  coverage weighs VM samples (§16.5): 5 s for the first, then the gap
  since the one before, at most 15 s. Samples are pruned after 7 days,
  so `online_s` is nil for older days rolled up the first time.
- `allocatable_vcpus` and `allocatable_memory_mib` are
  `Crew.Scheduler.capacity(box)` when the day is rolled up, or nil.
- Memory use is Σ `mem_mib_s` / (`allocatable_memory_mib` × `online_s`),
  shown capped at 100%; vCPU use is the same with `vcpu_s`. A dash when
  an input is nil or zero.

**Storage** (§22): `usage_days` has one row per (day, box, repo, vCPUs,
memory) with any activity. It keeps the shape, not the size, so editing
or deleting a size leaves history alone; the UI names a shape after the
size that matches it. `usage_box_days` has a box's online time and
capacity, and `usage_rollups` marks a day done, even one with no rows.
All three are kept forever (§9.4).

**`Crew.Usage.compute(day)`** reads one day from the raw rows, on the
indexes that exist: VMs overlapping the day (`Crew.VMs.overlapping/2`),
jobs on `(classification, gh_state, completed_at)`, samples on
`(box_id, t)`.

**`Crew.Usage.Rollup`** (Oban, `:maintenance`, hourly at :53, unique for
30 minutes):

- Each day is written in one transaction: its rows deleted from all
  three tables, the computed ones inserted, `usage_rollups` upserted.
  Running it twice gives the same rows.
- Every run recomputes the last 2 closed days: a job that finished at
  23:59 on GitHub's clock can arrive after midnight.
- Then it fills in the oldest days with no `usage_rollups` row, from the
  first VM requested or job completed: at most 31 a run, so a fresh
  deploy's history fills in over a few hours rather than in one long
  job on a queue the prunes share.
- It never rolls up today.
- A closed day older than the last 2 isn't computed again: a job whose
  webhook comes more than 2 days late, or a VM destroyed more than 2
  days after the day it was requested on, leaves that day as it was
  stored.

### 16.7 Cache misses

A dependency step that takes about as long on every run usually means
its cache never hits. `Crew.Jobs.CacheMisses` finds them in a job's
stored steps (GitHub's), over the job's last 10 successful runs:

- **A dependency step** installs or fetches what the job needs, going by
  its name: `mix deps.get` and `deps.compile`; `npm`, `yarn`, `pnpm`,
  `bun` or `composer` `ci`/`install`; `bundle install`, `pip install`,
  `poetry install`, `uv sync`, `go mod download`, `cargo fetch`; a
  `setup-*` action or a step whose name starts "Set up" (not the
  runner's "Set up job", nor Buildx or QEMU, which have nothing to
  cache); a step named for dependencies or deps; and a cache's post step
  (`Post Run actions/cache@v4`), which saves only on a miss. A cache's
  restore isn't one: a miss is the restore's fast case.
- **A step** is known by its name and which step of that name it is in
  its run, so two installs with the same name stay apart.
- **It misses its cache** when it ran in at least 5 of those runs, and
  even its fastest took 15 s or more and at least half its p50. A cache
  that hit even once would have made one run much faster. A skipped step
  counts as a run of 0 s (the usual way to skip an install on a hit); a
  failed or cancelled one doesn't count.
- The job page marks the step (§17.6), unless this run skipped it or
  its took under half the p50; the repo page lists them (§17.3), each
  linked to the step on the newest run with a run of it that counts.

Registry pulls aren't counted per job: on a vz box every VM reaches the
cache through the Mac (§14.3), so the cache can't tell them apart.

## 17. UI

### 17.1 Foundations

**Copied from Foreman:**
- `core_components.ex`; `foreman_components.ex` as `crew_components.ex`;
  `layouts.ex`; `sidebar.ex`; `root.html.heex`
- `assets/css/app.css` (role-named tokens, `[data-theme=dark]`,
  self-hosted Inter); `assets/js/theme.js`; topbar; heroicons
- `charts/geometry.ex`: hand-built SVG charts, no chart library
- **Foreman's CSP:** `script-src 'self'; style-src 'self'`, with no inline
  scripts or style *attributes*.
  - Positioning through the CSSOM (`el.style.transform = …`) from
    `assets/js` is allowed by this CSP, and the log viewer uses it.
  - Oban Web keeps its one exception.

**Rules:**
- **Live:** every page updates through PubSub, and no page needs a refresh.
- **Themes:** light and dark.
- **Narrow screens:** usable at 360 px wide, with tables collapsing to cards
  as in Foreman.
- **Accessibility:**
  - status is never colour alone (always an icon and text);
  - focus states follow Foreman's;
  - the log viewer is keyboard-driven (§17.6).
- **Empty states:**
  - zero boxes: "Add your first box", linking to Add box;
  - zero repos: "Install the App on a repo";
  - no Crew jobs yet: show the `runs-on` snippet.

### 17.2 Navigation

The sidebar has:
- **Dashboard**
- **Runs**
- **Queue**
- **Repos**
- **Boxes**
- **Right-sizing**
- **Usage**
- **Admin** (admins only): Images, Sizes & labels, Caches, People, Audit,
  Deployment, Oban

### 17.3 Pages

**Dashboard (`/`)**
- **Fleet capacity:** a full-width aggregate of online boxes, boxes taking
  jobs or needing attention, live VMs, and reserved vs allocatable vCPUs
  and memory. Host CPU is weighted by cores, host memory by bytes, and
  VM storage free is summed across fresh reports. Boxes has the individual
  machines and their histories.
- **Counters:** running and waiting jobs link to filtered Runs, booting VMs
  link to Queue, and job minutes today (UTC, §16.6) displays
  yesterday's in its note, linking to Usage. Waiting counts regular jobs,
  and its note gives the spare jobs waiting when there are any
  ("+ 42 spare", §7.2). Running and booting count both tiers.
- **Waiting:** the 10 longest-waiting jobs, each with its reason (§8.3);
  regular jobs first, then spare ones, tagged (§7.2).
- **Recent:** the last 20 completed jobs.
- **Charts (24 hours):** jobs started per half hour, stacked by conclusion;
  p50 and p95 wait and boot times, plus outcome counts and the share of
  completed Crew jobs that succeeded.
- **Activity feed** (Foreman's `Activity`): joins, leaves, quarantines,
  stalls, approvals, image rollouts, CA rotations, OS updates flagged,
  reboots and rollbacks.

**Runs (`/runs`)**
- **Run attempts, newest first,** with earlier attempts of the same run
  folded under the latest.
- **Columns:** status, workflow and run number, repo, branch or PR (number
  and title), short SHA, actor, a per-job state bar, duration, age.
- **Filters**, kept in the URL: repo, branch, PR, status, actor, and
  "mine".
- **Stack view:** runs grouped by branch, with superseded runs (an older
  head SHA on the same branch) collapsed under the newest. This is the view
  for a stack of 10+ PRs that keeps getting rebased.

**Run (`/runs/:id/attempts/:n`)**
- **The header:** workflow, attempt, trigger, branch or PR, SHA and commit
  message, actor, duration.
  - **Actions:** Cancel run, Re-run failed jobs, Re-run all (all need
    `can_push`, §18.3), and Open on GitHub.
- **Jobs:** shown as a graph, ordered by start time and grouped by matrix
  prefix.
- **A table** of each job's state, size, box, wait, boot and run times, and
  peak memory against its size.

**Job (`/jobs/:id`):** §17.6.

**Queue (`/queue`)**
- The summary shows all queued jobs, how many already have a runner, how
  many are blocked and the longest current wait.
- **Waiting units** in placement order (§8.4), with class, wait and reason,
  and a "spare" tag on spare ones (§7.2), which list after the regular
  ones because of the order.
- **Per class:** demand, supply, deficit, its tier ("spare", or "mixed"
  while a rename hands its label over, §7.1), and stalled or backoff
  state.
- **A 6-hour chart** of queue depth and booting VMs.
- **Admins can change a repo's priority** from here (audit-logged).

**Usage (`/usage`)** (§16.6)
- **The range:** the last 7, 30 or 90 UTC days (`?days=`, 30 by
  default); the subtitle says the days are UTC.
- **Tiles:** job minutes, with the rounded-up minutes GitHub would bill;
  VM minutes, overhead as a share of VM time, and the memory and vCPUs
  reserved, in GiB-hours and vCPU-hours.
- **A chart** of VM minutes per day stacked by phase, with job minutes
  as a line. Beside it, each phase shows its minutes and share of the
  selected period.
- **By box:** VM minutes, busy share, job minutes, memory and vCPU use,
  reserved GiB-hours. Every box, for members too; a revoked one says so.
- **By repo:** jobs, job minutes, rounded-up minutes, VM minutes and
  overhead. Members see the repos they can read, and the rest as one
  "Other repos" row with no name or link.
- **By size:** each shape, named after the size that matches it, with
  jobs, job minutes and VM minutes.
- Closed days come from the rollup; today is counted live. Older days
  it hasn't stored yet are named as not counted. On a phone the tables
  drop their secondary columns.

**Repos (`/repos`)**
- **The repo list:** enabled, jobs over 7 days, success rate, p50 wait and
  run, the most-used size, the last run.
- **Filters**, kept in the URL: a search on the name, enabled or disabled,
  public or private, and "has a priority".
- **A repo page,** full width, over the last 7 or 30 days (in the URL,
  30 by default), from `Crew.Jobs.Insights`: the jobs that ran on Crew
  (ours, completed, started, with a runner), by the UTC day they
  finished. Jobs finishing refresh it, a few seconds at a time.
  - **A stats strip:** jobs (passed, failed, other), pass rate (of passed
    and failed; `timed_out` and `startup_failure` count as failed,
    `cancelled` and `skipped` as other), run time p50 with p95, queue
    wait p50 with p95 (queued, or seen, to started), job minutes with the
    rounded-up minutes, and flaky jobs. Percentiles are nearest-rank: p50
    of two values is the lower.
  - **Two charts:** jobs per day stacked by outcome, in the status hues;
    and run time, the p50 and p95 per day as lines, broken on days with
    no jobs.
  - **Workflows and jobs:** one row per `(workflow, job)`, the most
    minutes first: runs, pass rate with a meter, p50, p95, wait p50,
    minutes, and its last run, linked.
  - **Flaky jobs:** a job that failed and then passed on a re-run of the
    same commit, within the window; how many flakes in how many runs,
    linked to the last flaky run. A failure fixed by a new commit, or a
    pass followed by a failure, isn't flaky.
  - **Cache misses** (§16.7): each job's dependency steps that miss
    their cache, the slowest first, with their p50 and how many runs,
    linked to the step on the last run that had it.
  - **Recent runs,** the latest 8, linking to Runs filtered to the repo.
  - right-sizing hints (§7.5);
  - **VM time** (§16.6): VM minutes, overhead, VMs and unused VMs, and
    the chart per day by phase with job minutes, linking to Usage;
  - a rail: settings (§7.4) and workflow schedules (§7.6) for admins,
    each schedule with its next run, when it last started and the last
    error, with Run now, Disable and Remove, and a form to add one; and
    the `runs-on` snippets;
  - permissions the installation is missing;
  - for public repos: a warning when fork-PR approval isn't set to
    "require approval for all outside collaborators" (§19.5).

**Boxes (`/boxes`)** (copy Foreman's box pages)
- **The list,** over 30 minutes, 1 hour, 6 hours or 24 hours (in the
  URL), live:
  - **the fleet:** boxes online, the cores and memory the online boxes
    offer job VMs, and VMs by state;
  - **a callout** naming each box that can't take jobs for a problem
    (offline, not reported, firewall not verified, needs approval,
    quarantined) and why;
  - **a card per box:** CPU and memory trends, allocated vs allocatable,
    VMs by state and size, agent version, driver, arch, badges (an
    unverified firewall among them), and what keeps jobs off it;
  - below the cards, vCPUs and memory provisioned against what is
    allocatable, each as a meter and a chart stacked by box. Revoked
    boxes keep their VM history.
- **A box page:**
  - **Charts,** 15 minutes to 7 days (Foreman's ranges): CPU and memory as
    the box total with each VM's share stacked beneath, then disk, load
    against cores, and cache hit rate.
  - **Running VMs:** job, repo, size, uptime, live CPU and memory. Admins
    can kill one (audit-logged).
  - **Usage** over 30 days (§16.6): VM minutes by phase, job minutes,
    memory and vCPU use, a chart per day, and the box's repos by VM
    minutes, each repo a member can't read named "a private repo" as the
    running VMs' are; linking to Usage.
  - **Capacity overrides** (§8.3), `spare_pct` among them (audited with
    the others), drain and undrain, and clearing a quarantine. The
    capacity panel shows what all VMs hold and, next to it, what the
    spare VMs hold (count, vCPUs, memory) against the spare share. Spare
    VMs are tagged in the VM list.
  - **Reboot** (copy Foreman's banner for a box waiting on a Flatcar
    update): the pending versions with links to their release notes,
    **Reboot** (drain, then reboot) and **Reboot now** (§12.1). While
    it's draining, the page shows the jobs still running. On the M1,
    the same controls for its cache VM.
  - **Approving changed capabilities** (§8.3).
  - **Images and their states;** agent and protocol versions; update state;
    capabilities; firewall and virtualisation.
  - **Reprovision Ignition** (§12.2) and **Revoke** (copy Foreman's).
  - **Add box:** a tab per type, copying Foreman's: the launcher command
    (`linux-vm`), the Ignition download (`linux-metal`, and
    `linux-vm` for a VM built by hand), or the macOS steps (`mac-vz`)
    (§10.2, §12.2).

**Admin pages**
- **Images:** the default or pinned image per arch, runner and Docker
  versions, the runner freshness warning (§13.1), rollout state per box,
  and pin and unpin.
- **Sizes & labels:** the sizes (§7.1) and aliases (§7.3), and a
  **label tester**: paste a `runs-on` value and see how it parses, whether
  it's spare, and which boxes could hold it (for a spare label, which
  boxes' spare shares could, §8.2). A size named before the `spare` rule
  shows its name error with "rename it to use `crew-spare`" (or
  `crew-<name>`), and that runners already started for the label finish
  their jobs first (§7.1).
- **Caches:**
  - per box: hit rate, bytes saved, store size, top images;
  - the enabled hosts, the allowlist (with the public check), the parent
    cache;
  - purge, and rotate CA.
- **People, Audit, Deployment, Oban:** Foreman's. Deployment adds:
  - the GitHub budget per installation;
  - webhook health: last delivery, failures, redeliveries, and a **Send
    ping** button;
  - the Funnel URL;
  - the release public-key fingerprint.

### 17.4 Status vocabulary

| State | Icon | Text |
|---|---|---|
| Waiting | clock | Waiting · 1m 12s · "no box with 16 GiB free" |
| Blocked | pause | Blocked · "checking fork status" |
| Booting | spinner | Booting on m3max |
| Running | pulsing dot | Running · 3m 04s |
| Succeeded | check | Succeeded in 4m 31s |
| Failed | x | Failed in 2m 10s |
| Cancelled | slash | Cancelled |
| Skipped | dash | Skipped |
| Unsatisfiable | warning | Can't run · "size xl not allowed for this repo" |
| Refused | shield | Refused · "fork PRs are refused on this repo" |
| Not Crew's | none, muted | Not a Crew job · ran on `ubuntu-24.04` |

### 17.5 Live update performance

- **Lists** use LiveView streams.
- **PubSub updates are coalesced** in each LiveView and flushed at most
  every 250 ms.
- **Pagination** is keyset (`id < cursor`), 50 rows by default.

### 17.6 The job page

**Layout:**
- **Left: the steps.** Each shows an icon, its name, a live duration, and
  "usually X" (the median for that step over the last 10 successful runs).
  A dependency step that misses its cache (§16.7) says "No cache hit in
  N runs".
  The current step is highlighted, and clicking one scrolls the log to it.
- **Top: the timing bar,** with the phases from §16.4 drawn to scale.
- **Right, collapsible:**
  - live charts of the VM's CPU and memory against its size, disk and
    network;
  - placement (box, size, image, VM name), with a "spare" tag next to the
    size for a spare job (§7.2), whose wait reasons (§8.2) show with its
    status while it waits;
  - after the job finishes, the resource summary and a right-sizing hint.
- **Main: the log.** A toggle switches between GitHub's log (once it
  exists) and "reported by the VM".

**The log viewer** is `assets/js/log_viewer.js`, a hook in a
`phx-update="ignore"` container. It must provide:

1. **Virtualised rendering.** Only visible lines, plus 200 above and below,
   are in the DOM, positioned through the CSSOM. That's smooth for 500k
   lines.
2. **Range fetches.** `pushEvent("lines", {source, from, to})` is answered
   with lines from the files (§16.3). The server clamps each reply to
   `to − from ≤ 5000` **and** 1 MiB.
3. **Live tail.** `push_event("append", …)` batches, coalesced per §17.5.
   - **Follow mode** is on at the bottom, and pauses when the user scrolls
     up.
   - A "Jump to live (N new)" pill appears while it's paused.
4. **ANSI.** SGR 30–37, 90–97, 40–47, 100–107, `38;5;n`, `48;5;n`,
   `38;2;r;g;b` and `48;2;r;g;b`, bold, dim, italic, underline and reset.
   - These map to classes; 24-bit colour goes to the nearest palette class.
   - Every other escape sequence is stripped.
   - **All text goes in as text nodes**, never as HTML.
5. **Groups.** `::group::` and `##[group]` up to the matching end fold.
   They start collapsed in finished steps and open in the running step.
6. **Annotations.** `::error`, `::warning` and `::notice` render as badges,
   collected in a summary bar where clicking jumps to the line.
   - **Links to files** are built only as
     `https://github.com/<repo>/blob/<sha>/<URL-encoded path>#L<line>`.
   - **URLs in log text are never auto-linked.**
7. **Search.** `/` or Ctrl-F; Enter and Shift-Enter step through hits, with
   a counter.
   - The server searches the file: `pushEvent("search", {source, q, regex,
     case})` returns line numbers, at most 10,000.
   - Regexes run through `:re` with `match_limit` and
     `match_limit_recursion` set, in a Task with a 2 s timeout, and one
     search per user at a time.
8. **Jump to first error.** On failed jobs: the first `::error`, otherwise
   the last 50 lines of the failed step.
9. **Line links.** `#L123` and `#L120-L140`; click or shift-click a line
   number.
10. **Toggles.** Timestamps (wall clock or offset from step start) and
    wrap.
11. **Copy and download.** Copy the selection without line numbers.
    **Download raw** is served with:
    - `Content-Type: text/plain; charset=utf-8`;
    - `X-Content-Type-Options: nosniff`;
    - `Content-Disposition: attachment`.
12. **Keys:**
    - `j`/`k`: steps
    - `g`/`G`: top/bottom
    - `f`: follow
    - `t`: timestamps
    - `w`: wrap
    - `e`: first error
    - `?`: help
13. **Memory.** The hook holds at most 20,000 lines, and evicted lines are
    fetched again when scrolled back.

**When GitHub's log arrives,** the view switches to it, keeping its
position by step and the line within that step.

## 18. Sign-in and authorization

### 18.1 Sign-in (identical to Foreman's)

Copy Foreman's, with `FOREMAN_` renamed `CREW_`:
- `Accounts`, the auth controller, sessions, rate limits,
  `security_headers.ex` and `client_ip.ex`.
- **Sign-in** is the App's user OAuth flow with PKCE and a `state` check.
- **Who may sign in:** `CREW_ADMINS`, `CREW_ALLOWED_USERS` and
  `CREW_ALLOWED_ORG`, with Foreman's semantics: an admin dropped from all
  three is refused, and the org 404 rule applies.
- **Re-checks** at every token refresh and every six hours.
- **Matching** by GitHub id.
- **Sessions:** 32 random bytes, stored hashed, in an encrypted, signed,
  `HttpOnly`, `SameSite=Lax` cookie, for 30 days. They're renewed at
  sign-in, and open LiveViews are dropped when a user is disabled or their
  role changes.
- **Setup:** the `/setup` one-time token, printed in the boot log.
- **The dev sign-in route** is compiled out of production builds.

### 18.2 Roles

| Role | Can |
|---|---|
| Admin | Everything |
| Member | Runs, jobs and logs of repos they can read on GitHub (§18.3), and acting on those runs with `can_push`; the dashboard, queue and boxes, with other repos masked |

### 18.3 Repo access

**Where access comes from:** the user's token, through
`GET /user/installations/{installation_id}/repositories`. It's cached in
`user_repo_access(user_id, repo_id, can_push, checked_at)`:
- **refreshed** at sign-in, at every token refresh, and every 30 minutes for
  users with a live session;
- **on an error,** the last known result is kept for up to 6 hours, and
  then access lapses.

**Enforced on every request,** including every LiveView event (`lines`,
`search`, actions) and Download raw. When a refresh removes a repo, the
user's LiveViews showing it are told to re-check. Those showing that
repo's jobs drop their subscriptions and navigate away.

**Masking for members:** anywhere fleet-wide (dashboard, queue, box pages,
activity), a job in a repo the member can't read shows as "a job in
another repo", with its size, state and timings but no repo, workflow, job
or branch names.

**Actions:** cancel and re-run need `can_push`. They're made with the
installation token and audit-logged with the requesting user.

## 19. Security model

Write `docs/security.md` in Foreman's format: what's worth stealing, the
trust boundaries, known gaps, things worth trying. Its content is this
section.

### 19.1 What's worth stealing

| Asset | Where |
|---|---|
| App private key, webhook secret, client secret | Control plane DB (encrypted) or its environment |
| User tokens | Control plane DB (encrypted) |
| JIT configs | `Crew.VMs.Server` memory → `vm.start` over WSS → agent memory → guest API (once) → `/run/crew/jit` in the guest (deleted once read) |
| Agent private keys | `${CREW_DATA_DIR}/agent/identity.json` (0600, `_crewagent`) |
| Release signing key | A GitHub Environment, protected (§20.1) |
| Cache intermediate CA keys | Each box's cache (`cache/ca/`, 0600, `crewcache`) |
| Registry credentials in transit | Jobs' `docker login` tokens, in crew_cache memory while proxying |
| Logs | Control plane data volume |

### 19.2 Boundaries and defences

1. **Job VM → host (the main boundary):**
   - KVM, and Cloud Hypervisor with its seccomp filters;
   - a unique uid and gid per VM, with no capabilities, set by crew-vmctl
     before the VMM starts (§11.3);
   - Landlock on the whole VMM process, and Cloud Hypervisor's own on the
     threads that run the guest;
   - systemd limits and sandboxing: an empty read-only `/srv/crew` but
     for the VM's own files, `/dev/kvm` and `/dev/net/tun` as its only
     devices;
   - the guest API runs in the **unprivileged** agent, and root work goes
     through `crew-vmctl`'s fixed verbs (§10.8);
   - nftables (§14.2).
   - On vz: Apple's hypervisor, plus `crew-vz` as `_crewvm` in a sandbox.
2. **Host VM → physical host:** a second hypervisor boundary on `linux-vm` boxes.
3. **Job VM → network:** §14.4.
4. **Job VM → cache:**
   - read-only to guests;
   - content-addressed, with digests verified;
   - nothing fetched with credentials is stored;
   - upstreams compiled in;
   - tags always resolved upstream;
   - a name-constrained intermediate with the root key destroyed (§15).
5. **Job → job:** nothing persists between jobs, and the cache is the only
   shared state, which guests can't write.
6. **Agent ↔ control plane** (Foreman's pattern):
   - signed connects with nonces;
   - the fixed command vocabulary, validated by `CrewProtocol`;
   - an agent reports only on its own box;
   - no distributed Erlang anywhere;
   - capabilities pinned at enrolment (§8.3), so a stolen key can't claim a
     huge box and draw in the fleet's jobs.
7. **Webhook endpoint:** its own listener with one route, HMAC verified, a
   size cap, deduplication, and Funnel on its port only.
8. **People ↔ control plane:** §18, with Foreman's CSP and headers.
9. **Code:** agents, caches, guest images and the helpers are all signed
   with the release key, and verified before use. A compromised control
   plane can't push code.

### 19.3 What a compromised piece can do

| Compromised | Can | Can't |
|---|---|---|
| A job | Use its VM's resources until the deadline; reach the public internet; lie in its own live log, steps and metrics; read its own (spent) JIT config | Reach other VMs, the host, the LAN, the tailnet or the site's public IP; persist; write to the cache; change GitHub's authoritative log |
| A host VM (after a VM escape and a root escalation) | Everything on that box: its VMs, their JIT configs, the cache CA, the agent key (so act as that box and receive the jobs placed on it), registry credentials passing through its cache | Change its pinned capabilities without an admin's approval; reach other boxes' VMs; sign code; read logs of jobs on other boxes |
| An agent key alone | Pose as that box and receive the JIT configs placed on it | Claim more capacity (pinned); act for other boxes |
| The control plane | Create runners on every installed repo, and change repo settings there (Administration: write); approve fork-PR runs and cancel or re-run anything (Actions: write); read all logs; change the cache allowlist | Push agent, cache, guest or helper code; redirect cache upstreams; make the cache CA vouch for other names; run commands on boxes |
| The parent cache | Refuse service | Serve wrong content (digests are verified, and tags are never resolved through it) |

### 19.4 Known gaps (start the red team here)

1. **Administration: write is broad.** GitHub has no narrower permission for
   repo-level runners. Keep the App installed only on the repos that use
   Crew, and the control plane tailnet-only. Org-level runners (Later) only
   need the org's "Self-hosted runners" permission.
2. **Public repos.** Fork-PR refusal (§19.5) is enforced in the VM before
   any job code runs, but repos must still require approval for outside
   contributors. Workflows triggered by `issue_comment` or
   `pull_request_target` run the base repo's workflow on Crew. Treat these
   triggers as running untrusted input.
3. **Egress is open** to the public internet, as on GitHub's own runners:
   abuse, mining, exfiltration of whatever the job has. Per-repo egress
   policy is Later.
4. **Live data is untrusted.** The live log, steps and metrics come from
   inside the VM. GitHub's log, once fetched, is shown as authoritative
   (§16.3).
5. **The guest API token is readable in the guest,** by design (§13.3).
6. **Nested virtualization is the less proven setup.** A `linux-vm` box
   runs Cloud Hypervisor inside a Flatcar VM, on the host's nested KVM.
   The repo records nested runs only from development (an arm64 Flatcar
   VM on a Mac), and this spec doesn't rely on Cloud Hypervisor's project
   supporting nested use in production. `linux-vm` boxes trade that for
   not needing a dedicated machine. `linux-metal` is the hardened
   option, and repos can be pinned to it (`allowed_boxes`). Firecracker,
   which Linux boxes ran first, allows nesting for development only.
7. **The vz driver's network isolation is Crew's own code:** the userspace
   stack in `crew-vz`, vendored gVisor netstack. A bug there is an
   isolation bug. It runs sandboxed as `_crewvm` (§11.4).
8. **First install.** Flatcar boxes check signatures against the release
   key embedded in the Ignition, which the control plane writes. The admin
   must compare the fingerprint shown on Add box with the published one,
   or the first install trusts the control plane. The macOS steps verify
   against the published fingerprint the admin types in.
9. **Registry credentials pass through crew_cache** in memory while being
   proxied. A compromised host VM sees them.
10. **In-memory state** (rate limits, the nonce cache) resets on restart, as
    in Foreman.
11. **Design B interception** (if S8 picks it) changes the guest's view of
    the intercepted registries. Clients that bypass the guest's trust
    settings fail closed with x509 errors; they aren't silently
    intercepted.
12. **A VMM can connect to abstract Unix sockets.** Its unit shares the
    host's network namespace, and neither `RestrictAddressFamilies=AF_UNIX`
    nor `cloud-run`'s Landlock rules, which govern only files, scope the
    abstract namespace (§11.3). A compromised VMM, as the lease's uid with
    no capabilities, could connect to any service's abstract-namespace
    socket that accepts it; on a shared host those are the operator's.

### 19.5 Fork PRs

**Enforcement is in the VM, before any job code runs:**
- **The hook:** the runner's job-started hook
  (`ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/crew/hooks/job-started`). It's a
  small script baked into the signed image, and GitHub fails the job if it
  exits non-zero.
- **What it reads:** `$GITHUB_EVENT_NAME`, `$GITHUB_EVENT_PATH`, and the
  repo's `fork_prs` policy from the payload (crew-guest writes the policy
  to `/run/crew/policy.json` before starting the runner).
- **When it refuses:** for events `pull_request`, `pull_request_target`,
  `pull_request_review` and `pull_request_review_comment`, it exits 1 when
  the policy is `refuse` and `pull_request.head.repo` is null or its
  `full_name` differs from `repository.full_name`.
- **When it refuses, it:**
  - prints "Crew: fork PRs are refused on this repo";
  - reports `job_refused` through the guest API;
  - exits 1.
- No job code has run at that point, so the hook can be trusted.

**The control plane also checks, as an optimisation:**
- a job whose run attempt isn't known yet is blocked with "checking fork
  status" and isn't counted as demand. The run fetch is essential (§6.6),
  and on an error the job stays blocked: it fails closed.
- **When the run is a fork PR and the policy is `refuse`:**
  - the job becomes `unsatisfiable` ("fork PRs are refused on this repo");
  - Crew cancels the run (Actions: write) and records an audit event.
  - **Cross-class taking** (§7.2) can still hand the job to an idle Crew
    runner before the cancel lands. The hook then refuses it.
- **When `in_progress` names a Crew VM for a refused job,** the control
  plane sends `vm.stop force` right away, deletes the runner, and posts an
  activity notice.

**Approval setting:** the repo page warns when a public repo doesn't require
approval for outside contributors' workflows (§17.3).

### 19.6 Things worth trying

**From a job:**
- reach the host on any non-service port, another VM, the LAN, the
  tailnet, `169.254.169.254`, the site's public IP or the Mac;
- spoof another VM's address, or inject into its flows;
- send IPv6 RAs;
- exhaust conntrack;
- fill the host disk;
- flood the console, log, steps or state endpoints;
- fetch a second payload, or use another VM's token;
- forge `job_finished` or `job_refused` for another VM.

**Against the cache:**
- serve a private image to another job: tags, `Accept` variants,
  `Authorization` reuse, Host/SNI mismatch, redirects to private
  addresses;
- get a certificate for a non-registry name;
- poison the store through the parent.

**Fork PRs:** get one past the hook: other event types, a null head repo, a
renamed fork.

**Against the control plane:**
- as an agent, act on another box's VMs, replay a connect, or report
  inflated capabilities;
- **through logs:** script injection in the UI (ANSI, HTML, `javascript:`,
  giant lines), and ReDoS through search;
- **as a member:** read a repo's logs without GitHub access, through any
  page, event, search or download, or see private repo names on the
  dashboard, queue or boxes;
- **through webhooks:** forge, replay, 25 MB payloads, or flood the
  endpoint to crowd out GitHub's deliveries.

## 20. Releases, signing and updates

### 20.1 Release (copy Foreman's `release.yml`, hardened)

A tag `vX.Y.Z` builds everything.

**Workflow hardening:**
- every action pinned by commit SHA;
- `permissions: {}` by default, granted per job;
- no third-party actions in the sign job.

**The signing key:**
- held in a GitHub Environment `release-signing` with required reviewers,
  usable only from protected `v*` tags;
- only the `sign` job uses that environment.

**Jobs:**
1. **check:** the tag equals every `mix.exs` version; the public key
   matches the one compiled into `crew_protocol`.
2. **native:** build `crew-vmctl` (linux amd64 and arm64), and `crew-vz`
   (darwin arm64, on a GitHub-hosted `macos` arm64 runner).
   - Go with `GOFLAGS=-mod=vendor GOPROXY=off`, plus `govulncheck`.
   - The darwin binaries are ad-hoc signed:
     `codesign --force -s - --entitlements native/entitlements.plist`.
3. **agents:** `crew_agent` for linux-amd64 and linux-arm64 (with
   `crew-vmctl`, the pinned `cloud-hypervisor` for the arch, `etc/nft.conf`,
   `etc/connlimit.rules` and crew-vmctl's units; no Firecracker or jailer),
   and for darwin-arm64 (with `crew-vz`, the launchd plists, and vfkit
   downloaded at its pinned version and checked against its SHA-256).
   - Each one is smoke-tested on its runner: it starts, prints its version,
     and runs its driver checks.
4. **cache:** `crew_cache` for linux-amd64 and linux-arm64.
5. **guest:** guest images for x86_64 and aarch64 (§13.1).
   - The conformance suite runs against `cloud-hypervisor` on the x86_64
     runner, once it has KVM (S10).
   - The aarch64 conformance runs before release on an Apple silicon `mac-vz` box
     through `e2e/release-check.sh`, and its result is attached to the
     release.
6. **sign:** `mix crew.sign` (copy `mix foreman_agent.sign`) signs each
   tarball (covering version, target and SHA-256) and each image manifest
   (its exact bytes).
7. **control plane images:** GHCR, amd64 and arm64, SQLite and Postgres
   variants (copy Foreman's).
   - They contain the signed tarballs and image manifests, but not the
     large rootfs files. The control plane downloads those from the release
     when it registers them, and verifies them against the signed manifest.
8. **publish:** a GitHub release with every asset and signature, and the
   release key's fingerprint in the notes.

**Vendored Go modules:** bumped only through the review in §20.4.

### 20.2 Agent and cache updates

**Copied from Foreman:**
- the control plane registers what its image carries;
- boxes follow the newest unless pinned;
- `agent.update` is signed and checked before download;
- `current`/`previous` are swapped atomically, with an `update-pending`
  marker;
- Flatcar root records its highest verified version in `root/version-floor`.
  To authorize a pinned downgrade, a box administrator writes the exact
  target version to `/etc/crew-box/allow-downgrade`. Root consumes that
  authorization once. Its own recovery to the previous installed release
  preserves the floor.
- rollback on a crash loop, or no join within 5 minutes;
- two failures of a version on a box stop it being sent again.

**Differences from Foreman:**
- **Running VMs aren't waited on.** They survive the restart (§10.7). The
  agent waits only for in-flight ops (≤ 10 minutes) and for no VM to be in
  `starting` (≤ 90 s).
- **crew_cache updates with the agent** (the same version). The agent swaps
  it and restarts `crew-cache` through `crew-vmctl` (a `restart-cache`
  verb). Its store survives. Pulls fail for ≤ 5 s during the restart, and
  Docker retries.
- **macOS:** launchd daemons with `KeepAlive` for the agent and for
  `crew-vzd`.
  - Rollback is `/Library/Application Support/Crew/agent/current/bin/crew-launch`,
    which counts starts in `agent/crashes`. After 3 starts within 120 s of
    an update, it switches `current` back to `previous`: Foreman's
    `OnFailure` unit, done for launchd.
  - `crew-vzd` is updated only when no VMs are running. The agent asks it to
    restart once its VM count reaches 0. Until then, the old `crew-vzd`
    keeps serving.
- **First install:** downloads come from the GitHub release, never from the
  control plane, and are checked against the release key (§12.2, §10.2).

### 20.3 Control plane updates

Copy Foreman's `foreman-update` as `crew-update`. The container can only ask
for a newer version. A root updater in the service VM pulls it, backs up the
data volume (database and logs), recreates the container, and rolls back if
`/healthz` doesn't answer.

### 20.4 Guest image rollout and the release cadence

**Rollout:**
- each release's images are registered, and the newest per arch becomes
  the default unless one is pinned;
- boxes prepare it in the background, and until it's `ready` they keep
  using their usable image (§8.3);
- **rolling back** means pinning the previous image.

**Cadence:** a release at least every 21 days, so the runner never goes
stale (§13.1). `docs/releasing.md` lists the bumps:
- `actions/runner`;
- Cloud Hypervisor;
- the kernel's point release;
- the Ubuntu snapshot timestamp and base digest, with `packages.lock`;
- Flatcar;
- the Go modules.

**For each bump:** a **supply-chain review** of the upstream changes since
the last version. That means new dependencies, downloads, start-up scripts,
ownership changes and network calls. Record a verdict (clean / suspicious /
can't tell) in the release notes. A "suspicious" verdict blocks the bump.

## 21. Configuration reference

### 21.1 Control plane

Foreman's variables, renamed: `CREW_DB`, `CREW_ENCRYPTION_KEY`,
`SECRET_KEY_BASE`, `CREW_ADMINS`, `CREW_ALLOWED_USERS`, `CREW_ALLOWED_ORG`,
`CREW_GITHUB_*`, `PHX_HOST`, and the rest. New ones:

| Variable | Default | Meaning |
|---|---|---|
| `CREW_HOOK_PORT` | 4001 | Webhook endpoint port (§6.2) |
| `CREW_WEBHOOKS` | `on` | `off` = poll-only mode |
| `CREW_IDLE_GRACE` | 30 | §8.5 |
| `CREW_IDLE_MAX` | 600 | §8.5 |
| `CREW_JOB_MAX` | 22500 | The VM's hard deadline (6 h 15 min) |
| `CREW_LOG_LIMIT_BYTES` | 104857600 | Per VM (100 MiB) |
| `CREW_LOG_DIR` | `/var/lib/crew/logs` | |
| `CREW_LOG_MAX_GIB` | 20 | |
| `CREW_LOG_RETENTION_DAYS` | 30 | |
| `CREW_JOB_RETENTION_DAYS` | 90 | |
| `CREW_DEV` | unset | Allows the null driver and `ws://` |

`settings.public_host` (the tailnet hostname, used for the App's URLs) and
the deployment id live in the `settings` table, set on `/setup`.

### 21.2 Agent (`${CREW_DATA_DIR}/agent/env`)

| Variable | Default | Meaning |
|---|---|---|
| `CREW_URL` | required | `wss://…` |
| `CREW_BOX_NAME` | the hostname | A DNS label, ≤ 40 characters |
| `CREW_DRIVER` | `cloud-hypervisor` on Linux, `vz` on macOS | `firecracker`, left in an older Flatcar box's `agent/env`, loads as `cloud-hypervisor` |
| `CREW_DATA_DIR` | `/srv/crew` / `/Library/Application Support/Crew` | |
| `CREW_SERVICE_IP` | `10.199.0.1` | §14.1 |
| `CREW_VM_NET` | `10.200.0.0/16` | §14.1 |
| `CREW_UPLINK` | the default-route interface | §14.2 |
| `CREW_EXTRA_BLOCKED` | empty | CIDRs added to `site4` |
| `CREW_VZ_HOST_RESERVE_VCPUS` | 2 | §11.4 |
| `CREW_VZ_HOST_RESERVE_MIB` | 8192 | §11.4 |
| `CREW_VZ_VM_AREA_GIB` | 400 | §11.4 |
| `CREW_CACHE_MGMT_URL` | `http://127.0.0.1:7780` (Linux); the cache VM's tailnet URL (vz) | §15.8 |
| `CREW_CACHE_MGMT_TOKEN` | unset (Linux); issued by the control plane (vz) | |

### 21.3 crew_cache (`${CREW_DATA_DIR}/cache/env`)

| Variable | Default | Meaning |
|---|---|---|
| `CREW_CACHE_MODE` | `box` | `box` or `parent` |
| `CREW_CACHE_MAX_GIB` | 25% of the data disk | Store quota |
| `CREW_DNS_UPSTREAMS` | `1.1.1.1,9.9.9.9` | §15.2 |
| `CREW_CACHE_LISTEN` | `10.199.0.1` (Linux box); the NAT address (cache VM); the tailnet address `:5443` (parent) | |
| `CREW_CACHE_MGMT_TOKEN` | unset on Linux boxes | Required off loopback |

## 22. Data model

Ids are UUIDv7 unless stated otherwise. Timestamps are
`utc_datetime_usec`, except metrics, which use Unix seconds (as Foreman).
Defaults (sizes, the cache config singleton) come from migrations.

```
users, sessions, user_tokens, join_tokens, audit_events, settings   -- copy Foreman
settings += public_host, deployment_id, release_pubkey_fingerprint

installations(id, github_id unique, account_login, account_type, permissions map,
              suspended_at)
repos(id, installation_id, github_id unique, full_name, private, default_branch, enabled,
      allowed_sizes [string] null, allowed_boxes [uuid] null, max_concurrent int null,
      fork_prs enum(refuse, allow), priority int, archived_at)
user_repo_access(user_id, repo_id, can_push, checked_at)            pk(user_id, repo_id)
sizing_dismissals(id, repo_id, workflow_name, job_name, vcpus, memory_mib, kind,
                  reason null, user_id null, user_login null)  -- §7.5
                  unique(repo_id, workflow_name, job_name, vcpus, memory_mib, kind)
schedules(id, repo_id, workflow, ref, cron, enabled, last_due_at, last_dispatched_at,
          last_error null)                   unique(repo_id, workflow, ref, cron)  -- §7.6

sizes(id, name unique, vcpus, memory_mib, disk_gib, disk_iops null,
      disk_bandwidth_mbps null, net_bandwidth_mbps null, is_default, retired_at)
label_aliases(id, labels [string] unique (sorted), size_id, arch enum(any, x64, arm64))

run_attempts(id, repo_id, github_run_id, run_attempt, run_number, workflow_name,
             workflow_path null,                     -- GitHub's `path` (§7.5)
             event, head_branch, head_sha, head_commit_message, actor_login, actor_id,
             pull_requests map, head_repo_full_name, is_fork bool null, status,
             conclusion, gh_created_at, gh_updated_at)
             unique(github_run_id, run_attempt)
jobs(id, repo_id, run_attempt_id null, github_id unique, github_run_id, run_attempt,
     name, workflow_name, labels [string], label_key [string] null, size_id null, arch,
     classification enum(ours, not_ours, unsatisfiable), unsatisfiable_reason null,
     gh_state enum(waiting, queued, in_progress, completed), blocked_reason null,
     conclusion null, runner_name null, vm_id null, taken_cross_class bool,
     spare bool,                                      -- from the labels (§7.2)
     queued_at, seen_at, started_at, completed_at,
     steps map, log_source enum(github, live) null,
     peak_mem_mib, peak_cpu_pct, avg_cpu_pct, peak_disk_mib, net_bytes, oom bool)
job_events(id, job_id, source enum(webhook, api, guest, scheduler), kind, payload map, at)

boxes(id, name unique, type enum(linux-native, linux-metal, linux-vm, mac-vz), driver,
      guest_arch, public_key, key_fingerprint, agent_version, protocol_version,
      capabilities map, pinned_capabilities map, needs_approval bool,
      allocatable_vcpus_override null, allocatable_memory_mib_override null,
      reserve_vcpus, reserve_memory_mib null, cpu_overcommit, max_vms null,
      spare_pct int null,                             -- 0–100; null is 50 (§8.3)
      draining bool, drain_reason enum(admin, reboot) null,
      reboot_required bool, reboot_packages list, boot_id null, os_version null,
      can_restart bool, reboot_requested_at null, cache_vm_reboot map null,
      quarantined_until null, consecutive_failures,
      firewall_ok bool, virtualized bool, hypervisor_vendor null,
      last_repo_ran_at map, online_at, offline_at, revoked_at,
      update fields …)                                -- Foreman keeps agent keys on boxes too
operations(...)                                       -- copy Foreman; args never include jit_config
vms(id, box_id, name unique, repo_id, class_key [string], size_id, vcpus, memory_mib,
    disk_gib, spare bool,                            -- the tier it was placed for; never changes
    image_id, lease_index, start_op_id null,
    state enum(requested, starting, booted, idle, busy, finished, failed, destroyed),
    fail_reason null, job_id null, runner_id null, deadline, log_epoch null,
    last_log_seq, last_log_n,
    requested_at, started_at, booted_at, idle_at, busy_at, finished_at, failed_at,
    destroyed_at)
vm_events(id, vm_id, kind, payload map, at)
class_state(repo_id, class_key [string], consecutive_failures, backoff_until null,
            stalled_until null, idle_max_reaps, pk(repo_id, class_key))

images(id, version, arch, manifest bytes, signature, kernel_sha256, rootfs_sha256,
       runner_version, registered_at, pinned bool)
box_images(box_id, image_id, state, progress, error, retry_at null, updated_at)

log_segments(source enum(vm, job), owner_id, first_n, last_n, byte_offset, byte_len,
             pk(source, owner_id, first_n))

box_metrics(box_id, t, cpu_pct, mem_used_mib, mem_total_mib, swap_used_mib, load1,
            disk_used_mib, disk_total_mib, vm_area_free_mib, cache_used_mib, vms_running)
vm_metrics(vm_id, box_id, job_id null, t, cpu_pct, mem_used_mib, mem_total_mib,
           disk_used_mib, net_rx_bps, net_tx_bps, host_cpu_pct, host_rss_mib)
cache_stats(box_id, t, host, hits, misses, bytes_served, bytes_stored, mismatches)

usage_days(day date, box_id null, repo_id, vcpus, memory_mib, vm_count, unused_count,
           boot_s, idle_s, busy_s, teardown_s, vcpu_s, mem_mib_s,
           job_count, success_count, failure_count, job_s, job_billable_min)
                                                      -- seconds and MiB-seconds are bigint
usage_box_days(day date, box_id, online_s null, allocatable_vcpus null,
               allocatable_memory_mib null)           unique(box_id, day)
usage_rollups(day date pk, computed_at)

webhook_deliveries(github_delivery_id unique, event, action, received_at,
                   processed_at null, error null)              -- no payload column
cache_config(singleton: enabled_hosts [string], allowlist [string], parent_enabled bool)
cache_tokens(id, box_id, kind enum(parent, mgmt), token_hash, expires_at)
```

**Indexes** (beyond the uniques):
- `jobs(classification, gh_state, queued_at)`
- `jobs(repo_id, completed_at desc)`
- `jobs(run_attempt_id)`
- `vms(box_id, state)`
- `vms(repo_id, class_key, state)`
- `vm_metrics(vm_id, t)`
- `box_metrics(box_id, t)`
- `job_events(job_id, at)`
- `usage_days(day)`, `usage_days(repo_id, day)`, `usage_days(box_id, day)`

## 23. Testing

- **`crew_protocol`:**
  - contract tests for every command, event and guest API body;
  - StreamData fuzzing of invalid inputs;
  - table tests for `Labels.parse/3` (case, generic labels, aliases, every
    unsatisfiable reason).
- **Scheduler** (`Plan.plan/1` is pure), with property tests that:
  - memory, including VMM overhead, is never overcommitted;
  - every placement fits;
  - demand is met once capacity frees;
  - two repos alternate;
  - excess is reaped;
  - stalled classes back off;
  - offline boxes' VMs leave supply;
  - VM names are unique.
  - **Fixed tests:** the worked example (§8.3) and the full §8.6 transition
    table, every cell.
- **GitHub:**
  - the client against recorded fixtures (`Req.Test`);
  - webhook signatures with GitHub's test vectors;
  - out-of-order and duplicate deliveries converge;
  - concurrent workers can't move a job backwards (on Postgres and SQLite);
  - the write bucket and budget classes.
- **Control plane:** Foreman's fake agent over the channel, and the null
  driver for end-to-end UI tests.
- **Agent:**
  - drivers behind the behaviour, with Mox;
  - `crew-vmctl` verb validation (Go unit tests, including path traversal
    and out-of-range values);
  - the conformance suite (§11.6).
- **crew_cache,** against a local `distribution` registry and recorded
  upstreams:
  - the allowlist and pass-through matrix;
  - anonymous-fetch fallback;
  - digest mismatch;
  - fetch coalescing;
  - eviction;
  - Host/SNI;
  - redirects to blocked addresses;
  - after every test, an assertion that nothing credentialed was stored;
  - the name constraints, checked with Go, OpenSSL, Node and the JDK.
- **Log viewer** (Playwright, `e2e/`), with a 500k-line fixture:
  - no frame over 50 ms;
  - search;
  - ReDoS timeouts;
  - follow mode;
  - groups;
  - ANSI;
  - XSS fixtures that render as text.
- **End to end** (`e2e/github/`, a test App and test repo with their own
  deployment id), before each release:
  - 30 jobs over 3 sizes on 2 boxes;
  - a cancellation mid-queue;
  - a re-run;
  - a fork-PR refusal, both by the scheduler and by the hook (forced
    cross-class);
  - an agent update mid-job (the job must finish);
  - a control plane restart mid-placement;
  - **Reboot** on a box with a busy job: no new placements, the job
    finishes, the box reboots and rejoins, and the drain clears; then
    **Reboot now** fails its running job and reboots at once;
  - with `E2E_OS_UPDATE=1`, a real Flatcar update (copy Foreman's
    `e2e/flatcar/run.sh`): first-boot version, then a newer one flagged,
    rebooted from the page, and the flag cleared.
- **Crew's own CI** runs on GitHub-hosted runners, never on Crew.

## 24. Spikes

Run these first. They decide details, not the architecture.

| # | Question | How | If it fails |
|---|---|---|---|
| S1 | Retired nested Apple silicon workers in issue #162. | New Mac workers use the native vz driver. | Existing workers drain while operators migrate. |
| S2 | **Resolved** by ntodd/foreman#132: Flatcar arm64 boots under vfkit's EFI bootloader on an M4 Max, and the prep boot of §12.3 stages the Ignition. Its e2e run covers enrollment, reboots, a killed VM, sleep and a real Flatcar update. | S3 covers operation as a LaunchDaemon | None needed |
| S3 | Under launchd, with nobody logged in, after a reboot: does VZ work from a LaunchDaemon as `_crewvm`? Does the `sandbox-exec` profile work? Can the helper reach the cache VM (local network privacy)? Does vfkit, with NAT networking, work from a LaunchDaemon (Foreman's runs as a LaunchAgent), and as `_crewvm`? | Install, reboot, test | LaunchAgents can't be the fallback (local network privacy, and nobody is logged in). Run vfkit as root and document it. For `mac-vz`, run unsandboxed as `_crewvm`, documented in security.md. |
| S4 | Is the `crew-vz` netstack isolated and fast enough? | Conformance 5 plus `iperf3` and `docker pull` (≥ 1 Gbit/s) | First, `VZVmnetNetworkDeviceAttachment` with one vmnet network per VM (macOS 26+), if conformance 5 passes (Apple doesn't document isolation between networks). Second, VZ NAT plus a pf ruleset (needs root). |
| S5 | Do page capture and worker-log parsing work at the pinned runner version (naming, timestamps, read-after-delete, step records)? **Are pages masked?** | A job with a secret, `::add-mask::`, nested groups and a 20 MB step | Unmasked pages: no live log (§16.2). Worker log won't parse: steps from the API while watched, and page order otherwise. |
| S6 | Does a JIT runner get exactly the labels passed, and nothing else? How long does an unused one stay registered? | Register `[crew-m]`; check it in the API; run `runs-on: [self-hosted, crew-m]` against it (must not match); leave one unused for 25 h | Defaults added: include them in every class key on both sides. Lingering runners are handled by Crew's GC. |
| S7 | crew-guest's boot cost | Kernel start to `GET /v1/payload` | Rewrite its boot path as a small static binary (Later). It doesn't block v1. |
| S8 | Mirrors (Design A) or interception (Design B)? Does dockerd with the containerd image store honour `hosts.toml`, in `/etc/docker/certs.d` or `/etc/containerd/certs.d`, for non-Docker-Hub registries, through a mirror at `10.199.0.1`? | Docker (pinned) in the guest; public and private pulls from every host in §15.3 | Design B |
| S9 | How stale can a runner be before GitHub stops assigning it jobs? Does a decoded JIT config's `.runner` carry `DisableUpdate: true`? | GitHub docs and changelog; decode a JIT config; try an old runner | Adjust the freshness thresholds. If JIT runners don't disable updates, find the supported switch, or block the runner's update endpoint inside the guest image. |
| S10 | Do GitHub-hosted Ubuntu runners have `/dev/kvm`? Does the jailer `exec` Firecracker so the unit's main PID is the VMM? Does `--no-api` work for the whole lifecycle we need? | A workflow running Firecracker under the §11.3 unit | Conformance runs on a Crew box. If the PID isn't the VMM, add `-p PIDFile=` with the jailer's pid file. If `--no-api` is too limiting, keep the API socket inside the jail, owned by the VM's uid. |
| S11 | Boot latency end to end on each box type | 20 concurrent starts | p95 over 10 s: look at snapshot restore (Later) |
| S12 | How does a box learn the site's public egress IP for `site4`? | Compare the Tailscale endpoint the control plane sees with `curl` from the box to a fixed echo service | The agent asks a fixed echo service (configurable) at boot and every 10 minutes |

S10's jailer and `--no-api` questions were answered under Firecracker
(`docs/architecture.md`) and no longer apply: Linux boxes run Cloud
Hypervisor (§11.3). Whether GitHub-hosted runners have `/dev/kvm` is
still open.

## 25. Build order

Each step ends with something that runs.

1. **Spikes that need no product code:** S3 (with throwaway helpers),
   S5, S6, S8, S9, S10. Write the results into `docs/architecture.md`
   "Spike results", as in Foreman.
2. **The repo skeleton:**
   - the Mix projects and `native/`;
   - CI: format, warnings as errors, credo, sobelow, tests, govulncheck;
   - `crew_protocol` with labels, commands, events and guest bodies.
3. **Control plane basics:** copy Foreman's accounts, sign-in, setup,
   layouts, components and CSS, plus Crew's manifest. **Done when:** you can
   sign in on a fresh deployment, and the App is created with webhooks.
4. **GitHub intake:** the webhook endpoint, deliveries and redelivery,
   upserts, classification, run attempts, the reconciler, and repo sync.
   **Done when:** real runs show on the Runs page, with Crew jobs queued and
   the rest `not_ours`.
5. **The agent and the null driver:**
   - connection, enrolment, ops, `vm.start` and `vm.stop`;
   - the guest API, crew-guest against a stub runner;
   - logs with epochs.

   **Done when:** a fake VM lifecycle is visible in the UI.
6. **Scheduler:** the plan, the VM state machine, reaping, stalls,
   quarantine, the property tests. **Done when:** the worked example and the
   transition table pass, simulated on the null driver.
7. **Guest image:** the kernel, the pinned packages, crew-guest, the runner,
   the job-started hook. **Done when:** a real job runs in a Firecracker VM
   on a `linux-metal` box with a JIT runner.
8. **The Firecracker driver, complete:** `crew-vmctl`, the jailer unit,
   nftables, leases, rate limits, adoption, the disk watchdog. **Done
   when:** conformance passes on `linux-metal`. (Built on Firecracker.
   Every Linux box has since moved to Cloud Hypervisor, §11.3: the same
   crew-vmctl, nftables, leases, adoption and watchdog, with its own
   unit and Cloud Hypervisor's rate limiters.)
9. **crew_cache:** per S8 (Design A or B), with DNS, the store, the CA chain
   and management. **Done when:** conformance item 4 passes.
10. **Live logs and telemetry:** capture per S5, storage, the final log,
    the log viewer, VM metrics, timings, the job page.
11. **The UI, complete:** dashboard, runs, stack view, queue, repos, boxes,
    admin pages, masking.
12. **Host VMs:** Ignition, reprovisioning, the `linux-vm` docs,
    the two launchers, the cache and service VMs, then S1 and S12. **Done
    when:** the M3 box passes conformance (or becomes `mac-vz` per S1).
13. **The vz driver:** `crew-vzd`, `crew-vz`, the netstack, the sandbox, the
    macOS install, S4. **Done when:** the M1 passes conformance.
14. **Releases and updates:**
    - signing in a protected environment;
    - the release workflow;
    - agent and cache self-update on Linux and macOS;
    - `crew-update`;
    - image rollout;
    - S7 and S11 measured.
15. **Hardening:** `docs/security.md`, the red-team list (§19.6) worked
    through, the end-to-end suite (§23).
16. **Migration:**
    - aliases for existing labels;
    - move streamhop, clerkcast, capsend, zbtv, zbtv-live, next and foreman
      over one at a time;
    - deregister and stop `~/docker-runners`.

## 26. Decisions

| Topic | Decision |
|---|---|
| Languages | Elixir everywhere. Go only in `native/` (Apple framework helpers and the Linux root helper), with vendored modules. |
| Layout | A monorepo of separate Mix projects |
| Registration | Repo-level JIT runners (v1) |
| Scheduling unit | Class = (repo, label key). Supply tracks demand, and excess is reaped. |
| Job state | Classification and GitHub state are separate fields. Capacity problems block a job; they never make it unsatisfiable. |
| Webhooks | Tailscale Funnel on :8443 to a one-route endpoint; redelivery plus a reconciler |
| Sizes | Admin-defined named sizes; labels `crew[-size][-arch]` |
| Overcommit | Memory never (VMM overhead counted); CPU 1.5× per box |
| VM lifetime | VMs survive agent restarts (systemd units through `crew-vmctl`; `crew-vzd` on macOS) |
| Agent privilege | Unprivileged agent; a root helper with fixed verbs (Linux) |
| Linux VMM | Cloud Hypervisor on every Linux box, started by crew-vmctl as a per-VM uid with no capabilities and Landlock. It replaced Firecracker and its jailer on Flatcar boxes. |
| Guest network | A /30 per VM. nftables with static interface matching and pre-conntrack anti-spoofing (Linux); a per-VM userspace stack (vz). IPv4 only. |
| Registry cache | Per-box pull-through for allowlisted public images. Upstreams compiled in; tags always resolved upstream. Mirrors (A) or interception (B) per S8. |
| Live logs | Captured in the guest from runner pages, stored per VM; GitHub's log is authoritative once fetched |
| Fork PRs | Refused by default, enforced by the runner's job-started hook in the VM |
| Host OS | Flatcar stable, which applies its own signed updates; reboots only by an admin, as drain then reboot (Foreman's model); state on the data disk |
| Clones | Reflink (XFS) / clonefile (APFS); never a full copy |
| Auth | Foreman's, plus GitHub repo-access scoping for members |
| Box trust | Capabilities pinned at enrolment; changes need an admin's approval |

## 27. Later

- **Org-level runners** for org installations: a Crew runner group, and
  classes per `(org, label key)`, so one idle VM serves any repo. It only
  needs the org's "Self-hosted runners" permission.
- **Snapshot restore** for sub-second boots: VMGenID, reseeding after
  restore, and never restoring the same snapshot twice without reseeding.
- **Sticky cache disks** per (repo, arch), promoted only from
  default-branch jobs.
- **A local `actions/cache` server.**
- **Per-repo egress policies** by hostname.
- **macOS guests** on vz (Apple allows 2 per Mac).
- **More drivers:** QEMU microvm. Cloud Hypervisor, the Linux driver now
  (§11.3), also offers GPU passthrough and virtio-fs.
- **Dropping Firecracker from the guest image** once no box runs it:
  virtio-mmio, the i8042 keyboard and `ctrl-alt-del.target`, and
  crew-guest's `reboot=k` path (§13.1, §13.5).
- **A warm pool** of pre-booted idle VMs per popular class.
- **crew-guest's boot path as a static binary,** if S7 says so.

---

## Appendix A: review log

Revision 1 was reviewed independently for (a) correctness and completeness
and (b) security and platform realism. Every finding was accepted. The main
changes, by area:

| Area | Change |
|---|---|
| Fork PRs | Enforced in the VM by the runner's job-started hook. The control-plane check now fails closed: run lookups are essential, and unknown runs are blocked. A refused job taken by a Crew runner is killed. |
| Scheduler | Separate classification and GitHub state; capacity problems block instead of making jobs unsatisfiable; offline boxes leave supply; excess reaping; stalled classes; usable-image rules; disk projected per placement; VMM overhead counted; per-VM maxima; fairness recomputed per placement; the plan is pure and JIT generation moved out of the scheduler; a corrected and derivable worked example. |
| VM lifecycle | A full transition table; timeouts delete the runner first; failed-but-alive VMs handled; recovery on control plane boot; `vm.start` never resent and idempotent by id; collision-free runner names scoped to the deployment. |
| GitHub | Crew's own manifest (webhooks on, Administration: write); a write-rate bucket; budget classes; a budgeted reconciler that fetches per run; the job-log format; run attempts as separate rows; conditional upserts; Funnel-aware client IPs; signed webhooks never rate-limited. |
| Agent | An unprivileged agent with the `crew-vmctl` root helper; all state on the data disk; guest sessions persisted; log epochs, acks and resends; `crew-vzd` instead of `launchctl submit`; macOS local network privacy; a sandboxed `_crewvm` helper. |
| Firecracker | A working jailer + systemd-run unit (no jailer cgroups); unique uids by lease; clone ownership; regular files for logs and metrics; console caps; graceful stop through the guest API, since `SendCtrlAltDel` is x86-only. |
| Network | Static `crewt*` rules that fail closed; pre-conntrack anti-spoofing; conntrack caps on input and forward; `site4` against hairpin access; IPv6 and RA hardening; networkd kept off the taps; firewall verification gates placement. |
| Cache | Upstreams compiled in, with no runtime overrides; tags never resolved through the parent; `/v2/` passed through; an anonymous token flow; anonymous-failure fallback; an `Accept`-aware tag cache; an intermediate CA with exclusions and the root key destroyed; mirrors preferred if S8 allows; other trust stores configured; a separate cache VM on the M1; a hardened DNS resolver. |
| Supply chain | Snapshot-pinned packages and a lock file; Flatcar and kernel signatures checked; Go modules vendored and checked with govulncheck; the signing key in a protected environment; first install from GitHub release assets, checked against the published fingerprint; a documented review gate per bump. |
| Guest | systemd packages; a kernel config checked by `check-config.sh` and a Crew list; IPv6 loopback kept; the `DisableUpdate` check; extra trust-store variables; buffering when the guest API is unreachable. |
| Flatcar | `srv-crew.mount`; identity and agent on the data disk; reprovision Ignition; Tailscale on boxes; `wss://` only; Docker masked on boxes; a valid userns sysctl. |
| Host VMs (revision 3) | After ntodd/foreman#132: `crew-hostvm` dropped for pinned vfkit; the Ignition staged by a prep boot, since vfkit's `--ignition` needs vsock in the initrd and macOS can't write the btrfs OEM partition; `linux-vm` gets a launcher copied from Foreman's sandboxed QEMU service; the Ignition fetched by token; the OEM copy of the Ignition deleted after enrollment; the RTC clock sync on VZ; `/etc` noexec and console handling; sparse disks on APFS; LaunchDaemons where Foreman uses a LaunchAgent; a sleep warning. S2 closed. OS updates switched to Foreman's model: Flatcar updates itself, `box.reboot` reports it, and an admin's **Reboot** drains and then reboots through `box.restart` and `crew-vmctl reboot`; the service VM and cache VM get their own reboot paths. |
| UI | Masking for members everywhere; PubSub carrying ids only; access re-checked per event; ReDoS limits; byte caps; safe raw downloads; annotation links built, never auto-linked; empty states. |
