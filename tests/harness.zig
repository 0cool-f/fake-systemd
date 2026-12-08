// SPDX-License-Identifier: GPL-3.0-or-later
//! Test harness: a tmp root, the fake backend and a recording runner behind the real `ops` entry point.
const std = @import("std");
const Io = std.Io;
const fs_sys = @import("fake_systemd");

pub const core = fs_sys.core;
pub const ops = fs_sys.ops;
pub const backend = fs_sys.backend;
pub const index = fs_sys.index;
pub const detect = fs_sys.detect;
pub const unit = fs_sys.unit;
pub const cli = fs_sys.cli;

const testing = std.testing;

pub const Harness = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    fs: core.Fs,
    environ: std.process.Environ.Map,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,
    diag: core.Diag,
    ctx: core.Context,
    fake: backend.Fake,
    rec: backend.runner.Recording,
    backend_override: ?backend.Backend = null,
    runner_override: ?backend.Runner = null,
    detected: []const u8 = "fake",

    pub fn init(h: *Harness) !void {
        h.arena = .init(testing.allocator);
        const alloc = h.arena.allocator();
        h.tmp = testing.tmpDir(.{ .iterate = true });
        h.fs = .initDir(testing.io, h.tmp.dir);
        h.environ = .init(alloc);
        try h.environ.put("HOME", "/root");
        h.out = .init(alloc);
        h.err = .init(alloc);
        h.diag = .init(&h.err.writer, .notice);
        h.ctx = try .init(alloc, testing.io, &h.fs, &h.diag, &h.environ, .system, 0);
        h.fake = .init(alloc);
        h.rec = .{ .gpa = alloc };
        h.backend_override = null;
        h.runner_override = null;
        h.detected = "fake";
    }

    pub fn deinit(h: *Harness) void {
        h.tmp.cleanup();
        h.arena.deinit();
    }

    pub fn a(h: *Harness) std.mem.Allocator {
        return h.arena.allocator();
    }

    pub fn write(h: *Harness, path: []const u8, content: []const u8, mode: u16) !void {
        try h.fs.makePath(std.fs.path.dirname(path).?);
        try h.fs.writeFileAtomic(path, content, mode);
    }

    pub fn read(h: *Harness, path: []const u8) ![]u8 {
        return h.fs.readFileAlloc(h.a(), path, 1 << 20);
    }

    pub fn exists(h: *Harness, path: []const u8) bool {
        return h.fs.exists(path);
    }

    /// Writes a service unit and its executable.
    pub fn addUnit(h: *Harness, dir: []const u8, name: []const u8, exec: []const u8, install: ?[]const u8) !void {
        const path = try std.fmt.allocPrint(h.a(), "{s}/{s}", .{ dir, name });
        const text = try std.fmt.allocPrint(
            h.a(),
            "[Unit]\nDescription=Unit {s}\n\n[Service]\nExecStart={s} --run\n{s}",
            .{ name, exec, if (install) |i| try std.fmt.allocPrint(h.a(), "\n[Install]\n{s}\n", .{i}) else "" },
        );
        try h.write(path, text, 0o644);
        if (!h.exists(exec)) try h.write(exec, "#!/bin/sh\n", 0o755);
    }

    /// Writes a native service file that runs `exec`.
    pub fn addNative(h: *Harness, name: []const u8, exec: []const u8) !void {
        const path = try std.fmt.allocPrint(h.a(), "/etc/fake-native/{s}", .{name});
        try h.write(path, try std.fmt.allocPrint(h.a(), "exec = {s}\n", .{exec}), 0o644);
    }

    /// Gives the unit at `path` an `ExecReload=`, which a generated service needs for `reload`.
    pub fn addReload(h: *Harness, path: []const u8) !void {
        const text = try h.read(path);
        const at = (std.mem.find(u8, text, "[Service]\n") orelse return error.NoServiceSection) + "[Service]\n".len;
        try h.write(path, try std.mem.concat(h.a(), u8, &.{ text[0..at], "ExecReload=/bin/kill -HUP $MAINPID\n", text[at..] }), 0o644);
    }

    pub fn addFoo(h: *Harness) !void {
        try h.addUnit("/usr/lib/systemd/system", "foo.service", "/usr/bin/foo", "WantedBy=multi-user.target");
    }

    pub fn deps(h: *Harness) ops.Deps {
        return .{
            .backend = h.backend_override orelse h.fake.backend(),
            .runner = h.runner_override orelse h.rec.runner(),
            .out = &h.out.writer,
            .err = &h.err.writer,
            .detected = h.detected,
        };
    }

    /// Runs `systemctl` with `args`; output buffers are cleared first.
    pub fn run(h: *Harness, args: []const []const u8) u8 {
        h.out.clearRetainingCapacity();
        h.err.clearRetainingCapacity();
        h.diag.threshold = .notice;
        return ops.systemctlArgs(&h.ctx, h.deps(), args);
    }

    /// Runs `args` and fails with the diagnostics when the exit code is not `want`.
    pub fn expectRun(h: *Harness, want: u8, args: []const []const u8) !void {
        const got = h.run(args);
        if (got != want) {
            std.debug.print("exit {d}, wanted {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ got, want, h.stdout(), h.stderr() });
            return error.TestUnexpectedExitCode;
        }
    }

    pub fn stdout(h: *Harness) []const u8 {
        return h.out.written();
    }

    pub fn stderr(h: *Harness) []const u8 {
        return h.err.written();
    }

    /// Complete content of the tree, for byte-identical comparisons.
    pub fn snapshot(h: *Harness) ![]const u8 {
        var buf: Io.Writer.Allocating = .init(h.a());
        try h.walk(&buf.writer, "/");
        return buf.written();
    }

    fn walk(h: *Harness, w: *Io.Writer, dir: []const u8) !void {
        const entries = try h.fs.iterateDir(h.a(), dir);
        for (entries) |e| {
            const path = try std.fs.path.join(h.a(), &.{ dir, e.name });
            switch (e.kind) {
                .directory => {
                    try w.print("d {s}\n", .{path});
                    try h.walk(w, path);
                },
                .sym_link => {
                    var link: [std.fs.max_path_bytes]u8 = undefined;
                    try w.print("l {s} -> {s}\n", .{ path, try h.fs.readLink(path, &link) });
                },
                else => try w.print("f {s}\n{s}\n", .{ path, try h.read(path) }),
            }
        }
    }

    pub fn indexText(h: *Harness) ![]u8 {
        return h.read("/var/lib/fake-systemd/fake/index");
    }
};

