#!/bin/sh
# Installs the Crew agent and crew_cache on a Flatcar box's data disk
# (docs/crew_spec.md §12.2, §20.2): the first install from
# crew-agent-install.service, which crew-provision starts, and on every
# other boot from crew-agent-upgrade.service, before anything runs the
# agent or root's half. A native worker's crew-worker-enroll runs it too.
#
# With an agent installed, it installs the release in release.env only
# when that's newer than the agent's and not below root's floor, and
# hasn't been applied on this OS disk yet (release-applied), and
# otherwise does nothing. That's how a reprovision (a new OS disk, whose
# Ignition brings a release) moves a box onto a release its old OS
# disk's scripts couldn't install, a Firecracker box onto Cloud
# Hypervisor; and since release.env stays on the OS disk while the box
# updates itself, it never takes a box back.
#
# The tarballs come from the URLs in the Ignition (the GitHub release's;
# the control plane's in development). Each must match its SHA-256 and
# carry an ed25519 signature by the release key the Ignition embeds,
# over CrewProtocol.Auth.release_message/3's bytes. Then:
#
#   /srv/crew/agent/<version>/          the agent tarball (root's, read-only)
#   /srv/crew/agent/<version>/cache/    the crew_cache tarball
#   /srv/crew/agent/current -> <version>
#   /srv/crew/agent/env                 the agent's settings (0600)
#   /srv/crew/root/<version>/           what root runs: bin/crew-vmctl,
#                                       bin/cloud-hypervisor, etc/ (the
#                                       ruleset and crew-vmctl's units)
#   /srv/crew/root/current -> <version>
#
# The agent owns agent/ (it updates itself, §20.2), so root never runs
# anything from there: root/ is root's, and the units are pointed at it.
#
# Both halves are put in place beside the ones the box runs and synced
# before anything points at them. Then root/current moves, as
# root-install.sh moves it for an update, and agent/current last: it's
# also the completion marker. Before root/current moves, root/moving
# names the release the move starts from and the one it moves to, on
# the disk; it goes once agent/current has moved. A move that fails
# before agent/current puts root/current back, so the box starts on the
# release it had and the next boot tries again. One a power cut stops
# is put back by the next boot's run, whatever release its Ignition
# brings (or none), before anything runs the agent or root's half.
#
# CREW_BOX_ETC and CREW_BOX_DATA move /etc/crew-box and /srv/crew, for
# the control plane's tests.
set -eu
# The release runs as three different users. Secrets are written inside
# the private staging directory below with an explicit mode.
umask 022

