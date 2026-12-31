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

fn Storage(comptime borrowed: bool) type {
    if (borrowed) return struct { bytes: []u8 };
    return struct { len: usize };
}

fn borrow(bytes: []u8) Storage(true) {
    return .{ .bytes = bytes };
}

fn genericTypeWithTwoReturns() Storage(true) {
    var buf: [8]u8 = undefined;
    return borrow(&buf);
}

fn pointerToHolderInLocal() []u8 {
    var buf: [8]u8 = undefined;
    var holder: Holder = .{ .items = &buf, .n = 0 };
    const p = &holder;
    return itemsOf(p);
}

fn typedPointerToHolder() []u8 {
    var buf: [8]u8 = undefined;
    var holder: Holder = .{ .items = &buf, .n = 0 };
    const p: *Holder = &holder;
    return itemsOf(p);
}

fn rawOfAny(bytes: anytype) [*]u8 {
    return bytes.ptr;
}

fn manyPointerOfArray() [*]u8 {
    var buf: [8]u8 = undefined;
    return rawOfAny(&buf);
}

fn manyPointerOfSliceLocal() [*]u8 {
    var buf: [8]u8 = undefined;
    const bytes: []u8 = &buf;
    return rawOfAny(bytes);
}

fn manyPointerOfInferredSlice() [*]u8 {
    var buf: [8]u8 = undefined;
    const bytes = buf[0..];
    return rawOfAny(bytes);
}

fn rawItems(holder: *Holder) [*]u8 {
    return holder.items.ptr;
}

fn manyPointerOfField() [*]u8 {
    var buf: [8]u8 = undefined;
    var holder: Holder = .{ .items = &buf, .n = 0 };
    return rawItems(&holder);
}

fn WrappedStorage(comptime borrowed: bool) type {
    return Storage(borrowed);
}

fn wrappedGenericType() WrappedStorage(true) {
    var buf: [8]u8 = undefined;
    return .{ .bytes = &buf };
}

fn Data(comptime borrowed: bool) type {
    if (borrowed) return struct { data: []u8 };
    return struct { data: usize };
}

fn fieldOfOneOfTwoTypes() Data(true) {
    var buf: [8]u8 = undefined;
    const result: Data(true) = .{ .data = &buf };
    return result;
}

fn pointerInFieldOfLocal() []u8 {
    var buf: [8]u8 = undefined;
    var holder: Holder = .{ .items = &buf, .n = 0 };
    const outer = .{ .inner = &holder };
    return itemsOf(outer.inner);
}

fn storedThroughPointer() []u8 {
    var buf: [8]u8 = undefined;
    var holder: Holder = .{ .items = "", .n = 0 };
    const p = &holder;
    p.items = &buf;
    return p.items;
}

fn storedThroughCopiedPointer() []u8 {
    var buf: [8]u8 = undefined;
    var holder: Holder = .{ .items = "", .n = 0 };
    const p = &holder;
    const q = p;
    q.items = &buf;
    return itemsOf(q);
}

fn castPointerArgument() []u8 {
    var buf: [8]u8 = undefined;
    var holder: Holder = .{ .items = &buf, .n = 0 };
    return itemsOf(@as(*Holder, &holder));
}

fn manyPointerOfArrayPointer() [*]u8 {
    var buf: [8]u8 = undefined;
    const bytes: *[8]u8 = &buf;
    return rawOfAny(bytes);
}

const Parsed = struct { event: ?[]u8, rest: usize };

fn parse(bytes: []u8) !Parsed {
    return .{ .event = bytes, .rest = 0 };
}

fn fieldOfCallResult() !?[]u8 {
    var buf: [8]u8 = undefined;
    return (try parse(&buf)).event;
}

// EXPECT: line=32 rule=stack-escape-engine severity=error
// EXPECT: line=37 rule=stack-escape-engine severity=error
// EXPECT: line=43 rule=stack-escape-engine severity=error
// EXPECT: line=48 rule=stack-escape-engine severity=error
// EXPECT: line=53 rule=stack-escape-engine severity=error
// EXPECT: line=58 rule=stack-escape-engine severity=error
// EXPECT: line=72 rule=stack-escape-engine severity=error
// EXPECT: line=79 rule=stack-escape-engine severity=error
// EXPECT: line=86 rule=stack-escape-engine severity=error
// EXPECT: line=95 rule=stack-escape-engine severity=error
// EXPECT: line=101 rule=stack-escape-engine severity=error
// EXPECT: line=107 rule=stack-escape-engine severity=error
// EXPECT: line=117 rule=stack-escape-engine severity=error
// EXPECT: line=126 rule=stack-escape-engine severity=error
// EXPECT: line=137 rule=stack-escape-engine severity=error
// EXPECT: line=144 rule=stack-escape-engine severity=error
// EXPECT: line=152 rule=stack-escape-engine severity=error
// EXPECT: line=161 rule=stack-escape-engine severity=error
// EXPECT: line=167 rule=stack-escape-engine severity=error
// EXPECT: line=173 rule=stack-escape-engine severity=error
// EXPECT: line=184 rule=stack-escape-engine severity=error
