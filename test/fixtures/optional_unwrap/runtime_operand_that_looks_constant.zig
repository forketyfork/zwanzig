const dep = @import("dep");
const Config = struct {
    var current: ?u8 = null;
};
var global: ?u8 = null;

fn containerVar() u8 {
    const v = Config.current.?;
    return v;
}

fn globalVar() u8 {
    const v = global.?;
    return v;
}

fn copyOfContainerVar() u8 {
    const c = Config.current;
    const v = c.?;
    return v;
}

// The declaration is not visible, so it may be a `var`.
fn packageMember() u8 {
    const state = dep.state;
    const v = state.current.?;
    return v;
}

// A C function, although its name looks like the one of a type function.
fn foreignCall() *u8 {
    const h = dep.GetModuleHandleW("a").?;
    return h;
}

// A weak symbol can be missing at run time.
fn weakSymbol() *u8 {
    const p = @extern(*u8, .{ .name = "x", .linkage = .weak });
    const v = p.?;
    return v;
}

// EXPECT: line=8 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=13 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=19 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=26 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=32 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=39 rule=optional-unwrap severity=warning message=forced optional unwrap