etc=${CREW_BOX_ETC:-/etc/crew-box}
data=${CREW_BOX_DATA:-/srv/crew}
# shellcheck source=SCRIPTDIR/lib.sh
. "$etc/lib.sh"
# The script works from inside agent/ (enter_stage), so both are absolute.
case "$etc:$data" in /*:/*) ;; *) fail "CREW_BOX_ETC and CREW_BOX_DATA must be absolute" ;; esac

agent="$data/agent"
root_dir="$data/root"
moving="$root_dir/moving"

# reconcile: a move this script started and didn't finish (root/moving,
# "<from> <to>"): while agent/current is still on the release it started
# from and root/current on the one it moved to, root/current goes back,
# if root has the release, so the box starts on a pair that runs
# together. Only a move of this script's: root-install.sh's updates have
# root ahead of the agent for a moment, and their own way back
# (agent-rollback.sh). At the start of every run, whatever release.env
# says, and after a move that failed.
#
# A release-applied (below) naming the release the move was going to
# outlived the loss of agent/current's rename: it goes first, and is off
# the OS disk before root/current moves back, so root/moving, still
# there, has a run do it again after a cut in between.
reconcile() {
  if [ ! -f "$moving" ] || [ -L "$moving" ]; then return 0; fi
  _from="" _to=""
  read -r _from _to < "$moving" || true
  if release_version "$_from" && release_version "$_to" &&
    exact_link "$agent/current" && [ "$link" = "$_from" ] &&
    exact_link "$root_dir/current" && [ "$link" = "$_to" ] &&
    root_release "$root_dir" "$_from"; then
    # The cleanup runs this as `reconcile || true`, where set -e stops
    # nothing: the record stays for the next run unless root moved back.
    if [ "$(head -n 1 "$etc/release-applied" 2>/dev/null)" = "$_to" ]; then
      rm -f "$etc/release-applied" && sync || return 1
    fi
    relink "$root_dir" current "$_from" || return 1
    echo "root's half is back on $_from"
  fi
  rm -f "$moving"
}
reconcile

# `agent-install.sh reconcile` does only that: crew-agent-upgrade's
# ExecStopPost, which systemd runs however the install ended, killed at
# its timeout or by the OOM killer included (when the shell's cleanup
# doesn't run), and before the units ordered after it start.
if [ "${1:-}" = reconcile ]; then exit 0; fi

# CREW_BOX_NAME and CREW_BOX_TYPE.
# shellcheck source=/dev/null
. "$etc/box.env"

# An Ignition brings no release when the control plane had none for the
# box's arch; an installed box is then left as it is.
if [ ! -e "$etc/release.env" ] && [ -e "$agent/current" ]; then
  echo "the agent is installed, and the Ignition brings no release"
  exit 0
fi
# CREW_VERSION, CREW_TARGET, CREW_{AGENT,CACHE}_{URL,SHA256,SIG},
# CREW_AGENT_SOCKET_URL, CREW_RELEASE_PUBLIC_KEY,
# CREW_RELEASE_KEY_FINGERPRINT and CREW_DEV.
# shellcheck source=/dev/null
. "$etc/release.env"
# The join token, until the box has enrolled.
CREW_JOIN_TOKEN=""
# shellcheck source=/dev/null
if [ -f "$etc/provision.env" ]; then . "$etc/provision.env"; fi

# release-applied: the release in release.env is on the box, recorded
# beside it in /etc/crew-box, which a reprovision or a reimage replaces
# along with it. From then on no boot of this OS disk moves the box to
# it again, so an update an admin allowed back below it holds (root's
# floor stays at the newest release). Recorded once agent/current has
# moved and is on the data disk, and by any run that finds the box on
# the release.env's release, a move a power cut stopped in between
# included. A record written though agent/current's move was lost (the
# OS disk and the data disk are two filesystems) goes when reconcile
# puts that move back. One that can't be written isn't one either, and
# the next boot writes it.
applied="$etc/release-applied"
release_applied() { [ -f "$applied" ] && [ "$(head -n 1 "$applied")" = "$CREW_VERSION" ]; }
record_applied() {
  write_applied "$etc" "$CREW_VERSION" ||
    echo "couldn't record in $applied that the release.env's release is applied"
}

# A move needs the release to be newer than the agent's current one, not
# below root's floor (lib.sh), which stays at the newest release root
# installed when an admin allows a downgrade, and not applied already.
# One at the floor moves: the floor is recorded before anything moves,
# so a move that stopped part way is the same release again at the next
# boot.
from=""
settings_only=""
if [ -e "$agent/current" ]; then
  installed=$(readlink "$agent/current" || true)
  floor=$(version_floor "$root_dir" 2>/dev/null) || floor=$installed
  if ! release_applied && release_version "$installed" && release_version "$floor" &&
    release_version "$CREW_VERSION" && version_before "$installed" "$CREW_VERSION" &&
    ! version_before "$CREW_VERSION" "$floor"; then
    from=$installed
  else
    release_version "$installed" || installed="not a release"
    # The journal's alone: this runs at every boot, and a launcher
    # following the consoles takes "crew-box: the agent ..." as the end.
    echo "the agent is installed ($installed)"
    # On the release.env's release, a move that stopped after
    # agent/current may have left the settings to change. Only a release
    # with Cloud Hypervisor's: the box may already run a release.env's
    # from before it (all the control plane had), whose agent knows no
    # cloud-hypervisor driver.
    [ "$installed" = "$CREW_VERSION" ] || exit 0
    record_applied
    if ! root_release "$root_dir" "$installed" || [ ! -x "$root_dir/$installed/bin/cloud-hypervisor" ]; then
      exit 0
    fi
    settings_only=1
  fi
fi

if [ -z "$settings_only" ]; then
  release_version "$CREW_VERSION" || fail "the release version in release.env isn't one"
  case "$CREW_TARGET" in linux-amd64 | linux-arm64) ;; *) fail "the target '$CREW_TARGET' isn't one" ;; esac
  # An Ignition for the other arch would verify, install and switch to
  # binaries that can't run here.
  mine=$(box_target)
  [ "$CREW_TARGET" = "$mine" ] || fail "the release is for $CREW_TARGET, and this box is $mine"
fi
[ -d "$agent" ] || fail "$agent isn't there (crew-quota.service makes it)"

root=""
if [ "$(id -u)" -eq 0 ]; then root=1; fi

# At boot the network may still be coming up, and in development the
# URLs are the control plane's, over the tailnet: a move waits for them
# for up to 5 minutes (and a box whose move fails starts on what it
# has). A first install, which crew-provision starts once the control
# plane answers, tries for 10 seconds.
wait_s=10
pause=2
if [ -n "$from" ]; then
  say "moving the agent from $from to $CREW_VERSION"
  wait_s=300
  pause=5
fi

# get <url> <file>: what's tried again is what a network coming up looks
# like (a name that doesn't resolve yet, a host it can't reach, a timeout
# or a broken transfer) and the answers worth asking for again (408, 429
# and 5xx); anything else, a 404 among them, fails at once. A transfer
# gives up after 10 minutes, or after a minute under 1 KiB/s, so a
# stalled one can't hold the boot.
get() {
  _until=$(($(date +%s) + wait_s))
  while :; do
    _status=0
    _code=$(curl -fsSL --connect-timeout 20 --max-time 600 --speed-limit 1024 --speed-time 60 \
      -w '%{http_code}' -o "$2" "$1" </dev/null) || _status=$?
    [ "$_status" -ne 0 ] || return 0
    case "$_status:$_code" in
      22:408 | 22:429 | 22:5??) ;;
      5:* | 6:* | 7:* | 16:* | 18:* | 28:* | 35:* | 52:* | 55:* | 56:* | 92:*) ;;
      *) return 1 ;;
    esac
    [ "$(date +%s)" -lt "$_until" ] || return 1
    sleep "$pause"
  done
}

# Root's directory for the downloads and its half, on the data disk (not
# /tmp, which is memory) and out of the agent's reach; and the one it
# puts the agent's half together in, inside agent/ (enter_stage). Either
# left behind by a run a power cut stopped goes.
tmp="$root_dir/.install.$$"
stage="$agent/.install.$$"
cleanup() {
  _status=$?
  cd /
  if [ "$_status" -ne 0 ]; then reconcile || true; fi
  rm -rf "$tmp" "$stage" || true
}
mkdir -p "$root_dir"
if [ -n "$root" ]; then chown root:root "$root_dir"; fi
chmod 0755 "$root_dir"
rm -rf "$root_dir"/.install.*
mkdir -m 0700 "$tmp"
trap cleanup EXIT

# enter_stage: what goes into agent/ is put together in a directory of
# root's inside it, so it moves into place by a rename inside agent/'s
# quota project (quota.sh), not a copy across projects that a full quota
# could stop half way. The agent owns agent/ and could swap the
# directory's name for a link, so the shell works inside it: from here
# on root writes only there, through the working directory, and renames
# out of it into "..".
enter_stage() {
  rm -rf "$agent"/.install.*
  mkdir -m 0700 "$stage"
  cd "$stage"
  if [ "$(pwd -P)" != "$(cd "$agent" && pwd -P)/${stage##*/}" ] ||
    [ -z "$(find . -maxdepth 0 -type d -user "$(id -u)")" ]; then
    fail "$stage isn't root's own directory"
  fi
}

