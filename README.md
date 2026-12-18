# Crew

Crew runs GitHub Actions jobs on hardware you own. A workflow picks a runner
with `runs-on`. Crew finds a worker with room, boots a fresh Linux VM, and
registers a single-use runner with GitHub. When the job finishes, Crew
destroys the VM and returns its CPU and memory to the pool.

The dashboard shows which workers (called *boxes*) are online, how much
capacity is reserved, and how long jobs spend waiting for a box and booting.
The screenshots in this guide show an example fleet.

![Crew dashboard with three boxes online, four running jobs, and charts for job throughput, wait time, boot time, and outcomes](docs/screenshots/dashboard.png)

## Run your first job

Once your repository and a box are connected, save this as
`.github/workflows/crew.yml` on the default branch. In GitHub Actions,
open **Try Crew** and choose **Run workflow**. The step prints the guest OS
and CPU architecture in the job log.

```yaml
name: Try Crew
on: workflow_dispatch

jobs:
  runner-info:
    runs-on: crew-m
    steps:
      - run: uname -sm
```

Use the same `runs-on` label in an existing job to move it to Crew. The
built-in `m` size provides 4 vCPUs, 8 GiB of memory, and a 60 GiB disk.

| Label | When to use it |
| --- | --- |
| `crew` | Use the deployment’s default size on either architecture. |
| `crew-m` | Request a medium VM on either architecture. |
| `crew-m-arm64` or `crew-m-x64` | Run a build or test that needs a particular architecture. |
| `crew-s-spare` | Let a small, lower-priority job wait for spare capacity. |

Admins can change sizes under **Sizes & labels**. [Runner labels and sizes](docs/crew_spec.md#7-labels-and-sizes)

## Set up a fleet

The control plane runs in Docker and handles GitHub events, scheduling, and
the web UI. Boxes supply the compute. A box is one machine running the Crew
agent. Its type sets how the agent is installed and what starts the job VMs.
A fleet can mix types.

### Choose a box type

| Type | Host | Job VMs | Job architecture | Shares the machine |
| --- | --- | --- | --- | --- |
| `linux-native` | Debian 13 or Ubuntu 24.04 on x86-64 | Cloud Hypervisor on the host's KVM | x64 | Yes, within a CPU and memory budget you set |
| `linux-metal` | Flatcar installed on the machine | Cloud Hypervisor on the host's KVM | The host's, x64 or arm64 | No. Installing Flatcar erases the OS disk |
| `linux-vm` | Flatcar in a VM on a Linux host with nested KVM | Cloud Hypervisor inside that VM | x64 | Yes, up to the CPUs and memory you give the VM |
| `mac-vz` | macOS 14 or later on Apple silicon | Virtualization.framework | arm64 | Yes, alongside macOS |

- **`linux-native`** suits a Debian or Ubuntu machine that also does other
  work. Jobs run directly on the host's KVM, with no VM in between to
  size. You install a package, give Crew an empty XFS filesystem at
  `/srv/crew`, and keep the host patched and rebooted yourself.
  [Native worker setup](docs/setup/native-linux.md)
- **`linux-metal`** suits a machine you can hand over to Crew. Flatcar
  updates itself and Crew reboots the box when you ask it to. This is the
  only type for arm64 Linux hardware, and the one to pin sensitive
  repositories to.
- **`linux-vm`** suits a Linux host that can't run the native package:
  another distribution, an older release, or an appliance such as TrueNAS
  SCALE where you can't install packages. On the host, Crew is one QEMU
  process running as an unprivileged user. Jobs run two hypervisors deep,
  on nested KVM, which costs some speed and is less proven than bare
  metal.
- **`mac-vz`** is the only type for a Mac. The Mac has to stay awake, since
  a sleeping Mac pauses its jobs. Job network isolation is Crew's own
  userspace stack instead of the kernel's firewall.

All three Linux types run job VMs with Cloud Hypervisor. The `linux-metal`
and `linux-vm` types run the same Flatcar image and agent and differ only
in how they are installed. For how each type isolates a job, see the
[security model](docs/security.md). A Flatcar box added on Crew 0.3.2 or
earlier still runs Firecracker until you reprovision it: follow the
[Cloud Hypervisor move](docs/setup/upgrading.md#move-a-flatcar-box-from-firecracker-to-cloud-hypervisor).
For an existing nested Mac worker, follow the
[mac-vz migration steps](docs/setup/upgrading.md#migrate-a-mac-vm-worker-to-mac-vz).

### Install the control plane and add a box

1. On the control-plane host, create `/etc/crew/crew.env`, owned by root
   and readable only by root. Set `PHX_HOST` to its full tailnet hostname
   and `CREW_ADMINS` to your GitHub login. Generate separate values for
   `SECRET_KEY_BASE` (`openssl rand -hex 64`) and `CREW_ENCRYPTION_KEY`
   (`openssl rand -base64 32`). Save the command outputs as the values.
2. From the checkout root, run `sudo docker compose -f docker/compose.yml up -d`
   with Docker Compose 2.30 or later. The default image stores SQLite data
   in the `crew-data` volume. Follow the Tailscale commands in the Compose
   file to serve the dashboard on your tailnet and expose the GitHub webhook
   listener through Funnel. [Compose configuration](docker/compose.yml)
3. Open `https://<your-tailnet-host>/setup` and enter the one-time token
   from `sudo docker logs crew`. Create the GitHub App and install it on
   the repositories whose jobs Crew should run.
4. Sign in, open **Boxes → Add box**, and choose the host type. Follow its
   enrollment instructions. When the dashboard shows the box taking jobs,
   run the example workflow above.

For more on host requirements, network access, and what a job VM can reach,
see the [deployment guide](docs/crew_spec.md#5-hosts-and-deployment) and
[security model](docs/security.md).

## See where the capacity goes

**Usage** separates time spent running jobs from time spent booting, idle,
or tearing down VMs. Start with the fleet totals, then look by box,
repository, or runner size to see what used the capacity.

![Seven-day usage report with job and VM minutes, time spent in each VM phase, and a breakdown by box](docs/screenshots/usage.png)

**Right-sizing** uses measurements from recent runs to suggest changes to
`runs-on`. In this fleet, the test job peaked at 1.1 GiB across eight runs
on an 8 GiB VM. The report suggests `xs` for that job and a larger size
for an end-to-end job that ran out of memory.

![Right-sizing hints for a repository, including a smaller test runner, a custom build size, and more memory for an end-to-end job](docs/screenshots/right-sizing.png)

## Upgrades and development

Before updating, check the fingerprint on **Deployment** against the
[release signing key](packaging/release/release-key.pub). Crew’s Ed25519
key is `SHA256:TrcrLZdM0LoA/2ExLBqg2MH7QNVZazyPsHqhb5jDt+8`.
See the [upgrade guide](docs/setup/upgrading.md) for updates and rollback.

The control plane, box agent, guest, registry cache, and shared protocol
are separate Mix projects in [apps/](apps/). The VM helpers live in
[native/](native/) and the guest and Flatcar build files in [images/](images/).
The [design spec](docs/crew_spec.md) and [architecture notes](docs/architecture.md)
cover how the pieces fit together, including what Crew shares with
[Foreman](https://github.com/ntodd/foreman).

With the tool versions in [mise.toml](mise.toml) installed, run the
shared protocol tests from the checkout root.

```sh
cd apps/crew_protocol
mix deps.get
mix test
```
