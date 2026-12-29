//! Integer arithmetic on abstract values, with the overflow rules of Zig's operators.

const std = @import("std");
const AbstractValue = @import("value.zig").AbstractValue;

pub const Operator = enum {
    add,
    sub,
    mul,
    div,
    rem,
    shl,
    shr,
    bit_and,
    bit_or,
    bit_xor,
};

/// What the operator does with a result that the type cannot hold.
pub const Overflow = enum {
    /// Illegal behavior: the program does not go on with such a result.
    illegal,
    /// The result keeps its low bits. `<<` is in this group: it drops the bits it shifts out.
    wrap,
    /// The result is the nearest limit of the type.
    saturate,
};

pub const Operation = struct {
    operator: Operator,
    overflow: Overflow,

    /// The operation of a compound assignment, null for any other node.
    pub fn fromAssignTag(tag: std.zig.Ast.Node.Tag) ?Operation {
        return switch (tag) {
            .assign_add => .{ .operator = .add, .overflow = .illegal },
            .assign_sub => .{ .operator = .sub, .overflow = .illegal },
            .assign_mul => .{ .operator = .mul, .overflow = .illegal },
            .assign_div => .{ .operator = .div, .overflow = .illegal },
            .assign_mod => .{ .operator = .rem, .overflow = .illegal },
            .assign_shr => .{ .operator = .shr, .overflow = .illegal },
            .assign_bit_and => .{ .operator = .bit_and, .overflow = .illegal },
            .assign_bit_or => .{ .operator = .bit_or, .overflow = .illegal },
            .assign_bit_xor => .{ .operator = .bit_xor, .overflow = .illegal },
            .assign_add_wrap => .{ .operator = .add, .overflow = .wrap },
            .assign_sub_wrap => .{ .operator = .sub, .overflow = .wrap },
            .assign_mul_wrap => .{ .operator = .mul, .overflow = .wrap },
            .assign_shl => .{ .operator = .shl, .overflow = .wrap },
            .assign_add_sat => .{ .operator = .add, .overflow = .saturate },
            .assign_sub_sat => .{ .operator = .sub, .overflow = .saturate },
            .assign_mul_sat => .{ .operator = .mul, .overflow = .saturate },
            .assign_shl_sat => .{ .operator = .shl, .overflow = .saturate },
            else => null,
        };
    }
};

/// A fixed-width integer type of at most 64 bits.
pub const IntType = struct {
    signed: bool,
    bits: u7,

    pub fn minValue(self: IntType) i128 {
        if (!self.signed or self.bits == 0) return 0;
        return -(@as(i128, 1) << (self.bits - 1));
    }

    pub fn maxValue(self: IntType) i128 {
        if (self.bits == 0) return 0;
        const magnitude_bits = if (self.signed) self.bits - 1 else self.bits;
        return (@as(i128, 1) << magnitude_bits) - 1;
    }

    fn holds(self: IntType, range: Range) bool {
        return range.min >= self.minValue() and range.max <= self.maxValue();
    }

    fn wrap(self: IntType, value: i128) i128 {
        if (self.bits == 0) return 0;
        const modulus = @as(i128, 1) << self.bits;
        const low_bits = @mod(value, modulus);
        return if (low_bits > self.maxValue()) low_bits - modulus else low_bits;
    }

    fn clamp(self: IntType, value: i128) i128 {
        return std.math.clamp(value, self.minValue(), self.maxValue());
    }
};

/// What is known about the integer type of the operands.
pub const OperandType = union(enum) {
    fixed: IntType,
    /// `usize` (unsigned) or `isize`: the width depends on the target.
    pointer_sized: Signedness,
    /// An integer type of a width that the analysis cannot tell.
    unknown_width,

    pub const Signedness = enum { signed, unsigned };

    /// The type that a primitive type name stands for; null when the name is not a primitive
    /// integer type of at most 64 bits.
    pub fn fromPrimitiveName(name: []const u8) ?OperandType {
        if (std.mem.eql(u8, name, "usize")) return .{ .pointer_sized = .unsigned };
        if (std.mem.eql(u8, name, "isize")) return .{ .pointer_sized = .signed };
        if (name.len < 2 or (name[0] != 'u' and name[0] != 'i')) return null;
        const bits = std.fmt.parseInt(u7, name[1..], 10) catch |err| switch (err) {
            error.InvalidCharacter, error.Overflow => return null,
        };
        if (bits > 64) return null;
        return .{ .fixed = .{ .signed = name[0] == 'i', .bits = bits } };
    }
};

const pointer_widths = [_]u7{ 16, 32, 64 };