# settings: the agent's settings (§21.2), as ./env.new, when they change.
# systemd reads them as root; the agent never needs to. root reads the
# old ones only from a plain file, never through a link: what it reads
# is a hard link of its own to whatever agent/env named when it looked
# (ln -P links a link, not what it points at), so the agent can't swap
# the name between the look and the read. A first install (or a join
# token) writes them whole. Otherwise they're the box's, and only the
# driver is this script's to set: Cloud Hypervisor, on every Linux box
# (a Firecracker box's say firecracker).
#
# The box's are read whole into a file of root's here, with the read's
# status checked and its size the old file's, and refused past 64 KiB
# (they're a few lines) rather than cut; and the new ones keep every
# other line. Otherwise they stay as they are ($unset; put_settings
# fails, and the next boot tries again): a read cut short must never
# become the box's settings.
settings() {
  tidy=""
  unset=""
  if ! ln -P ../env env.old 2>/dev/null && { [ -e ../env ] || [ -L ../env ]; }; then
    fail "couldn't read the agent's settings in $agent/env"
  fi
  umask 077
  if [ -n "$CREW_JOIN_TOKEN" ] || [ -L env.old ] || [ ! -f env.old ] || [ ! -s env.old ]; then
    if [ -n "$settings_only" ]; then return 0; fi
    {
      echo "CREW_URL=$CREW_AGENT_SOCKET_URL"
      echo "CREW_BOX_NAME=$CREW_BOX_NAME"
      echo "CREW_DATA_DIR=$data"
      echo "CREW_DRIVER=cloud-hypervisor"
      echo "CREW_CACHE_MGMT_URL=http://127.0.0.1:7780"
      echo "CREW_RELEASE_PUBLIC_KEY=$CREW_RELEASE_PUBLIC_KEY"
      if [ "${CREW_DEV:-}" = 1 ]; then echo "CREW_DEV=1"; fi
      if [ -n "$CREW_JOIN_TOKEN" ]; then echo "CREW_JOIN_TOKEN=$CREW_JOIN_TOKEN"; fi
    } > env.new
  elif ! head -c 65537 env.old > env.read || [ "$(wc -c < env.read)" -ne "$(wc -c < env.old)" ]; then
    unset="couldn't read the agent's settings in $agent/env whole"
  elif [ "$(wc -c < env.read)" -gt 65536 ]; then
    unset="the agent's settings in $agent/env are over 64 KiB"
  elif ! awk '/^CREW_DRIVER=/ { if (!set) print "CREW_DRIVER=cloud-hypervisor"; set = 1; next }
      { print }
      END { if (!set) print "CREW_DRIVER=cloud-hypervisor" }' env.read > env.new ||
    ! awk '!/^CREW_DRIVER=/' env.read > env.kept || ! awk '!/^CREW_DRIVER=/' env.new > env.check ||
    ! cmp -s env.kept env.check; then
    unset="couldn't rewrite the agent's settings in $agent/env"
    rm -f env.new
  elif cmp -s env.new env.read; then
    rm -f env.new
  else
    tidy=1
  fi
  umask 022
  if [ -n "$unset" ]; then echo "$unset; leaving them as they are"; fi
  if [ -f env.new ]; then
    if [ -n "$root" ]; then chown root:root env.new; fi
    chmod 0600 env.new
  fi
}

