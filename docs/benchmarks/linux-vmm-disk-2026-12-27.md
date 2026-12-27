# Job disk performance under Firecracker and Cloud Hypervisor

Measured December 27, 2026. With direct I/O and guest flushes passed through, Cloud Hypervisor made small synced writes about ten times slower than Crew 0.3.3's Firecracker setup. Mounting the guest's disk with `nobarrier` removed the difference. Crew now does that.

Values are medians of four runs, in seconds.

| Test | Firecracker (0.3.3) | Cloud Hypervisor, flushes passed on | Cloud Hypervisor, `nobarrier` |
| --- | ---: | ---: | ---: |
| 300 SQLite commits | 0.46 | 3.97 | 0.26 |
| 1,000 4 KiB writes, each with `fdatasync` | 0.32 | 3.79 | 0.32 |
| `dpkg -i`, 2,000 files | 0.70 | 0.55 | 0.47 |
| Write 1 GiB | 4.80 | 3.31 | 3.33 |
| `sync` after it | 1.25 | 0.05 | 0.05 |
| Read it back, guest cache dropped | 1.22 | 0.54 | 0.42 |
| Read `/usr/lib` and `/usr/share`, guest cache dropped | 3.63 | 4.29 | 4.13 |
| Touch 1.5 GiB of memory | 5.05 | 3.99 | 3.92 |
| 1.5 million SHA-256 rounds, one thread | 0.46 | 0.30 | 0.27 |
| Kernel start to first process | 1.58 | 0.75 | 0.73 |

Reading many small files was the one test where the medians favour Firecracker, whose reads can come from the host's page cache. The ranges overlap: 2.70 to 6.78 s against 4.02 to 5.28 s.

## Four VMs at once

Three bursts of four VMs under each, 12 VMs in all. Values are medians per VM, in seconds.

| Test | Firecracker (0.3.3) | Cloud Hypervisor, `nobarrier` |
| --- | ---: | ---: |
| 300 SQLite commits | 0.18 | 0.24 |
| 1,000 4 KiB writes, each with `fdatasync` | 0.22 | 0.36 |
| `dpkg -i`, 2,000 files | 0.56 | 0.54 |
| Write 1 GiB | 4.86 | 3.11 |
| `sync` after it | 1.18 | 0.05 |
| Read it back, guest cache dropped | 1.50 | 0.43 |
| Read `/usr/lib` and `/usr/share`, guest cache dropped | 4.91 | 3.46 |
| Touch 1.5 GiB of memory | 5.44 | 3.75 |
| Whole run, from container start to VM exit | 22.96 | 13.96 |

## How it ran

The host was a Ryzen 9 9950X with a Samsung 9100 PRO, running Ubuntu 24.04.5 on kernel 7.0.0-44. It was busy with other work throughout (load average around 70 on 32 threads), so small differences here mean little. Firecracker 1.17.0 and Cloud Hypervisor 54.1 were the pinned release binaries. Each VM had 2 vCPUs, 4,220 MiB and a fresh copy of the same disk, in a container limited to 4,500 MiB and 2 CPUs (3 for the bursts, which is the quota Crew now sets). There was no network device. The order of the configurations was reversed every other round.

Both booted the x64 guest image CI built for this change. Firecracker used its default drive settings, as Crew 0.3.3 did. Cloud Hypervisor used direct I/O without transparent huge pages, as `crew-vmctl` does. Production clones the disk on XFS; this host's filesystem is ext4 on LVM.

The raw file also has two configurations Crew doesn't use: `ch-noflush`, which sets the guest's `write_cache` to `write through`, and `ch-buffered-noflush`, which adds the host's page cache. [Raw measurements](linux-vmm-disk-2026-12-27.jsonl)
