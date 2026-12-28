// Tests that a `catch` that can yield a value does not guard the unwrap
// EXPECT: line=14 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=23 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=32 rule=optional-unwrap message=forced optional unwrap
const std = @import("std");

fn load() ![]const u8 {
    return error.NotFound;
}

fn yieldsNull() []const u8 {
    var text: ?[]const u8 = "default";
    text = load() catch null;
    return text.?;
}

fn yieldsNullFromLabeledBlock() []const u8 {
    var text: ?[]const u8 = "default";
    text = load() catch blk: {
        std.log.warn("not loaded", .{});
        break :blk null;
    };
    return text.?;
}

fn yieldsNullFromOneBranch(strict: bool) ![]const u8 {
    var text: ?[]const u8 = "default";
    text = load() catch |err| if (strict)
        return err
    else
        null;
    return text.?;
}
