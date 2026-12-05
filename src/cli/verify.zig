// SPDX-License-Identifier: GPL-3.0-or-later
//! Command line of `fake-systemd --verify`, given as a systemctl request for the shared session.
const std = @import("std");
const Allocator = std.mem.Allocator;
const systemctl = @import("systemctl.zig");

pub const usage =
    \\usage: fake-systemd --verify [--user|--system] [--root DIR] [-q] [UNIT...]
    \\  Shows, for each unit (every service unit when none is named), what the backend makes of
    \\  it and which directives are left out and why. Nothing is written.
    \\
;

pub const Parsed = union(enum) {
    ok: systemctl.Request,
    help,
    err: []const u8,
};

pub fn isVerifyCommand(args: []const []const u8) bool {
    return args.len > 0 and std.mem.eql(u8, args[0], "--verify");
}

/// Parses the arguments after the program name, `--verify` first.
pub fn parse(gpa: Allocator, args: []const []const u8) Allocator.Error!Parsed {
    var req: systemctl.Request = .{};
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--user")) {
            req.options.scope = .user;
        } else if (std.mem.eql(u8, a, "--system")) {
            req.options.scope = .system;
        } else if (std.mem.eql(u8, a, "-q") or std.mem.eql(u8, a, "--quiet")) {
            req.options.quiet = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return .help;
        } else if (std.mem.eql(u8, a, "--root")) {
            i += 1;
            if (i >= args.len) return .{ .err = "--root needs a directory" };
            req.options.root = args[i];
        } else if (std.mem.startsWith(u8, a, "--root=")) {
            req.options.root = a["--root=".len..];
        } else if (std.mem.eql(u8, a, "--")) {
            try names.appendSlice(gpa, args[i + 1 ..]);
            break;
        } else if (a.len > 1 and a[0] == '-') {
            return .{ .err = "unknown option" };
        } else {
            try names.append(gpa, a);
        }
    }
    req.units = names.items;
    return .{ .ok = req };
}

const testing = std.testing;

test "options and units" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(isVerifyCommand(&.{"--verify"}));
    try testing.expect(!isVerifyCommand(&.{"--exec"}));
    const r = (try parse(a, &.{ "--verify", "--user", "--root=/mnt", "foo", "--", "-bar" })).ok;
    try testing.expectEqual(@import("../core/types.zig").Scope.user, r.options.scope);
    try testing.expectEqualStrings("/mnt", r.options.root.?);
    try testing.expectEqual(@as(usize, 2), r.units.len);
    try testing.expectEqualStrings("-bar", r.units[1]);
    try testing.expect((try parse(a, &.{ "--verify", "--root" })) == .err);
    try testing.expect((try parse(a, &.{ "--verify", "-x" })) == .err);
    try testing.expect((try parse(a, &.{ "--verify", "-h" })) == .help);
}
