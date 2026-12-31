// EXPECT: line=19 rule=identifier-style message=payload 'Item' should use snake_case
// EXPECT: line=20 rule=identifier-style message=payload 'Found' should use snake_case
// EXPECT: line=21 rule=identifier-style message=payload 'PATH' should use snake_case
// EXPECT: line=22 rule=identifier-style message=payload 'NextItem' should use snake_case
// EXPECT: line=24 rule=identifier-style message=payload 'Info' should use snake_case
// EXPECT: line=28 rule=identifier-style message=payload 'completionItem' should use snake_case
// A runtime loop or a runtime optional cannot bind a type.

const Lookup = struct {
    fn get(self: Lookup, name: []const u8) ?[]const u8 {
        _ = self;
        return name;
    }
};

pub fn run(comptime T: type, items: []const u8, maybe: ?u8, lookup: Lookup, iterator: anytype) void {
    var n: usize = 0;
    _ = &n;
    for (items) |Item| _ = Item;
    if (maybe) |Found| _ = Found;
    if (lookup.get("PATH")) |PATH| _ = PATH;
    while (iterator.next()) |NextItem| _ = NextItem;
    switch (@typeInfo(T)) {
        .int => |Info| _ = Info,
        else => {},
    }
    inline for (.{1}) |one| _ = one;
    inline for (iterator.items) |completionItem| _ = completionItem;
}
