// SPDX-License-Identifier: GPL-3.0-or-later
//! Copies of a file that a package manager installs next to a file it does not overwrite (§9):
//! pacman `.pacnew`, xbps `.new-<version>_<revision>`, apk `.apk-new`, dpkg `.dpkg-dist` and
//! `.dpkg-new`, portage `._cfgNNNN_<name>`. A pattern counts only when its manager is installed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Fs = @import("../core/Fs.zig");

pub const Manager = enum {
    pacman,
    xbps,
    apk,
    dpkg,
    portage,

    /// Database paths, any of which shows the manager is in use on the root.
    fn databases(m: Manager) []const []const u8 {
        return switch (m) {
            .pacman => &.{"/var/lib/pacman/local"},
            .xbps => &.{"/var/db/xbps"},
            .apk => &.{ "/lib/apk/db/installed", "/usr/lib/apk/db/installed" },
            .dpkg => &.{"/var/lib/dpkg/status"},
            .portage => &.{"/var/db/pkg"},
        };
    }

    /// How the user merges a parked copy with the distribution's tools.
    pub fn mergeHint(m: Manager) []const u8 {
        return switch (m) {
            .pacman => "merge it with pacdiff",
            .xbps => "merge it by hand",
            .apk => "merge it with update-conf",
            .dpkg => "merge it by hand",
            .portage => "merge it with etc-update or dispatch-conf",
        };
    }
};

pub const Managers = std.EnumSet(Manager);

/// Package managers whose database exists on the root of `fs`.
pub fn detect(fs: Fs) Managers {
    var set: Managers = .empty;
    for (std.enums.values(Manager)) |m| {
        for (m.databases()) |db| if (fs.exists(db)) set.insert(m);
    }
    return set;
}

pub const Copy = struct {
    path: []const u8,
    manager: Manager,
    /// dpkg stopped before configuring the package (`.dpkg-new`); the copy is not final.
    unconfigured: bool = false,
};

const Suffix = struct { manager: Manager, suffix: []const u8, unconfigured: bool = false };

const fixed_suffixes = [_]Suffix{
    .{ .manager = .pacman, .suffix = ".pacnew" },
    .{ .manager = .apk, .suffix = ".apk-new" },
    .{ .manager = .dpkg, .suffix = ".dpkg-dist" },
    .{ .manager = .dpkg, .suffix = ".dpkg-new", .unconfigured = true },
};

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// True when `entry` is `<base>.new-<version>_<revision>` with a version that starts with a digit.
fn isXbpsCopy(base: []const u8, entry: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, entry, base) orelse return false;
    const version = std.mem.cutPrefix(u8, rest, ".new-") orelse return false;
    if (version.len == 0 or !std.ascii.isDigit(version[0])) return false;
    const underscore = std.mem.findScalarLast(u8, version, '_') orelse return false;
    return allDigits(version[underscore + 1 ..]);
}

/// True when `entry` is `._cfg<4 digits>_<base>`.
fn isPortageCopy(base: []const u8, entry: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, entry, "._cfg") orelse return false;
    return rest.len == 5 + base.len and allDigits(rest[0..4]) and rest[4] == '_' and std.mem.eql(u8, rest[5..], base);
}

fn isRegularFile(fs: Fs, path: []const u8) bool {
    const st = fs.lstat(path) catch return false;
    return st.kind == .file;
}

/// Parked copies of the file at `path` for the managers in `managers`, as regular files.
pub fn find(gpa: Allocator, fs: Fs, managers: Managers, path: []const u8) ![]const Copy {
    var out: std.ArrayList(Copy) = .empty;
    if (managers.count() == 0) return out.items;
    for (fixed_suffixes) |s| {
        if (!managers.contains(s.manager)) continue;
        const candidate = try std.mem.concat(gpa, u8, &.{ path, s.suffix });
        if (isRegularFile(fs, candidate)) try out.append(gpa, .{ .path = candidate, .manager = s.manager, .unconfigured = s.unconfigured });
    }
    if (managers.contains(.xbps) or managers.contains(.portage)) {
        const dir = std.fs.path.dirname(path) orelse "/";
        const base = std.fs.path.basename(path);
        const listing = fs.iterateDir(gpa, dir) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => return out.items,
            else => return e,
        };
        for (listing) |entry| {
            const manager: Manager = if (managers.contains(.xbps) and isXbpsCopy(base, entry.name))
                .xbps
            else if (managers.contains(.portage) and isPortageCopy(base, entry.name))
                .portage
            else
                continue;
            const candidate = try std.fs.path.join(gpa, &.{ dir, entry.name });
            if (isRegularFile(fs, candidate)) try out.append(gpa, .{ .path = candidate, .manager = manager });
        }
    }
    return out.items;
}