# put_settings: renames ./env.new onto agent/env, where systemd reads it:
# onto the name, replacing whatever the agent left there, never through
# a link to a directory into it (lib.sh's replace). Fails when settings
# couldn't make them.
put_settings() {
  [ -z "$unset" ] || return 1
  [ -f env.new ] || return 0
  replace env.new ../env || return 1
  if [ -n "$tidy" ]; then say "set CREW_DRIVER=cloud-hypervisor in the agent's settings"; fi
}
unset_settings="couldn't set CREW_DRIVER=cloud-hypervisor in the agent's settings; the next boot tries again"

if [ -n "$settings_only" ]; then
  enter_stage
  settings
  put_settings || say "$unset_settings"
  exit 0
fi

# fetch <name> <url> <sha256> <signature>
fetch() {
  say "downloading the $1 $CREW_VERSION ($CREW_TARGET)"
  get "$2" "$tmp/$1.tar.gz" || fail "couldn't download the $1 from $2"
  check_release "$1" "$tmp/$1.tar.gz" "$CREW_VERSION" "$CREW_TARGET" "$3" "$4" \
    "$etc/release-key.pem" "$tmp" || fail "$why ($CREW_RELEASE_KEY_FINGERPRINT)"
}

fetch agent "$CREW_AGENT_URL" "$CREW_AGENT_SHA256" "$CREW_AGENT_SIG"
fetch cache "$CREW_CACHE_URL" "$CREW_CACHE_SHA256" "$CREW_CACHE_SIG"

