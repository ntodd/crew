#!/bin/sh
# Installs the Crew agent and crew_cache on a Flatcar box's data disk
# (docs/crew_spec.md §12.2, §20.2): the first install from
# crew-agent-install.service, which crew-provision starts, and on every
# other boot from crew-agent-upgrade.service, before anything runs the
# agent or root's half. A native worker's crew-worker-enroll runs it too.
#
# With an agent installed, it installs the release in release.env only
# when that's newer than everything the data disk has had, and otherwise
# does nothing. That's how a reprovision (a new OS disk, whose Ignition
# brings a release) moves a box onto a release its old OS disk's scripts
# couldn't install, a Firecracker box onto Cloud Hypervisor; and since
# release.env stays on the OS disk while the box updates itself, it
# never takes a box back.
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

# CREW_BOX_NAME and CREW_BOX_TYPE.
# shellcheck source=/dev/null
. "$etc/box.env"
# CREW_VERSION, CREW_TARGET, CREW_{AGENT,CACHE}_{URL,SHA256,SIG},
# CREW_AGENT_SOCKET_URL, CREW_RELEASE_PUBLIC_KEY,
# CREW_RELEASE_KEY_FINGERPRINT and CREW_DEV.
# shellcheck source=/dev/null
. "$etc/release.env"
# The join token, until the box has enrolled.
CREW_JOIN_TOKEN=""
# shellcheck source=/dev/null
if [ -f "$etc/provision.env" ]; then . "$etc/provision.env"; fi

agent="$data/agent"
root_dir="$data/root"

# Newer than the agent's current release and than root's floor (lib.sh),
# which stays at the newest release root installed when an admin allows
# a downgrade: one the box has never had.
from=""
if [ -e "$agent/current" ]; then
  installed=$(readlink "$agent/current" || true)
  floor=$(version_floor "$root_dir" 2>/dev/null) || floor=$installed
  if release_version "$installed" && release_version "$floor" && release_version "$CREW_VERSION" &&
    version_before "$installed" "$CREW_VERSION" && version_before "$floor" "$CREW_VERSION"; then
    from=$installed
  else
    release_version "$installed" || installed="not a release"
    # The journal's alone: this runs at every boot, and a launcher
    # following the consoles takes "crew-box: the agent ..." as the end.
    echo "the agent is installed ($installed)"
    exit 0
  fi
fi

release_version "$CREW_VERSION" || fail "the release version in release.env isn't one"
case "$CREW_TARGET" in linux-amd64 | linux-arm64) ;; *) fail "the target '$CREW_TARGET' isn't one" ;; esac
# An Ignition for the other arch would verify, install and switch to
# binaries that can't run here.
mine=$(box_target)
[ "$CREW_TARGET" = "$mine" ] || fail "the release is for $CREW_TARGET, and this box is $mine"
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

mkdir -p "$root_dir"
if [ -n "$root" ]; then chown root:root "$root_dir"; fi
chmod 0755 "$root_dir"

# On the data disk, not /tmp, which is memory, and in root's directory,
# out of the agent's reach.
tmp="$root_dir/.install.$$"
rm -rf "$tmp"
mkdir -m 0700 "$tmp"
trap 'rm -rf "$tmp"' EXIT

# fetch <name> <url> <sha256> <signature>
fetch() {
  say "downloading the $1 $CREW_VERSION ($CREW_TARGET)"
  get "$2" "$tmp/$1.tar.gz" || fail "couldn't download the $1 from $2"
  check_release "$1" "$tmp/$1.tar.gz" "$CREW_VERSION" "$CREW_TARGET" "$3" "$4" \
    "$etc/release-key.pem" "$tmp" || fail "$why ($CREW_RELEASE_KEY_FINGERPRINT)"
}

fetch agent "$CREW_AGENT_URL" "$CREW_AGENT_SHA256" "$CREW_AGENT_SIG"
fetch cache "$CREW_CACHE_URL" "$CREW_CACHE_SHA256" "$CREW_CACHE_SIG"

