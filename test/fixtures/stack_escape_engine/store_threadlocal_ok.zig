// EXPECT: none

const Worker = struct {
    id: u32 = 0,

    threadlocal var current: ?*Worker = null;

    // The entry function of a thread publishes its own frame, which lives as long as the
    // thread and its thread-local storage do.
    fn run() void {
        var self: Worker = .{};
        current = &self;
        self.id += 1;
    }
};

threadlocal var active: ?*Worker = null;

fn runAtRoot() void {
    var self: Worker = .{};
    active = &self;
    Worker.current = &self;
    self.id += 1;
}
