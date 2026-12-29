// `x = try f()` stays a guard when the file does not show that `f` yields an optional.
// EXPECT: none
const other = @import("other.zig");

fn compute() !u8 {
    return 1;
}

fn find() !?u8 {
    return null;
}

const Plain = struct {
    fn read(self: *Plain) !u8 {
        _ = self;
        return 1;
    }
};

const Optional = struct {
    fn read(self: *Optional) !?u8 {
        _ = self;
        return null;
    }
};

fn resultIsNotOptional() !u8 {
    var x: ?u8 = null;
    x = try compute();
    return x.?;
}

fn catchResultIsNotOptional() u8 {
    var x: ?u8 = null;
    x = compute() catch return 0;
    return x.?;
}

fn functionOfAnotherFile() !u8 {
    var x: ?u8 = null;
    x = try other.compute();
    return x.?;
}

// `other.find` is not the `find` of this file.
fn sameNameInAnotherFile() !u8 {
    var x: ?u8 = null;
    x = try other.find();
    return x.?;
}

// The file has two methods `read`, and the type of `reader` is not known.
fn methodWithTwoDeclarations(reader: anytype) !u8 {
    var x: ?u8 = null;
    x = try reader.read();
    return x.?;
}

fn optionalResultWithOrelse() !u8 {
    var x: ?u8 = null;
    x = (try find()) orelse return 0;
    return x.?;
}
