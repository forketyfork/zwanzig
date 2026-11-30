const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zwanzig = b.dependency("zwanzig", .{
        .target = target,
        .optimize = optimize,
    });
    b.installArtifact(zwanzig.artifact("zwanzig"));
}
