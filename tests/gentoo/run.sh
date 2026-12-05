#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Installs both ebuilds of the packaging/gentoo overlay in the official Gentoo stage3 container with the
# gentoo/portage tree: sys-apps/fake-systemd-bin first, then sys-apps/fake-systemd (built with Zig 0.17),
# which must replace it through the blocker. Needs network access for distfiles and the Zig toolchain.
# Usage: tests/gentoo/run.sh   (CONTAINER_ENGINE overrides podman; the amd64 stage3 is used;
# GENTOO_STAGE3_IMAGE and GENTOO_PORTAGE_IMAGE override the pinned images)
# The build directory is a tmpfs, because file name limits of some container storage break the test suite.
# The inner script is an sh program for the container, so single quotes without expansion are intended.
# shellcheck disable=SC2016
set -eu

engine=${CONTAINER_ENGINE:-podman}
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
overlay=$root/packaging/gentoo
stage3=${GENTOO_STAGE3_IMAGE:-docker.io/gentoo/stage3:20261012@sha256:51ce189617666fe6e92498ed910e764713fa439143ffddbcca798df764bb6fed}
portage=${GENTOO_PORTAGE_IMAGE:-docker.io/gentoo/portage@sha256:ed1652a9f36ada8847e8d7e763c081753c52ea882894e0537df11342b58337c6}

version=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$root/build.zig.zon")
[ -n "$version" ] || { echo "no version in build.zig.zon" >&2; exit 1; }
[ -f "$overlay/sys-apps/fake-systemd/fake-systemd-$version.ebuild" ] ||
    { echo "no ebuild for version $version in $overlay" >&2; exit 1; }

# The portage image declares the tree as a volume that is populated when its container starts.
tree=fake-systemd-gentoo-tree-$$
trap '"$engine" rm -f "$tree" >/dev/null 2>&1 || true' EXIT INT TERM
"$engine" create --name "$tree" "$portage" >/dev/null
"$engine" start "$tree" >/dev/null

inner='
n=0
fail=0
ok() { n=$((n + 1)); echo "ok $n - $1"; }
not_ok() { n=$((n + 1)); fail=1; echo "not ok $n - $1"; }
check() { desc=$1; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else not_ok "$desc"; fi; }
run() { desc=$1; shift; echo "# $*"; if "$@"; then ok "$desc"; else not_ok "$desc"; fi; }
emerge_pkg() { emerge --oneshot --verbose --color=n --nospinner "$1"; }
repo_visible() { portageq get_repos / | tr " " "\n" | grep -qx fake-systemd; }
keyword_set() { portageq metadata / ebuild "$1" KEYWORDS | grep -q "~$arch"; }
version_ok() { [ "$(systemctl --version | head -n 1)" = "fake-systemd $VERSION" ]; }
links_ok() { [ "$(readlink /usr/bin/systemctl)" = fake-systemd ] && [ "$(readlink /usr/bin/journalctl)" = fake-systemd ]; }
is_static() { ! readelf -l /usr/bin/fake-systemd | grep -q INTERP; }
bin_replaced() { [ -d "/var/db/pkg/sys-apps/fake-systemd-$VERSION" ] && ! ls -d /var/db/pkg/sys-apps/fake-systemd-bin-*; }
rdepend_blocks_systemd() { portageq metadata / ebuild "$1" RDEPEND | grep -q "!sys-apps/systemd"; }

arch=$(portageq envvar ARCH)
mkdir -p /etc/portage/repos.conf /etc/portage/package.accept_keywords
printf "[fake-systemd]\nlocation = /overlay\n" >/etc/portage/repos.conf/fake-systemd.conf
for pkg in sys-apps/fake-systemd sys-apps/fake-systemd-bin dev-lang/zig-bin; do
    echo "$pkg ~$arch" >>/etc/portage/package.accept_keywords/fake-systemd
done
# Containers cannot create the namespaces behind these sandboxes; FEATURES=test runs src_test.
echo "FEATURES=\"-ipc-sandbox -network-sandbox -pid-sandbox -usersandbox test\"" >>/etc/portage/make.conf

check "overlay is visible to portage" repo_visible
check "ebuild is keyworded for $arch" keyword_set "sys-apps/fake-systemd-bin-$VERSION"

start=$(date +%s)
run "emerge sys-apps/fake-systemd-bin" emerge_pkg sys-apps/fake-systemd-bin
echo "# fake-systemd-bin took $(($(date +%s) - start))s"
check "systemctl --version prints the version" version_ok
check "systemctl and journalctl link to fake-systemd" links_ok
check "the binary is static" is_static
check "the binary ebuild blocks sys-apps/systemd" rdepend_blocks_systemd "sys-apps/fake-systemd-bin-$VERSION"

start=$(date +%s)
run "emerge sys-apps/fake-systemd (built from source, tests included)" emerge_pkg sys-apps/fake-systemd
echo "# fake-systemd took $(($(date +%s) - start))s"
check "the source package replaced the binary package" bin_replaced
check "systemctl --version prints the version" version_ok
check "systemctl and journalctl link to fake-systemd" links_ok
check "the source ebuild blocks sys-apps/systemd" rdepend_blocks_systemd "sys-apps/fake-systemd-$VERSION"

echo "1..$n"
exit $fail
'

"$engine" run --rm --volumes-from "$tree" --tmpfs /var/tmp/portage:exec,dev,size=8g -v "$overlay:/overlay:ro,Z" -e "VERSION=$version" \
    "$stage3" sh -c "$inner" </dev/null
