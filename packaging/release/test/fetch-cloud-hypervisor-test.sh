#!/bin/sh
# Tests packaging/release/fetch-cloud-hypervisor.sh against a fake curl
# that serves made-up manifests and binaries, run from a copy of the
# script beside an aarch64 pin of the test's own.
#
#   packaging/release/test/fetch-cloud-hypervisor-test.sh
set -u

here=$(cd "$(dirname "$0")" && pwd)

pass=0 fail=0
T=$(mktemp -d "${TMPDIR:-/tmp}/crew-fetch-ch-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cp "$here/../fetch-cloud-hypervisor.sh" "$T/"

# curl serves Foreman's manifest from $SERVED/manifest and a release asset
# from $SERVED/<version>/<asset>, and logs every URL it's asked for.
cat > "$T/bin/curl" << 'EOF'
#!/bin/sh
url="" out=""
while [ $# -gt 0 ]; do
  case $1 in
    -o) out=$2 && shift ;;
    https://*) url=$1 ;;
  esac
  shift
done
echo "$url" >> "$SERVED/urls"
case $url in
  https://raw.githubusercontent.com/ntodd/foreman/*/cloud-hypervisor.sha256) file=$SERVED/manifest ;;
  https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/*)
    file=$SERVED/${url#https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/} ;;
  *) echo "curl: no $url here" >&2 && exit 22 ;;
esac
[ -f "$file" ] || { echo "curl: (22) The requested URL returned error: 404" >&2 && exit 22; }
cp "$file" "$out"
EOF
chmod 0755 "$T/bin/curl"

sha() {
  if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d ' ' -f 1
}

# release VERSION X86 ARM: a fresh server with both arches' binaries for
# VERSION, Foreman's manifest pinning the x86-64 one, and our aarch64 pin
# naming the aarch64 one.
release() {
  rm -rf "$T/served" "$T/out"
  mkdir -p "$T/served/$1"
  printf '%s' "$2" > "$T/served/$1/cloud-hypervisor-static"
  printf '%s' "$3" > "$T/served/$1/cloud-hypervisor-static-aarch64"
  printf '# Foreman\n%s  %s/cloud-hypervisor-static\n' "$(sha "$T/served/$1/cloud-hypervisor-static")" "$1" > "$T/served/manifest"
  pin "$1" "$(sha "$T/served/$1/cloud-hypervisor-static-aarch64")"
}

# pin VERSION SHA256: our aarch64 pin.
pin() {
  printf '# ours\n%s  %s/cloud-hypervisor-static-aarch64\n' "$2" "$1" > "$T/cloud-hypervisor-aarch64.sha256"
}

# check DESC pass|fail SAYS ARCH...: fetch to $T/out for ARCH.
check() {
  desc=$1 expect=$2 says=$3
  shift 3
  if PATH="$T/bin:$PATH" SERVED="$T/served" "$T/fetch-cloud-hypervisor.sh" "$T/out" "$@" > "$T/log" 2>&1; then
    status=pass
  else
    status=fail
  fi
  if [ "$status" = "$expect" ] && grep -qF -- "$says" "$T/log"; then
    pass=$((pass + 1))
    printf 'ok    %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s (%s)\n' "$desc" "$status"
    sed 's/^/      /' "$T/log"
  fi
}

# installed DESC BYTES: what the last fetch installed.
installed() {
  if [ -x "$T/out" ] && [ "$(cat "$T/out")" = "$2" ]; then
    pass=$((pass + 1))
    printf 'ok    %s\n' "$1"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s: %s\n' "$1" "$(cat "$T/out" 2> /dev/null || echo nothing)"
  fi
}

release v54.1 x86 arm
check "x86_64 takes Foreman's pin" pass "Cloud Hypervisor v54.1 (x86_64)" x86_64
installed "x86_64 gets the x86-64 binary" x86

release v54.1 x86 arm
check "amd64 is x86_64" pass "Cloud Hypervisor v54.1 (x86_64)" amd64
installed "amd64 gets the x86-64 binary" x86

release v54.1 x86 arm
check "aarch64 takes our pin" pass "Cloud Hypervisor v54.1 (aarch64)" aarch64
installed "aarch64 gets the aarch64 binary" arm
grep -q '/v54.1/cloud-hypervisor-static-aarch64$' "$T/served/urls" ||
  { fail=$((fail + 1)) && echo "FAIL  aarch64 downloads cloud-hypervisor-static-aarch64"; }

release v54.1 x86 arm
check "arm64 is aarch64" pass "Cloud Hypervisor v54.1 (aarch64)" arm64
installed "arm64 gets the aarch64 binary" arm

release v55.0 x86 arm
mkdir -p "$T/served/v54.1" && printf arm > "$T/served/v54.1/cloud-hypervisor-static-aarch64"
pin v54.1 "$(sha "$T/served/v54.1/cloud-hypervisor-static-aarch64")"
check "aarch64 pinned at another version than Foreman's fails" fail \
  "cloud-hypervisor-aarch64.sha256 pins v54.1, but Foreman's manifest pins v55.0" aarch64
check "so does x86_64, so neither arch moves alone" fail \
  "cloud-hypervisor-aarch64.sha256 pins v54.1, but Foreman's manifest pins v55.0" x86_64

release v54.1 x86 arm
printf tampered > "$T/served/v54.1/cloud-hypervisor-static-aarch64"
check "an aarch64 binary that isn't the pinned one fails" fail "doesn't match its pinned SHA-256" aarch64
[ ! -e "$T/out" ] || { fail=$((fail + 1)) && echo "FAIL  the tampered binary was installed"; }

release v54.1 x86 arm
printf tampered > "$T/served/v54.1/cloud-hypervisor-static"
check "an x86-64 binary that isn't the pinned one fails" fail "doesn't match its pinned SHA-256" x86_64

release v54.1 x86 arm
printf '# Foreman\n' > "$T/served/manifest"
check "a manifest without a pin fails" fail "Foreman's manifest doesn't pin cloud-hypervisor-static" x86_64

release v54.1 x86 arm
printf '# ours\n' > "$T/cloud-hypervisor-aarch64.sha256"
check "our pin without a pin fails" fail \
  "cloud-hypervisor-aarch64.sha256 doesn't pin cloud-hypervisor-static-aarch64" aarch64

release v54.1 x86 arm
check "an arch with no build fails" fail "no Cloud Hypervisor build for riscv64" riscv64
check "no arch fails" fail "usage: fetch-cloud-hypervisor.sh OUT x86_64|aarch64"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
