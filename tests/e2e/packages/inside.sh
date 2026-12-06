#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs inside the container started by run.sh, with the init not running.
export PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
passed=0
failed=0

ok() { passed=$((passed + 1)); echo "ok $((passed + failed)) - $1"; }
fail() { failed=$((failed + 1)); echo "not ok $((passed + failed)) - $1"; shift; for l in "$@"; do echo "#   $l"; done; }

# expect DESC EXPECTED_RC EXPECTED_STDERR_SUBSTRING COMMAND...
expect() {
    desc=$1 want_rc=$2 want_err=$3
    shift 3
    out=$("$@" 2>/tmp/stderr)
    rc=$?
    err=$(cat /tmp/stderr)
    if [ "$rc" != "$want_rc" ]; then
        fail "$desc" "command: $*" "exit $rc, wanted $want_rc" "stdout: $out" "stderr: $err"
    elif [ -n "$want_err" ] && ! printf '%s' "$err" | grep -qF -- "$want_err"; then
        fail "$desc" "command: $*" "stderr does not contain: $want_err" "stdout: $out" "stderr: $err"
    else
        ok "$desc"
    fi
}

# check DESC COMMAND...  (succeeds when the command exits 0)
check() {
    desc=$1
    shift
    if "$@" >/tmp/check.out 2>&1; then ok "$desc"; else fail "$desc" "command: $*" "$(cat /tmp/check.out)"; fi
}

. /e2e-lib/packages.sh

install -m 755 /opt/fake-systemd/fake-systemd /usr/bin/fake-systemd
ln -sf fake-systemd /usr/bin/systemctl
ln -sf fake-systemd /usr/bin/journalctl
mkdir -p /usr/lib/systemd/system /usr/local/bin

manager=$(pkg_detect)
if [ -x /sbin/openrc-run ] || [ -x /usr/bin/openrc-run ]; then
    backend=openrc
elif command -v runsvdir >/dev/null 2>&1; then
    backend=runit
else
    backend=sysvinit
fi
# PID 1 of the container is a shell, which detection would take for BusyBox init.
export FAKE_SYSTEMD_INIT=$backend
echo "# $manager on $backend"

# svc_file NAME  (service file of NAME, generated or native)
svc_file() {
    case $backend in
        runit) echo "/etc/sv/$1/run" ;;
        *) echo "/etc/init.d/$1" ;;
    esac
}

# svc_native EXEC  (a native service of the init that runs EXEC)
svc_native() {
    case $backend in
        openrc) printf '#!/sbin/openrc-run\ncommand=%s\n' "$1" ;;
        runit) printf '#!/bin/sh\nexec %s\n' "$1" ;;
        sysvinit) printf '#!/bin/sh\n### BEGIN INIT INFO\n# Provides: %s\n# Required-Start:\n# Required-Stop:\n# Default-Start: 2 3 4 5\n# Default-Stop: 0 1 6\n### END INIT INFO\nDAEMON=%s\ncase "$1" in\nstart) start-stop-daemon --start --background --exec $DAEMON ;;\nstop) start-stop-daemon --stop --exec $DAEMON ;;\nesac\n' "$(basename "$1")" "$1" ;;
    esac
}

# unit NAME  (a service unit that runs /usr/local/bin/NAME)
unit() {
    printf '#!/bin/sh\nexec sleep 1000\n' >"/usr/local/bin/$1"
    chmod 755 "/usr/local/bin/$1"
    printf '[Service]\nExecStart=/usr/local/bin/%s\n\n[Install]\nWantedBy=multi-user.target\n' "$1" >"/usr/lib/systemd/system/$1.service"
}

# pkg_tree DIR NAME EXEC  (adds the native service NAME that runs EXEC to the package tree DIR)
pkg_tree() {
    f=$1$(svc_file "$2")
    mkdir -p "$(dirname "$f")"
    svc_native "$3" >"$f"
    chmod 755 "$f"
}

generated() { grep -q '^# Generated automatically by fake-systemd' "$1"; }
native_in_place() { [ "$(cat "$1")" = "$(svc_native "$2")" ]; }

# ---- a package copy parked next to an intact generated file takes its place ------------------

unit e2e-pkga
unit e2e-pkgb
a=$(svc_file e2e-pkga)
b=$(svc_file e2e-pkgb)
expect "the units are enabled" 0 "" systemctl enable e2e-pkga e2e-pkgb
check "the service files are generated" sh -c "grep -q 'Generated automatically' '$a' && grep -q 'Generated automatically' '$b'"
echo '# local tweak' >>"$b"

