// SPDX-License-Identifier: GPL-3.0-or-later
//! The notification socket of a `Type=notify` service: a datagram socket below the runtime
//! state of the executor, passed to the service as `$NOTIFY_SOCKET`. Only `READY=1` is read;
//! every sender is accepted, as `NotifyAccess=` is not supported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const core = @import("../core/root.zig");
const dirs = @import("dirs.zig");
const fdtree = @import("fdtree.zig");

/// Mode of the directory that holds the sockets; root owns it.
const dir_mode = 0o755;
/// Size of `sun_path`, terminating NUL included.
const max_path = @typeInfo(@FieldType(linux.sockaddr.un, "path")).array.len;
/// Largest datagram read; longer ones are truncated, as systemd reads at most this much.
const max_message = 4096;

pub const Socket = struct {
    fd: i32,
    /// Real path of the socket, also the value of `$NOTIFY_SOCKET`.
    path: [:0]const u8,

    /// Closes the socket and removes its file.
    pub fn close(s: Socket) void {
        _ = linux.close(s.fd);
        _ = linux.unlink(s.path.ptr);
    }

    /// Reads every pending datagram and returns true when one of them holds `READY=1`.
    pub fn receivedReady(s: Socket) bool {
        var ready = false;
        var buf: [max_message]u8 = undefined;
        while (true) {
            const rc = linux.recvfrom(s.fd, &buf, buf.len, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => ready = ready or reportsReady(buf[0..rc]),
                .INTR => {},
                else => return ready,
            }
        }
    }
};

/// True when a line of the notification message is `READY=1`.
pub fn reportsReady(message: []const u8) bool {
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, "READY=1")) return true;
    return false;
}

/// Binds the socket `<state_dir>/notify/<name>`, writable only by `owner_uid` and root, replacing
/// a stale one. `state_dir` is a path inside the root of the context.
pub fn open(ctx: *core.Context, state_dir: []const u8, name: []const u8, owner_uid: u32) !Socket {
    const dir = try std.fs.path.join(ctx.gpa, &.{ state_dir, "notify" });
    try dirs.ensureRootDir(ctx, dir, dir_mode);
    const real_dir = try hostPath(ctx, dir);
    const path = try std.fmt.allocPrintSentinel(ctx.gpa, "{s}/{s}", .{ real_dir, name }, 0);
    if (path.len >= max_path) return error.PathTooLong;

    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Socket;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    _ = linux.unlink(path.ptr);
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.Bind;
    errdefer _ = linux.unlink(path.ptr);
    if (linux.geteuid() == 0 and owner_uid != 0) {
        if (linux.errno(linux.chown(path.ptr, owner_uid, 0)) != .SUCCESS) return error.Bind;
    }
    if (linux.errno(linux.chmod(path.ptr, 0o600)) != .SUCCESS) return error.Bind;
    return .{ .fd = fd, .path = path };
}

/// Path on the host of the directory `abs` inside the root of the context, which the service
/// sees as it is not confined to that root.
fn hostPath(ctx: *core.Context, abs: []const u8) ![]const u8 {
    const real = try ctx.fs.realpath(ctx.gpa, abs);
    const fd = try fdtree.openResolved(ctx.fs.root.handle, real);
    defer fdtree.close(fd);
    var link_buf: [32]u8 = undefined;
    const link = try std.fmt.bufPrintSentinel(&link_buf, "/proc/self/fd/{d}", .{fd}, 0);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const rc = linux.readlink(link.ptr, &buf, buf.len);
    if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
    return ctx.gpa.dupe(u8, buf[0..rc]);
}

const testing = std.testing;

test "READY=1 is found on any line and nowhere else" {
    try testing.expect(reportsReady("READY=1"));
    try testing.expect(reportsReady("STATUS=starting\nREADY=1\n"));
    try testing.expect(reportsReady("MAINPID=42\nREADY=1"));
    try testing.expect(!reportsReady("READY=0"));
    try testing.expect(!reportsReady("STATUS=READY=1"));
    try testing.expect(!reportsReady(" READY=1"));
    try testing.expect(!reportsReady(""));
}

fn send(path: [:0]const u8, message: []const u8) !void {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const sent = linux.sendto(fd, message.ptr, message.len, 0, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(sent));
}

test "the socket below the root receives READY=1 and goes when closed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var fs: core.Fs = .initDir(testing.io, tmp.dir);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var diag: core.Diag = .init(&err.writer, .notice);
    var ctx = try core.Context.init(arena.allocator(), testing.io, &fs, &diag, &env, .system, 0);

    const s = open(&ctx, "/run/fake-systemd", "42", 0) catch |e| switch (e) {
        error.PathTooLong => return error.SkipZigTest,
        else => return e,
    };
    try testing.expect(std.mem.endsWith(u8, s.path, "/run/fake-systemd/notify/42"));
    try testing.expectEqual(@as(u16, 0o600), (try fs.stat("/run/fake-systemd/notify/42")).mode & 0o777);
    try send(s.path, "STATUS=starting");
    try testing.expect(!s.receivedReady());
    try send(s.path, "STATUS=up\nREADY=1\n");
    try testing.expect(s.receivedReady());
    s.close();
    try testing.expect(!fs.exists("/run/fake-systemd/notify/42"));
}
