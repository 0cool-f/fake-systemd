#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs inside the container started by run.sh; CRON_MODE names the scheduler.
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

# wait_for DESC SECONDS COMMAND...
wait_for() {
    desc=$1 secs=$2
    shift 2
    i=0
    while [ $i -lt $((secs * 10)) ]; do
        if "$@" >/dev/null 2>&1; then ok "$desc"; return; fi
        sleep 0.1
        i=$((i + 1))
    done
    fail "$desc" "timed out after ${secs}s: $*"
}

install -m 755 /opt/fake-systemd/fake-systemd /usr/bin/fake-systemd
ln -sf fake-systemd /usr/bin/systemctl
ln -sf fake-systemd /usr/bin/journalctl
mkdir -p /usr/lib/systemd/system

mode=$CRON_MODE
job='/usr/bin/fake-systemd --run-job e2e-cron.service --timer e2e-cron.timer'
case $mode in
    busybox) backend=openrc adapter=busybox service=crond ;;
    dcron) backend=openrc adapter=dcron service=dcron ;;
    fcron) backend=openrc adapter=fcron service=fcron ;;
    debian)
        backend=sysvinit adapter=cron
        update-rc.d cron defaults >/dev/null 2>&1
        cron -f >/tmp/crond.log 2>&1 &
        ;;
    *) echo "unknown CRON_MODE: $mode" >&2; exit 2 ;;
esac
if [ "$backend" = openrc ]; then
    # What booting does, without being PID 1: OpenRC starts the enabled scheduler, and fake-systemd
    # sees a running init, which fcron needs.
    rc-update add "$service" default >/dev/null
    mkdir -p /run/openrc
    touch /run/openrc/softlevel
    openrc default >/tmp/openrc-default.log 2>&1
fi
# The container has no init of its own: detection is told which one the system has.
export FAKE_SYSTEMD_INIT=$backend
index=/var/lib/fake-systemd/$backend/index
echo "# $mode on $backend"
[ "$backend" = openrc ] && check "OpenRC started $service" rc-service "$service" status

# table  (prints the jobs the scheduler holds for root)
table() {
    case $mode in
        busybox | dcron) cat /etc/crontabs/root ;;
        fcron) fcrontab -l -u root 2>/dev/null ;;
        debian) cat /etc/cron.d/fake-systemd ;;
    esac
}

cat > /usr/lib/systemd/system/e2e-cron.service <<'X'
[Service]
Type=oneshot
ExecStart=/bin/echo e2e-cron-output
X
cat > /usr/lib/systemd/system/e2e-cron.timer <<'X'
[Timer]
OnCalendar=minutely

[Install]
WantedBy=timers.target
X
cat > /usr/lib/systemd/system/e2e-pers.service <<'X'
[Service]
Type=oneshot
ExecStart=/bin/echo e2e-pers-output
X
cat > /usr/lib/systemd/system/e2e-pers.timer <<'X'
[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
X

case $mode in busybox | dcron) cp /etc/crontabs/root /tmp/root.before ;; esac

# ---- a minutely timer goes to the scheduler, whose daemon runs its job -----------------------

# has LINE  (the scheduler holds LINE for root)
has() { table | grep -qxF -- "$1"; }
lacks() { ! table | grep -qF -- "$1"; }

expect "enable of a minutely timer succeeds" 0 "" systemctl enable e2e-cron.timer
check "the timer is assigned to $adapter" grep -q "^timer.e2e-cron.timer.cron:$adapter" "$index"
case $mode in
    debian) check "cron.d holds the job with the user field" has "* * * * * root $job" ;;
    *) check "the table of root holds the job without a user field" has "* * * * * $job" ;;
esac
case $mode in
    busybox | dcron)
        check "the job sits in the fake-systemd block" sh -c "sed -n '/^# BEGIN fake-systemd\$/,/^# END fake-systemd\$/p' /etc/crontabs/root | grep -qF -- '$job'"
        check "the lines of the crontab outside the block are kept" sh -c "! grep -vxF -f /etc/crontabs/root /tmp/root.before"
        ;;
esac
check "no runner unit is needed" sh -c "! ls /etc/init.d/fake-systemd-timers* >/dev/null 2>&1"
wait_for "$mode ran the job within a minute" 90 grep -q e2e-cron-output /var/log/fake-systemd/e2e-cron.service/current
check "journalctl -u shows the job output" sh -c "journalctl -u e2e-cron.service --no-pager | grep -qF e2e-cron-output"
wait_for "the index records the run" 10 grep -q "^timer.e2e-cron.timer.cron:$adapter.*success$" "$index"
expect "list-timers shows the timer" 0 "" sh -c "systemctl list-timers | grep -F e2e-cron.timer"

# ---- Persistent=true: fcron catches up at boot, the other schedulers cannot ------------------

expect "enable of a persistent timer succeeds" 0 "" systemctl enable e2e-pers.timer
if [ "$mode" = fcron ]; then
    check "the persistent timer goes to fcron" grep -q "^timer.e2e-pers.timer.cron:fcron" "$index"
    check "its job has the bootrun option" has "&bootrun 0 * * * * /usr/bin/fake-systemd --run-job e2e-pers.service --timer e2e-pers.timer"
else
    check "the persistent timer goes to the built-in runner" grep -q "^timer.e2e-pers.timer.builtin" "$index"
    check "the scheduler does not get it" lacks "e2e-pers.service"
fi
expect "disable of the persistent timer succeeds" 0 "" systemctl disable e2e-pers.timer

# ---- disable takes the job away from the scheduler ------------------------------------------

expect "disable succeeds" 0 "" systemctl disable e2e-cron.timer
case $mode in
    debian) check "cron.d file is gone" test ! -e /etc/cron.d/fake-systemd ;;
    fcron) check "fcron no longer holds the job" lacks "$job" ;;
    *)
        check "the block is gone" sh -c "! grep -q 'fake-systemd' /etc/crontabs/root"
        check "the crontab is back to what it was" cmp /etc/crontabs/root /tmp/root.before
        ;;
esac

echo "# $passed passed, $failed failed"
[ "$failed" -eq 0 ]