const leftover_suffixes = [_][]const u8{
    ".pacnew",    ".pacsave",     ".pacorig",  ".apk-new",
    ".dpkg-dist", ".dpkg-new",    ".dpkg-old", ".dpkg-bak",
    ".dpkg-tmp",  ".dpkg-remove", ".ucf-new",  ".ucf-old",
    ".ucf-dist",
};

/// True when a directory entry is a copy a package manager keeps next to another file (new,
/// saved or backup); such a file is never a service of its own.
pub fn isLeftover(name: []const u8) bool {
    for (leftover_suffixes) |s| if (name.len > s.len and std.mem.endsWith(u8, name, s)) return true;
    if (std.mem.startsWith(u8, name, "._cfg") and name.len > 10 and allDigits(name[5..9]) and name[9] == '_') return true;
    if (std.mem.findLast(u8, name, ".new-")) |i| if (i > 0 and isXbpsCopy(name[0..i], name)) return true;
    return false;
}

const testing = std.testing;

test "leftover names" {
    for ([_][]const u8{ "foo.pacnew", "foo.apk-new", "foo.dpkg-dist", "foo.dpkg-new", "foo.dpkg-old", "._cfg0000_foo", "run.new-1.0_1", "foo.new-2.4.1rc1_12" }) |n| {
        try testing.expect(isLeftover(n));
    }
    for ([_][]const u8{ "foo", "foo.new", "foo.new-bak", "foo.new-1.0", "foo.new-x1_1", "._cfg00_foo", ".pacnew", "foo-daemon" }) |n| {
        try testing.expect(!isLeftover(n));
    }
}

test "copies are found for the installed managers only" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const fs: Fs = .initDir(testing.io, tmp.dir);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try fs.makePath("/etc/init.d");
    for ([_][]const u8{ "foo", "foo.pacnew", "foo.apk-new", "foo.dpkg-new", "._cfg0003_foo", "foo.new-1.0_1", "foo.new-bak", "._cfg0001_foobar" }) |n| {
        try fs.writeFileAtomic(try std.fs.path.join(a, &.{ "/etc/init.d", n }), "x", 0o644);
    }
    try testing.expectEqual(@as(usize, 0), detect(fs).count());
    try testing.expectEqual(@as(usize, 0), (try find(a, fs, detect(fs), "/etc/init.d/foo")).len);

    const apk = try find(a, fs, .initOne(.apk), "/etc/init.d/foo");
    try testing.expectEqual(@as(usize, 1), apk.len);
    try testing.expectEqualStrings("/etc/init.d/foo.apk-new", apk[0].path);

    const dpkg = try find(a, fs, .initOne(.dpkg), "/etc/init.d/foo");
    try testing.expectEqual(@as(usize, 1), dpkg.len);
    try testing.expect(dpkg[0].unconfigured);

    const xbps = try find(a, fs, .initOne(.xbps), "/etc/init.d/foo");
    try testing.expectEqual(@as(usize, 1), xbps.len);
    try testing.expectEqualStrings("/etc/init.d/foo.new-1.0_1", xbps[0].path);

    const portage = try find(a, fs, .initOne(.portage), "/etc/init.d/foo");
    try testing.expectEqual(@as(usize, 1), portage.len);
    try testing.expectEqualStrings("/etc/init.d/._cfg0003_foo", portage[0].path);

    try fs.makePath("/var/lib/pacman/local");
    try testing.expect(detect(fs).contains(.pacman));
    try testing.expectEqual(@as(usize, 1), (try find(a, fs, detect(fs), "/etc/init.d/foo")).len);
}
