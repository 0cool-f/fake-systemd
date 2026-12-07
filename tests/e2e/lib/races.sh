# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck shell=sh
# Control races shared by the e2e suites, sourced by an inside.sh that defines check, expect and
# wait_for: stop and restart return only once the init has done what they asked, for a service that
# takes two seconds to stop, and a burst of start and stop leaves one process.

race_pid() { cat /run/e2e-slowstop.pid 2>/dev/null; }
race_alive() { case $1 in '' | *[!0-9]*) return 1 ;; esac; kill -0 "$1" 2>/dev/null; }
# race_count  (processes of the probe service)
race_count() {
    n=0
    for p in /proc/[0-9]*; do
        tr '\0' ' ' <"$p/cmdline" 2>/dev/null | grep -q '^/bin/sh /usr/local/bin/e2e-slowstop' && n=$((n + 1))
    done
    echo "$n"
}
race_one_left() { n=$(race_count); [ "$n" -eq 1 ] || { echo "$n processes"; return 1; }; }
race_none_left() { n=$(race_count); [ "$n" -eq 0 ] || { echo "$n processes"; return 1; }; }

race_checks() {
    mkdir -p /usr/local/bin /usr/lib/systemd/system
    cat >/usr/local/bin/e2e-slowstop <<'X'
#!/bin/sh
echo $$ >/run/e2e-slowstop.pid
trap 'sleep 2; exit 0' TERM
while :; do sleep 0.2 & wait $!; done
X
    chmod 755 /usr/local/bin/e2e-slowstop
    printf '[Unit]\nDescription=Race probe\n\n[Service]\nExecStart=/usr/local/bin/e2e-slowstop\nTimeoutStopSec=10\n\n[Install]\nWantedBy=multi-user.target\n' \
        >/usr/lib/systemd/system/e2e-slowstop.service
    rm -f /run/e2e-slowstop.pid

    expect "race: the slow-stopping service starts" 0 "" systemctl start e2e-slowstop
    wait_for "race: it runs" 10 sh -c '[ -s /run/e2e-slowstop.pid ]'
    first=$(race_pid)
    expect "race: restart of it succeeds" 0 "" systemctl restart e2e-slowstop
    check "race: restart returned after the old process ended" sh -c "! kill -0 '$first' 2>/dev/null"
    expect "race: restart returned with the service active" 0 "active" systemctl is-active e2e-slowstop
    wait_for "race: a new process runs" 10 sh -c "p=\$(cat /run/e2e-slowstop.pid 2>/dev/null); [ -n \"\$p\" ] && [ \"\$p\" != '$first' ] && kill -0 \"\$p\""
    second=$(race_pid)
    expect "race: stop of it succeeds" 0 "" systemctl stop e2e-slowstop
    check "race: stop returned after the process ended" sh -c "! kill -0 '$second' 2>/dev/null"
    expect "race: stop returned with the service inactive" 3 "" systemctl is-active e2e-slowstop

    # A burst of start and stop: every command lands in order, and one process is left.
    for _ in 1 2 3; do
        systemctl start e2e-slowstop >/dev/null 2>&1
        systemctl stop e2e-slowstop >/dev/null 2>&1
    done
    systemctl start e2e-slowstop >/dev/null 2>&1
    expect "race: after a burst of start and stop the service is active" 0 "active" systemctl is-active e2e-slowstop
    sleep 3
    check "race: after a burst one process of the service runs" race_one_left
    expect "race: it is still active a moment later" 0 "active" systemctl is-active e2e-slowstop
    expect "race: the probe service stops" 0 "" systemctl stop e2e-slowstop
    check "race: no process of it is left" race_none_left
}
