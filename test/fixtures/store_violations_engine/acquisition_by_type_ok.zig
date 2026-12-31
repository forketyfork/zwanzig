const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

const Socket = struct {
    fd: posix.fd_t,

    fn handle(self: *const Socket) posix.fd_t {
        return self.fd;
    }

    fn id(self: Socket) posix.fd_t {
        return self.fd;
    }
};

const User = struct {
    number: u32,

    fn id(self: User) u32 {
        return self.number;
    }
};

fn getter(socket: *const Socket) void {
    const fd = socket.handle();
    std.log.debug("{}", .{fd});
}

fn sameMethodName(user: User, socket: Socket) void {
    const a = user.id();
    std.log.debug("{} {}", .{ a, socket.fd });
}

fn standardStreams(io: std.Io) !void {
    const out = std.Io.File.stdout();
    try out.writeStreamingAll(io, "a");
    const cwd = std.Io.Dir.cwd();
    try cwd.access(io, "a", .{});
}

fn wrappedSystemCall(old: posix.fd_t) !posix.fd_t {
    const rc = posix.system.dup(old);
    return switch (posix.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        else => error.Failed,
    };
}

fn localArena(gpa: Allocator) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const temp = state.allocator();
    const a = try temp.alloc(u8, 4);
    const b = try std.fmt.allocPrint(state.allocator(), "{s}", .{a});
    return b.len;
}

fn arenaParameter(arena: Allocator) !usize {
    const buf = try arena.alloc(u8, 4);
    return buf.len;
}

fn buildAllocator(b: *std.Build) !usize {
    const buf = try b.allocator.alloc(u8, 4);
    return buf.len;
}

fn fallbackIntoArena(arena: Allocator) !usize {
    var stack = std.heap.stackFallback(64, arena);
    const buf = try stack.get().alloc(u8, 4);
    return buf.len;
}

fn fixedBuffer() !usize {
    var storage: [64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const buf = try fixed.allocator().alloc(u8, 4);
    return buf.len;
}

fn getsArenaFromCaller(alloc: Allocator) !usize {
    const buf = try alloc.alloc(u8, 4);
    return buf.len;
}

fn callerWithArena(gpa: Allocator) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    return getsArenaFromCaller(state.allocator());
}

fn writtenPart(writer: *std.Io.Writer.Allocating) usize {
    const bytes = writer.written();
    return bytes.len;
}

fn viewOfBytes(gpa: Allocator) !*u64 {
    const bytes = try gpa.alignedAlloc(u8, .of(u64), 8);
    const value = std.mem.bytesAsValue(u64, bytes);
    return value;
}

fn pointerField(gpa: Allocator, self: *Table) !void {
    const bytes = try gpa.alignedAlloc(u8, .of(u64), 8);
    const other: Table = .{ .bytes = bytes.ptr };
    self.* = other;
}

const Table = struct { bytes: [*]align(8) u8 };

fn grownInLoop(gpa: Allocator, reader: *std.Io.Reader) ![]u8 {
    var buf = try gpa.alloc(u8, 4);
    errdefer gpa.free(buf);
    while (reader.takeByte()) |byte| {
        buf[buf.len - 1] = byte;
        buf = try gpa.realloc(buf, buf.len + 1);
    } else |_| {}
    return buf;
}

fn valueOfTryIsNoError(gpa: Allocator, exists: bool) ![]u8 {
    const path = try gpa.alloc(u8, 4);
    errdefer gpa.free(path);
    const legacy = try gpa.alloc(u8, 4);
    if (exists) {
        gpa.free(path);
        return legacy;
    }
    gpa.free(legacy);
    return path;
}

const OpenError = error{Empty};

fn namedErrorSet(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    const file = try dir.openFile(io, "a", .{});
    errdefer file.close(io);
    if (try file.length(io) == 0) return OpenError.Empty;
    return file;
}

fn freedInHandler(gpa: Allocator, source: *Socket) ![]u8 {
    const memory = try gpa.alloc(u8, 4);
    const filled = fill(source, memory) catch |err| {
        gpa.free(memory);
        return err;
    };
    return filled;
}

