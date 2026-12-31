// EXPECT: none
const S = struct { size: struct { inner: struct { width: ?u8 } } };

fn andOperand(s: S) bool {
    return s.size.inner.width != null and s.size.inner.width.? == 0;
}

fn orOperand(s: *const S) bool {
    return s.size.inner.width == null or s.size.inner.width.? == 0;
}

fn condition(s: S) u8 {
    if (s.size.inner.width != null and s.size.inner.width.? == 0) return 1;
    return 0;
}

fn loop(s: *S) void {
    while (s.size.inner.width != null and s.size.inner.width.? > 0) {
        s.size.inner.width.? -= 1;
    }
}
