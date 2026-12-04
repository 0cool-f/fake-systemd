#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Prints the latest stable fake-systemd version whose release carries both musl tarballs, or nothing;
# aur-ci uses it to move the fake-systemd-bin AUR package. Needs gh with GH_TOKEN.
set -eu

repo=${GITHUB_REPOSITORY:-0cool-f/fake-systemd}
release=$(gh api "repos/$repo/releases/latest")
ver=$(printf '%s' "$release" | jq -r .tag_name | sed 's/^v//')
echo "$ver" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' || { echo "unexpected tag: $ver" >&2; exit 1; }

assets=$(printf '%s' "$release" | jq -r '.assets[].name')
for target in x86_64-linux-musl aarch64-linux-musl; do
    printf '%s\n' "$assets" | grep -qxF "fake-systemd-$ver-$target.tar.gz" || { echo "release v$ver has no $target tarball yet" >&2; exit 0; }
done
echo "$ver"
