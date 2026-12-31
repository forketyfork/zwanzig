const S = struct { cached: ?u32 = null };

fn guardAfterLimit(self: *S, out: []u32) *u32 {
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    if (self.cached == null) {
        self.cached = 1;
    }
    return &self.cached.?;
}

fn assignmentAfterLimit(self: *S, out: []u32) *u32 {
    if (self.cached == null) {
        self.cached = 1;
    }
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    out[0] = 0;
    self.cached = next();
    return &self.cached.?;
}

fn next() ?u32 {
    return null;
}

// EXPECT: line=145 rule=optional-unwrap severity=warning message=forced optional unwrap
