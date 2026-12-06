// SPDX-License-Identifier: GPL-3.0-or-later
//! Runtime verbs: start, stop, restart, reload and friends, kill and power (§3.1).
const std = @import("std");
const unit = @import("../unit/root.zig");
const cli = @import("../cli/root.zig");
const backend_pkg = @import("../backend/root.zig");
const Session = @import("session.zig");
const pipeline = @import("pipeline.zig");
const lifecycle = @import("lifecycle.zig");
const units = @import("units.zig");
const timers = @import("timers.zig");
const started = @import("started.zig");

const Name = unit.name.Name;
const Verb = cli.systemctl.Verb;
const Exit = cli.output.Exit;

/// Verbs that leave an excluded unit alone instead of failing.
fn toleratesUnsupported(verb: Verb) bool {
    return switch (verb) {
        .stop, .try_restart, .try_reload_or_restart => true,
        else => false,
    };
}

fn isActive(s: *Session, service: []const u8) bool {
    const st = s.deps.backend.status(s.env(), service) catch return false;
    return st.state == .active or st.state == .activating or st.state == .reloading;
}

fn call(s: *Session, verb: Verb, plan: *const pipeline.Plan, service: []const u8) u8 {
    const b = s.deps.backend;
    const env = s.env();
    const stale = switch (verb) {
        .restart, .try_restart => started.recordedDaemon(s, plan),
        .reload_or_restart, .try_reload_or_restart => if (plan.unit.?.exec_reload.len == 0) started.recordedDaemon(s, plan) else null,
        else => null,
    };
    const result = switch (verb) {
        .start => b.start(env, service),
        .stop => b.stop(env, service),
        .restart, .try_restart => b.restart(env, service),
        .reload => b.reload(env, service),
        .reload_or_restart, .try_reload_or_restart => if (plan.unit.?.exec_reload.len > 0)
            b.reload(env, service)
        else
            b.restart(env, service),
        else => unreachable,
    };
    result catch |e| return s.backendFailed(verb.name(), plan.name.full, e);
    const restarted = switch (verb) {
        .start, .restart, .try_restart => true,
        .reload_or_restart, .try_reload_or_restart => plan.unit.?.exec_reload.len == 0,
        else => false,
    };
    if (restarted) return started.awaitDaemon(s, verb.name(), plan, service, stale);
    return Exit.success;
}

/// Timers are armed and disarmed in the index; `reload` has no meaning for them.
fn timerVerb(s: *Session, verb: Verb, name: Name) !u8 {
    switch (verb) {
        .start => return timers.arm(s, name),
        .stop => return timers.disarm(s, name),
        .restart => {
            _ = try timers.disarm(s, name);
            return timers.arm(s, name);
        },
        .try_restart => return if (timers.activeState(s, name) == .active) timers.arm(s, name) else Exit.success,
        .reload, .reload_or_restart, .try_reload_or_restart => return notApplicable(s, verb, name),
        else => unreachable,
    }
}

fn notApplicable(s: *Session, verb: Verb, name: Name) !u8 {
    try cli.output.writeJobNotApplicable(s.err(), verb.name(), name.full);
    return Exit.failure;
}

fn one(s: *Session, verb: Verb, name: Name) !u8 {
    const plan = try pipeline.prepare(s, name);
    if (plan.outcome == .not_found) {
        try cli.output.writeUnitDoesNotExist(s.err(), verb.name(), name.full);
        return Exit.not_installed;
    }
    if (plan.outcome == .timer) return timerVerb(s, verb, name);
    if (plan.outcome == .unsupported and toleratesUnsupported(verb)) {
        s.ctx.diag.notice("{s}: not translated ({s}), nothing to do", .{ name.full, plan.class.?.reason });
        return Exit.success;
    }
    if (try lifecycle.earlyOutcome(s, verb.name(), &plan)) |code| return code;
    // A native service reloads by its own means; a generated one only through ExecReload=.
    if (verb == .reload and plan.outcome == .generate and plan.unit.?.exec_reload.len == 0) return try notApplicable(s, verb, name);

    const current = (try pipeline.currentService(s, &plan)).?;
    switch (verb) {
        .try_restart, .try_reload_or_restart => if (!isActive(s, current)) return Exit.success,
        else => {},
    }
    if (try pipeline.replacedService(s, &plan)) |old| {
        if (stopsService(verb, &plan)) return replace(s, verb, &plan, old);
    }
    switch (verb) {
        .stop, .reload => return call(s, verb, &plan, current),
        else => {},
    }
    const service = try pipeline.commit(s, &plan, .explicit);
    return call(s, verb, &plan, service);
}

