// Locals in different functions that are initialized from each other by name. Local types are
// looked up by name in the whole file, so resolving `bytes` leads to `remaining` in `first` and
// back to `bytes`. This must not recurse forever.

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