const Range = struct {
    min: i128,
    max: i128,

    fn fromValue(value: AbstractValue) ?Range {
        return switch (value) {
            .concrete_int => |v| .{ .min = v, .max = v },
            .int_range => |r| .{ .min = r.min, .max = r.max },
            .unknown, .null_val, .non_null, .concrete_bool => null,
        };
    }

    fn toValue(self: Range) AbstractValue {
        const min = std.math.cast(i64, self.min) orelse return .unknown;
        const max = std.math.cast(i64, self.max) orelse return .unknown;
        if (min == max) return .{ .concrete_int = min };
        return .{ .int_range = .{ .min = min, .max = max } };
    }

    fn isSingle(self: Range) bool {
        return self.min == self.max;
    }

    fn spanOf(candidates: []const i128) Range {
        var range: Range = .{ .min = candidates[0], .max = candidates[0] };
        for (candidates[1..]) |candidate| {
            range.min = @min(range.min, candidate);
            range.max = @max(range.max, candidate);
        }
        return range;
    }
};

/// The value of `lhs <operation> rhs`. Unknown when an operand is not a known integer, when the
/// result needs the width of the type and `operand_type` does not give it, or when the operation
/// is illegal for every value of the operands.
pub fn apply(operation: Operation, lhs: AbstractValue, rhs: AbstractValue, operand_type: OperandType) AbstractValue {
    const lhs_range = Range.fromValue(lhs) orelse return .unknown;
    const rhs_range = Range.fromValue(rhs) orelse return .unknown;

    switch (operand_type) {
        .fixed => |int_type| return applyTyped(operation, lhs_range, rhs_range, int_type),
        .unknown_width => return applyTyped(operation, lhs_range, rhs_range, null),
        .pointer_sized => |signedness| {
            // The result counts only when it is the same on every target.
            var agreed: ?AbstractValue = null;
            for (pointer_widths) |bits| {
                const int_type: IntType = .{ .signed = signedness == .signed, .bits = bits };
                const value = applyTyped(operation, lhs_range, rhs_range, int_type);
                if (agreed) |previous| {
                    if (!previous.eql(value)) return .unknown;
                } else {
                    agreed = value;
                }
            }
            return agreed orelse .unknown;
        },
    }
}

fn applyTyped(operation: Operation, lhs: Range, rhs: Range, int_type: ?IntType) AbstractValue {
    if (int_type) |known_type| {
        // An operand outside its own type is a value that the analysis got wrong.
        if (!known_type.holds(lhs)) return .unknown;
        if (shiftAmountIsIllegal(operation, rhs, known_type)) return .unknown;
    }
    const exact = exactResult(operation.operator, lhs, rhs) orelse return .unknown;

    const result: Range = switch (operation.overflow) {
        .illegal => blk: {
            const known_type = int_type orelse break :blk exact;
            if (exact.min > known_type.maxValue() or exact.max < known_type.minValue()) return .unknown;
            // The program goes on only with the results that the type holds.
            break :blk .{ .min = known_type.clamp(exact.min), .max = known_type.clamp(exact.max) };
        },
        .wrap => blk: {
            const known_type = int_type orelse return .unknown;
            if (known_type.holds(exact)) break :blk exact;
            if (!exact.isSingle()) return .unknown;
            const wrapped = known_type.wrap(exact.min);
            break :blk .{ .min = wrapped, .max = wrapped };
        },
        .saturate => blk: {
            const known_type = int_type orelse return .unknown;
            break :blk .{ .min = known_type.clamp(exact.min), .max = known_type.clamp(exact.max) };
        },
    };
    return result.toValue();
}

/// `<<` and `>>` need a shift amount below the width of the type; `<<|` takes any amount.
fn shiftAmountIsIllegal(operation: Operation, amount: Range, int_type: IntType) bool {
    return switch (operation.operator) {
        .shl => operation.overflow != .saturate and amount.max >= int_type.bits,
        .shr => amount.max >= int_type.bits,
        .add, .sub, .mul, .div, .rem, .bit_and, .bit_or, .bit_xor => false,
    };
}

