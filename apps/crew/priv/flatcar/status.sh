#!/bin/sh
# Says on the consoles how a boot of an installed box went, from
# crew-box-status.service after the agent starts (docs/crew_spec.md
# §12.2): every boot after the first, and the first boot of a
# reprovisioned OS disk, where the launchers' `crew-box reimage` waits
# for "crew-box: agent started". The first boot of a new box says
# "crew-box: enrolled" instead (provision.sh).
#
# CREW_BOX_ETC and CREW_BOX_DATA move /etc/crew-box and /srv/crew, for
# the control plane's tests.
set -u

etc=${CREW_BOX_ETC:-/etc/crew-box}
data=${CREW_BOX_DATA:-/srv/crew}
# shellcheck source=SCRIPTDIR/lib.sh
. "$etc/lib.sh"

agent=$data/agent
if ! mountpoint -q "$data"; then
  say "the data disk isn't mounted (journalctl -u crew-format-data -u srv-crew.mount)"
elif [ ! -e "$agent/current" ]; then
  say "there's no agent on the data disk; add the box again with a new join token"
elif [ ! -s "$agent/identity.json" ]; then
  say "the agent on the data disk never enrolled; add the box again with a new join token"
else
  running=$(readlink "$agent/current" || true)
  release_version "$running" || running="not a release"
  # A move to the Ignition's release that failed (agent-install.sh) leaves
  # the box on the release it had, which starts. That's said first, as
  # "the agent ...": every launcher's `crew-box reimage` stops at the
  # first such line, so it's the one an admin sees. A box on the
  # Ignition's release moved, though the unit failed (killed just after
  # agent/current moved, say).
  if systemctl is-failed --quiet crew-agent-upgrade.service; then
    # shellcheck source=/dev/null
    want=$(. "$etc/release.env" 2>/dev/null && printf '%s' "${CREW_VERSION:-}")
    release_version "$want" || want="the Ignition's release"
    if [ "$running" != "$want" ]; then
      say "the agent couldn't move to $want and is still on $running; the next boot tries again (journalctl -u crew-agent-upgrade)"
    fi
  fi
  if systemctl is-active --quiet crew-agent.service; then
    say "agent started ($running)"
  else
    say "the agent didn't start (journalctl -u crew-agent)"
  fi
fi
