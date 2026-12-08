#!/usr/bin/env bash
# Build the Debian package from this checkout. No maintainer scripts: the units are installed but
# never enabled, and nothing starts a service or touches the network.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
version=$(sed -n 's/^readonly WATTPULSE_VERSION="\([^"]*\)"$/\1/p' "$repo/wattpulse.sh" | head -1)
[ -n "$version" ] || { echo "build.sh: no WATTPULSE_VERSION in wattpulse.sh" >&2; exit 1; }
out=${OUT:-$repo/dist}
mkdir -p "$out"
stage=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse-deb.XXXXXX")
trap 'rm -rf "$stage"' EXIT

make -C "$repo" install PREFIX=/usr DESTDIR="$stage" >/dev/null
install -D -m 0644 "$repo/packaging/completions/wattpulse.bash" \
    "$stage/usr/share/bash-completion/completions/wattpulse"
install -d "$stage/etc/systemd/system"
install -m 0644 "$repo"/packaging/systemd/*.service "$repo"/packaging/systemd/*.timer \
    "$stage/etc/systemd/system/"

installed_size=$(du -sk "$stage" | cut -f1)
mkdir -p "$stage/DEBIAN"
cat > "$stage/DEBIAN/control" <<CONTROL
Package: wattpulse
Version: $version
Section: utils
Priority: optional
Architecture: all
Maintainer: Piotr Adamiak <maintainer@slonik.vip>
Installed-Size: $installed_size
Depends: bash, coreutils, awk
Recommends: systemd, upower, jq, curl
Description: Linux power diagnostic: voltage sag, battery wear and throttle attribution
 WattPulse is a pure-bash power diagnostic for Linux laptops, single board computers,
 desktops and UPS-backed machines. It separates a supply that sags under load from one
 that is simply low, reports battery wear and charge behaviour, and ends with a verdict,
 a cause and an exit code. This package installs the tool, its libraries, the man page,
 the shell completion and the systemd units. The units are installed but not enabled.
CONTROL

deb="$out/wattpulse_${version}_all.deb"
dpkg-deb --build --root-owner-group "$stage" "$deb" >/dev/null
sha256sum "$deb"
