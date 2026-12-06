// SPDX-License-Identifier: GPL-3.0-or-later
//! Native service lookup (§6.3): name candidates, executable confirmation and the decision table.
const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../unit/model.zig");
const Config = @import("../config/Config.zig");
const NativeService = @import("../backend/interface.zig").NativeService;
const exec_norm = @import("../backend/exec_norm.zig");

pub const Decision = union(enum) {
    /// Use this native service; nothing is generated.
    native: NativeService,
    generate,
    /// The name is taken by a native service with a different executable.
    conflict: NativeService,
};

fn stripService(name: []const u8) []const u8 {
    return std.mem.cutSuffix(u8, name, ".service") orelse name;
}

/// Candidate names in priority order: alias, name, `d` variants, `-daemon` variants, `Alias=`.
pub fn candidates(gpa: Allocator, config: Config, u: model.Unit) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const base = u.name.base();
    if (config.aliases.get(u.name.full)) |a| try out.append(gpa, a);
    try out.append(gpa, base);
    if (std.mem.endsWith(u8, base, "d") and base.len > 1) {
        try out.append(gpa, base[0 .. base.len - 1]);
    } else {
        try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}d", .{base}));
    }
    try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}-daemon", .{base}));
    try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}daemon", .{base}));
    for (u.alias) |a| try out.append(gpa, stripService(a));
    return out.items;
}

fn findByName(natives: []const NativeService, names: []const []const u8, ignore_case: bool) ?NativeService {
    for (names) |want| {
        for (natives) |n| {
            const same = if (ignore_case) std.ascii.eqlIgnoreCase(n.name, want) else std.mem.eql(u8, n.name, want);
            if (same) return n;
        }
    }
    return null;
}

fn execMatches(n: NativeService, u: model.Unit, unit_exec: ?[]const u8) bool {
    const want = unit_exec orelse return false;
    if (!std.mem.eql(u8, n.exec, want)) return false;
    // Instances of a template share the executable; the instance must show in the service name.
    if (u.name.isInstance()) return std.mem.find(u8, n.name, u.name.instance.?) != null;
    return true;
}

fn findByExec(natives: []const NativeService, u: model.Unit, unit_exec: ?[]const u8, skip: ?NativeService) ?NativeService {
    for (natives) |n| {
        if (n.bare) continue;
        if (skip) |s| if (std.mem.eql(u8, s.name, n.name)) continue;
        if (execMatches(n, u, unit_exec)) return n;
    }
    return null;
}

/// The native service `[Aliases]` maps the unit to, whatever program either runs.
pub fn aliased(config: Config, natives: []const NativeService, u: model.Unit) ?NativeService {
    const a = config.aliases.get(u.name.full) orelse return null;
    const pinned = [_][]const u8{a};
    return findByName(natives, &pinned, false) orelse findByName(natives, &pinned, true);
}

/// Applies the decision table of §6.3. A native service named by `[Aliases]` is used without
/// comparing executables. `service_name` is the name the backend would generate.
pub fn decide(
    gpa: Allocator,
    config: Config,
    natives: []const NativeService,
    u: model.Unit,
    unit_exec: ?[]const u8,
    service_name: []const u8,
) Allocator.Error!Decision {
    if (aliased(config, natives, u)) |n| return .{ .native = n };
    const names = try candidates(gpa, config, u);
    const by_name = findByName(natives, names, false) orelse findByName(natives, names, true);
    if (by_name) |cand| {
        if (execMatches(cand, u, unit_exec)) return .{ .native = cand };
        if (findByExec(natives, u, unit_exec, cand)) |other| return .{ .native = other };
        for (natives) |n| if (std.mem.eql(u8, n.name, service_name)) return .{ .conflict = n };
        return .generate;
    }
    if (findByExec(natives, u, unit_exec, null)) |other| return .{ .native = other };
    return .generate;
}

/// Native service that runs a program with the name of `unit_exec` from another path. It is only
/// reported: the name alone does not show that both are the same program.
pub fn findNamesake(natives: []const NativeService, u: model.Unit, unit_exec: ?[]const u8) ?NativeService {
    const want = unit_exec orelse return null;
    if (want.len == 0 or want[0] != '/' or exec_norm.isBareInterpreter(want)) return null;
    const base = std.fs.path.basename(want);
    for (natives) |n| {
        if (n.exec.len == 0 or std.mem.eql(u8, n.exec, want)) continue;
        if (!std.mem.eql(u8, std.fs.path.basename(n.exec), base)) continue;
        if (u.name.isInstance() and std.mem.find(u8, n.name, u.name.instance.?) == null) continue;
        return n;
    }
    return null;
}

