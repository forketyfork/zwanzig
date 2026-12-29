// The value of a `break` or of a `continue` to a labeled switch uses the parameter.
// EXPECT: none
fn lookup(key: u8) ?u8 {
    return if (key > 1) key else null;
}

fn fromBlock(key: u8) u8 {
    const value: u8 = blk: {
        break :blk lookup(key) orelse 0;
    };
    return value;
}

fn fromSwitchProng(key: u8, kind: u8) u8 {
    return switch (kind) {
        1 => blk: {
            if (kind > 3) break :blk 0;
            break :blk key;
        },
        else => 0,
    };
}

fn fromLoop(items: []const u8, fallback: u8) u8 {
    return for (items) |item| {
        if (item != 0) break item;
    } else fallback;
}

fn fromLabeledSwitch(start: u8, next: u8) u8 {
    return state: switch (start) {
        0 => continue :state next,
        else => |other| other,
    };
}
