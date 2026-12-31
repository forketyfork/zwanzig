const std = @import("std");
// zwanzig-disable: unused-decl

// A method named `close` does not make its receiver a handle.

const Path = struct {
    len: u64,

    fn close(self: *Path) void {
        self.len += 2;
    }
};

const Session = struct {
    io: *Ring,
    count: u64,

    fn close(self: *Session) void {
        self.count = 0;
    }

    fn restart(self: *Session) u64 {
        self.close();
        self.count += 1;
        return self.count;
    }

    fn closeInRing(self: *Session, fd: i32) u64 {
        self.io.close(fd);
        return self.io.pending;
    }
};

const Ring = struct {
    pending: u64,

    fn close(self: *Ring, _: i32) void {
        self.pending += 1;
    }
};

fn drawing() u64 {
    var path: Path = .{ .len = 0 };
    path.close();
    return path.len;
}

fn closedTwice(path: *Path) void {
    path.close();
    path.close();
}

// EXPECT: none
