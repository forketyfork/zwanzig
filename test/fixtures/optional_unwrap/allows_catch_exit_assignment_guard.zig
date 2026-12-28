// Tests that an assignment whose `catch` never yields a value guards the unwrap,
// as `x = try f()` does.
// EXPECT: none
const std = @import("std");

fn load() ![]const u8 {
    return "schema";
}

fn returnsFromBlock() ![]const u8 {
    var text: ?[]const u8 = null;
    text = load() catch |err| {
        std.log.err("failed to load: {s}", .{@errorName(err)});
        return err;
    };
    return text.?;
}

fn exitsToOuterBlock() ![]const u8 {
    var text: ?[]const u8 = null;
    return blk: {
        text = load() catch |err| {
            if (err == error.FileNotFound) {
                break :blk "implicit";
            }
            return err;
        };
        break :blk text.?;
    };
}

fn returnsDirectly() usize {
    var text: ?[]const u8 = null;
    text = load() catch return 0;
    return text.?.len;
}

fn continuesLoop() usize {
    var total: usize = 0;
    var text: ?[]const u8 = null;
    for (0..3) |_| {
        text = load() catch continue;
        total += text.?.len;
    }
    return total;
}

fn cannotFail() usize {
    var text: ?[]const u8 = null;
    text = load() catch unreachable;
    return text.?.len;
}
