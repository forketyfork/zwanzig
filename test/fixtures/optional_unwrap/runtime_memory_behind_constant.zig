const App = struct {
    window: ?u32 = null,
    var shared: App = .{};
};
const Holder = struct { slot: *?u32 };
var global: ?u32 = null;
const app = &App.shared;
const holder: Holder = .{ .slot = &global };
extern "c" const symbol: ?*const u8;

fn constantPointer() u32 {
    const v = app.window.?;
    return v;
}

fn pointerInConstant() u32 {
    const v = holder.slot.*.?;
    return v;
}

fn comptimePointer(comptime self: *App) u32 {
    const v = self.window.?;
    return v;
}

fn comptimeType(comptime T: type) u32 {
    const v = T.current.?;
    return v;
}

fn tupleOfPointers() u32 {
    var n: u32 = 0;
    inline for (.{&global}) |p| {
        const v = p.*.?;
        n += v;
    }
    return n;
}

fn fieldByName() u32 {
    const v = @field(@This(), "global").?;
    return v;
}

fn externConstant() u8 {
    const p = symbol.?;
    return p.*;
}

const weak = @extern(?*const u8, .{ .name = "x", .linkage = .weak });
const alias = weak;
fn aliasOfWeakSymbol() u8 {
    const p = alias.?;
    return p.*;
}

// EXPECT: line=53 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=12 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=17 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=22 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=27 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=34 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=41 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=46 rule=optional-unwrap severity=warning message=forced optional unwrap
