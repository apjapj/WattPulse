#!/usr/bin/env bash
# Build the RPM from this checkout. No %post: the units are installed but never enabled.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
version=$(sed -n 's/^readonly WATTPULSE_VERSION="\([^"]*\)"$/\1/p' "$repo/wattpulse.sh" | head -1)
[ -n "$version" ] || { echo "build.sh: no WATTPULSE_VERSION in wattpulse.sh" >&2; exit 1; }
spec_version=$(sed -n 's/^Version:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$repo/packaging/rpm/wattpulse.spec" | head -1)
[ "$spec_version" = "$version" ] || {
    echo "build.sh: spec Version $spec_version does not match wattpulse.sh $version" >&2; exit 1; }
command -v rpmbuild >/dev/null || { echo "build.sh: rpmbuild is required" >&2; exit 1; }
out=${OUT:-$repo/dist}
mkdir -p "$out"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/wattpulse-rpm.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{SOURCES,SPECS,BUILD,RPMS,SRPMS}
tar --exclude=.git --exclude=dist -czf "$tmp/SOURCES/wattpulse-${version}.tar.gz" \
    --transform "s,^\.,wattpulse-${version}," -C "$repo" .
rpmbuild -bb "$repo/packaging/rpm/wattpulse.spec" \
    --define "_topdir $tmp" \
    --define "_sourcedir $tmp/SOURCES" \
    --define "_specdir $tmp/SPECS" \
    --define "_builddir $tmp/BUILD" \
    --define "_rpmdir $tmp/RPMS" \
    --define "_srcrpmdir $tmp/SRPMS" >/dev/null
rpm=$(find "$tmp/RPMS" -name 'wattpulse-*.rpm' -type f | head -1)
[ -n "$rpm" ] || { echo "build.sh: rpmbuild produced no rpm" >&2; exit 1; }
cp "$rpm" "$out/"
sha256sum "$out/$(basename "$rpm")"
