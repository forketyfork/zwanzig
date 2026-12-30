// EXPECT: line=8 rule=unused-decl severity=warning message=Constant 'limit' is never used
const Options = @This();

speed: u8 = 0,

const fast: Options = .{ .speed = 9 };

const limit: u8 = 3;

fn custom(speed: u8) Options {
    return .{ .speed = speed };
}

pub fn defaults() [2]Options {
    return .{ .fast, .custom(4) };
}

pub const Level = enum { limit };

pub fn level() Level {
    return .limit;
}
