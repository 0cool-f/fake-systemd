# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

ZIG_SLOT="0.17"

inherit zig

DESCRIPTION="systemctl and journalctl compatibility layer for systems without systemd"
HOMEPAGE="https://github.com/0cool-f/fake-systemd"
SRC_URI="https://github.com/0cool-f/fake-systemd/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"

LICENSE="GPL-3+ LGPL-2.1+"
SLOT="0"
KEYWORDS="~amd64 ~arm64"

RDEPEND="
	!sys-apps/fake-systemd-bin
	!sys-apps/systemd
"
