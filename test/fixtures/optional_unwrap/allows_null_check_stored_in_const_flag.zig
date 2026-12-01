// A `const` flag that holds a null check guards the unwrap like the check itself.
// EXPECT: none
const S = struct {
    anim: ?u8 = null,

    pub fn viaIf(self: *S, row: usize) u8 {
        const on = self.anim != null and row == 0;
        if (on) {
            return self.anim.?;
        }
        return 0;
    }

    pub fn viaOperand(self: *S, row: usize) bool {
        const on = self.anim != null and row == 0;
        return on and self.anim.? == 1;
    }

    pub fn viaNegatedOperand(self: *S) bool {
        const missing = self.anim == null;
        return missing or self.anim.? == 1;
    }

    pub fn viaEarlyExit(self: *S, row: usize) u8 {
        const on = self.anim != null and row == 0;
        if (!on) return 0;
        return self.anim.?;
    }

    pub fn viaElse(self: *S) u8 {
        const missing = self.anim == null;
        return if (missing) 0 else self.anim.?;
    }

    pub fn viaTwoFlags(a: ?u8, b: ?u8) u8 {
        const has_a = a != null;
        const has_b = b != null;
        if (has_a and has_b) return a.? + b.?;
        return 0;
    }
};
