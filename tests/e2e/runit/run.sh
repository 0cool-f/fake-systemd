#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# End-to-end test of the runit backend: builds the static binary, then drives a real runsvdir
# (not PID 1) in a Void Linux container through systemctl.
# Usage: tests/e2e/runit/run.sh   (needs podman, or CONTAINER_ENGINE=docker, and the `fake-systemd-build` image)
set -eu

engine=${CONTAINER_ENGINE:-podman}

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
prefix="$root/.zig-cache/e2e-prefix"

"$engine" run --rm -v "$root:/src:Z" -w /src fake-systemd-build \
    zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix .zig-cache/e2e-prefix

"$here/../lib/image.sh" fake-systemd-e2e-runit "$here"

exec "$engine" run --rm \
    -v "$prefix/bin:/opt/fake-systemd:ro,Z" \
    -v "$here:/e2e:ro,Z" -v "$here/../lib:/e2e-lib:ro,Z" \
    -v "$root/tests/golden/runit:/golden:ro,Z" \
    fake-systemd-e2e-runit sh /e2e/inside.sh