const testing = std.testing;

fn testUnit(name: []const u8, aliases: []const []const u8) !model.Unit {
    const name_mod = @import("../unit/name.zig");
    return .{ .name = try name_mod.parse(testing.allocator, name), .scope = .system, .alias = aliases };
}

const natives_fixture = [_]NativeService{
    .{ .name = "foo", .path = "/etc/dinit.d/foo", .exec = "/usr/bin/foo" },
    .{ .name = "other", .path = "/etc/dinit.d/other", .exec = "/usr/bin/bar" },
    .{ .name = "Baz", .path = "/etc/dinit.d/Baz", .exec = "/usr/bin/baz" },
};

fn run(name: []const u8, exec: ?[]const u8, svc: []const u8) !Decision {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const u = try testUnit(name, &.{});
    defer testing.allocator.free(u.name.full);
    return decide(arena.allocator(), .{}, &natives_fixture, u, exec, svc);
}

test "name and executable agree" {
    const d = try run("foo.service", "/usr/bin/foo", "foo");
    try testing.expectEqualStrings("foo", d.native.name);
}

test "name matches but another native has the executable" {
    const d = try run("foo.service", "/usr/bin/bar", "foo");
    try testing.expectEqualStrings("other", d.native.name);
}

test "name occupied by a different program conflicts when the generated name is taken" {
    const d = try run("foo.service", "/usr/bin/none", "foo");
    try testing.expectEqualStrings("foo", d.conflict.name);
}

test "name candidate with free generated name generates" {
    const d = try run("food.service", "/usr/bin/none", "food");
    try testing.expect(d == .generate);
}

test "no name candidate: executable decides" {
    const hit = try run("unrelated.service", "/usr/bin/bar", "unrelated");
    try testing.expectEqualStrings("other", hit.native.name);
    const miss = try run("unrelated.service", "/usr/bin/zzz", "unrelated");
    try testing.expect(miss == .generate);
}

test "a program named without a path confirms a name but does not choose a service alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const natives = [_]NativeService{
        .{ .name = "lockfiles", .path = "/etc/sv/lockfiles", .exec = "/usr/bin/true", .bare = true },
        .{ .name = "docker", .path = "/etc/sv/docker", .exec = "/usr/bin/dockerd", .bare = true },
    };
    const lone = try testUnit("e2e-true.service", &.{});
    defer testing.allocator.free(lone.name.full);
    try testing.expect(try decide(arena.allocator(), .{}, &natives, lone, "/usr/bin/true", "e2e-true") == .generate);
    const named = try testUnit("docker.service", &.{});
    defer testing.allocator.free(named.name.full);
    try testing.expectEqualStrings("docker", (try decide(arena.allocator(), .{}, &natives, named, "/usr/bin/dockerd", "docker")).native.name);
}

test "case-insensitive candidates are tried last" {
    const d = try run("baz.service", "/usr/bin/baz", "baz");
    try testing.expectEqualStrings("Baz", d.native.name);
}

test "instance units need the instance in the native name" {
    const exe_hit = try run("foo@x.service", "/usr/bin/bar", "foo@x");
    try testing.expect(exe_hit != .native);
}

test "an [Aliases] entry names a native service whatever it runs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var config: Config = .{};
    try config.aliases.put(a, "foo.service", "foo");
    const u = try testUnit("foo.service", &.{});
    defer testing.allocator.free(u.name.full);
    const d = try decide(a, config, &natives_fixture, u, "/usr/bin/none", "foo");
    try testing.expectEqualStrings("foo", d.native.name);
    const plain = try decide(a, .{}, &natives_fixture, u, "/usr/bin/none", "foo");
    try testing.expectEqualStrings("foo", plain.conflict.name);
}

test "a program of the same name from another path is a namesake, a bare interpreter is not" {
    const u = try testUnit("food.service", &.{});
    defer testing.allocator.free(u.name.full);
    try testing.expectEqualStrings("foo", findNamesake(&natives_fixture, u, "/usr/local/bin/foo").?.name);
    try testing.expect(findNamesake(&natives_fixture, u, "/usr/bin/foo") == null);
    try testing.expect(findNamesake(&natives_fixture, u, "/usr/local/bin/qux") == null);
    const py = [_]NativeService{.{ .name = "py", .path = "/etc/dinit.d/py", .exec = "/usr/bin/python3" }};
    try testing.expect(findNamesake(&py, u, "/usr/local/bin/python3") == null);
}
