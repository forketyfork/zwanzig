const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

const Holder = struct {
    text: []const u8,
    w: std.Io.File.Writer,
    fba: std.heap.FixedBufferAllocator,

    fn setText(self: *Holder, text: []const u8) void {
        self.text = std.mem.trim(u8, text, " ");
    }

    fn setBuf(self: *Holder, buf: []u8) void {
        self.fba = std.heap.FixedBufferAllocator.init(buf);
    }
};

const Socket = struct {
    fd: posix.fd_t,

    fn close(self: *Socket) void {
        posix.close(self.fd);
    }
};

const Raw = struct {
    fd: i32,

    fn deinit(self: *Raw) void {
        posix.close(self.fd);
    }

    fn take(self: *Raw, fd: i32) void {
        self.fd = fd;
    }
};

const Value = union(enum) { a: []u8, b: u8 };

fn freeBytes(allocator: Allocator, items: []u32) void {
    allocator.free(std.mem.sliceAsBytes(items));
}

fn storedView(allocator: Allocator, h: *Holder) !void {
    const s = try allocator.dupe(u8, "abc");
    h.setText(s);
}

fn storedInFixedBufferAllocator(allocator: Allocator, h: *Holder) !void {
    const s = try allocator.alloc(u8, 4);
    h.setBuf(s);
}

fn freedAsBytes(allocator: Allocator) !void {
    const s = try allocator.alloc(u32, 4);
    freeBytes(allocator, s);
}

fn ownerWithClose() !void {
    const fd = try posix.open("a", .{}, 0);
    var s: Socket = .{ .fd = fd };
    s.close();
}

fn ownerWithDeferredClose() !void {
    const fd = try posix.open("a", .{}, 0);
    var s: Socket = .{ .fd = fd };
    defer s.close();
}

fn bufferOfStoredWriter(allocator: Allocator, s: *Holder, file: std.Io.File, io: std.Io) !void {
    const buf = try allocator.alloc(u8, 4096);
    s.w = file.writer(io, buf);
}

fn bufferOfReturnedWriter(allocator: Allocator) !std.Io.Writer {
    const buf = try allocator.alloc(u8, 4096);
    return std.Io.Writer.fixed(buf);
}

fn returnedIterator(allocator: Allocator) !std.mem.TokenIterator(u8, .scalar) {
    const buf = try allocator.alloc(u8, 4096);
    return std.mem.tokenizeScalar(u8, buf, ' ');
}

fn returnedPartOfBuffer(allocator: Allocator, s: []const u8) ![]const u8 {
    const buf = try allocator.alloc(u8, 4096);
    return std.fmt.hexToBytes(buf, s);
}

fn freedByRawFree(allocator: Allocator) !void {
    const buf = try allocator.alloc(u8, 4);
    allocator.rawFree(buf, .@"1", @returnAddress());
}

fn freedByC(allocator: Allocator) !void {
    const buf = try allocator.alloc(u8, 4);
    std.c.free(buf.ptr);
}

fn addressAsUserData(allocator: Allocator, ring: *std.os.linux.IoUring) !void {
    const op = try allocator.create(u64);
    _ = try ring.nop(@intFromPtr(op));
}

fn publishedWithAtomicValue(allocator: Allocator, v: *std.atomic.Value(?*u64)) !void {
    const p = try allocator.create(u64);
    if (v.cmpxchgStrong(null, p, .acq_rel, .acquire) != null) allocator.destroy(p);
}

fn publishedWithBuiltin(allocator: Allocator, v: *?*u64) !void {
    const p = try allocator.create(u64);
    if (@cmpxchgStrong(?*u64, v, null, p, .acq_rel, .acquire) != null) allocator.destroy(p);
}

fn returnInsideReturnedSwitch(allocator: Allocator, c: u8) !*u64 {
    const p = try allocator.create(u64);
    return switch (c) {
        0 => return p,
        else => unreachable,
    };
}

fn destructured(allocator: Allocator) !void {
    const p = try allocator.create(u64);
    const q = try allocator.create(u64);
    const a, const b = .{ p, q };
    allocator.destroy(a);
    allocator.destroy(b);
}

fn freedThroughField(allocator: Allocator) !void {
    const x = try allocator.alloc(u8, 4);
    const h: Value = .{ .a = x };
    allocator.free(h.a);
}

fn freedThroughCapture(allocator: Allocator) !void {
    const x = try allocator.alloc(u8, 4);
    const u: Value = .{ .a = x };
    switch (u) {
        .a => |v| allocator.free(v),
        .b => {},
    }
}

fn descriptorInInteger() !void {
    const fd = try posix.open("a", .{}, 0);
    var s: Raw = .{ .fd = fd };
    s.deinit();
}

fn descriptorTakenByMethod(s: *Raw) !void {
    const fd = try posix.open("a", .{}, 0);
    s.take(fd);
}

// CONFIG: {"use_widening": false}
// EXPECT: none
