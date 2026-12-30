pub const Sink = struct {
    const Self = @This();
    pub fn publish(_: *Self, _: *u32) void {}
};

pub fn Pool(comptime T: type) type {
    return struct {
        item: T,
        sink: Sink,

        pub fn get(self: *@This()) *Sink {
            return &self.sink;
        }
    };
}
