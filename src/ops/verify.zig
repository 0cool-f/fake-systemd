// SPDX-License-Identifier: GPL-3.0-or-later
//! `fake-systemd --verify`: for each unit, what the backend makes of it and which directives are
//! left out and why. It translates in memory, as `--dry-run` does, and writes nothing.
const std = @import("std");
const Io = std.Io;
const unit = @import("../unit/root.zig");
const cli = @import("../cli/root.zig");
const model = unit.model;
const pipeline = @import("pipeline.zig");
const native = @import("native.zig");
const units = @import("units.zig");
const Session = @import("session.zig");

const Exit = cli.output.Exit;
const Name = unit.name.Name;

/// Checks the named units, or every service unit when none is named. Exits 1 when a unit cannot
/// be used or has a directive that changes what it does, is invalid or does not parse.
pub fn run(s: *Session) !u8 {
    const names = (try units.parseArgs(s)) orelse return Exit.failure;
    const list = if (s.req.units.len > 0) names else try allServices(s);
    var code: u8 = Exit.success;
    for (list, 0..) |name, i| {
        if (i > 0) try s.out().writeAll("\n");
        if (!try verifyOne(s, name)) code = Exit.failure;
    }
    return code;
}

fn allServices(s: *Session) ![]const Name {
    const gpa = s.ctx.gpa;
    const listed = try unit.resolve.list(gpa, s.ctx.fs.*, s.resolveOptions());
    var out: std.ArrayList(Name) = .empty;
    for (listed) |l| {
        const name = unit.name.parse(gpa, l.name) catch continue;
        if (name.kind == .service and !name.isTemplate()) try out.append(gpa, name);
    }
    return out.items;
}

/// Writes the report of one unit; false when it has a problem.
fn verifyOne(s: *Session, name: Name) !bool {
    const w = s.out();
    const plan = try pipeline.prepare(s, name);
    if (plan.fragmentPath()) |path| try w.print("{s} ({s})\n", .{ name.full, path }) else try w.print("{s}\n", .{name.full});
    var ok = try writeOutcome(s, w, plan);
    if (plan.parked) |p| try writeParked(w, p);
    if (plan.namesake) |n| try w.print("  the native service {s} runs {s}, a program with the name of {s}; map the unit with [Aliases] if it is the same program\n", .{ n.service.name, n.service.exec, n.unit_exec });
    const u = plan.unit orelse return ok;
    for (u.issues) |issue| {
        try writeIssue(w, u, issue);
        if (isProblem(issue.kind)) ok = false;
    }
    if (plan.outcome == .generate) {
        const closure = try pipeline.collectClosure(s, &plan);
        for (closure.dropped) |d| {
            if (std.mem.eql(u8, d.owner, name.full)) try w.print("  dependency {s} left out: {s}\n", .{ d.dep, d.reason });
        }
    }
    return ok;
}

fn writeOutcome(s: *Session, w: *Io.Writer, plan: pipeline.Plan) !bool {
    switch (plan.outcome) {
        .not_found => try w.writeAll("  not found\n"),
        .masked => try w.writeAll("  masked: not translated\n"),
        .unsupported => try w.print("  not translated: {s}\n", .{if (plan.class) |c| c.reason else "excluded"}),
        .template => try w.writeAll("  not translated: template unit without DefaultInstance=\n"),
        .timer => try w.writeAll("  handled by the timer runner, not translated\n"),
        .no_backend => try w.print("  not translated: the {s} backend cannot translate units\n", .{s.deps.backend.name()}),
        .native => |n| if (native.aliased(s.ctx.config, &.{n}, plan.unit.?) != null)
            try w.print("  uses the native service {s} of {s}, as [Aliases] maps it\n", .{ n.name, s.deps.backend.name() })
        else
            try w.print("  uses the native service {s} of {s}, which runs the same program\n", .{ n.name, s.deps.backend.name() }),
        .conflict => |n| try w.print("  conflict: the native service {s} runs another program; map the unit with [Aliases]\n", .{n.name}),
        .generate => |g| {
            try w.print("  translated to the {s} service {s}\n", .{ s.deps.backend.name(), g.generated.service_name });
            for (g.generated.files) |f| try w.print("  file {s}\n", .{f.path});
            if (runsExecutor(g.generated.files, plan.name.full)) try w.writeAll("  the commands run through the executor (fake-systemd --exec)\n");
            for (g.generated.notes) |note| try w.print("  note: {s}\n", .{note});
        },
    }
    return switch (plan.outcome) {
        .not_found, .conflict => false,
        else => true,
    };
}

fn writeParked(w: *Io.Writer, p: pipeline.Parked) !void {
    const blocked = p.blocked orelse
        return w.print("  the package copy {s} takes the place of the generated {s}\n", .{ p.copy, p.target });
    const why = switch (blocked) {
        .modified => "the generated file was edited",
        .several => "there is more than one copy",
        .unconfigured => "dpkg has not configured the package",
        .other_program => "it does not run the ExecStart= program",
    };
    try w.print("  the package copy {s} stays next to the generated {s}: {s}\n", .{ p.copy, p.target, why });
}

fn runsExecutor(files: anytype, name: []const u8) bool {
    for (files) |f| {
        var lines = std.mem.splitScalar(u8, f.content, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "--exec") != null and std.mem.find(u8, line, name) != null) return true;
        }
    }
    return false;
}

fn isProblem(kind: model.IssueKind) bool {
    return switch (kind) {
        .behavior_key, .invalid_value, .invalid_specifier, .syntax => true,
        else => false,
    };
}

fn issueText(kind: model.IssueKind) []const u8 {
    return switch (kind) {
        .unknown_key => "unknown directive, ignored",
        .unknown_section => "unknown section, ignored",
        .ignored_key => "not translated; it does not change what the service runs",
        .sandbox_key => "sandboxing, ignored",
        .resource_key => "resource control, ignored",
        .behavior_key => "not supported, and it changes what the service does",
        .invalid_value => "invalid value, directive ignored",
        .invalid_specifier => "specifier cannot be resolved, directive ignored",
        .syntax => "syntax error, line ignored",
    };
}

fn writeIssue(w: *Io.Writer, u: model.Unit, issue: model.Issue) !void {
    const path = if (issue.file < u.files.len) u.files[issue.file].path else u.name.full;
    try w.print("  {s}:{d}: ", .{ path, issue.line });
    if (issue.kind == .unknown_section) {
        try w.print("[{s}] ", .{issue.section});
    } else if (issue.key.len > 0) {
        try w.print("{s}= ", .{issue.key});
    }
    try w.writeAll(issueText(issue.kind));
    if (issue.detail.len > 0) try w.print(": {s}", .{issue.detail});
    try w.writeAll("\n");
}
