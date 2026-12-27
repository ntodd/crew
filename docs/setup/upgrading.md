# Upgrading the control plane

The control plane runs from [`docker/compose.yml`](../../docker/compose.yml),
with its settings in `/etc/crew/crew.env` and its data (the SQLite
database, logs and mirrored guest images) in the `crew-data` volume. A
release publishes `ghcr.io/<owner>/crew:X.Y.Z` (SQLite) and
`:X.Y.Z-pg` (Postgres), which carry that release's agents, caches and
guest image manifests ([releasing.md](../releasing.md)). Upgrading is a
pull and a restart: migrations run on boot, the image registers what it
carries, and boxes then follow its agent.

Jobs keep running through it. VMs don't depend on the control plane
being up, and boxes reconnect when it's back.

An upgrade keeps the host's `compose.yml`. When a release changes it,
its notes say so: take the new one from the release's checkout and
`sudo docker compose up -d` to recreate the container with it. One that
adds `CREW_TRUSTED_PROXIES: ${CREW_TRUSTED_PROXIES-gateway}` makes rate
limits key on each client again rather than the Docker bridge; until
then they share one, as before.

## From the Deployment page

The control plane checks `CREW_UPDATE_REPO`'s releases (default
`ntodd/crew`) daily, and at its first boot; `CREW_UPDATE_CHECK=false`
turns that off. The Deployment page shows the running version and the
newest release, and once the host's updater is installed, an admin's
**Update to X** button.

For SQLite, the page estimates dashboard downtime before you confirm. It
counts the data the updater will archive, including the database, job and
VM logs, and agent releases. Mirrored guest images are excluded. The range
allows for compression, verification and restart. The image download happens
while Crew is still online. Disk speed and migration time vary by host.
For example, 3 GiB gives a rough estimate of 3–10 minutes offline.

The control plane can't replace its own container, so `crew-update`,
a script run as root by a systemd path unit on the host, does it. The
button writes the version to `/var/lib/crew-update/request/`, mounted
into the container, and the updater:

1. takes it only if it's `X.Y.Z` and newer than the running version, and
   pulls that version from the running image's repository (`-pg` for
   Postgres). A version is all the control plane can ask for.
2. stops the control plane and backs up the `crew-data` volume to
   `/var/lib/crew-update/backups/`, keeping the last three. The
   mirrored guest images aren't in the backup: they're large, and the
   control plane downloads them again.
3. pins the version in the `.env` beside `compose.yml` (`CREW_IMAGE`)
   and starts it.
4. waits up to five minutes for `/healthz`. If the new version doesn't
   answer, or keeps restarting, it restores the backup and the previous
   version, so the database is as it was.
5. replaces itself with the copy the new image carries.

Anything else that goes wrong once the control plane is stopped (the
backup fails or fills the disk, systemd's 30-minute timeout stops the
run) also starts the previous version again, with its `.env`, and with
the backup restored if the new version had started. If the host goes
down mid-update, the updater finishes putting the previous version back
when it comes up: it keeps its progress in
`/var/lib/crew-update/run.state`, and the path unit starts it whenever
that file exists.

A backup is read back whole before the update goes on, and again before
a rollback empties the volume to restore it. If it has gone missing or
can't be read by then, the updater restores nothing: it leaves the data
as the new version left it and Crew stopped, and the Deployment page and
`crew-update status` say so. Restore an older backup by hand (below), or
start the new version again, as the release notes suggest.

The page follows along and reconnects once the new version is up. Read
the release notes first all the same: they say whether the protocol
changed and which migrations run.

Install the updater once, as root, from the image the control plane
runs, with the path to its `compose.yml`:

```sh
img=$(sudo docker inspect -f '{{.Config.Image}}' crew)
sudo docker run --rm --entrypoint cat "$img" /app/updater/crew-update |
  sudo sh -s -- install /opt/crew/compose.yml
```

It needs `compose.yml` to mount `/var/lib/crew-update/request` and
`/var/lib/crew-update/status`, as `docker/compose.yml` does; the
installer says so if they're missing. Root's Docker login is what
pulls the image.

On the host:

```sh
sudo crew-update status                 # the last run
sudo journalctl -u crew-update          # what it did, and the new version's logs if it rolled back
ls /var/lib/crew-update/backups/        # the volume backups
```

With Postgres there's no volume backup: take a snapshot at your
provider first. A failed update still goes back to the previous
version, but the database keeps whatever the new version's migrations
did.

To remove it: `sudo systemctl disable --now crew-update.path`, then
delete `/usr/local/sbin/crew-update`, the two
`/etc/systemd/system/crew-update.*` units and `/etc/crew/update.conf`.

