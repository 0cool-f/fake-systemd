# Gentoo overlay

This directory is a complete Gentoo overlay (repository name `fake-systemd`) with two packages:

| Package | Installs | Keywords |
| --- | --- | --- |
| `sys-apps/fake-systemd` | builds from source with `dev-lang/zig:0.17` and `zig.eclass` | `~amd64 ~arm64` |
| `sys-apps/fake-systemd-bin` | the prebuilt static release binary | `~amd64 ~arm64 ~x86` |

Both install `/usr/bin/fake-systemd` with `systemctl` and `journalctl` links, and block each other and
`sys-apps/systemd`, which owns the same paths. `dev-lang/zig` 0.17 is itself `~amd64 ~arm64`, so the source
package needs `dev-lang/zig:0.17` (or `dev-lang/zig-bin:0.17`) to be accepted as well.

## Adding the overlay

`eselect repository add ... git` clones a whole repository and expects the overlay at its root, so it does not
work with this subdirectory. Two options:

- Use a checkout of this repository and point portage at the subdirectory:

  ```sh
  git clone https://github.com/0cool-f/fake-systemd /var/db/repos/fake-systemd-src
  cat > /etc/portage/repos.conf/fake-systemd.conf <<'EOF'
  [fake-systemd]
  location = /var/db/repos/fake-systemd-src/packaging/gentoo
  EOF
  ```

  Update it with `git -C /var/db/repos/fake-systemd-src pull`.
- Mirror `packaging/gentoo/` to a dedicated overlay repository (for example with `git subtree split`), after
  which `eselect repository add fake-systemd git <url>` works. No such repository exists yet.

## Installing

```sh
echo 'sys-apps/fake-systemd-bin ~amd64' >> /etc/portage/package.accept_keywords/fake-systemd
emerge --ask sys-apps/fake-systemd-bin
```

For the source package also accept `dev-lang/zig` (or `dev-lang/zig-bin`) `~amd64` and emerge
`sys-apps/fake-systemd`. Use `~arm64` or `~x86` on those architectures.

## Bumping to a new release

1. Copy both ebuilds to the new version and delete the old ones once the new ones are tested.
2. In `fake-systemd-<version>.ebuild` check `ZIG_SLOT` against `minimum_zig_version` in `build.zig.zon`.
3. Regenerate the manifests inside a Gentoo environment, for example `ebuild fake-systemd-<version>.ebuild
   manifest` in each package directory. The `-bin` manifest covers the tarball of every architecture.
4. Run `tests/gentoo/run.sh`, which installs both ebuilds in the official stage3 container.
