// Locals in different functions that are initialized from each other by name. Each reference
// resolves to the declaration in its own function, so resolving `bytes` in `second` does not go
// to `remaining` in `first` and back.

fn first(bytes: []const u8) usize {
    var remaining = bytes;
    remaining = remaining[1..];
    return remaining.len;
}

fn second(buffer: []u8) *u8 {
    const remaining = buffer;
    const bytes = remaining;
    return &bytes[0];
}

// EXPECT: none
