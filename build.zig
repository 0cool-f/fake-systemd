// SPDX-License-Identifier: GPL-3.0-or-later
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{ .name = "fake-systemd", .root_module = root });
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);

    const links = b.addSystemCommand(&.{
        "sh", "-c", "ln -sfn fake-systemd \"$1/systemctl\" && ln -sfn fake-systemd \"$1/journalctl\"", "sh",
    });
    links.addDirectoryArg(.{ .relative = .{ .base = .install_bin } });
    links.has_side_effects = true;
    links.step.dependOn(&install_exe.step);
    b.getInstallStep().dependOn(&links.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run fake-systemd").dependOn(&run_cmd.step);

    const lib = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    const integration = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fake_systemd", .module = lib }},
    });
    const exe_options = b.addOptions();
    exe_options.addOptionPath("exe_path", exe.getEmittedBin());
    integration.addOptions("build_options", exe_options);

    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = root })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = integration })).step);

    // `zig build fuzz --fuzz=<limit>` fuzzes the tests named by -Dfuzz-filter; a limit covers only
    // one test, so name one per run. The coverage the fuzzer follows needs LLVM.
    const fuzz_filter = b.option([]const u8, "fuzz-filter", "Fuzz only the tests whose name contains this text") orelse "fuzz:";
    const fuzz_tests = b.addTest(.{ .root_module = root, .use_llvm = true, .filters = &.{fuzz_filter} });
    b.step("fuzz", "Run the fuzz tests, built with LLVM").dependOn(&b.addRunArtifact(fuzz_tests).step);
}
