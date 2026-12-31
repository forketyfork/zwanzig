// A path where a checked optional is null after a call still reports what no check covers.
// EXPECT: line=16 rule=optional-unwrap severity=warning
// EXPECT: line=26 rule=optional-unwrap severity=warning
// EXPECT: line=34 rule=optional-unwrap severity=warning
const std = @import("std");
extern fn log() void;
const N = struct { next: ?*N, v: u8 };
const M = struct {
    l: ?*N,
    r: ?*N,
    out: u8,
    pub fn neverChecked(self: *const M) u8 {
        if (self.l == null) return 0;
        log();
        if (self.l == null) {
            const n = self.r.?;
            return n.v;
        }
        return 1;
    }

    pub fn assertedNull(self: *M) u8 {
        if (self.l == null) return 0;
        log();
        std.debug.assert(self.l == null);
        const n = self.r.?;
        return n.v;
    }

    pub fn nullInOnePath(self: *M, c: bool) u8 {
        if (self.l == null or self.r == null) return 0;
        log();
        if (c) self.r = null;
        const n = self.r.?;
        return n.v;
    }
};
