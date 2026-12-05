#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests packaging/install.sh offline (--from) in containers: BusyBox-only Alpine, Debian with --root, a
# fake real systemd, a corrupted tarball, a missing cosign and an unreplaced version placeholder.
# Usage: tests/install/run.sh [DIR]   (DIR holds the x86_64-linux-musl release tarball; without it one is
# built into .zig-cache; CONTAINER_ENGINE overrides podman)
# The scenarios are sh programs for the container, so single quotes without expansion are intended.
# shellcheck disable=SC2016
set -eu

engine=${CONTAINER_ENGINE:-podman}
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# The images are those of the BusyBox and finit e2e setups, so Dependabot keeps them current.
alpine=$(awk '$1 == "FROM" { ref = $2 } END { print ref }' "$root/tests/e2e/busybox/Containerfile")
debian=$(awk '$1 == "FROM" { print $2; exit }' "$root/tests/e2e/finit/Containerfile")
[ -n "$alpine" ] && [ -n "$debian" ] || { echo "no base image found in the e2e Containerfiles" >&2; exit 1; }

if [ $# -ge 1 ]; then
    dist=$(cd "$1" && pwd)
else
    dist=$root/.zig-cache/install-test-dist
    "$root/packaging/build-tarball.sh" x86_64-linux-musl "$dist" >/dev/null
fi
set -- "$dist"/fake-systemd-*-x86_64-linux-musl.tar.gz
[ -f "$1" ] || { echo "no x86_64-linux-musl tarball in $dist" >&2; exit 1; }
tarball=$(basename "$1")
version=${tarball#fake-systemd-}
version=${version%-x86_64-linux-musl.tar.gz}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
mkdir "$work/good" "$work/bad" "$work/script"
cp "$dist/$tarball" "$work/good/"
(cd "$work/good" && sha256sum -- "$tarball" >SHA256SUMS)
# A tarball that does not match its checksum line.
cp "$work/good/SHA256SUMS" "$work/bad/"
{ cat "$dist/$tarball"; printf 'x'; } >"$work/bad/$tarball"
sed "s/^default_version=@VERSION@\$/default_version=$version/" "$root/packaging/install.sh" >"$work/script/install.sh"
cp "$root/packaging/install.sh" "$work/script/install-unreplaced.sh"
if grep -q @VERSION@ "$work/script/install.sh" || ! grep -q "^default_version=$version\$" "$work/script/install.sh"; then echo "placeholder not replaced" >&2; exit 1; fi

passed=0
failed=0
n=0

# run  (IMAGE FROMDIR SCRIPT)  runs SCRIPT (a sh program) in a container with the install script at /i/install.sh
run() {
    "$engine" run --rm -v "$work/script:/i:ro,Z" -v "$2:/from:ro,Z" "$1" sh -c "$3"
}

# check  (DESCRIPTION IMAGE FROMDIR SCRIPT)
check() {
    n=$((n + 1))
    if out=$(run "$2" "$3" "$4" 2>&1); then
        passed=$((passed + 1))
        echo "ok $n - $1"
    else
        failed=$((failed + 1))
        echo "not ok $n - $1"
        printf '%s\n' "$out" | sed 's/^/#   /'
    fi
}

check "alpine: install into /, symlinks, version, idempotent reinstall, uninstall" "$alpine" "$work/good" '
    sh /i/install.sh --from /from 2>/dev/null &&
    [ "$(readlink /usr/bin/systemctl)" = fake-systemd ] && [ "$(readlink /usr/bin/journalctl)" = fake-systemd ] &&
    [ -x /usr/bin/fake-systemd ] && [ ! -L /usr/bin/fake-systemd ] &&
    systemctl --version | grep -q "^fake-systemd '"$version"'" &&
    sh /i/install.sh --from /from 2>/dev/null &&
    [ "$(readlink /usr/bin/systemctl)" = fake-systemd ] &&
    sh /i/install.sh --uninstall &&
    [ ! -e /usr/bin/systemctl ] && [ ! -L /usr/bin/systemctl ] && [ ! -e /usr/bin/journalctl ] && [ ! -e /usr/bin/fake-systemd ]'

check "debian: install with --root, dry-run changes nothing, uninstall" "$debian" "$work/good" '
    sh /i/install.sh --root /tmp/r --dry-run --from /from >/dev/null && [ ! -e /tmp/r ] &&
    sh /i/install.sh --root /tmp/r --from /from 2>/dev/null &&
    [ "$(readlink /tmp/r/usr/bin/journalctl)" = fake-systemd ] && /tmp/r/usr/bin/systemctl --version | grep -q "^fake-systemd" &&
    sh /i/install.sh --root /tmp/r --uninstall >/dev/null &&
    [ ! -e /tmp/r/usr/bin/fake-systemd ] && [ ! -L /tmp/r/usr/bin/systemctl ]'

check "a regular systemctl is refused without --force and replaced with it" "$alpine" "$work/good" '
    mkdir -p /usr/bin && echo real >/usr/bin/systemctl &&
    ! sh /i/install.sh --from /from 2>/dev/null && [ "$(cat /usr/bin/systemctl)" = real ] && [ ! -e /usr/bin/fake-systemd ] &&
    sh /i/install.sh --from /from --force 2>/dev/null && [ "$(readlink /usr/bin/systemctl)" = fake-systemd ]'

check "a systemctl in /usr/local/bin is refused without --force and kept with it" "$alpine" "$work/good" '
    mkdir -p /usr/local/bin && ln -s system-control /usr/local/bin/systemctl &&
    ! sh /i/install.sh --from /from 2>/dev/null && [ ! -e /usr/bin/fake-systemd ] &&
    sh /i/install.sh --from /from --force 2>/tmp/err && grep -q "shadows" /tmp/err &&
    [ "$(readlink /usr/local/bin/systemctl)" = system-control ] && [ "$(readlink /usr/bin/systemctl)" = fake-systemd ]'

check "a checksum mismatch is refused and installs nothing" "$alpine" "$work/bad" '
    ! sh /i/install.sh --from /from 2>/tmp/err && grep -q "checksum mismatch" /tmp/err && [ ! -e /usr/bin/fake-systemd ]'

check "--require-signature without cosign is refused" "$alpine" "$work/good" '
    ! sh /i/install.sh --from /from --require-signature 2>/tmp/err && grep -q cosign /tmp/err && [ ! -e /usr/bin/fake-systemd ]'

check "without cosign the checksum-only warning is printed" "$alpine" "$work/good" '
    sh /i/install.sh --from /from --root /tmp/r 2>&1 >/dev/null | grep -q "only the checksum was checked"'

check "an unreplaced version placeholder needs --version" "$alpine" "$work/good" '
    ! sh /i/install-unreplaced.sh --from /from 2>/tmp/err && grep -q -- --version /tmp/err &&
    sh /i/install-unreplaced.sh --version v'"$version"' --from /from --root /tmp/r 2>/dev/null'

check "an unknown option exits 2" "$alpine" "$work/good" '
    sh /i/install.sh --bogus 2>/dev/null; [ $? -eq 2 ]'

echo "# $passed passed, $failed failed"
[ "$failed" -eq 0 ]
