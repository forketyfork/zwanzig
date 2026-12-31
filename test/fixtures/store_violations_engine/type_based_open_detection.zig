const std = @import("std");
// zwanzig-disable: unused-decl

// Test that type-based open detection recognizes known file methods
// that return std.fs.File wrapped in error union.

fn useFileWithKnownOpen() !void {
    // openFile returns !std.fs.File - should be tracked as a resource
    const file = try std.fs.cwd().openFile("/tmp/test.txt", .{});
    // Missing file.close() - this should be detected as a leak
    _ = file;
}

// EXPECT: line=9 rule=store-violations-engine severity=error message=resource leak
// The exit of the function joins the leaking path with one that never allocated. Widening
// merges the two and forgets the resource.
// CONFIG: {"use_widening": false}