enter_stage
mkdir -p release/cache
tar -xzf "$tmp/agent.tar.gz" -C release --no-same-owner
tar -xzf "$tmp/cache.tar.gz" -C release/cache --no-same-owner

# What the agent tarball holds (native/crew-vmctl's README): the agent,
# crew-vmctl, Cloud Hypervisor, the ruleset and the units; the cache's,
# crew_cache. The root half is copied out of the agent's release: the
# binaries root runs, the ruleset, and the units pointed at root/current
# (lib.sh's root_half, which root-install.sh uses too).
[ -x release/cache/bin/crew_cache ] || fail "the release has no cache/bin/crew_cache"
priv="$tmp/root"
root_half release "$priv" || fail "$why"

# Both root's and read-only: crew_cache runs as crewcache from agent/,
# and the agent from agent/ as itself.
for d in release "$priv"; do
  if [ -n "$root" ]; then chown -R root:root "$d"; fi
  chmod -R go-w "$d"
  chmod 0755 "$d"
done
settings

record_version_floor "$root_dir" "$CREW_VERSION" "$etc" || fail "release is below the root version floor"
rm -rf "${root_dir:?}/${CREW_VERSION:?}"
mv "$priv" "$root_dir/$CREW_VERSION"
rm -rf "../$CREW_VERSION"
replace release "../$CREW_VERSION"
# A move's record (reconcile), and both halves, on the disk, names and
# contents, before a link points at them.
if [ -n "$from" ]; then printf '%s %s\n' "$from" "$CREW_VERSION" > "$moving"; fi
sync

relink "$root_dir" current "$CREW_VERSION"
# Nothing to roll back to, after an upgrade as after a first install: the
# release it replaced may not run as the box is set up now (a Firecracker
# release), and no update of the agent's is in flight.
rm -f "$root_dir/previous" "$agent/previous" "$agent/update-pending" "$agent/crashes"
# A first install's settings come before current, which marks it done.
# A move's come after: the agent it moves from may not read them (a
# Firecracker release knows no cloud-hypervisor driver), and the one it
# moves to reads firecracker as cloud-hypervisor (CrewAgent.Config), so
# they're set once the box is on it, or by the next boot.
if [ -z "$from" ]; then put_settings; fi
sync
relink "$agent" current "$CREW_VERSION"
# agent/current on the data disk before root/moving goes and before the
# OS disk says the release is applied: a power cut can keep a write to
# one filesystem and lose an earlier one to the other. Unsynced, both
# wait for the next boot, which finds the box on the release.
if sync; then
  # Left behind, the next run drops it: agent/current is past its "from".
  rm -f "$moving" || true
  record_applied
else
  echo "couldn't sync the data disk; the next boot records the move"
fi
if [ -n "$from" ] && ! put_settings; then say "$unset_settings"; fi
say "installed the agent $CREW_VERSION"
