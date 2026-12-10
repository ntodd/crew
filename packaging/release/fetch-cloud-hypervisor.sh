#!/bin/bash
# Downloads the pinned static Cloud Hypervisor for an arch, checks its
# SHA-256 and installs it as OUT.
#
#   packaging/release/fetch-cloud-hypervisor.sh OUT x86_64|aarch64
#
# x86-64's pin is Foreman's release manifest, which both projects use.
# Advance the commit to adopt a reviewed Foreman pin; no moving branch is
# a build input. Foreman doesn't run on arm64, so aarch64's pin is
# cloud-hypervisor-aarch64.sha256, beside this script, in the manifest's
# format. Both arches are always the same version: if the two pins name
# different ones, every fetch fails.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
usage="usage: fetch-cloud-hypervisor.sh OUT x86_64|aarch64"
out=${1:?$usage}
arch=${2:?$usage}
case $arch in
  x86_64 | amd64) arch=x86_64 asset=cloud-hypervisor-static ;;
  aarch64 | arm64) arch=aarch64 asset=cloud-hypervisor-static-aarch64 ;;
  *) echo "fetch-cloud-hypervisor: no Cloud Hypervisor build for $arch" >&2; exit 1 ;;
esac
foreman=4c8232d6932d5118bdb8aba379101179e1b1538e
manifest=https://raw.githubusercontent.com/ntodd/foreman/$foreman/apps/foreman_agent/rel/tools/cloud-hypervisor.sha256
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# pin FILE NAME ASSET: FILE's one line, "<sha256>  v<version>/ASSET", in
# $digest and $version.
pin() {
  local line
  line=$(grep -v '^#' "$1" || true)
  [[ "$line" =~ ^([0-9a-f]{64})[[:space:]]+(v[0-9]+(\.[0-9]+)+)/"$3"$ ]] || {
    echo "fetch-cloud-hypervisor: $2 doesn't pin $3" >&2
    exit 1
  }
  digest=${BASH_REMATCH[1]}
  version=${BASH_REMATCH[2]}
}

curl --proto '=https' -fsSL --retry 3 "$manifest" -o "$tmp/manifest"
pin "$here/cloud-hypervisor-aarch64.sha256" cloud-hypervisor-aarch64.sha256 cloud-hypervisor-static-aarch64
aarch64_digest=$digest aarch64_version=$version
pin "$tmp/manifest" "Foreman's manifest" cloud-hypervisor-static
[[ $aarch64_version = "$version" ]] || {
  echo "fetch-cloud-hypervisor: cloud-hypervisor-aarch64.sha256 pins $aarch64_version, but Foreman's manifest pins $version: pin the same version for both" >&2
  exit 1
}
if [[ $arch = aarch64 ]]; then digest=$aarch64_digest; fi

curl --proto '=https' -fsSL --retry 3 "https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/$version/$asset" -o "$tmp/cloud-hypervisor"
if command -v sha256sum >/dev/null; then
  actual=$(sha256sum "$tmp/cloud-hypervisor")
else
  actual=$(shasum -a 256 "$tmp/cloud-hypervisor")
fi
[[ ${actual%% *} = "$digest" ]] || {
  echo "fetch-cloud-hypervisor: $version/$asset doesn't match its pinned SHA-256" >&2
  exit 1
}
install -m 0755 "$tmp/cloud-hypervisor" "$out"
echo "fetch-cloud-hypervisor: Cloud Hypervisor $version ($arch) in $out"