/// The range of the mathematical result, before the type limits it. Null when the range is not
/// computed for these operands.
fn exactResult(operator: Operator, lhs: Range, rhs: Range) ?Range {
    switch (operator) {
        .add => return .{ .min = lhs.min + rhs.min, .max = lhs.max + rhs.max },
        .sub => return .{ .min = lhs.min - rhs.max, .max = lhs.max - rhs.min },
        .mul => return Range.spanOf(&.{
            lhs.min * rhs.min,
            lhs.min * rhs.max,
            lhs.max * rhs.min,
            lhs.max * rhs.max,
        }),
        // `/` and `%` take runtime operands only when these are not negative; signed operands
        // need `@divTrunc` and its relatives.
        .div => {
            if (lhs.min < 0 or rhs.min <= 0) return null;
            return .{ .min = @divTrunc(lhs.min, rhs.max), .max = @divTrunc(lhs.max, rhs.min) };
        },
        .rem => {
            if (lhs.min < 0 or rhs.min <= 0) return null;
            if (lhs.isSingle() and rhs.isSingle()) {
                const remainder = @rem(lhs.min, rhs.min);
                return .{ .min = remainder, .max = remainder };
            }
            if (lhs.max < rhs.min) return lhs;
            return .{ .min = 0, .max = @min(lhs.max, rhs.max - 1) };
        },
        .shl => {
            if (rhs.min < 0 or rhs.max > 63) return null;
            const min_factor = @as(i128, 1) << @intCast(rhs.min);
            const max_factor = @as(i128, 1) << @intCast(rhs.max);
            return Range.spanOf(&.{
                lhs.min * min_factor,
                lhs.min * max_factor,
                lhs.max * min_factor,
                lhs.max * max_factor,
            });
        },
        .shr => {
            if (rhs.min < 0 or rhs.max > 63) return null;
            const min_amount: u7 = @intCast(rhs.min);
            const max_amount: u7 = @intCast(rhs.max);
            return Range.spanOf(&.{
                lhs.min >> min_amount,
                lhs.min >> max_amount,
                lhs.max >> min_amount,
                lhs.max >> max_amount,
            });
        },
        // Sign extension keeps the result of a bitwise operation, so the width does not matter.
        .bit_and => {
            if (lhs.isSingle() and rhs.isSingle()) {
                const bits = lhs.min & rhs.min;
                return .{ .min = bits, .max = bits };
            }
            if (lhs.min < 0 or rhs.min < 0) return null;
            return .{ .min = 0, .max = @min(lhs.max, rhs.max) };
        },
        .bit_or => {
            if (!lhs.isSingle() or !rhs.isSingle()) return null;
            const bits = lhs.min | rhs.min;
            return .{ .min = bits, .max = bits };
        },
        .bit_xor => {
            if (!lhs.isSingle() or !rhs.isSingle()) return null;
            const bits = lhs.min ^ rhs.min;
            return .{ .min = bits, .max = bits };
        },
    }
}

const testing = std.testing;

fn int(value: i64) AbstractValue {
    return .{ .concrete_int = value };
}

fn span(min: i64, max: i64) AbstractValue {
    return .{ .int_range = .{ .min = min, .max = max } };
}

fn oper(operator: Operator, overflow: Overflow) Operation {
    return .{ .operator = operator, .overflow = overflow };
}

const type_u8: OperandType = .{ .fixed = .{ .signed = false, .bits = 8 } };
const type_i8: OperandType = .{ .fixed = .{ .signed = true, .bits = 8 } };
const type_u64: OperandType = .{ .fixed = .{ .signed = false, .bits = 64 } };
const type_usize: OperandType = .{ .pointer_sized = .unsigned };

fn expectValue(expected: AbstractValue, actual: AbstractValue) !void {
    if (!expected.eql(actual)) {
        std.debug.print("expected {any}, found {any}\n", .{ expected, actual });
        return error.TestExpectedEqual;
    }
}

test "plain operators give the mathematical result" {
    try expectValue(int(0), apply(oper(.sub, .illegal), int(1), int(1), type_u8));
    try expectValue(int(7), apply(oper(.add, .illegal), int(3), int(4), .unknown_width));
    try expectValue(int(12), apply(oper(.mul, .illegal), int(3), int(4), type_usize));
    try expectValue(int(3), apply(oper(.div, .illegal), int(13), int(4), type_u8));
    try expectValue(int(1), apply(oper(.rem, .illegal), int(13), int(4), type_u8));
    try expectValue(int(2), apply(oper(.shr, .illegal), int(8), int(2), type_u8));
    try expectValue(int(-2), apply(oper(.shr, .illegal), int(-8), int(2), type_i8));
    try expectValue(int(0b0100), apply(oper(.bit_and, .illegal), int(0b0110), int(0b1100), type_u8));
    try expectValue(int(0b1110), apply(oper(.bit_or, .illegal), int(0b0110), int(0b1100), type_u8));
    try expectValue(int(0b1010), apply(oper(.bit_xor, .illegal), int(0b0110), int(0b1100), type_u8));
    try expectValue(int(5), apply(oper(.bit_and, .illegal), int(-1), int(5), type_i8));
}

