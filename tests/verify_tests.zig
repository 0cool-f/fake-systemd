// SPDX-License-Identifier: GPL-3.0-or-later
const std = @import("std");
const h = @import("harness.zig");

const testing = std.testing;

fn verify(t: *h.Harness, units: []const []const u8) !u8 {
    t.out.clearRetainingCapacity();
    t.err.clearRetainingCapacity();
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(t.a(), "--verify");
    try args.appendSlice(t.a(), units);
    const req = (try h.cli.verify.parse(t.a(), args.items)).ok;
    return h.ops.verifyUnits(&t.ctx, t.deps(), req);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("missing: {s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "verify reports the translation and the ignored directives, and writes nothing" {
    var t: h.Harness = undefined;
    try t.init();
    defer t.deinit();
    try t.write("/usr/lib/systemd/system/foo.service", "[Service]\nExecStart=/usr/bin/foo\nBogus=1\nProtectSystem=strict\nNotifyAccess=main\n", 0o644);
    try t.write("/usr/bin/foo", "#!/bin/sh\n", 0o755);
    const before = try t.snapshot();
    try testing.expectEqual(@as(u8, 0), try verify(&t, &.{"foo"}));
    const out = t.out.written();
    try expectContains(out, "foo.service (/usr/lib/systemd/system/foo.service)\n");
    try expectContains(out, "  translated to the fake service foo\n");
    try expectContains(out, "/usr/lib/systemd/system/foo.service:3: Bogus= unknown directive, ignored\n");
    try expectContains(out, ":4: ProtectSystem= sandboxing, ignored\n");
    try expectContains(out, ":5: NotifyAccess= not translated");
    try testing.expectEqualStrings(before, try t.snapshot());
    try testing.expectEqual(@as(usize, 0), t.rec.calls.items.len);
}

test "verify fails for a missing unit and for a directive that changes the behaviour" {
    var t: h.Harness = undefined;
    try t.init();
    defer t.deinit();
    try t.write("/usr/lib/systemd/system/dyn.service", "[Service]\nExecStart=/usr/bin/foo\nDynamicUser=yes\nNice=abc\n", 0o644);
    try t.write("/usr/bin/foo", "#!/bin/sh\n", 0o755);
    try testing.expectEqual(@as(u8, 1), try verify(&t, &.{"dyn"}));
    try expectContains(t.out.written(), "DynamicUser= not supported, and it changes what the service does\n");
    try expectContains(t.out.written(), "Nice= invalid value, directive ignored: ");
    try testing.expectEqual(@as(u8, 1), try verify(&t, &.{"nothere"}));
    try expectContains(t.out.written(), "nothere.service\n  not found\n");
}

test "verify names the native service it would use, and checks every service by default" {
    var t: h.Harness = undefined;
    try t.init();
    defer t.deinit();
    try t.addFoo();
    try t.addNative("foo", "/usr/bin/foo");
    try t.addUnit("/usr/lib/systemd/system", "bar.service", "/usr/bin/bar", null);
    try testing.expectEqual(@as(u8, 0), try verify(&t, &.{}));
    const out = t.out.written();
    try expectContains(out, "foo.service (/usr/lib/systemd/system/foo.service)\n  uses the native service foo of fake");
    try expectContains(out, "bar.service (/usr/lib/systemd/system/bar.service)\n  translated to the fake service bar\n");
}
