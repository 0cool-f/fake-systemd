#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds fake-systemd_<version>-1_<debarch>.deb from a release tarball with dpkg-deb in the pinned Debian
# image of the finit e2e setup, so the host needs no dpkg. The output depends only on the tarball and
# SOURCE_DATE_EPOCH (default: the last commit time).
# Usage: packaging/build-deb.sh TARBALL OUTDIR   (CONTAINER_ENGINE overrides podman)
set -eu

[ $# -eq 2 ] || { echo "usage: $0 TARBALL OUTDIR" >&2; exit 2; }
tarball=$1
out=$2
engine=${CONTAINER_ENGINE:-podman}
root=$(cd "$(dirname "$0")/.." && pwd)

base=$(basename "$tarball")
rest=${base#fake-systemd-}
rest=${rest%.tar.gz}
[ "$rest" != "$base" ] && [ "${base%.tar.gz}" != "$base" ] || { echo "not a fake-systemd release tarball: $base" >&2; exit 1; }
case $rest in
    *-x86_64-linux-musl) target=x86_64-linux-musl arch=amd64 ;;
    *-aarch64-linux-musl) target=aarch64-linux-musl arch=arm64 ;;
    *-arm-linux-musleabihf) target=arm-linux-musleabihf arch=armhf ;;
    *-riscv64-linux-musl) target=riscv64-linux-musl arch=riscv64 ;;
    *-x86-linux-musl) target=x86-linux-musl arch=i386 ;;
    *) echo "unsupported target in $base" >&2; exit 1 ;;
esac
version=${rest%-"$target"}
# A pre-release suffix (0.2.0-rc1) sorts before the release as 0.2.0~rc1.
debversion=$(printf '%s' "$version" | sed 's/-/~/')

image=$(awk '$1 == "FROM" { print $2; exit }' "$root/tests/e2e/finit/Containerfile")
[ -n "$image" ] || { echo "no base image found in tests/e2e/finit/Containerfile" >&2; exit 1; }
epoch=${SOURCE_DATE_EPOCH:-$(git -C "$root" log -1 --format=%ct 2>/dev/null || echo 0)}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
doc=$work/pkg/usr/share/doc/fake-systemd
mkdir -p "$work/src" "$work/pkg/DEBIAN" "$work/pkg/usr/bin" "$doc"
tar -xzf "$tarball" -C "$work/src" --strip-components=1
[ -f "$work/src/fake-systemd" ] || { echo "$base holds no fake-systemd binary" >&2; exit 1; }

install -m 0755 "$work/src/fake-systemd" "$work/pkg/usr/bin/fake-systemd"
ln -s fake-systemd "$work/pkg/usr/bin/systemctl"
ln -s fake-systemd "$work/pkg/usr/bin/journalctl"
gzip -9n <"$work/src/README.md" >"$doc/README.md.gz"
cp "$root/packaging/debian/copyright" "$doc/copyright"
chmod 0644 "$doc/README.md.gz" "$doc/copyright"

size=0
for f in "$work/pkg/usr/bin/fake-systemd" "$doc/README.md.gz" "$doc/copyright"; do
    size=$((size + $(wc -c <"$f")))
done
cat >"$work/pkg/DEBIAN/control" <<CONTROL
Package: fake-systemd
Version: $debversion-1
Architecture: $arch
Maintainer: 0cool-f <0cool-f@users.noreply.github.com>
Installed-Size: $(((size + 1023) / 1024))
Conflicts: systemd-sysv, systemd, systemctl, nosh-systemd-shims
Section: admin
Priority: optional
Homepage: https://github.com/0cool-f/fake-systemd
Description: systemctl and journalctl compatibility layer for systems without systemd
 fake-systemd is a single static binary that answers the systemctl and
 journalctl command lines on systems that run another init, such as sysvinit,
 OpenRC, runit, s6, dinit or finit. Service operations are carried out by the
 init that is running.
 .
 The package provides systemctl and journalctl as links to the binary, so it
 conflicts with systemd, systemd-sysv, systemctl and nosh-systemd-shims, whose
 systemctl in /usr/local/bin would shadow it.
CONTROL
chmod 0644 "$work/pkg/DEBIAN/control"
chmod 0755 "$work/pkg" "$work/pkg/DEBIAN" "$work/pkg/usr" "$work/pkg/usr/bin" "$work/pkg/usr/share" "$work/pkg/usr/share/doc" "$doc"
find "$work/pkg" -exec touch -h -d "@$epoch" {} +

mkdir -p "$out"
out=$(cd "$out" && pwd)
deb=fake-systemd_$debversion-1_$arch.deb
"$engine" run --rm -e SOURCE_DATE_EPOCH="$epoch" -v "$work/pkg:/pkg:ro,Z" -v "$out:/out:Z" "$image" \
    dpkg-deb --root-owner-group -Zxz --build /pkg "/out/$deb" >/dev/null
echo "$out/$deb"
