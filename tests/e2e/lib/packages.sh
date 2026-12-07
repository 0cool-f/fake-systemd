# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck shell=sh
# Native packages built and installed with the package manager of the container, sourced by an
# inside.sh that defines check and expect. A package installs a service file over the one
# fake-systemd generated, as a file the manager protects, so the manager parks its copy next to it.

# pkg_detect  (prints the package manager of the container)
pkg_detect() {
    for m in apk dpkg xbps-install pacman emerge; do
        command -v "$m" >/dev/null 2>&1 || continue
        case $m in
            xbps-install) echo xbps ;;
            emerge) echo portage ;;
            *) echo "$m" ;;
        esac
        return
    done
}

# pkg_install NAME ROOT PROTECTED...  (installs the tree ROOT as package NAME, version 1, with the
# PROTECTED absolute paths as configuration files; DPKG_FORCE adds --force-<value> to dpkg)
pkg_install() {
    name=$1 tree=$2
    shift 2
    out=/tmp/pkg-$name
    rm -rf "$out"
    mkdir -p "$out"
    case $(pkg_detect) in
        apk)
            apk mkpkg -I "name:$name" -I version:1-r0 -I arch:noarch -I description:e2e -F "$tree" -o "$out/$name.apk" &&
                apk add --allow-untrusted --no-network "$out/$name.apk"
            ;;
        dpkg)
            mkdir -p "$tree/DEBIAN"
            printf 'Package: %s\nVersion: 1\nArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: e2e\n' "$name" >"$tree/DEBIAN/control"
            : >"$tree/DEBIAN/conffiles"
            for p in "$@"; do echo "$p" >>"$tree/DEBIAN/conffiles"; done
            dpkg-deb --root-owner-group --build "$tree" "$out/$name.deb" >/dev/null || return 1
            rm -rf "$tree/DEBIAN"
            dpkg -i ${DPKG_FORCE:+--force-$DPKG_FORCE} "$out/$name.deb" </dev/null
            ;;
        xbps)
            conf=
            for p in "$@"; do conf="$conf $p"; done
            (cd "$out" && xbps-create -A noarch -n "$name-1_1" -s e2e --config-files "${conf# }" "$tree" >/dev/null &&
                xbps-rindex -a "$out/$name-1_1.noarch.xbps" >/dev/null) &&
                xbps-install -y -R "$out" "$name"
            ;;
        pacman)
            {
                printf 'pkgname = %s\npkgbase = %s\npkgver = 1-1\npkgdesc = e2e\nbuilddate = 1\npackager = e2e\nsize = 1\narch = any\n' "$name" "$name"
                for p in "$@"; do echo "backup = ${p#/}"; done
            } >"$tree/.PKGINFO"
            (cd "$tree" && bsdtar -cf "$out/$name-1-1-any.pkg.tar.gz" .PKGINFO etc) &&
                rm -f "$tree/.PKGINFO" &&
                pacman -U --noconfirm "$out/$name-1-1-any.pkg.tar.gz"
            ;;
        portage)
            repo=/var/db/repos/e2e
            mkdir -p "$repo/metadata" "$repo/profiles" "$repo/app-misc/$name/files" /etc/portage/repos.conf
            printf 'masters = gentoo\nthin-manifests = true\nsign-manifests = false\n' >"$repo/metadata/layout.conf"
            echo e2e >"$repo/profiles/repo_name"
            printf '[e2e]\nlocation = %s\n' "$repo" >/etc/portage/repos.conf/e2e.conf
            rm -rf "$repo/app-misc/$name/files/root"
            cp -R "$tree" "$repo/app-misc/$name/files/root"
            # shellcheck disable=SC2016
            printf 'EAPI=8\nDESCRIPTION="e2e"\nHOMEPAGE="https://example.invalid"\nS="${WORKDIR}"\nLICENSE="MIT"\nSLOT="0"\nKEYWORDS="~amd64 amd64"\nsrc_install() { cp -R "${FILESDIR}/root/." "${D}/" || die; }\n' \
                >"$repo/app-misc/$name/$name-1.ebuild"
            emerge --oneshot --color=n --nospinner --quiet "app-misc/$name"
            ;;
        *) echo "no known package manager" >&2; return 1 ;;
    esac
}

# pkg_intact NAME PATH CONTENT  (PATH holds CONTENT, and the database of the package manager
# records it unchanged in package NAME, where the database can be queried)
pkg_intact() {
    name=$1 path=$2 want=$3
    [ "$(cat "$path")" = "$want" ] || return 1
    case $(pkg_detect) in
        apk) ;;
        dpkg) ! dpkg --verify "$name" | grep -qF " $path" ;;
        xbps) ! xbps-pkgdb "$name" 2>&1 | grep -qF "$path" ;;
        pacman) pacman -Qkk "$name" >/dev/null 2>&1 || ! pacman -Qkk "$name" 2>&1 | grep -qF "$path" ;;
        portage) grep "^obj $path " "/var/db/pkg/app-misc/$name-1/CONTENTS" | grep -q " $(md5sum <"$path" | cut -d' ' -f1) " ;;
    esac
}

# first_of PATH...  (prints the first path that exists, which for a glob is the first by name)
first_of() {
    for p in "$@"; do
        if [ -e "$p" ]; then echo "$p"; return; fi
    done
}

# pkg_copy PATH  (prints the copy the package manager parked next to PATH)
pkg_copy() {
    dir=$(dirname "$1") base=$(basename "$1")
    case $(pkg_detect) in
        apk) echo "$1.apk-new" ;;
        dpkg) if [ -e "$1.dpkg-dist" ]; then echo "$1.dpkg-dist"; else echo "$1.dpkg-new"; fi ;;
        xbps) first_of "$dir/$base".new-* ;;
        pacman) echo "$1.pacnew" ;;
        portage) first_of "$dir"/._cfg????_"$base" ;;
    esac
}