/// True when the verb stops the service of `plan` or starts it again.
fn stopsService(verb: Verb, plan: *const pipeline.Plan) bool {
    return switch (verb) {
        .stop, .restart, .try_restart => true,
        .reload_or_restart, .try_reload_or_restart => plan.unit.?.exec_reload.len == 0,
        else => false,
    };
}

/// `stop` or a restart of a unit whose generated service `old` a native one replaces: `old` stops
/// through its own files, which then make room for the native service, started again unless the
/// verb is `stop`.
fn replace(s: *Session, verb: Verb, plan: *const pipeline.Plan, old: []const u8) !u8 {
    if (isActive(s, old)) {
        s.deps.backend.stop(s.env(), old) catch |e| return s.backendFailed(verb.name(), plan.name.full, e);
    }
    s.replaced_stopped = true;
    const committed = pipeline.commit(s, plan, .explicit);
    s.replaced_stopped = false;
    const service = try committed;
    if (verb == .stop) return Exit.success;
    return call(s, .start, plan, service);
}

pub fn run(s: *Session, verb: Verb) !u8 {
    const names = (try units.parseArgs(s)) orelse return Exit.failure;
    if (names.len == 0) return units.tooFew(s);
    var agg: units.Aggregate = .{};
    for (names) |n| {
        if (s.ctx.offline) {
            s.offlineNotice(verb.name(), n.full);
            continue;
        }
        agg.note(try one(s, verb, n));
    }
    return agg.code;
}

fn killSignal(s: *Session) []const u8 {
    for (s.req.ignored) |o| {
        if (std.mem.eql(u8, o.name, "signal")) return o.value orelse "TERM";
    }
    return "TERM";
}

pub fn kill(s: *Session) !u8 {
    const names = (try units.parseArgs(s)) orelse return Exit.failure;
    if (names.len == 0) return units.tooFew(s);
    var agg: units.Aggregate = .{};
    for (names) |n| {
        if (s.ctx.offline) {
            s.offlineNotice("kill", n.full);
            continue;
        }
        const plan = try pipeline.prepare(s, n);
        if (plan.outcome == .not_found) {
            try cli.output.writeUnitDoesNotExist(s.err(), "kill", n.full);
            agg.note(Exit.not_installed);
        } else if (try lifecycle.earlyOutcome(s, "kill", &plan)) |code| {
            agg.note(code);
        } else if (s.deps.backend.kill(s.env(), (try pipeline.currentService(s, &plan)).?, killSignal(s))) {} else |e| {
            agg.note(s.backendFailed("kill", n.full, e));
        }
    }
    return agg.code;
}

pub fn power(s: *Session, verb: Verb) !u8 {
    if (s.ctx.offline) {
        s.ctx.diag.notice("init is not running, not contacting it: skipping '{s}'", .{verb.name()});
        return Exit.success;
    }
    const action: backend_pkg.interface.Power = switch (verb) {
        .reboot => .reboot,
        .poweroff => .poweroff,
        .halt => .halt,
        else => unreachable,
    };
    s.deps.backend.power(s.env(), action) catch |e| return s.backendFailed(verb.name(), "system", e);
    return Exit.success;
}

const tool_dirs = [_][]const u8{ "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin" };

fn hasTool(s: *Session, tool: []const u8) bool {
    for (tool_dirs) |dir| {
        const path = std.fs.path.join(s.ctx.gpa, &.{ dir, tool }) catch return false;
        const st = s.ctx.fs.stat(path) catch continue;
        if (st.kind == .file) return true;
    }
    return false;
}

/// suspend and hibernate are delegated to `loginctl`.
pub fn sleepVerb(s: *Session, verb: Verb) !u8 {
    if (s.ctx.offline) {
        s.ctx.diag.notice("init is not running, not contacting it: skipping '{s}'", .{verb.name()});
        return Exit.success;
    }
    if (!hasTool(s, "loginctl")) {
        s.ctx.diag.err("loginctl is not installed, cannot {s}", .{verb.name()});
        return Exit.failure;
    }
    const res = s.runner().run(s.ctx.gpa, &.{ "loginctl", verb.name() }, .inherit) catch |e| {
        s.ctx.diag.err("cannot run loginctl: {t}", .{e});
        return Exit.failure;
    };
    return res.code;
}
