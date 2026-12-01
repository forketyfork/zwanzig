// EXPECT: none
// Locals whose type the file declares, through a function of a nested container type, `@as`,
// `catch`, a file-scope function or `@This()`, hold pointers. A field or element reached
// through them lies outside the frame. So does an element of a call result whose type is
// declared in another file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Registry = @This();

graph: *Graph,

pub const Graph = struct {
    arena: Allocator,
};

const Conn = struct { id: u32 };

pub const Connection = struct {
    pub const Plain = struct {
        connection: Conn,

        fn create(gpa: Allocator) error{OutOfMemory}!*Plain {
            return gpa.create(Plain);
        }
    };
};

const Dirent = extern struct { reclen: u16, namlen: u8, name: [16]u8 };

const Entry = struct { name: []const u8 };

const Iterator = struct {
    buf: [64]u8,
    index: usize,

    fn next(self: *Iterator) Entry {
        const entry = @as(*align(1) Dirent, @ptrCast(&self.buf[self.index]));
        const name = @as([*]u8, @ptrCast(&entry.name))[0..entry.namlen];
        return .{ .name = name };
    }
};

fn heapConn(gpa: Allocator) error{OutOfMemory}!*Conn {
    return gpa.create(Conn);
}

fn tryNestedTypeFunction(gpa: Allocator) !*Conn {
    const pc = try Connection.Plain.create(gpa);
    return &pc.connection;
}

fn catchNestedTypeFunction(gpa: Allocator) *Conn {
    const pc = Connection.Plain.create(gpa) catch unreachable;
    return &pc.connection;
}

fn fileScopeFunction(gpa: Allocator) !*u32 {
    const conn = try heapConn(gpa);
    return &conn.id;
}

fn arenaThroughThisField(b: *Registry) *Conn {
    const graph = b.graph;
    const arena = graph.arena;
    const plain = arena.create(Connection.Plain) catch @panic("OOM");
    plain.* = .{ .connection = .{ .id = 1 } };
    return &plain.connection;
}

fn elementOfCallResult(list: std.ArrayList(u32), i: usize) *u32 {
    const items = list.allocatedSlice();
    return &items[i];
}

fn elementOfTryCallResult(gpa: Allocator, i: usize) !*u8 {
    const bytes = try gpa.dupe(u8, "abc");
    return &bytes[i];
}

fn catchSwitchOfReturns(gpa: Allocator) error{ OutOfMemory, Failed }!*Conn {
    const pc = Connection.Plain.create(gpa) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
    };
    return &pc.connection;
}

fn catchIfOfReturns(gpa: Allocator, strict: bool) error{ OutOfMemory, Failed }!*Conn {
    const pc = Connection.Plain.create(gpa) catch if (strict) return error.Failed else unreachable;
    return &pc.connection;
}
