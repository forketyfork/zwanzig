// An assignment to the optional between the flag and the unwrap voids the flag, also inside nested statements.
// EXPECT: line=12 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=20 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=30 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=39 rule=optional-unwrap message=forced optional unwrap
const S = struct {
    value: ?u8 = null,

    pub fn directAssignment(self: *S) u8 {
        const on = self.value != null;
        self.value = null;
        if (on) return self.value.?;
        return 0;
    }

    pub fn insideTheGuardedBranch(self: *S) u8 {
        const on = self.value != null;
        if (on) {
            self.value = null;
            return self.value.?;
        }
        return 0;
    }

    pub fn inEarlierBranch(self: *S, reset: bool) u8 {
        const on = self.value != null;
        if (reset) {
            self.value = null;
        }
        if (on) return self.value.?;
        return 0;
    }

    pub fn inLoop(self: *S, count: usize) u8 {
        const on = self.value != null;
        for (0..count) |_| {
            self.value = null;
        }
        if (on) return self.value.?;
        return 0;
    }
};
