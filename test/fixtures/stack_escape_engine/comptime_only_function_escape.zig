// The function may run at run time, or the memory is that of a `var`.
const table = both();

fn both() []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return &final;
}

fn runtime() []const u8 {
    return both();
}

const variable = mutable();

fn mutable() []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    return &buf;
}

const public_table = public();

pub fn public() []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return &final;
}

const pointer = &addressTaken;
const called = addressTaken();

fn addressTaken() []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return &final;
}

fn unused() []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return &final;
}

fn inTest() []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return &final;
}

test "runs at run time" {
    _ = inTest();
}

const Holder = struct {
    fn make() []const u8 {
        var buf: [8]u8 = undefined;
        buf[0] = 1;
        const final = buf;
        return &final;
    }
};

const from_holder = Holder.make();

fn memberCall() []const u8 {
    return Holder.make();
}

const from_ping = ping(3);

fn ping(n: usize) []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return if (n == 0) &final else pong(n - 1);
}

fn pong(n: usize) []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return if (n == 0) &final else ping(n - 1);
}

pub fn runtimePing(n: usize) []const u8 {
    return ping(n);
}

const first_letters = letters();

fn letters() *const [2]u8 {
    var buf: [2]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return &final;
}

fn inputOfInlineFor() u32 {
    var sum: u32 = 0;
    inline for (letters()) |letter| sum += letter;
    return sum;
}

// EXPECT: line=8 rule=stack-escape-engine severity=error
// EXPECT: line=20 rule=stack-escape-engine severity=error
// EXPECT: line=29 rule=stack-escape-engine severity=error
// EXPECT: line=39 rule=stack-escape-engine severity=error
// EXPECT: line=46 rule=stack-escape-engine severity=error
// EXPECT: line=53 rule=stack-escape-engine severity=error
// EXPECT: line=65 rule=stack-escape-engine severity=error
// EXPECT: line=81 rule=stack-escape-engine severity=error
// EXPECT: line=88 rule=stack-escape-engine severity=error
// EXPECT: line=101 rule=stack-escape-engine severity=error
