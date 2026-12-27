# Run a Crew worker alongside Foreman on Linux

A native worker runs one Cloud Hypervisor process per job using the physical machine’s KVM, as every Linux box does. The control plane can run elsewhere. Crew’s x86-64 release build takes the static VMM and checksum from Foreman’s pinned release manifest, so both run the same Cloud Hypervisor build. Each product owns its service identities, VM disks, network interfaces and updates.

## Install on Debian or Ubuntu

Use Debian 13 or Ubuntu 24.04 on x86-64. The package requires glibc 2.39 or later. Install the matching control-plane release first and select its x64 guest image. Use a guest image from the same release. Its kernel has the PVH entry point Cloud Hypervisor boots through, and its guest service powers off Cloud Hypervisor when a job ends.

1. Provide an empty dedicated XFS filesystem mounted persistently at `/srv/crew`, with reflinks and project quotas enabled. Crew takes ownership of that filesystem. Enrollment checks the mount and never formats a disk. Reserve `10.199.0.1`, `10.200.0.0/16`, UID/GID 200001–216383, and the service names `_crewagent`, `crewvm` and `crewcache`. The host needs KVM, TUN, systemd and cgroup v2. Foreman’s default guest address pool is `10.250.0.0/16`.
2. Download `crew-worker_VERSION_amd64.deb`, its `.sha256` and its `.sig` from the same GitHub release. From a trusted Crew checkout, verify the files and install the package. Replace `VERSION` with the release number.

   ```sh
   packaging/debian/verify.sh ./crew-worker_VERSION_amd64.deb packaging/release/release-key.pub
   sudo apt install ./crew-worker_VERSION_amd64.deb
   ```

3. In **Boxes → Add box**, choose **Debian or Ubuntu on x86-64**. Run the displayed enrollment command and enter the join token at the prompt. Set the total budget for job VMs with `--cpus` and `--memory-mib`. For example, this reserves a maximum of eight CPUs’ time and 16 GiB for jobs on the shared machine.

   ```sh
   sudo crew-worker-enroll https://crew.example.org build01 --cpus 8 --memory-mib 16384
   ```

The defaults are two CPUs and 8192 MiB. The kernel enforces aggregate job limits through `crew-jobs.slice`. Leave capacity for Debian, Foreman, the Crew agent and its cache. Enable IPv4 forwarding in the host's persistent network configuration before enrollment and use a kernel with Landlock enabled. Crew needs TCP ports 53, 80, 443 and 7777 and UDP port 53 on `10.199.0.1`, plus TCP port 7780 on loopback for authenticated cache management. Crew installs its own nftables table. Forwarded traffic between unrelated interfaces passes through Crew’s chain. The host’s remaining firewall rules still apply. Enrollment refuses a host whose IPv4 firewall drops forwarded or incoming traffic by default and has no rule for Crew’s `crewt*` interfaces. Crew leaves host reboots to the operator.

Docker sets that forwarding policy to drop when it starts on a host where IPv4 forwarding is off. Turn forwarding on in `/etc/sysctl.d`, then reboot, and Docker leaves the policy alone. To keep a drop policy, accept Crew’s traffic in both directions, in a way that survives a reboot. With Docker, that’s:

```sh
sudo iptables -I DOCKER-USER -i crewt+ -j ACCEPT
sudo iptables -I DOCKER-USER -o crewt+ -j ACCEPT
```

The `ufw` firewall also drops incoming traffic, which includes the job VMs’ requests to Crew on `10.199.0.1`. Enrollment checks this once, so check again if you change the firewall later.

The agent and cache come from the control plane’s signed release set. APT manages the enrollment package and service definitions. Crew’s existing Deployment workflow manages signed runtime updates and rollback. To diagnose enrollment, use `journalctl -u crew-agent -u crew-net -u crew-cache`. Rerun the same enrollment command to resume an interrupted install. Without `--cpus` and `--memory-mib`, a rerun keeps the budget the host already has. An expired token can be replaced with a new token from Add box.

## Re-enroll a worker

Crew never reuses a box name, and a join token always makes a new box. To bring back a host that already has Crew installed, add a new box for it and re-enroll the installation with `--reenroll OLD_NAME`, where `OLD_NAME` is the box the host is enrolled as now. Re-enrollment keeps the installed runtime, the data on `/srv/crew`, the service users, the network setup and the control plane URL.

Use the join token issued for the name on the command line. Crew refuses a token issued for another box before using it, so the token stays good for its own box, and `crew-worker-enroll` reports that the token is for another box.

