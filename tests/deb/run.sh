#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests the amd64 .deb offline in the pinned Debian and Devuan images: install with apt-get, version,
# links, file list, removal and purge, and the refusal to install next to systemd or the systemd shims of nosh.
# Usage: tests/deb/run.sh [DIR]   (DIR holds the .deb; without it one is built into .zig-cache;
# CONTAINER_ENGINE overrides podman)
# The scenarios are sh programs for the container, so single quotes without expansion are intended.
# shellcheck disable=SC2016
set -eu

engine=${CONTAINER_ENGINE:-podman}
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# The images are those of the finit and OpenRC e2e setups, so Dependabot keeps them current.
debian=$(awk '$1 == "FROM" { print $2; exit }' "$root/tests/e2e/finit/Containerfile")
devuan=$(awk '$1 == "FROM" { print $2; exit }' "$root/tests/e2e/openrc/devuan/Containerfile")
[ -n "$debian" ] && [ -n "$devuan" ] || { echo "no base image found in the e2e Containerfiles" >&2; exit 1; }

if [ $# -ge 1 ]; then
    dist=$(cd "$1" && pwd)
else
    dist=$root/.zig-cache/deb-test-dist
    "$root/packaging/build-tarball.sh" x86_64-linux-musl "$dist" >/dev/null
    "$root/packaging/build-deb.sh" "$dist"/fake-systemd-*-x86_64-linux-musl.tar.gz "$dist" >/dev/null
fi
set -- "$dist"/fake-systemd_*_amd64.deb
[ -f "$1" ] || { echo "no amd64 .deb in $dist" >&2; exit 1; }
deb=$(basename "$1")
version=${deb#fake-systemd_}
version=${version%_amd64.deb}
upstream=$(printf '%s' "${version%-1}" | sed 's/~/-/')

passed=0
failed=0
n=0

# check  (DESCRIPTION IMAGE SCRIPT)  runs SCRIPT (a sh program) with the .deb at /d/$DEB
check() {
    n=$((n + 1))
    if out=$("$engine" run --rm -e DEB="$deb" -v "$dist:/d:ro,Z" "$2" sh -c "$3" 2>&1); then
        passed=$((passed + 1))
        echo "ok $n - $1"
    else
        failed=$((failed + 1))
        echo "not ok $n - $1"
        printf '%s\n' "$out" | sed 's/^/#   /'
    fi
}

lifecycle='
    export DEBIAN_FRONTEND=noninteractive
    cp /d/$DEB /tmp/ && apt-get install -y -qq /tmp/$DEB >/dev/null &&
    dpkg-query -W -f="\${Status}\n" fake-systemd | grep -qx "install ok installed" &&
    [ -x /usr/bin/fake-systemd ] && [ ! -L /usr/bin/fake-systemd ] &&
    [ "$(readlink /usr/bin/systemctl)" = fake-systemd ] && [ "$(readlink /usr/bin/journalctl)" = fake-systemd ] &&
    systemctl --version | grep -q "^fake-systemd '"$upstream"'" &&
    journalctl --version | grep -q "^fake-systemd" &&
    dpkg -L fake-systemd | grep -qx /usr/share/doc/fake-systemd/copyright &&
    grep -q "^License: GPL-3.0-or-later" /usr/share/doc/fake-systemd/copyright &&
    apt-get remove -y -qq fake-systemd >/dev/null &&
    [ ! -e /usr/bin/fake-systemd ] && [ ! -L /usr/bin/systemctl ] && [ ! -L /usr/bin/journalctl ] &&
    [ ! -e /usr/share/doc/fake-systemd ] &&
    apt-get install -y -qq /tmp/$DEB >/dev/null && dpkg --purge fake-systemd >/dev/null &&
    ! dpkg -L fake-systemd >/dev/null 2>&1 && [ ! -e /usr/bin/fake-systemd ] && [ ! -L /usr/bin/systemctl ]'

check "debian: install, version, links, file list, remove, reinstall and purge" "$debian" "$lifecycle"
check "devuan: install, version, links, file list, remove, reinstall and purge" "$devuan" "$lifecycle"

check "the package declares its architecture and conflicts with systemd and the systemctl of nosh" "$debian" '
    [ "$(dpkg-deb -f /d/$DEB Conflicts)" = "systemd-sysv, systemd, systemctl, nosh-systemd-shims" ] &&
    [ "$(dpkg-deb -f /d/$DEB Architecture)" = amd64 ]'

# apt resolves the Conflicts by removing systemd, so only the simulation is run; dpkg itself refuses.
check "debian: next to an installed systemd package dpkg refuses and apt plans its removal" "$debian" '
    export DEBIAN_FRONTEND=noninteractive
    mkdir -p /tmp/stub/DEBIAN &&
    printf "Package: systemd\nVersion: 1\nArchitecture: all\nMaintainer: test <test@example.invalid>\nDescription: stub\n" >/tmp/stub/DEBIAN/control &&
    dpkg-deb --build /tmp/stub /tmp/systemd.deb >/dev/null && dpkg -i /tmp/systemd.deb >/dev/null &&
    cp /d/$DEB /tmp/ && ! dpkg -i /tmp/$DEB >/dev/null 2>&1 &&
    [ ! -e /usr/bin/fake-systemd ] &&
    apt-get -s install /tmp/$DEB 2>/dev/null | grep -q "^Remv systemd "'

check "debian: next to the systemd shims of nosh dpkg refuses" "$debian" '
    mkdir -p /tmp/stub/DEBIAN &&
    printf "Package: nosh-systemd-shims\nVersion: 1.42\nArchitecture: all\nMaintainer: test <test@example.invalid>\nDescription: stub\n" >/tmp/stub/DEBIAN/control &&
    dpkg-deb --build /tmp/stub /tmp/shims.deb >/dev/null && dpkg -i /tmp/shims.deb >/dev/null &&
    cp /d/$DEB /tmp/ && ! dpkg -i /tmp/$DEB >/dev/null 2>&1 && [ ! -e /usr/bin/fake-systemd ]'

echo "# $passed passed, $failed failed"
[ "$failed" -eq 0 ]
