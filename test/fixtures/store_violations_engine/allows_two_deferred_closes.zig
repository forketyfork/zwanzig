// zwanzig-disable: unused-decl

const Builder = struct {
    fn open(_: *Builder, _: u8) void {}
    fn close(_: *Builder) void {}
};

fn twoScopes(builder: *Builder) void {
    builder.open(0);
    defer builder.close();
    {
        builder.open(1);
        defer builder.close();
    }
    {
        builder.open(2);
        defer builder.close();
    }
}

// EXPECT: none
