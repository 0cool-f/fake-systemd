#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Checks every tracked shell script with shellcheck, configured by .shellcheckrc.
# Usage: tests/lint-shell.sh   (CONTAINER_ENGINE overrides podman)
set -eu

engine=${CONTAINER_ENGINE:-podman}
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

git ls-files -z '*.sh' | xargs -0 "$engine" run --rm -v "$root:/mnt:ro,Z" -w /mnt \
    docker.io/koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149
