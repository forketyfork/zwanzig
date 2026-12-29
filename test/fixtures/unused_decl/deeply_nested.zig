// EXPECT: line=5 col=15 rule=unused-decl severity=warning message=Declaration 'unused_inner' is never used
// EXPECT: line=9 col=11 rule=unused-decl severity=warning message=Declaration 'unused_outer' is never used
const outer = struct {
    const inner = struct {
        const unused_inner = 1;
        const used_inner = 2;
    };

    const unused_outer = inner.used_inner;

    pub fn get() i32 {
        return inner.used_inner;
    }
};

pub fn main() void {
    _ = outer.get();
}