fn fill(_: *Socket, memory: []u8) ![]u8 {
    return memory;
}

fn allocatorOf(state: *std.heap.ArenaAllocator) Allocator {
    return state.allocator();
}

fn arenaFromFunction(gpa: Allocator) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const a = allocatorOf(&state);
    const buf = try a.alloc(u8, 4);
    return buf.len;
}

const Context = struct { gpa: Allocator };

fn arenaInLiteral(gpa: Allocator) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const context: Context = .{ .gpa = state.allocator() };
    const buf = try context.gpa.alloc(u8, 4);
    return buf.len;
}

fn arenaInBranch(gpa: Allocator, c: bool) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const a = if (c) state.allocator() else std.heap.page_allocator;
    const buf = try a.alloc(u8, 4);
    return buf.len;
}

fn arenaAssignedLater(gpa: Allocator) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    var a: Allocator = undefined;
    a = state.allocator();
    const buf = try a.alloc(u8, 4);
    return buf.len;
}

fn promotedArena(gpa: Allocator, saved: std.heap.ArenaAllocator.State) !usize {
    var state = saved.promote(gpa);
    const buf = try state.allocator().alloc(u8, 4);
    return buf.len;
}

fn arenaThroughTwoFunctions(gpa: Allocator) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    return firstFunction(state.allocator());
}

fn firstFunction(alloc: Allocator) !usize {
    return secondFunction(alloc);
}

fn secondFunction(alloc: Allocator) !usize {
    const buf = try alloc.alloc(u8, 4);
    return buf.len;
}

fn allocatorOfUnknownType(context: anytype) !usize {
    const buf = try context.scratch.allocator().alloc(u8, 4);
    return buf.len;
}

fn ownerOfStep(step: *std.Build.Step) !usize {
    const b = step.owner;
    const buf = try b.allocator.alloc(u8, 4);
    return buf.len;
}

const Client = struct {
    stream: ?std.Io.net.Stream,
    log: posix.fd_t,

    fn cached(self: *Client, address: std.Io.net.IpAddress) !std.Io.net.Stream {
        if (self.stream) |stream| return stream;
        const fd = try posix.socket(2, 1, 0);
        const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fd, .address = address } };
        self.stream = stream;
        return stream;
    }

    fn current(self: *Client) std.Io.net.Stream {
        return self.stream.?;
    }

    fn loggedCurrent(self: *Client) !std.Io.net.Stream {
        const fd = try posix.open("log", .{}, 0);
        defer posix.close(fd);
        const stream = self.current();
        return stream;
    }
};

fn sharedHandles(client: *Client, address: std.Io.net.IpAddress) !void {
    const a = try client.cached(address);
    const b = try client.loggedCurrent();
    std.log.debug("{} {}", .{ a, b });
}

const Visitor = struct {
    fn run(_: *const Visitor, alloc: Allocator) !usize {
        const buf = try alloc.alloc(u8, 4);
        return buf.len;
    }
};

fn arenaForUnknownReceiver(gpa: Allocator, visitors: anytype) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const visitor = visitors.get("a") orelse return 0;
    return visitor.run(state.allocator());
}

fn task(alloc: Allocator, n: usize) void {
    const buf = alloc.alloc(u8, n) catch return;
    buf[0] = 1;
}

fn arenaForThread(gpa: Allocator) !void {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const thread = try std.Thread.spawn(.{}, task, .{ state.allocator(), 4 });
    thread.join();
}

// CONFIG: {"use_widening": false}
// EXPECT: none

pub fn grown(gpa: std.mem.Allocator) !void {
    var buf = try gpa.alloc(u8, 4);
    defer gpa.free(buf);
    buf = try gpa.realloc(buf, 8);
    buf[0] = 1;
}

pub fn fromChosenAllocator(gpa: std.mem.Allocator, large: bool) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    var chosen = gpa;
    if (large) chosen = state.allocator();
    const buf = try chosen.alloc(u8, 4);
    return buf.len;
}
