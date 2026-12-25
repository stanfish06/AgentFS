const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const agentfs = b.addModule("agentfs", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Kernel headers, imported only by the tests that compare our constants with them
    const headers = b.addTranslateC(.{
        .root_source_file = b.path("src/kernel_headers.h"),
        .target = target,
        .optimize = optimize,
    });

    b.installArtifact(b.addExecutable(.{
        .name = "agentfs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    }));

    const driver = b.addExecutable(.{
        .name = "bench-driver",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/driver.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "agentfs", .module = agentfs }},
        }),
    });
    b.installArtifact(driver);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "kernel_headers", .module = headers.createModule() }},
        }),
    });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
