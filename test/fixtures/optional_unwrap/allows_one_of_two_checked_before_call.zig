// One of the two is not null. A call between the check and the unwrap can change that, and nothing
// shows that it does: a path where the checked optional is null later is no evidence.
// EXPECT: none
extern fn log() void;
const N = struct { next: ?*N, v: u8 };
const M = struct {
    l: ?*N,
    r: ?*N,
    out: u8,
    pub fn inOrelse(self: *const M) u8 {
        if (self.l == null and self.r == null) return 0;
        log();
        const n = self.l orelse self.r.?;
        return n.v;
    }

    pub fn inElse(self: *const M) u8 {
        if (self.l == null and self.r == null) return 0;
        log();
        if (self.l) |l| {
            return l.v;
        } else {
            const n = self.r.?;
            return n.v;
        }
    }

    pub fn inThen(self: *const M) u8 {
        if (self.l != null or self.r != null) {
            log();
            const n = self.l orelse self.r.?;
            return n.v;
        }
        return 0;
    }

    pub fn inLoop(self: *M) u8 {
        var sum: u8 = 0;
        while (self.l != null or self.r != null) {
            log();
            if (self.l) |l| {
                sum += l.v;
                self.l = l.next;
                continue;
            }
            const n = self.r.?;
            sum += n.v;
            self.r = n.next;
        }
        return sum;
    }

    pub fn afterPointerWrite(self: *const M, out: *u8) u8 {
        if (self.l == null and self.r == null) return 0;
        out.* = 5;
        const n = self.l orelse self.r.?;
        return n.v;
    }

    pub fn checkedAgain(self: *const M) u8 {
        if (self.l == null) return 0;
        log();
        if (self.l != null) log();
        const n = self.l.?;
        return n.v;
    }

    pub fn otherAfterCheck(self: *const M) u8 {
        if (self.l == null or self.r == null) return 0;
        log();
        var sum: u8 = 0;
        if (self.l) |l| sum += l.v;
        const n = self.r.?;
        return n.v + sum;
    }

    pub fn onlyOneChecked(self: *const M) u8 {
        if (self.l == null) return 0;
        log();
        const n = self.l orelse self.r.?;
        return n.v;
    }
};