/// Generator of the current version for `backend_and_number` (such as `runit/3`), as generated files carry it.
pub fn generator(comptime backend_and_number: []const u8) []const u8 {
    return "fake-systemd " ++ backend.interface.version ++ " " ++ backend_and_number;
}

/// Golden files hold this in place of the version, so a version bump leaves them unchanged.
pub const golden_version = "VERSION";

/// Compares `actual`, with its version replaced by `golden_version`, with the golden file at `path`,
/// or rewrites that file when `FAKE_SYSTEMD_UPDATE_GOLDEN` is set.
pub fn expectGolden(a: std.mem.Allocator, path: []const u8, expected: []const u8, actual: []const u8) !void {
    const text = try std.mem.replaceOwned(u8, a, actual, "fake-systemd " ++ backend.interface.version ++ " ", "fake-systemd " ++ golden_version ++ " ");
    const env = try testing.environ.createMap(a);
    if (env.get("FAKE_SYSTEMD_UPDATE_GOLDEN") != null) return Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = text });
    testing.expectEqualStrings(expected, text) catch |err| {
        std.debug.print("golden mismatch for {s}\n", .{path});
        return err;
    };
}

pub fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

pub fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (!contains(haystack, needle)) {
        std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

pub fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    if (contains(haystack, needle)) {
        std.debug.print("expected NOT to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedContains;
    }
}

/// A unit whose literal settings hold a line break is refused by the backend of `h`, with the
/// reason, and nothing it controls reaches a generated file.
pub fn expectControlRefused(t: *Harness) !void {
    inline for ([_][]const u8{ "SupplementaryGroups=\"audio\\nINJECT\"", "SuccessExitStatus=\"1\\nINJECT\"" }) |setting| {
        const text = "[Unit]\nDescription=x\n[Service]\nExecStart=/usr/bin/foo --run\n" ++ setting ++ "\n[Install]\nWantedBy=multi-user.target\n";
        try t.write("/usr/lib/systemd/system/foo.service", text, 0o644);
        try testing.expect(t.run(&.{ "enable", "foo" }) != 0);
        try expectContains(t.stderr(), "holds a line break or NUL");
        try expectNotContains(try t.snapshot(), "\nINJECT");
    }
}