What the container can and can't do here: it writes to `request/` and
nowhere else, and reads `status/` read-only. The updater reads at most
a line of at most 32 bytes from `request/version`, after renaming it
out of the container's reach, and acts only on a newer `X.Y.Z` from
the repository already running. So a compromised control plane can ask
for a newer release, or nothing: not another image, not a downgrade,
not a command. Images aren't signed; the updater trusts the registry as
`docker compose pull` does.

## By hand

1. Back up (below).
2. Read the release notes.
3. Point `CREW_IMAGE` at the new version in the `.env` beside
   `compose.yml`, then:

   ```sh
   sudo docker compose pull
   sudo docker compose up -d
   ```

4. `sudo docker compose ps` shows it healthy once `/healthz` answers.
   If the log says a bundled tarball or guest image "wasn't
   registered", the release key the control plane trusts isn't the one
   the release was signed with: compare the Deployment page's
   fingerprint with the release notes'.

## Backing up SQLite

The database runs in WAL mode, so copy the volume with the control
plane stopped:

```sh
cd /opt/crew   # wherever compose.yml is
sudo docker compose stop
sudo docker run --rm -v crew-data:/data:ro -v "$PWD":/backup debian:trixie-slim \
  tar --exclude=./images -czf "/backup/crew-data-$(date +%F).tgz" -C /data .
sudo docker compose start
```

To restore one (an updater backup, or your own):

```sh
sudo docker compose stop
sudo docker run --rm -v crew-data:/data -v /var/lib/crew-update/backups:/backup:ro debian:trixie-slim \
  sh -c 'find /data -mindepth 1 -maxdepth 1 ! -name images -exec rm -rf {} + &&
         tar --numeric-owner -xzf /backup/crew-data-0.2.0-20261104T101500Z.tgz -C /data'
sudo docker compose up -d
```

## Rolling back

Point `CREW_IMAGE` at the previous version and `up -d` again.
Migrations don't run backwards, so check the notes of the release
you're leaving; one that changed the database in a way the older
version can't read means restoring the backup from before the upgrade.

The protocol sets a floor: the control plane accepts agents on its own
protocol and the one before (§10.5), so once boxes run agents on a
newer protocol, a control plane older than that refuses them. The
release notes say when the protocol changes.

A control plane on 0.3.3 or earlier refuses what a box on Cloud Hypervisor
reports, and its x64 guest images don't boot there. Once a box has moved,
or you've added a new Linux one, rolling back that far leaves the box
without jobs until you upgrade again. Run the new control plane for a few
days before you move the first box.

## Move a Flatcar box from Firecracker to Cloud Hypervisor

Every Linux box now runs its job VMs under Cloud Hypervisor. A
`linux-metal` or `linux-vm` box added on Crew 0.3.3 or earlier runs them
under Firecracker, and keeps doing so on the agent it has until you
reprovision it: a new OS disk over its data, from an Ignition that
brings the new release. The box keeps its data, name, identity and
tailnet node, and jobs, labels and sizes work as before. Each box takes
one reboot, and no jobs from the drain until you accept its new
capabilities.

1. Update the control plane first, to a release after 0.3.3, as above.
   Its image carries the release the boxes move to. **Deployment** then
   lists every box still on Firecracker under **Boxes to reprovision**.
2. **Before you reprovision an x86-64 box,** make this release's x64
   guest image the x64 default on the **Images** page (the newest is,
   unless an older one is pinned: pin this one instead), and wait until
   the page shows it ready on the box. Guest images up to 0.3.3 were
   built without the PVH entry Cloud Hypervisor needs to boot an x86-64
   kernel. Once the box has moved, its agent reports such an image as
   failed, saying why, and the box can't run a job until it has an
   image it can boot. arm64 boxes boot the older images as they are.
3. Open the box in **Boxes** and choose **Drain**. Idle runners are
   stopped and busy jobs run to completion. Wait until its VM list is
   empty: jobs still running when the box reboots are lost.
4. In the box page's **Reprovision** panel, choose the box's
   architecture. The panel names the release the Ignition brings (it
   should be the one you updated to); if it says this control plane has
   no release for the target, the Ignition can't move the box. If it
   names 0.3.3, stop: boxes follow the newest full release ahead of any
   prerelease, so a control plane running a prerelease still hands out
   0.3.3, which leaves a box on Firecracker and can't be installed on a
   new one. Move boxes with a full release. On a
   `linux-metal` box, check the OS disk's `/dev/disk/by-id/` path (the
   page fills in the one the box was added with) and, on a box with a
   separate data disk, the data disk. Add a break-glass SSH key if you
   want to log in to the box afterwards: a new OS disk keeps no other
   key, except the launcher's own on its VMs. Choose **Download
   Ignition**. The file is `crew-NAME-ARCH-reprovision.ign` and holds no
   join token or Tailscale key.
