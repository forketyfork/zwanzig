const library = @import("library.zig");
const Node = library.Node;

count: u32 = 0,

pub fn heapField(gpa: library.Allocator) !*u32 {
    const node = try Node.create(gpa);
    return &node.base;
}

pub fn arrayElement(seed: u8) *const u8 {
    const buffer = library.makeBuffer(seed);
    return &buffer[0];
}

pub fn aliasedSlice() library.Bytes {
    var buf: library.Buffer = undefined;
    return buf[0..];
}

pub fn copy(gpa: library.Allocator) !library.Bytes {
    var buf: library.Buffer = undefined;
    return gpa.dupe(u8, &buf);
}

pub fn roundTrip() void {
    library.root().touch();
}

fn touch(self: @This()) void {
    _ = self;
}

pub fn viewFromHelper() []u8 {
    var buf: library.Buffer = undefined;
    return library.head(&buf);
}

pub fn scalarsFromHelper() @TypeOf(library.settingsOf(undefined)) {
    var owner: struct { settings: library.Settings } = undefined;
    return library.settingsOf(&owner);
}