dest="$agent/$CREW_VERSION"
new="$tmp/release"
mkdir -p "$new/cache"
tar -xzf "$tmp/agent.tar.gz" -C "$new" --no-same-owner
tar -xzf "$tmp/cache.tar.gz" -C "$new/cache" --no-same-owner

# What the agent tarball holds (native/crew-vmctl's README): the agent,
# crew-vmctl, Cloud Hypervisor, the ruleset and the units; the cache's,
# crew_cache. The root half is copied out of the agent's release: the
# binaries root runs, the ruleset, and the units pointed at root/current
# (lib.sh's root_half, which root-install.sh uses too).
[ -x "$new/cache/bin/crew_cache" ] || fail "the release has no cache/bin/crew_cache"
priv="$tmp/root"
root_half "$new" "$priv" || fail "$why"

# Both root's and read-only: crew_cache runs as crewcache from agent/,
# and the agent from agent/ as itself.
for d in "$new" "$priv"; do
  if [ -n "$root" ]; then chown -R root:root "$d"; fi
  chmod -R go-w "$d"
  chmod 0755 "$d"
done
record_version_floor "$root_dir" "$CREW_VERSION" "$etc" || fail "release is below the root version floor"
rm -rf "$dest" "${root_dir:?}/${CREW_VERSION:?}"
mv "$priv" "$root_dir/$CREW_VERSION"
mv "$new" "$dest"
relink "$root_dir" current "$CREW_VERSION"
# Nothing to roll back to, after an upgrade as after a first install: the
# release it replaced may not run as the box is set up now (a Firecracker
# release, with the driver below), and no update of the agent's is in
# flight.
rm -f "$root_dir/previous" "$agent/previous" "$agent/update-pending" "$agent/crashes"

# The agent's settings (§21.2). systemd reads them as root; the agent
# never needs to. Written in root's directory and renamed into agent/,
# which is the agent's: nothing it put there is written through, and
# root reads them only from a plain file, never through a link. A first
# install (or a join token) writes them whole. Otherwise they're the
# box's, and only the driver is this script's to set: Cloud Hypervisor,
# on every Linux box (a Firecracker box's say firecracker).
umask 077
if [ -n "$CREW_JOIN_TOKEN" ] || [ -L "$agent/env" ] || [ ! -f "$agent/env" ] || [ ! -s "$agent/env" ]; then
  {
    echo "CREW_URL=$CREW_AGENT_SOCKET_URL"
    echo "CREW_BOX_NAME=$CREW_BOX_NAME"
    echo "CREW_DATA_DIR=$data"
    echo "CREW_DRIVER=cloud-hypervisor"
    echo "CREW_CACHE_MGMT_URL=http://127.0.0.1:7780"
    echo "CREW_RELEASE_PUBLIC_KEY=$CREW_RELEASE_PUBLIC_KEY"
    if [ "${CREW_DEV:-}" = 1 ]; then echo "CREW_DEV=1"; fi
    if [ -n "$CREW_JOIN_TOKEN" ]; then echo "CREW_JOIN_TOKEN=$CREW_JOIN_TOKEN"; fi
  } > "$tmp/env"
else
  awk '/^CREW_DRIVER=/ { if (!set) print "CREW_DRIVER=cloud-hypervisor"; set = 1; next }
    { print }
    END { if (!set) print "CREW_DRIVER=cloud-hypervisor" }' "$agent/env" > "$tmp/env"
  if cmp -s "$tmp/env" "$agent/env"; then
    rm -f "$tmp/env"
  else
    say "set CREW_DRIVER=cloud-hypervisor in the agent's settings"
  fi
fi
if [ -f "$tmp/env" ]; then
  if [ -n "$root" ]; then chown root:root "$tmp/env"; fi
  chmod 0600 "$tmp/env"
  mv -f "$tmp/env" "$agent/env"
fi

# current is also the completion marker on a retry.
relink "$agent" current "$CREW_VERSION"
say "installed the agent $CREW_VERSION"