test "plain operators on ranges" {
    try expectValue(span(1, 12), apply(oper(.add, .illegal), span(0, 10), span(1, 2), type_u8));
    try expectValue(span(-2, 9), apply(oper(.sub, .illegal), span(0, 10), span(1, 2), .unknown_width));
    try expectValue(span(-20, 20), apply(oper(.mul, .illegal), span(-2, 2), span(5, 10), type_i8));
    try expectValue(span(2, 10), apply(oper(.div, .illegal), span(10, 20), span(2, 5), type_u8));
    try expectValue(span(0, 4), apply(oper(.rem, .illegal), span(0, 20), span(2, 5), type_u8));
    try expectValue(span(0, 3), apply(oper(.rem, .illegal), span(0, 3), span(5, 9), type_u8));
    try expectValue(span(2, 40), apply(oper(.shl, .wrap), span(1, 5), span(1, 3), type_u8));
    try expectValue(span(1, 10), apply(oper(.shr, .illegal), span(8, 20), span(1, 3), type_u8));
    try expectValue(span(0, 7), apply(oper(.bit_and, .illegal), span(0, 200), int(7), type_u8));
    try expectValue(.unknown, apply(oper(.bit_or, .illegal), span(0, 3), int(4), type_u8));
    try expectValue(.unknown, apply(oper(.bit_xor, .illegal), span(0, 3), int(4), type_u8));
}

test "an overflow of a plain operator leaves only the results that the type holds" {
    try expectValue(.unknown, apply(oper(.sub, .illegal), int(0), int(1), type_u8));
    try expectValue(.unknown, apply(oper(.add, .illegal), int(255), int(1), type_u8));
    try expectValue(.unknown, apply(oper(.sub, .illegal), int(0), int(1), type_usize));
    try expectValue(span(250, 255), apply(oper(.add, .illegal), span(240, 250), int(10), type_u8));
    try expectValue(int(0), apply(oper(.sub, .illegal), span(0, 1), int(1), type_u8));
    // Without the width, the result is the mathematical one: the program does not go on
    // with any other.
    try expectValue(int(-1), apply(oper(.sub, .illegal), int(0), int(1), .unknown_width));
    try expectValue(int(256), apply(oper(.add, .illegal), int(255), int(1), .unknown_width));
}

test "wrapping operators keep the low bits" {
    try expectValue(int(255), apply(oper(.sub, .wrap), int(0), int(1), type_u8));
    try expectValue(int(0), apply(oper(.add, .wrap), int(255), int(1), type_u8));
    try expectValue(int(-128), apply(oper(.add, .wrap), int(127), int(1), type_i8));
    try expectValue(int(127), apply(oper(.sub, .wrap), int(-128), int(1), type_i8));
    try expectValue(int(144), apply(oper(.mul, .wrap), int(20), int(20), type_u8));
    try expectValue(int(0xFE), apply(oper(.shl, .wrap), int(0xFF), int(1), type_u8));
    try expectValue(int(-2), apply(oper(.shl, .wrap), int(-1), int(1), type_i8));
    try expectValue(int(3), apply(oper(.add, .wrap), int(1), int(2), type_u8));
    try expectValue(span(1, 12), apply(oper(.add, .wrap), span(0, 10), span(1, 2), type_u8));
    // A range that wraps for some of its values is not a range any more.
    try expectValue(.unknown, apply(oper(.add, .wrap), span(250, 255), int(1), type_u8));
}

test "saturating operators stop at the limits of the type" {
    try expectValue(int(0), apply(oper(.sub, .saturate), int(0), int(1), type_u8));
    try expectValue(int(255), apply(oper(.add, .saturate), int(250), int(10), type_u8));
    try expectValue(int(-128), apply(oper(.sub, .saturate), int(-100), int(100), type_i8));
    try expectValue(int(127), apply(oper(.mul, .saturate), int(100), int(100), type_i8));
    try expectValue(int(255), apply(oper(.shl, .saturate), int(1), int(20), type_u8));
    try expectValue(int(16), apply(oper(.shl, .saturate), int(1), int(4), type_u8));
    try expectValue(span(0, 9), apply(oper(.sub, .saturate), span(0, 10), int(1), type_u8));
    try expectValue(span(245, 255), apply(oper(.add, .saturate), span(240, 250), int(5), type_u8));
}

test "wrapping and saturating operators need the width of the type" {
    try expectValue(.unknown, apply(oper(.add, .wrap), int(1), int(2), .unknown_width));
    try expectValue(.unknown, apply(oper(.sub, .saturate), int(1), int(2), .unknown_width));
    try expectValue(.unknown, apply(oper(.shl, .wrap), int(1), int(2), .unknown_width));
}

