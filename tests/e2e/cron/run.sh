#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# End-to-end test of the cron schedulers other than cronie: builds the static binary, then in one
# container per scheduler enables the scheduler service, runs the real daemon (OpenRC boots its
# default runlevel without being PID 1; on sysvinit the daemon is started by hand) and checks
# that a timer reaches it and its job runs. Setups:
#   busybox  BusyBox crond on OpenRC    dcron  dcron on OpenRC
#   fcron    fcron on OpenRC            debian cron of Debian on sysvinit (Devuan)
# Usage: tests/e2e/cron/run.sh [busybox|dcron|fcron|debian]...   (needs podman, or
# CONTAINER_ENGINE=docker, and the `fake-systemd-build` image; all run without arguments)
set -eu

engine=${CONTAINER_ENGINE:-podman}

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
prefix="$root/.zig-cache/e2e-prefix"

"$engine" run --rm -v "$root:/src:Z" -w /src fake-systemd-build \
    zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix .zig-cache/e2e-prefix

[ "$#" -gt 0 ] || set -- busybox dcron fcron debian

status=0
for mode in "$@"; do
    case $mode in
        busybox) "$here/../lib/image.sh" -f "$here/alpine/Containerfile" fake-systemd-e2e-cron-busybox "$here/alpine" --build-arg PACKAGES=busybox-openrc ;;
        dcron) "$here/../lib/image.sh" -f "$here/alpine/Containerfile" fake-systemd-e2e-cron-dcron "$here/alpine" --build-arg "PACKAGES=dcron dcron-openrc" ;;
        fcron) "$here/../lib/image.sh" -f "$here/alpine/Containerfile" fake-systemd-e2e-cron-fcron "$here/alpine" --build-arg "PACKAGES=fcron fcron-openrc busybox-openrc" ;;
        debian) "$here/../lib/image.sh" fake-systemd-e2e-cron-debian "$here/devuan" ;;
        *) echo "unknown setup: $mode" >&2; exit 2 ;;
    esac
    echo "# setup: $mode"
    # --init gives the container a PID 1 that reaps the daemons the service managers orphan.
    "$engine" run --rm --init -e CRON_MODE="$mode" \
        -v "$prefix/bin:/opt/fake-systemd:ro,Z" -v "$here:/e2e:ro,Z" \
        "fake-systemd-e2e-cron-$mode" sh /e2e/inside.sh || status=1
done
exit $status
