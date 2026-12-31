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

const Options = struct { size: ?usize = null };
const limit: ?usize = null;
const defaults: Options = .{};

// The compiler accepts these, and they panic.
fn nullConstant() usize {
    const v = limit.?;
    return v + defaults.size.?;
}

// A type leads to its declarations, which can be a `var`.
fn declarationOfType(p: anytype) u32 {
    const T = @typeInfo(@TypeOf(p)).pointer.child;
    const v = T.instance.?;
    return v;
}

fn runtimeIndex(comptime T: type, i: usize) usize {
    const v = @typeInfo(T).@"struct".field_attrs[i].@"align".?;
    return v;
}

var other: ?u8 = null;
fn escapedName() u8 {
    const v = @"\x6fther".?;
    return v;
}

fn quotedField(comptime T: type) u32 {
    var n: u32 = 0;
    inline for (@typeInfo(T).@"struct".fields) |field| {
        const v = field.@"type".instance.?;
        n += v;
    }
    return n;
}

fn runtimeElementAsIndex(comptime T: type, i: usize) usize {
    var n: usize = 0;
    inline for (.{ i, 0 }) |k| {
        const v = @typeInfo(T).@"struct".field_attrs[k].@"align".?;
        n += v;
    }
    return n;
}

// EXPECT: line=53 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=12 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=17 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=22 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=27 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=34 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=41 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=46 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=63 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=64 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=70 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=75 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=81 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=88 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=97 rule=optional-unwrap severity=warning message=forced optional unwrap