5. Apply it in one of three ways. The box page shows each command with
   the file name filled in.
   - **A `linux-vm` box the launcher made:** first update the launcher
     on the host. One installed before this release stops waiting after
     10 minutes, and a boot that moves the box to a new release can take
     longer. Run the install command again (the box page shows it with
     your control plane's URL); on a host that already has a box it
     updates the launcher in place, keeps the box, its disks and its
     enrollment, and asks for no join token:

     ```sh
     curl -fsSL https://CONTROL-PLANE/agent/linux-vm.sh | sudo sh -s
     ```

     Then copy the file to the host and run
     `sudo crew-box reimage crew-NAME-ARCH-reprovision.ign` there. It
     writes a fresh OS disk from the launcher's Flatcar, stages
     the Ignition and starts the box; the data disk stays as it is. Don't
     use `flatcar-reset` on these: the launcher gives its VM its own
     Ignition, which would win.
   - **From Flatcar's live image,** on a `linux-metal` box or a
     `linux-vm` built by hand: boot the machine or VM from the live
     image, copy the file in, and run the page's command, where
     `OS_DISK` is the by-id path, or `/dev/vda` on a hand-built VM:

     ```sh
     sudo flatcar-install -d OS_DISK -i crew-NAME-ARCH-reprovision.ign && sudo reboot
     ```

     With a separate data disk the page's command first checks with
     `lsblk` that the OS disk doesn't hold the data device. On a one-disk
     `linux-metal` box Crew's data is partition 10 of the OS disk: this
     Ignition keeps it, and installing Flatcar any other way erases it.
     That includes an install that stops half way: if the machine loses
     power after `flatcar-install` has written the disk and before it
     has copied the Ignition in, the next boot from that disk has no
     partition 10 and Flatcar grows its root filesystem over the data.
     On a one-disk box you can reach over SSH, use the in-place reset
     below instead, which never rewrites the partition table. If you do
     use the live image there, don't let the machine boot from its disk
     until the command has finished.
   - **In place, over SSH,** on a `linux-metal` box or a `linux-vm` built
     by hand, without the live image: copy the file to the box and run
     there

     ```sh
     sudo flatcar-reset --ignition-file crew-NAME-ARCH-reprovision.ign --keep-paths '/etc/ssh/ssh_host_.*' && sudo systemctl reboot
     ```

     At the next boot Flatcar empties its root filesystem, keeping the
     SSH host keys, and applies the Ignition. Crew's data isn't on that
     filesystem. The box stays on the Flatcar version it runs.

   As the box boots, `crew-agent-upgrade` downloads the release from
   its GitHub release, checks it against the release key, installs it
   and sets the agent's driver to Cloud Hypervisor, before the agent
   starts.
6. When the box reconnects it reports Cloud Hypervisor, and its page
   says the capabilities differ from the ones accepted and that it moved
   from Firecracker. It gets no jobs until an admin accepts them. Check
   what it reports first. Its VMs' overhead, the field it reports, drops
   from 64 MiB to 48, but placement now adds Cloud Hypervisor's page
   tables, 0.5% of each VM's boot size, so it charges more per VM from a
   size of 3,292 MiB up: an 8 GiB VM takes 8,480 MiB of the box where it
   took 8,455. Its largest VM shrinks a little for the same reason (from
   60,212 to 59,865 MiB on a box reporting 65,536;
   [spec §8.3](../crew_spec.md#83-placement)). Choose **Accept**, then
   **Undrain**. Accepting also clears the box's agent pin, if it has
   one: a pin set while it ran Firecracker can name a release without
   Cloud Hypervisor, which its agent now refuses. From here it follows
   the newest release, and you can pin it again. Until you accept, the
   box page doesn't offer a pin.
7. Check the box and its first job. Its capabilities name
   `cloud-hypervisor` with its version and crew-vmctl's, the firewall is
   verified, and the agent version is the release the Ignition brought.
   Run a workflow that lands on the box, check DNS and a registry pull
   from the job, and confirm the job finishes and its VM disappears from
   the box page. On the box, `sudo journalctl -u crew-agent-upgrade`
   shows the move, and `systemctl list-units 'crew-vm-*'` lists a
   running job's unit.

Repeat for each box. A box leaves **Boxes to reprovision** once it
reports Cloud Hypervisor.

If the box comes back still on Firecracker, its move didn't happen: it
runs the release it had, on the new OS disk, and its page still says it
needs reprovisioning. Its console says so ahead of the agent starting:

```
crew-box: the agent couldn't move to VERSION and is still on OLD; the next boot tries again (journalctl -u crew-agent-upgrade)
crew-box: agent started (OLD)
```

`crew-box reimage` stops at the first of those lines. A launcher from
this release then exits with an error; an older one prints the line and
says the box was reimaged. On the box,
`sudo journalctl -u crew-agent-upgrade` says why, such as a download
from GitHub that failed (a network that's still coming up is retried
for up to five minutes, a 404 isn't) or a release that doesn't match its
checksum or signature. A move that fails part way puts root's half back
on the release the agent is on, so the box runs the pair it had. One a
power cut stops is put back the same way at the next boot, before the
agent starts, whatever Ignition the box has by then, as long as it's
one downloaded from this release: an Ignition saved from before it has
no step that does this, so don't finish a stopped move with an old
file. The move runs at every boot and tries the same release
again, so fix the cause and reboot the box (`sudo systemctl reboot`). If
the Ignition brought no release, download it again once the control
plane has one, and reprovision again.

There's no way back to Firecracker for a box that has moved. Rolling
back would mean reinstalling the previous release's reprovision
Ignition, and that doesn't do it: that Ignition brings no release, and
its install script leaves an installed agent alone, so the box keeps
the Cloud Hypervisor release, on an OS disk whose scripts look for
Firecracker in every later release. The current script never installs
a release older than the box's agent or root's version floor, and the
agent refuses an update without Cloud Hypervisor. If a moved box
misbehaves, drain it and leave it drained until a release fixes it,
which reaches it as an ordinary agent update. Between Cloud Hypervisor
releases a pinned downgrade works as on any Flatcar box
([spec §20.2](../crew_spec.md#202-agent-and-cache-updates)).

Until it moves, a box on Firecracker keeps taking jobs on the agent it
has, and Crew can still reboot it. It gets no agent updates: the
control plane sends none, since its agent refuses a release without
Firecracker, and its page shows **Needs reprovisioning** instead of an
update and no way to pin a version. So it gets no fixes, security fixes
included, and a control plane two protocol versions ahead refuses it
([Rolling back](#rolling-back)).

## Migrate a mac-vm worker to mac-vz

Apple silicon workers now run the agent on macOS. Each job still gets a fresh
arm64 Linux VM. Virtualization.framework starts those VMs, and Crew's userspace
network stack enforces their network policy. The optional registry and DNS cache
runs in its own Flatcar VM. Size and architecture labels continue to work. Review
repository box restrictions and the new worker's reported capacity before moving
traffic. Account for macOS memory, disk space, other VMs on the Mac, and sleep.

1. After updating the control plane, open the old box in **Boxes**. Crew drains
   it automatically, reaps idle runners and lets busy jobs finish. Wait until the
   VM list is empty. Run `sudo crew-box stop OLD_NAME` on the Mac and keep the
   old VM's disks and installed launcher for recovery. Disable its boot-time
   launch with `sudo launchctl disable system/com.crew.hostvm.OLD_NAME`.
2. For both fresh installs and replacements, choose **Boxes → Add box → mac-vz**.
   Give the replacement a new name. Verify the release key and use the displayed
   Darwin installer command on the Mac. The new join token and key pair identify
   this box. Keep the nested agent's key on its original disk. If the Mac already
   runs a mac-vz worker, use that box and its existing identity.
3. The installer's `--cache-vm` option provisions the cache on a fresh install.
   An existing cache keeps its store, MAC address and management token. If the
   retired worker itself was named `cachevm`, back it up and remove that stopped
   worker with the old launcher before provisioning a cache with the same local name.
4. Check the new box's architecture, firewall and capacity on its box page.
   Run and cancel an arm64 workflow, check DNS and a registry pull, restart the
   agent during another job, and confirm the job finishes and its VM disappears.
   Record the macOS version and hardware with the result. Once satisfied, revoke
   the old box in Crew. Its historical runs remain under its original identity.

If native setup fails, keep the drained box and its disks while repairing the
mac-vz installation. Rerun the installer on an enrolled Mac to preserve its
identity. To repair the cache OS, download the cache reprovision Ignition from
the mac-vz box page and run its reimage command. The cache data disk is retained.
Revocation is permanent. If a control-plane rollback requires the old worker,
restore the previous release before revoking it, enable its original launch job
with `sudo launchctl enable system/com.crew.hostvm.OLD_NAME`, and use the old
launcher to start it.
