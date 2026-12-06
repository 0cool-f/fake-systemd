#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# End-to-end test of the Shepherd backend on Guix System, where shepherd is PID 1: boots the official
# VM image with QEMU and KVM in a container, writing to a throwaway overlay, and runs
# tests/e2e/shepherd/inside.sh in its `guix` mode. The image is checked against its SHA-256.
# Usage: tests/e2e/guix/run.sh   (needs podman, or CONTAINER_ENGINE=docker, a usable /dev/kvm and the
# `fake-systemd-build` image; GUIX_IMAGE_DIR holds the downloaded image, by default under ~/.cache)
set -eu

engine=${CONTAINER_ENGINE:-podman}

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
prefix="$root/.zig-cache/e2e-prefix"

# The image and its SHA-256, which the cache key of the CI is computed from.
read -r sha256 qcow <"$here/image.sha256"
version=${qcow#guix-system-vm-image-}
version=${version%%.x86_64-linux.qcow2}
cache=${GUIX_IMAGE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/fake-systemd-e2e/guix}
boot=$cache/boot-$version

[ -r /dev/kvm ] && [ -w /dev/kvm ] || { echo "guix: /dev/kvm is missing or not usable" >&2; exit 1; }

"$engine" run --rm -v "$root:/src:Z" -w /src fake-systemd-build \
    zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix .zig-cache/e2e-prefix

image=fake-systemd-e2e-guix
"$here/../lib/image.sh" "$image" "$here"

mkdir -p "$cache"
if ! echo "$sha256  $cache/$qcow" | sha256sum -c --status 2>/dev/null; then
    rm -rf "$boot"
    curl -fL --retry 5 --no-progress-meter -o "$cache/$qcow.part" "https://ftp.gnu.org/gnu/guix/$qcow"
    echo "$sha256  $cache/$qcow.part" | sha256sum -c --status || {
        rm -f "$cache/$qcow.part"
        echo "guix: $qcow does not match its SHA-256" >&2
        exit 1
    }
    mv "$cache/$qcow.part" "$cache/$qcow"
fi
if [ ! -s "$boot/cmdline" ]; then
    mkdir -p "$boot.part"
    "$engine" run --rm -v "$cache:/img:Z" -v "$here:/e2e:ro,Z" "$image" \
        sh /e2e/extract.sh "/img/$qcow" "/img/boot-$version.part"
    rm -rf "$boot"
    mv "$boot.part" "$boot"
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT INT TERM

status=0
"$engine" run --rm --device /dev/kvm \
    -v "$cache:/img:ro,Z" -v "$here:/guix:ro,Z" \
    -v "$prefix/bin:/share/bin:ro,Z" \
    -v "$root/tests/e2e/shepherd:/share/e2e:ro,Z" -v "$root/tests/e2e/lib:/share/lib:ro,Z" \
    -v "$root/tests/golden/shepherd:/share/golden:ro,Z" \
    -v "$out:/share/out:Z" \
    "$image" expect -f /guix/vm.exp "/img/$qcow" "/img/boot-$version" || status=1

# The power-off stopped the service that inside.sh left running, through its ExecStop=.
if [ -e "$out/e2e-shutdown-stop" ]; then
    echo "ok - ExecStop= ran at the power-off"
else
    echo "not ok - ExecStop= ran at the power-off"
    status=1
fi
exit $status
