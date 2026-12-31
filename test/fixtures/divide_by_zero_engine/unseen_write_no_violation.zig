// The value of a variable is not known any more after code that can change it without an
// assignment that names it.
// EXPECT: none
const Counter = struct {
    n: u8 = 0,
    fn bump(self: *Counter) void {
        self.n += 1;
    }
};

extern fn external(p: *u8) void;
fn init(p: *u8) void {
    p.* = 4;
}
fn nothing() void {}
var global: u8 = 0;

pub fn argument() u8 {
    var x: u8 = 0;
    init(&x);
    return 10 / x;
}

pub fn externalFunction() u8 {
    var x: u8 = 0;
    external(&x);
    return 10 / x;
}

pub fn pointerInLocal() u8 {
    var x: u8 = 0;
    const p = &x;
    p.* = 4;
    return 10 / x;
}

pub fn pointerInStruct() u8 {
    var x: u8 = 0;
    const holder: struct { p: *u8 } = .{ .p = &x };
    holder.p.* = 4;
    return 10 / x;
}

pub fn captureByPointer() u8 {
    var x: ?u8 = null;
    x = 0;
    if (x) |*value| value.* = 4;
    return 10 / x.?;
}

pub fn assembly() u8 {
    var x: u8 = 0;
    asm volatile (""
        : [out] "=r" (x),
    );
    return 10 / x;
}

pub fn globalVariable() u8 {
    global = 0;
    nothing();
    return 10 / global;
}

pub fn comptimeBlock() u8 {
    comptime var i: u8 = 0;
    comptime {
        i += 1;
    }
    return 10 / i;
}

pub fn blockInInitializer(a: u8) u8 {
    var x: u8 = 0;
    const y = blk: {
        x = 5;
        break :blk a;
    };
    return y / x;
}

pub fn payload() u8 {
    var x: ?u8 = 1;
    x = 0;
    x.? = 4;
    return 10 / x.?;
}

pub fn compoundPayload() u8 {
    var x: ?u8 = 1;
    x = 0;
    x.? += 4;
    return 10 / x.?;
}
