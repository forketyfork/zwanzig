// A call through a name that is computed can run any function of the file.
const table = make();

fn make() []const u8 {
    var buf: [2]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return &final;
}

fn callByName(comptime name: []const u8) []const u8 {
    const run = @field(@This(), name);
    return run();
}

// EXPECT: line=8 rule=stack-escape-engine severity=error
