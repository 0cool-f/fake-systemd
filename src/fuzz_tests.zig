// SPDX-License-Identifier: GPL-3.0-or-later
//! Fuzz tests of the parsers that read files fake-systemd does not write itself, or that a user can
//! edit. `zig build test` runs each on its corpus; `zig build test --fuzz=<limit>` mutates the input.
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const Smith = testing.Smith;

const ini = @import("unit/ini.zig");
const model = @import("unit/model.zig");
const name_mod = @import("unit/name.zig");
const specifier = @import("unit/specifier.zig");
const execline = @import("unit/execline.zig");
const timespan = @import("unit/timespan.zig");
const calendar = @import("timers/calendar.zig");
const tz = @import("exec/tz.zig");
const envfile = @import("exec/envfile.zig");
const Index = @import("index/Index.zig");
const marker = @import("index/marker.zig");
const block = @import("core/block.zig");
const Diag = @import("core/Diag.zig");

const max_input = 4096;

/// The corpus as `Smith.slice` reads it: each input is its length, a little-endian u32, then its bytes.
fn encoded(comptime raw: []const []const u8) [raw.len][]const u8 {
    var out: [raw.len][]const u8 = undefined;
    for (raw, &out) |r, *o| o.* = &std.mem.toBytes(std.mem.nativeToLittle(u32, r.len)) ++ r;
    return out;
}

/// Runs `check` on the bytes the smith provides, with an arena that the test allocator watches.
fn bytesTest(comptime check: fn (std.mem.Allocator, []const u8) anyerror!void, comptime corpus: []const []const u8) !void {
    const seeds = comptime encoded(corpus);
    const Context = struct {
        fn testOne(_: @This(), smith: *Smith) anyerror!void {
            var buf: [max_input]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            try check(arena.allocator(), input);
        }
    };
    return testing.fuzz(Context{}, Context.testOne, .{ .corpus = &seeds });
}

fn quietDiag(buf: []u8, w: *Io.Writer) Diag {
    w.* = .fixed(buf);
    return .init(w, .@"error");
}

fn checkUnit(a: std.mem.Allocator, input: []const u8) !void {
    var doc: ini.Document = .empty;
    try ini.parse(a, &doc, input, 0);
    var env = specifier.Env.system(.{ .name = "root", .uid = 0, .group = "root", .gid = 0, .home = "/root" });
    env.hostname = "host";
    _ = try model.fromDocument(a, try name_mod.parse(a, "fuzz.service"), &.{}, doc, .{ .env = env });
}

test "fuzz: unit files" {
    try bytesTest(checkUnit, &.{
        "[Unit]\nDescription=x\n[Service]\nExecStart=/bin/true a\\\n b\nUser=%i\n[Install]\nWantedBy=multi-user.target\n",
        "[Service]\nType=forking\nPIDFile=/run/x.pid\nEnvironment=\"A=1 2\" B=%h\nExecStartPre=-+/bin/sh -c 'echo $$A'\n",
        "[Timer]\nOnCalendar=Mon..Fri 09:00\nRandomizedDelaySec=5min\n",
    });
}

/// A calendar expression that parses has a normalized form that parses to the same normalized form.
fn checkCalendar(a: std.mem.Allocator, input: []const u8) !void {
    const spec = calendar.parse(a, input) catch return;
    var first: Io.Writer.Allocating = .init(a);
    try calendar.normalized(spec, &first.writer);
    const again = try calendar.parse(a, first.written());
    var second: Io.Writer.Allocating = .init(a);
    try calendar.normalized(again, &second.writer);
    try testing.expectEqualStrings(first.written(), second.written());
    _ = calendar.next(spec, &tz.Tz.utc, 1_700_000_000_000_000);
}

test "fuzz: calendar expressions" {
    try bytesTest(checkCalendar, &.{ "daily", "Mon..Fri *-*-* 09:00:00", "*-02-~1 12:00", "2026-*-1/3 0/5:30:10.5 Europe/Rome", "@1700000000", "quarterly" });
}

fn checkTz(a: std.mem.Allocator, input: []const u8) !void {
    _ = tz.Tz.parse(a, input) catch {};
    _ = tz.parsePosix(input) catch {};
}

test "fuzz: TZif files and POSIX TZ strings" {
    try bytesTest(checkTz, &.{
        "CET-1CEST,M3.5.0,M10.5.0/3",
        "<+0330>-3:30",
        "TZif2\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
    });
}

fn checkEnvfile(a: std.mem.Allocator, input: []const u8) !void {
    _ = envfile.parse(a, input) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {},
    };
}

test "fuzz: environment files" {
    try bytesTest(checkEnvfile, &.{ "A=1\nexport B='x y'\nC=\"a\\\"b\" # c\nD=multi\\\nline\n", "#x\n;y\nE = spaced \n" });
}

/// An index that parses renders to text that parses and renders to the same text.
fn checkIndex(a: std.mem.Allocator, input: []const u8) !void {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = undefined;
    var diag = quietDiag(&buf, &w);
    const loaded = Index.parse(a, &diag, input, "dinit", 1) catch return;
    var first: Io.Writer.Allocating = .init(a);
    try loaded.index.render(&first.writer);
    const again = try Index.parse(a, &diag, first.written(), "dinit", 1);
    var second: Io.Writer.Allocating = .init(a);
    try again.index.render(&second.writer);
    try testing.expectEqualStrings(first.written(), second.written());
}

test "fuzz: index files" {
    try bytesTest(checkIndex, &.{
        "# fake-systemd index v4 backend=dinit generator=1 config=xxh3:0123456789abcdef\n" ++
            "unit\tb.service\tsystem\tvendor\tmanaged\txxh3:0123456789abcdef\txxh3:0123456789abcdef\t\t\tdependency\tc.service,d\t0.1.0\n" ++
            "native\tfoo\t/etc/init.d/foo\txxh3:0a5169803fb7ec84\txxh3:9be0cd5c199c2de8\t\n",
        "garbage\n\tline\n",
    });
}

/// A block written into any content that has no malformed markers is found again there.
fn checkBlock(a: std.mem.Allocator, input: []const u8) !void {
    const begin = "# BEGIN fake-systemd";
    const end = "# END fake-systemd";
    const text = begin ++ "\njob\n" ++ end ++ "\n";
    var fault: block.Fault = undefined;
    const out = block.replace(a, input, begin, end, text, &fault) catch |e| switch (e) {
        error.MalformedBlock => return,
        else => return e,
    };
    const found = (try block.find(out, begin, end, &fault)) orelse return error.TestBlockLost;
    try testing.expect(std.mem.find(u8, out[found.start..found.end], "\njob\n") != null);
    const removed = try block.replace(a, out, begin, end, null, &fault);
    try testing.expect((try block.find(removed, begin, end, &fault)) == null);
    _ = marker.parse(input);
}

test "fuzz: managed blocks and markers" {
    try bytesTest(checkBlock, &.{
        "* * * * * mine\n# BEGIN fake-systemd\nold\n# END fake-systemd\ntail",
        "# Generated automatically by fake-systemd\n# Unit: a.service\n# Body-Hash: xxh3:0\nbody\n",
        "no newline at the end",
    });
}

fn checkCommands(a: std.mem.Allocator, input: []const u8) !void {
    _ = execline.parseAll(a, input) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {},
    };
    _ = timespan.parse(input) catch {};
}

test "fuzz: command lines and time spans" {
    try bytesTest(checkCommands, &.{ "-@/bin/sh sh -c 'echo \"$${A}\" \\; ok'", "/bin/a ; /bin/b", "1h 30min", "5us", "infinity" });
}
