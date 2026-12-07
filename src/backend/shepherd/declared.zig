// SPDX-License-Identifier: GPL-3.0-or-later
//! Services that the running Shepherd knows without a file fake-systemd can read, as on Guix System,
//! whose services are compiled from the operating-system declaration. `herd eval root` returns one
//! line per service: its provided names, then the words of its command while a process runs it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Fs = @import("../../core/Fs.zig");
const interface = @import("../interface.zig");
const exec_norm = @import("../exec_norm.zig");
const native = @import("native.zig");

/// Read-only expression evaluated by Shepherd; each line is the names separated by spaces, then
/// a tab before each word of the command.
pub const expression =
    \\(with-output-to-string (lambda () (for-each-service (lambda (s)
    \\  (let ((v (service-running-value s)))
    \\    (display (string-join (map symbol->string (service-provision s)) " "))
    \\    (when (process? v) (for-each (lambda (w) (display "\t") (display w)) (process-command v)))
    \\    (newline))))))
;

/// Native services in the output of `herd eval root expression`, one per provided name; the
/// command of a service that no process runs is empty. `path` is recorded as their path, and
/// names in `skip` are left out.
pub fn parse(gpa: Allocator, fs: Fs, stdout: []const u8, path: []const u8, skip: []const []const u8) ![]const interface.NativeService {
    // herd first echoes the expression, abbreviated, on a line of its own.
    const result = if (std.mem.startsWith(u8, stdout, "Evaluating ")) stdout[(std.mem.findScalar(u8, stdout, '\n') orelse return &.{}) + 1 ..] else stdout;
    var pos = std.mem.findScalar(u8, result, '"') orelse return &.{};
    const text = (try native.readString(gpa, result, &pos)) orelse return &.{};
    var out: std.ArrayList(interface.NativeService) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const names = fields.first();
        var words: std.ArrayList([]const u8) = .empty;
        while (fields.next()) |w| try words.append(gpa, w);
        const exec = if (words.items.len == 0) "" else (try exec_norm.normalizedExecutable(fs, gpa, words.items)) orelse "";
        var it = std.mem.tokenizeScalar(u8, names, ' ');
        while (it.next()) |name| {
            if (skipped(skip, name)) continue;
            try out.append(gpa, .{ .name = name, .path = path, .exec = exec });
        }
    }
    return out.items;
}

fn skipped(skip: []const []const u8, name: []const u8) bool {
    for (skip) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

const testing = std.testing;

test "every provided name of a declared service is a native service with the command of its process" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const fs: Fs = .initDir(testing.io, tmp.dir);
    const stdout =
        "Evaluating user expression (with-output-to-string (lambda () (# (# # \xe2\x80\xa6)))).\n" ++
        "\"ntpd\\t/gnu/store/x-ntp/bin/ntpd\\t-n\\t-c\\t/gnu/store/y-ntpd.conf\\n" ++
        "system-log syslogd\\n" ++
        "mine\\t/usr/bin/fake-systemd\\t--exec\\tmine.service\\n\"\n";
    const got = try parse(arena.allocator(), fs, stdout, "/run/current-system", &.{"mine"});
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqualStrings("ntpd", got[0].name);
    try testing.expectEqualStrings("/gnu/store/x-ntp/bin/ntpd", got[0].exec);
    try testing.expectEqualStrings("/run/current-system", got[0].path);
    try testing.expectEqualStrings("system-log", got[1].name);
    try testing.expectEqualStrings("syslogd", got[2].name);
    try testing.expectEqualStrings("", got[2].exec);
    try testing.expectEqual(@as(usize, 0), (try parse(arena.allocator(), fs, "herd: error: no\n", "/r", &.{})).len);
}
