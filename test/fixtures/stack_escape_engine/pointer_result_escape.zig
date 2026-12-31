// A type that holds a pointer somewhere keeps the origin of what the called function returns.
const Holder = struct { items: []u8, n: usize };
const Choice = union(enum) { bytes: []u8, none };
const Maybe = struct { bytes: ?[]u8 };

fn id(p: *u32) *u32 {
    return p;
}

fn self(p: anytype) @TypeOf(p) {
    return p;
}

fn itemsOf(holder: anytype) []u8 {
    return holder.items;
}

fn rawOf(bytes: []u8) [*]u8 {
    return bytes.ptr;
}

fn choose(bytes: []u8) Choice {
    return .{ .bytes = bytes };
}

fn maybe(bytes: []u8) error{Bad}!Maybe {
    return .{ .bytes = bytes };
}

fn pointer() *u32 {
    var x: u32 = 0;
    return id(&x);
}

fn pointerThroughAnytype() *u32 {
    var x: u32 = 0;
    return self(&x);
}

fn sliceInField() []u8 {
    var buf: [8]u8 = undefined;
    var holder: Holder = .{ .items = &buf, .n = 0 };
    return itemsOf(&holder);
}

fn manyPointer() [*]u8 {
    var buf: [8]u8 = undefined;
    return rawOf(&buf);
}

fn unionPayload() Choice {
    var buf: [8]u8 = undefined;
    return choose(&buf);
}

fn optionalField() !Maybe {
    var buf: [8]u8 = undefined;
    return maybe(&buf);
}

// EXPECT: line=32 rule=stack-escape-engine severity=error
// EXPECT: line=37 rule=stack-escape-engine severity=error
// EXPECT: line=43 rule=stack-escape-engine severity=error
// EXPECT: line=48 rule=stack-escape-engine severity=error
// EXPECT: line=53 rule=stack-escape-engine severity=error
// EXPECT: line=58 rule=stack-escape-engine severity=error
