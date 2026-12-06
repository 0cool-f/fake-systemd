#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# End-to-end test of native packages that install a service over one fake-systemd generated: builds
# the static binary, then in one container per package manager, with the init not running, builds
# and installs real packages whose protected service files the manager parks next to the generated
# ones. Setups:
#   alpine  apk on OpenRC       devuan  dpkg on sysvinit    void  xbps on runit
#   artix   pacman on OpenRC    gentoo  portage on OpenRC, with the tree of the gentoo/portage image
# Usage: tests/e2e/packages/run.sh [alpine|devuan|void|artix|gentoo]...   (needs podman, or
# CONTAINER_ENGINE=docker, and the `fake-systemd-build` image; all run without arguments)
set -eu

engine=${CONTAINER_ENGINE:-podman}
portage=${GENTOO_PORTAGE_IMAGE:-docker.io/gentoo/portage@sha256:ed1652a9f36ada8847e8d7e763c081753c52ea882894e0537df11342b58337c6}

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
prefix="$root/.zig-cache/e2e-prefix"

"$engine" run --rm -v "$root:/src:Z" -w /src fake-systemd-build \
    zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix .zig-cache/e2e-prefix

[ "$#" -gt 0 ] || set -- alpine devuan void artix gentoo

tree=
trap '[ -z "$tree" ] || "$engine" rm -f "$tree" >/dev/null 2>&1 || true' EXIT INT TERM

status=0
for mode in "$@"; do
    case $mode in
        alpine | devuan | void | artix | gentoo) ;;
        *) echo "unknown setup: $mode" >&2; exit 2 ;;
    esac
    echo "# setup: $mode"
    "$here/../lib/image.sh" "fake-systemd-e2e-packages-$mode" "$here/$mode"
    set --
    if [ "$mode" = gentoo ]; then
        # The portage image declares the tree as a volume that is populated when its container starts.
        tree=fake-systemd-e2e-portage-$$
        "$engine" create --name "$tree" "$portage" >/dev/null
        "$engine" start "$tree" >/dev/null
        set -- --volumes-from "$tree:ro"
    fi
    "$engine" run --rm "$@" \
        -v "$prefix/bin:/opt/fake-systemd:ro,Z" \
        -v "$here:/e2e:ro,Z" -v "$here/../lib:/e2e-lib:ro,Z" \
        "fake-systemd-e2e-packages-$mode" sh /e2e/inside.sh || status=1
done
exit $status
