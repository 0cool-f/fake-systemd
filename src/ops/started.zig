// SPDX-License-Identifier: GPL-3.0-or-later
//! The end of `start` for a `Type=forking` or `Type=notify` unit that the init runs through the
//! executor: the init reports it started when the executor runs, and `start` of systemd waits
//! for the daemon of `PIDFile=` or for `READY=1`, which the executor records in a state file.
const std = @import("std");
const unit = @import("../unit/root.zig");
const cli = @import("../cli/root.zig");
const backend_pkg = @import("../backend/root.zig");
const executor = @import("../exec/executor.zig");
const timespan = @import("../unit/timespan.zig");
const pipeline = @import("pipeline.zig");
const Session = @import("session.zig");

const Exit = cli.output.Exit;

const poll_ms = 100;
const default_wait_us = 90 * std.time.us_per_s;
/// Name the kernel gives the process of the executor.
const executor_comm = "fake-systemd";

fn waitMs(u: *const unit.model.Unit) u64 {
    const us = u.timeout_start_sec orelse default_wait_us;
    return if (us == timespan.infinity) std.math.maxInt(u64) else @max(us / std.time.us_per_ms, poll_ms);
}

/// What `start` waits for: the executor to record a process other than itself as the daemon, or
/// the main process to have sent `READY=1`.
const Wait = enum {
    daemon,
    ready,

    fn failedBefore(w: Wait) []const u8 {
        return switch (w) {
            .daemon => "it failed before the daemon was recorded",
            .ready => "it failed before it sent READY=1",
        };
    }

    fn timedOut(w: Wait) []const u8 {
        return switch (w) {
            .daemon => "no daemon was recorded within TimeoutStartSec=",
            .ready => "no READY=1 was received within TimeoutStartSec=",
        };
    }
};

fn waitFor(u: *const unit.model.Unit) ?Wait {
    return switch (u.service_type) {
        .forking => if (u.pid_file != null) .daemon else null,
        .notify, .@"notify-reload" => .ready,
        else => null,
    };
}

fn recordPath(s: *Session, u: *const unit.model.Unit, wait: Wait) ![]const u8 {
    return switch (wait) {
        .daemon => executor.execPidPath(s.ctx, u.name.full),
        .ready => executor.execReadyPath(s.ctx, u.name.full),
    };
}

/// True when a line of a file generated for the unit starts the executor for the main process
/// (`--exec <unit>` without `--phase`), which is not the case where the init follows `PIDFile=`
/// itself.
fn runsExecutor(plan: *const pipeline.Plan, u: *const unit.model.Unit) bool {
    const generated = switch (plan.outcome) {
        .generate => |g| g.generated,
        else => return false,
    };
    for (generated.files) |f| {
        var lines = std.mem.splitScalar(u8, f.content, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "--exec") != null and std.mem.find(u8, line, u.name.full) != null and
                std.mem.find(u8, line, "--phase") == null) return true;
        }
    }
    return false;
}

/// Process recorded for the unit of `plan`, taken before a restart. An init that restarts
/// asynchronously keeps it recorded for a while, so it must not count as the new one.
pub fn recordedDaemon(s: *Session, plan: *const pipeline.Plan) ?u32 {
    const u = &(plan.unit orelse return null);
    const record = recordPath(s, u, waitFor(u) orelse return null) catch return null;
    return backend_pkg.guard.recordedPid(s.ctx, record);
}

/// Waits for the executor to have recorded the daemon or the readiness of `service`, for at most
/// `TimeoutStartSec=`, and returns the exit code of the verb. A unit with nothing to wait for,
/// whose init follows the pid file itself, or that is not running is left alone; the recorded
/// process `stale` does not count.
pub fn awaitDaemon(s: *Session, verb: []const u8, plan: *const pipeline.Plan, service: []const u8, stale: ?u32) u8 {
    const u = &(plan.unit orelse return Exit.success);
    const wait = waitFor(u) orelse return Exit.success;
    if (s.ctx.dry_run or !runsExecutor(plan, u)) return Exit.success;
    const record = recordPath(s, u, wait) catch return Exit.success;
    const budget = waitMs(u);
    var waited: u64 = 0;
    while (true) {
        const st = s.deps.backend.status(s.env(), service) catch return Exit.success;
        switch (st.state) {
            .failed => {
                s.ctx.diag.err("Failed to {s} {s}: {s}", .{ verb, u.name.full, wait.failedBefore() });
                return Exit.failure;
            },
            .active, .activating, .reloading => {},
            else => return Exit.success,
        }
        if (backend_pkg.guard.recordedPid(s.ctx, record)) |main| {
            // The executor records itself as the main process until it has read `PIDFile=`.
            const own = wait == .daemon and backend_pkg.guard.hasName(s.ctx, main, executor_comm);
            if (main != stale and !own) return Exit.success;
        }
        if (waited >= budget) {
            s.ctx.diag.err("Failed to {s} {s}: {s}", .{ verb, u.name.full, wait.timedOut() });
            return Exit.failure;
        }
        s.ctx.io.sleep(.fromMilliseconds(poll_ms), .awake) catch return Exit.success;
        waited +|= poll_ms;
    }
}
