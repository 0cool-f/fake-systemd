# Alpine package

`APKBUILD` builds fake-systemd from the GitHub release tarball with Alpine's `zig` (aarch64, loongarch64, ppc64le, riscv64, s390x, x86_64; the zig aport does not exist for x86, armhf and armv7). It is meant for aports `testing/fake-systemd`.

## Test-build locally

```sh
tests/alpine/build.sh           # builds the released tag
tests/alpine/build.sh --local   # builds the current HEAD (git archive)
```

The script runs `abuild -r` in an `alpine:edge` container (pinned by digest), including `check()` (`zig build test`), then installs the apk in a fresh container and checks `systemctl --version` and the symlinks. Set `OUTDIR` to keep the apk.

## Submit to aports

1. Fork `alpinelinux/aports` on gitlab.alpinelinux.org and clone the fork.
2. `mkdir testing/fake-systemd && cp packaging/alpine/APKBUILD testing/fake-systemd/`
3. In that directory run `abuild checksum`, then build with `abuild -r` and lint with `apkbuild-lint APKBUILD`.
4. Commit as `testing/fake-systemd: new aport`, push the branch and open a merge request against `master`.

## Update for a new release

1. Set `pkgver` and reset `pkgrel=0`; bump `pkgrel` only for packaging changes within the same version.
2. Run `abuild checksum`.
3. Build and test, then commit as `testing/fake-systemd: upgrade to <version>` and open a merge request.
