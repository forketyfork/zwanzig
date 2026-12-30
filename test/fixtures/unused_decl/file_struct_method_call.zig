// EXPECT: line=23 rule=unused-decl severity=warning message=Function 'forgotten' is never used
const Counter = @This();

value: u32 = 0,

pub fn next(self: *Counter) u32 {
    self.advance();
    return self.current();
}

pub fn run(counter: anytype) void {
    counter.reset();
}

fn advance(self: *Counter) void {
    self.value += 1;
}

fn current(self: *const Counter) u32 {
    return self.value;
}

fn forgotten(self: *Counter) void {
    self.value = 7;
}

fn reset(self: *Counter) void {
    self.value = 0;
}
