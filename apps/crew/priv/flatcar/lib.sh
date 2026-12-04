# Sourced by the Flatcar box's scripts in /etc/crew-box (docs/crew_spec.md
# §12.2). Flatcar mounts /etc noexec, so every one of them runs as
# `/bin/sh /etc/crew-box/<script>`, and this file is only ever read.
# shellcheck shell=sh

# Progress goes to the journal (stdout) and to every console the kernel
# has: /dev/console is only the last of them (under QEMU a VGA screen
# nobody watches), and the launchers follow the serial console for
# `crew-box: ` lines.
console() {
  echo "$*"
  [ -r /proc/consoles ] || return 0
  while read -r c _; do
    if [ -w "/dev/$c" ]; then echo "$*" > "/dev/$c" 2>/dev/null || true; fi
  done < /proc/consoles
}

say() { console "crew-box: $*"; }
fail() { say "$*"; exit 1; }

# one_line <value> <extended regex>: the whole value is one line the
# pattern matches. grep matches line by line, so a value with a newline
# could pass on one good line: anything but the characters a version, a
# SHA-256, a nonce or base64 needs is refused before grep sees it (a
# newline among them).
one_line() {
  case "$1" in "" | *[!0-9A-Za-z.+/=-]*) return 1 ;; esac
  printf '%s\n' "$1" | grep -Eqx "$2"
}

