#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds packaging/alpine/APKBUILD with abuild in an alpine:edge container, then installs the resulting apk in a
# fresh alpine:edge container and checks the commands. Prints TAP; exits nonzero when a check fails.
# Usage: tests/alpine/build.sh [--local]   --local builds the current HEAD instead of the released tag.
#        CONTAINER_ENGINE overrides podman; OUTDIR keeps the built apk (default: a temporary directory);
#        ALPINE_IMAGE overrides the pinned alpine:edge image.
set -eu

edge=${ALPINE_IMAGE:-docker.io/library/alpine@sha256:2dea97a48e36f00d50cb2bb9dda99384da355affd1e2041e85dcf20321d9cc83}
engine=${CONTAINER_ENGINE:-podman}
root=$(cd "$(dirname "$0")/../.." && pwd)
local_src=0

case "${1:-}" in
    '') ;;
    --local) local_src=1 ;;
    *) echo "usage: $0 [--local]" >&2; exit 2 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
out=${OUTDIR:-$work/out}
mkdir -p "$out" "$work/in"
cp "$root/packaging/alpine/APKBUILD" "$work/in/APKBUILD"

version=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$root/build.zig.zon")
[ -n "$version" ] || { echo "no version in build.zig.zon" >&2; exit 1; }

if [ "$local_src" -eq 1 ]; then
    git -C "$root" archive --format=tar.gz --prefix="fake-systemd-$version/" \
        -o "$work/in/fake-systemd-$version.tar.gz" HEAD
    # shellcheck disable=SC2016
    sed -i -e 's|^source=.*|source="fake-systemd-$pkgver.tar.gz"|' -e "s|^pkgver=.*|pkgver=$version|" "$work/in/APKBUILD"
fi

n=0
failed=0
ok() { n=$((n + 1)); echo "ok $n - $1"; }
not_ok() { n=$((n + 1)); failed=1; echo "not ok $n - $1"; }

echo "TAP version 13"

# shellcheck disable=SC2016
if "$engine" run --rm --tmpfs /home/builder:size=6g,mode=755 -v "$work/in:/in:ro,Z" -v "$out:/out:Z" "$edge" sh -eu -c '
    apk add --no-cache alpine-sdk >/dev/null
    adduser -D builder
    addgroup builder abuild
    chown builder:builder /home/builder
    install -d -o builder -g builder /home/builder/pkg
    cp /in/* /home/builder/pkg/
    chown -R builder:builder /home/builder/pkg
    su builder -c "abuild-keygen -an >/dev/null"
    cp /home/builder/.config/abuild/*.rsa.pub /etc/apk/keys/
    su builder -c "
        set -eu
        cd /home/builder/pkg
        if ls /in/*.tar.gz >/dev/null 2>&1; then abuild checksum; fi
        abuild -r
    "
    find /home/builder -name "fake-systemd-[0-9]*.apk" -exec cp {} /out/ \;
    chmod -R a+rX /out
' >"$work/build.log" 2>&1; then
    ok "abuild -r builds the package and runs check()"
else
    not_ok "abuild -r builds the package and runs check()"
    sed 's/^/# /' "$work/build.log" | tail -n 60
fi

apk_file=$(find "$out" -name 'fake-systemd-[0-9]*.apk' | head -n 1)
if [ -z "$apk_file" ]; then
    not_ok "an apk was produced"
    echo "1..$n"
    exit 1
fi
ok "an apk was produced"

# shellcheck disable=SC2016
if result=$("$engine" run --rm -v "$apk_file:/pkg.apk:ro,Z" "$edge" sh -eu -c '
    apk add --no-cache --allow-untrusted /pkg.apk >/dev/null
    systemctl --version | head -n 1
    for c in fake-systemd systemctl journalctl; do test -x "/usr/bin/$c"; done
    test "$(readlink /usr/bin/systemctl)" = fake-systemd
    test "$(readlink /usr/bin/journalctl)" = fake-systemd
' 2>&1); then
    ok "apk installs in a fresh container and the symlinks exist"
else
    not_ok "apk installs in a fresh container and the symlinks exist"
    echo "$result" | sed 's/^/# /'
fi

if [ "$(echo "$result" | head -n 1)" = "fake-systemd $version" ]; then
    ok "systemctl --version prints fake-systemd $version"
else
    not_ok "systemctl --version prints fake-systemd $version"
    echo "$result" | sed 's/^/# /'
fi

echo "1..$n"
exit "$failed"