test "a pointer-sized type gives the result that all targets agree on" {
    try expectValue(int(1), apply(oper(.add, .wrap), int(0), int(1), type_usize));
    try expectValue(int(0), apply(oper(.sub, .saturate), int(0), int(1), type_usize));
    try expectValue(int(4), apply(oper(.shl, .wrap), int(1), int(2), type_usize));
    // 0 - 1 is 0xFFFF on a 16-bit target and 0xFFFF_FFFF on a 32-bit one.
    try expectValue(.unknown, apply(oper(.sub, .wrap), int(0), int(1), type_usize));
    // 1 << 20 is illegal on a 16-bit target.
    try expectValue(.unknown, apply(oper(.shl, .wrap), int(1), int(20), type_usize));
    try expectValue(.unknown, apply(oper(.add, .saturate), int(65_535), int(1), type_usize));
}

test "operands that are not known integers give an unknown result" {
    try expectValue(.unknown, apply(oper(.add, .illegal), .unknown, int(1), type_u8));
    try expectValue(.unknown, apply(oper(.add, .illegal), int(1), .unknown, type_u8));
    try expectValue(.unknown, apply(oper(.add, .illegal), .non_null, int(1), type_u8));
    try expectValue(.unknown, apply(oper(.bit_and, .illegal), .{ .concrete_bool = true }, int(1), type_u8));
    try expectValue(.unknown, apply(oper(.add, .illegal), int(300), int(1), type_u8));
}

test "division and remainder need a positive divisor" {
    try expectValue(.unknown, apply(oper(.div, .illegal), int(10), int(0), type_u8));
    try expectValue(.unknown, apply(oper(.rem, .illegal), int(10), int(0), type_u8));
    try expectValue(.unknown, apply(oper(.div, .illegal), int(10), span(0, 2), type_u8));
    try expectValue(.unknown, apply(oper(.div, .illegal), int(-10), int(2), type_i8));
}

test "a shift amount that reaches the width of the type gives an unknown result" {
    try expectValue(.unknown, apply(oper(.shl, .wrap), int(1), int(8), type_u8));
    try expectValue(.unknown, apply(oper(.shr, .illegal), int(1), int(8), type_u8));
    try expectValue(.unknown, apply(oper(.shr, .illegal), int(1), int(-1), type_u8));
    try expectValue(.unknown, apply(oper(.shl, .saturate), int(1), int(64), type_u8));
}

test "results beyond 64 bits are unknown" {
    try expectValue(.unknown, apply(oper(.add, .illegal), int(std.math.maxInt(i64)), int(1), type_u64));
    try expectValue(.unknown, apply(oper(.sub, .wrap), int(0), int(1), type_u64));
    try expectValue(.unknown, apply(oper(.mul, .illegal), int(std.math.maxInt(i64)), int(std.math.maxInt(i64)), .unknown_width));
    try expectValue(int(0), apply(oper(.mul, .wrap), int(1 << 32), int(1 << 32), type_u64));
}

test "OperandType.fromPrimitiveName" {
    try testing.expectEqual(type_u8, OperandType.fromPrimitiveName("u8").?);
    try testing.expectEqual(type_i8, OperandType.fromPrimitiveName("i8").?);
    try testing.expectEqual(type_usize, OperandType.fromPrimitiveName("usize").?);
    try testing.expectEqual(OperandType{ .pointer_sized = .signed }, OperandType.fromPrimitiveName("isize").?);
    try testing.expectEqual(@as(?OperandType, null), OperandType.fromPrimitiveName("u65"));
    try testing.expectEqual(@as(?OperandType, null), OperandType.fromPrimitiveName("u128"));
    try testing.expectEqual(@as(?OperandType, null), OperandType.fromPrimitiveName("f32"));
    try testing.expectEqual(@as(?OperandType, null), OperandType.fromPrimitiveName("index"));
    try testing.expectEqual(@as(?OperandType, null), OperandType.fromPrimitiveName("u"));
}

test "IntType limits" {
    const type_u0: IntType = .{ .signed = false, .bits = 0 };
    try testing.expectEqual(@as(i128, 0), type_u0.maxValue());
    try testing.expectEqual(@as(i128, 0), type_u0.wrap(5));
    const type_i64: IntType = .{ .signed = true, .bits = 64 };
    try testing.expectEqual(@as(i128, std.math.minInt(i64)), type_i64.minValue());
    try testing.expectEqual(@as(i128, std.math.maxInt(i64)), type_i64.maxValue());
    try testing.expectEqual(@as(i128, std.math.maxInt(u64)), type_u64.fixed.maxValue());
}