Re-enrollment keeps the host’s CPU and memory budget unless you pass `--cpus` or `--memory-mib`. While a re-enrollment is unfinished, leaving them out keeps the budget that re-enrollment was given. It is also the only way to change an enrolled worker’s budget, because a rerun without `--reenroll` refuses different settings.

With `--reenroll`, `crew-worker-enroll` always asks for a join token. It refuses when `OLD_NAME` isn’t the box this host is enrolled as, and while any job VM is running. To see what blocks it, run `systemctl list-units 'crew-vm-*'`. Once the new settings check out, it stops `crew-agent`, waits up to 30 seconds for `crew-vmctl` to finish or drop the agent’s last requests, including ones still queued in systemd, and checks for job VMs again. If anything fails up to that point, it starts the old agent again. From the stop until everything the agent reads is on disk, with the new token written last, `crew-agent` stays masked for the current boot so nothing else can start it early, and `/etc/crew-box/reenroll-pending` records the unfinished re-enrollment. Then it deletes the old agent identity in `/srv/crew/agent/identity.json` and any unused join token from an earlier attempt, restarts the empty `crew-jobs.slice` if the budget changed, records the new settings and starts the agent with the new token. If the command stops partway, run the same command again with a valid token. The rerun masks the agent again if a reboot cleared the mask, and releases it only when it finishes. A run without `--reenroll` refuses while a re-enrollment is unfinished and prints the command that finishes it. If that box’s token can no longer be used, re-enroll under another new name instead. If `crew-agent` is masked for any other reason, `crew-worker-enroll` refuses and changes nothing until you unmask it.

The new box is a separate box in Crew. It takes no jobs until an admin accepts its capabilities on its page. Repos restricted with `allowed_boxes` list boxes by ID, so they don’t allow the new box until you add it. The old box’s overrides in its **Capacity** panel don’t carry over.

### Replace a revoked worker

1. Revoke the old box on its page in Crew, if it isn’t revoked already. The **Revoke** panel shows the re-enrollment command with the old name filled in.
2. In **Boxes → Add box**, choose **Debian or Ubuntu on x86-64** and enter a new name. Crew refuses a revoked box’s name.
3. On the host, run the command with the new name and enter the new join token at the prompt. This replaces `build01` with `build02` and keeps the budget.

   ```sh
   sudo crew-worker-enroll --reenroll build01 https://crew.example.org build02
   ```

### Recover from an enrollment that did not complete

If `crew-worker-enroll` reports that the agent has not enrolled, it shows the control plane’s reason when the agent logged one, such as an expired token or a token for another box. Otherwise read `journalctl -u crew-agent`. Then check whether Crew lists the box.

- If the box isn’t on the Boxes page, Crew hasn’t used the name. Rerun the same command. When the token has expired, make a new one for the same name in **Add box** first.
- If the box is on the Boxes page but `/srv/crew/agent/identity.json` doesn’t exist on the host, Crew accepted the token and the agent stopped before saving its key. That name and token are spent. Revoke the box, add a box with a new name, and re-enroll under it. Here `build02` is the name the host was being enrolled as.

  ```sh
  sudo crew-worker-enroll --reenroll build02 https://crew.example.org build03
  ```

## Hardware acceptance

On a disposable x86-64 KVM test host, run the driver conformance suite as a shared host, with a freshly built guest kernel and root filesystem. `--shared-host` sets the host up as a native worker’s for the run, so Crew’s firewall keeps the host’s own forwarding and mangle policies and refuses reboots. It needs a host with no `/etc/crew-box` and no Crew tables, links or units, and no `ip mangle` table of any owner (`nft list tables`): the harness refuses a host with one, which rules out a host running Tailscale, since it has one.

```sh
sudo CREW_REAL_IMAGE_DIR=/path/to/x64-image native/crew-vmctl/kvm/run.sh --conformance --shared-host
```

The harness provisions test units, networking and storage on the test host. For shared-host acceptance, enroll a worker through the package on a separate test machine already running Foreman. Keep a Foreman environment active throughout. Run and cancel a GitHub Actions job, restart the agent during another job, and run concurrent jobs up to the configured budget. Verify Foreman retains network access while Crew reloads its rules and that completed jobs leave no VMMs or TAPs. Repeat after a host reboot and runtime upgrade.

Packaged worker acceptance on Debian and Ubuntu is tracked in [Crew #160](https://github.com/ntodd/crew/issues/160).
Flatcar boxes run Cloud Hypervisor too. One added on Crew 0.3.3 or earlier runs Firecracker until it’s reprovisioned: see [Move a Flatcar box from Firecracker to Cloud Hypervisor](upgrading.md#move-a-flatcar-box-from-firecracker-to-cloud-hypervisor).
