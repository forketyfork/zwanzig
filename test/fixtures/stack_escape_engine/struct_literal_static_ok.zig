// EXPECT: none
const Pair = struct { a: i8, b: i8 };
const Wrap = struct { p: *const Pair };
const Tagged = struct { name: []const u8, pair: Pair };

const limit: i8 = 9;

var counter: i8 = 0;

const Handle = struct { p: *const i8 };

fn literalPtr() *const Pair {
    return &Pair{ .a = 1, .b = 2 };
}

fn anonymousLiteralPtr() *const Pair {
    return &.{ .a = 1, .b = 2 };
}

fn negatedField() *const Pair {
    return &.{ .a = -1, .b = limit };
}

fn nestedAggregate() *const Tagged {
    return &.{ .name = "pair", .pair = .{ .a = 1, .b = 2 } };
}

fn nestedAddress() *const Wrap {
    return &Wrap{ .p = &Pair{ .a = 1, .b = 2 } };
}

fn comptimeParameterField(comptime n: i8) *const Pair {
    return &.{ .a = n, .b = 2 };
}

fn emptyLiteral() *const struct {} {
    return &.{};
}

fn addressOfGlobalVar() *const Handle {
    return &.{ .p = &counter };
}

fn comptimeVarField() *const Pair {
    comptime var n: i8 = 1;
    comptime {
        n += 1;
    }
    return &.{ .a = n, .b = 2 };
}

fn typeQueryOnly(n: u8) *const struct { size: usize } {
    return &.{ .size = @sizeOf(@TypeOf(n)) };
}