rm -rf /tmp/tree-pkg
pkg_tree /tmp/tree-pkg e2e-pkga /usr/local/bin/e2e-pkga
pkg_tree /tmp/tree-pkg e2e-pkgb /usr/local/bin/e2e-pkgb
[ "$manager" = dpkg ] && DPKG_FORCE=confold
check "$manager installs the package over the generated files" env DPKG_FORCE="${DPKG_FORCE:-}" sh -c ". /e2e-lib/packages.sh; pkg_install e2e-pkg /tmp/tree-pkg '$a' '$b'"
unset DPKG_FORCE
copy_a=$(pkg_copy "$a")
copy_b=$(pkg_copy "$b")
check "$manager keeps the generated files and parks its copies" sh -c "grep -q 'Generated automatically' '$a' && [ -f '$copy_a' ] && [ -f '$copy_b' ]"

expect "daemon-reload puts the copy in place of the intact generated file" 0 \
    "e2e-pkga.service: $manager installed $copy_a; it takes the place of the generated $a" systemctl daemon-reload
check "the service file is the one of the package" native_in_place "$a" /usr/local/bin/e2e-pkga
check "the copy is gone" sh -c "[ ! -e '$copy_a' ]"
check "$manager records the service file as installed" pkg_intact e2e-pkg "$a" "$(svc_native /usr/local/bin/e2e-pkga)"
expect "the unit is still enabled, now on the native service" 0 "" systemctl is-enabled e2e-pkga
expect "the unit uses the native service" 0 "" sh -c "fake-systemd --verify e2e-pkga | grep -F 'uses the native service e2e-pkga'"

expect "daemon-reload leaves the copy next to the edited file and says how to resolve it" 0 \
    "e2e-pkgb.service: $manager installed $copy_b next to the generated $b, which was edited" systemctl daemon-reload
check "the edited file is kept" sh -c "grep -q 'local tweak' '$b' && [ -f '$copy_b' ]"
expect "revert saves the edited file and leaves the copy to the user" 0 "" systemctl revert e2e-pkgb
check "the edited file is saved, the copy waits" sh -c "[ ! -e '$b' ] && [ -f '$copy_b' ] && ls /var/lib/fake-systemd/backup/*$b.fssave*"

# ---- a native service under another name takes over with the boot enablement ---------------

unit e2e-alt
alt=$(svc_file e2e-alt)
expect "the unit is enabled" 0 "" systemctl enable e2e-alt
rm -rf /tmp/tree-alt
pkg_tree /tmp/tree-alt e2e-alt-daemon /usr/local/bin/e2e-alt
check "$manager installs a native service under another name" sh -c ". /e2e-lib/packages.sh; pkg_install e2e-alt /tmp/tree-alt"
expect "daemon-reload hands the unit to the native service" 0 "using native service 'e2e-alt-daemon'" systemctl daemon-reload
check "the generated file is gone" sh -c "[ ! -e '$alt' ]"
check "the native service is enabled in its place" sh -c "systemctl is-enabled e2e-alt | grep -qx enabled"

# ---- dpkg: a copy of a package that is not configured yet stays where it is ------------------

if [ "$manager" = dpkg ]; then
    unit e2e-pkgc
    c=$(svc_file e2e-pkgc)
    expect "the unit is enabled" 0 "" systemctl enable e2e-pkgc
    rm -rf /tmp/tree-pkgc
    pkg_tree /tmp/tree-pkgc e2e-pkgc /usr/local/bin/e2e-pkgc
    check "dpkg without a terminal stops at the changed configuration file" sh -c ". /e2e-lib/packages.sh; ! pkg_install e2e-pkgc /tmp/tree-pkgc '$c' && [ -f '$c.dpkg-new' ]"
    expect "daemon-reload says to revert and configure" 0 "run 'systemctl revert e2e-pkgc.service', then 'dpkg --configure -a'" systemctl daemon-reload
    check "the generated file stays" generated "$c"
    expect "revert removes the generated file" 0 "" systemctl revert e2e-pkgc
    check "dpkg --configure -a installs the service file of the package" sh -c "dpkg --configure -a </dev/null && [ ! -e '$c.dpkg-new' ]"
    check "dpkg records the service file as installed" pkg_intact e2e-pkgc "$c" "$(svc_native /usr/local/bin/e2e-pkgc)"
fi

echo "# $passed passed, $failed failed"
[ "$failed" -eq 0 ]
