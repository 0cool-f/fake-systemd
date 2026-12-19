# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

DESCRIPTION="systemctl and journalctl compatibility layer for systems without systemd (prebuilt)"
HOMEPAGE="https://github.com/0cool-f/fake-systemd"
REL_URI="https://github.com/0cool-f/fake-systemd/releases/download/v${PV}/fake-systemd-${PV}"
SRC_URI="
	amd64? ( ${REL_URI}-x86_64-linux-musl.tar.gz )
	arm64? ( ${REL_URI}-aarch64-linux-musl.tar.gz )
	x86? ( ${REL_URI}-x86-linux-musl.tar.gz )
"
S="${WORKDIR}"

# The binary is statically linked against musl and the Zig standard library.
LICENSE="GPL-3+ LGPL-2.1+ MIT"
SLOT="0"
KEYWORDS="-* ~amd64 ~arm64 ~x86"

RDEPEND="
	!sys-apps/fake-systemd
	!sys-apps/systemd
"

QA_PREBUILT="usr/bin/fake-systemd"

src_install() {
	dobin fake-systemd-*/fake-systemd
	dosym fake-systemd /usr/bin/systemctl
	dosym fake-systemd /usr/bin/journalctl
	dodoc fake-systemd-*/README.md
}