# A release version, as CI tags them (CrewProtocol's): 1.2.3 or
# 1.2.3-rc.1. Never a path: no slash, and not `.` or `..`.
release_version() {
  case "$1" in */*) return 1 ;; esac
  one_line "$1" '[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}(-[0-9A-Za-z.]{1,32})?'
}

# box_target: the release target this machine runs (linux-amd64 or
# linux-arm64), or "unknown".
box_target() {
  case "$(uname -m)" in
    x86_64 | amd64) echo linux-amd64 ;;
    aarch64 | arm64) echo linux-arm64 ;;
    *) echo unknown ;;
  esac
}

# Order release versions by their numeric core and SemVer prerelease identifiers.
version_before() {
  LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN {
    split(a, x, "-"); split(b, y, "-")
    split(x[1], m, /[.]/); split(y[1], n, /[.]/)
    for (i=1; i<=3; i++) if (m[i]+0 != n[i]+0) exit !(m[i]+0 < n[i]+0)
    if (x[2] == "" || y[2] == "") exit !(x[2] != "" && y[2] == "")
    mx=split(x[2], m, /[.]/); nx=split(y[2], n, /[.]/)
    for (i=1; i<=mx && i<=nx; i++) {
      u=m[i]; v=n[i]; un=(u ~ /^[0-9]+$/); vn=(v ~ /^[0-9]+$/)
      if (un != vn) exit !un
      if (un) {
        sub(/^0+/, "", u); sub(/^0+/, "", v)
        if (length(u) != length(v)) exit !(length(u) < length(v))
      }
      if ("v" u != "v" v) exit !("v" u < "v" v)
    }
    exit !(mx < nx)
  }'
}

# version_floor <root dir>: prints the newest release root has installed,
# below which it installs nothing without an administrator's say-so
# (record_version_floor). Boxes from before the floor start at the
# version their root-owned current link names. Fails when root has
# installed nothing.
version_floor() {
  if [ -f "$1/version-floor" ]; then
    cat "$1/version-floor"
  elif [ -L "$1/current" ]; then
    readlink "$1/current"
  else
    return 1
  fi
}

# Called only after verifying both release archives, before changing root/current.
record_version_floor() {
  _floor_file="$1/version-floor"
  _floor=$(version_floor "$1") || _floor=$2
  release_version "$_floor" || return 1
  if version_before "$2" "$_floor"; then
    [ "$(cat "$3/allow-downgrade" 2>/dev/null)" = "$2" ] || return 1
    rm -f "$3/allow-downgrade" || return 1
  else
    _floor=$2
  fi
  printf '%s\n' "$_floor" > "$_floor_file.new" && mv -f "$_floor_file.new" "$_floor_file"
}

# write_applied <etc dir> <version>: records in <etc>/release-applied
# that release.env's release, <version>, is applied (agent-install.sh).
# Written beside it and renamed into place, so a torn write never reads
# as one, and synced before the caller goes on: it's on the OS disk, a
# filesystem apart from the data disk's links, which may be on the disk
# already. Fails, leaving none, when it can't be written.
write_applied() {
  if (printf '%s\n' "$2" > "$1/release-applied.new") 2>/dev/null &&
    mv -f "$1/release-applied.new" "$1/release-applied" 2>/dev/null; then
    sync
    return
  fi
  rm -f "$1/release-applied.new" 2>/dev/null || true
  return 1
}

# exact_link <path>: sets $link to the link's target exactly. $(readlink)
# would drop trailing newlines, and a target of "1.2.3\n" isn't 1.2.3.
# shellcheck disable=SC2034 # $link is for the scripts that source this
exact_link() {
  link=""
  [ -L "$1" ] || return 1
  # -n: the target alone, without a newline of readlink's own.
  _out=$(readlink -n "$1" && echo x) || return 1
  link=${_out%x}
}

# root_release <root dir> <version>: <root dir>/<version> is a release
# root installed: a version's name, a directory and not a link, owned by
# whoever runs this (root on a box). Never anything the agent wrote.
root_release() {
  release_version "$2" || return 1
  [ -d "$1/$2" ] && [ ! -L "$1/$2" ] || return 1
  [ -n "$(find "$1/$2" -maxdepth 0 -type d -user "$(id -u)" 2>/dev/null)" ]
}

# check_release <name> <file> <version> <target> <sha256> <signature> <key.pem> <workdir>
# Succeeds when the file matches the SHA-256 and the ed25519 signature,
# over CrewProtocol.Auth.release_message/3's bytes, verifies against the
# key; otherwise says why in $why.
# shellcheck disable=SC2034 # $why is for the scripts that source this
check_release() {
  if [ "$(openssl dgst -sha256 -r "$2" | cut -d' ' -f1)" != "$5" ]; then
    why="the $1 doesn't match its SHA-256"
    return 1
  fi
  printf 'crew-release-v1\n%s\n%s\n%s' "$3" "$4" "$5" > "$8/$1.msg"
  if ! printf '%s' "$6" | openssl base64 -d -A > "$8/$1.sig" 2>/dev/null; then
    why="the $1's signature isn't base64"
    return 1
  fi
  if ! openssl pkeyutl -verify -pubin -inkey "$7" -rawin \
    -in "$8/$1.msg" -sigfile "$8/$1.sig" >/dev/null 2>&1; then
    why="the $1's signature doesn't verify against the release key"
    return 1
  fi
}

# crew-vmctl's units (native/crew-vmctl/etc/systemd), in every release.
root_units="crew-vmctl.socket crew-vmctl@.service crew-net.service crew-net-site4.service crew-net-site4.timer"

# root_half <release> <out>: what root runs, copied out of an unpacked
# agent tarball: crew-vmctl and Cloud Hypervisor (every Linux box's VMM;
# the Firecracker and jailer a release may still carry stay behind), the
# ruleset, and crew-vmctl's units pointed at /srv/crew/root/current.
# Fails, saying why in $why, when the release lacks any of it, a unit
# would run anything from the agent's directory, or a step fails: the
# callers run it as `root_half ... || fail`, where set -e stops nothing
# inside it, so every step is checked here.
# shellcheck disable=SC2034 # $why is for the scripts that source this
root_half() {
  bins="crew-vmctl cloud-hypervisor"
  for b in crew_agent $bins; do
    if [ ! -x "$1/bin/$b" ]; then
      why="the release has no bin/$b"
      return 1
    fi
  done
  for f in etc/nft.conf etc/connlimit.rules; do
    if [ ! -f "$1/$f" ]; then
      why="the release has no $f"
      return 1
    fi
  done
  for u in $root_units; do
    if [ ! -f "$1/etc/systemd/$u" ]; then
      why="the release has no etc/systemd/$u"
      return 1
    fi
  done
  if ! mkdir -p "$2/bin" "$2/etc/systemd"; then
    why="couldn't make root's half in $2"
    return 1
  fi
  for b in $bins; do
    if ! cp "$1/bin/$b" "$2/bin/$b" || ! chmod 0755 "$2/bin/$b"; then
      why="couldn't copy bin/$b into root's half"
      return 1
    fi
  done
  if ! cp "$1/etc/nft.conf" "$1/etc/connlimit.rules" "$2/etc/"; then
    why="couldn't copy the ruleset into root's half"
    return 1
  fi
  for u in $root_units; do
    if ! sed 's|/srv/crew/agent/current/bin/|/srv/crew/root/current/bin/|g' \
      "$1/etc/systemd/$u" > "$2/etc/systemd/$u"; then
      why="couldn't copy etc/systemd/$u into root's half"
      return 1
    fi
    # 0 is a match, 1 none; anything else is grep failing, which is no
    # answer.
    _found=0
    grep -q '/srv/crew/agent/' "$2/etc/systemd/$u" || _found=$?
    case $_found in
      0)
        why="the release's $u takes something from the agent's directory, which root mustn't"
        return 1
        ;;
      1) ;;
      *)
        why="couldn't check root's etc/systemd/$u"
        return 1
        ;;
    esac
  done
}

# replace <from> <to>: renames <from> onto the name <to> itself, in one
# rename: a link there is replaced, never followed, and a directory
# there is an error, never moved into.
if mv --version >/dev/null 2>&1; then
  replace() { mv -fT "$1" "$2"; }
else
  # BSD mv (the control plane's tests on a Mac) has no -T; its -h renames
  # over a link to a directory, and only a directory itself is left.
  replace() {
    if [ -d "$2" ] && [ ! -L "$2" ]; then return 1; fi
    mv -fh "$1" "$2"
  }
fi

# relink <dir> <name> <target>: points <dir>/<name> at <target> with a new
# link renamed over the old one, so it always exists.
relink() {
  ln -sfn "$3" "$1/.$2.new"
  replace "$1/.$2.new" "$1/$2"
}
