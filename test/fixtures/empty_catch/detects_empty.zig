// EXPECT: line=9 col=13 end_col=18 rule=empty-catch-engine message=explain in a comment inside the block
// EXPECT: line=10 rule=empty-catch-engine
fn flush() error{Full}!void {
    return error.Full;
}

pub fn wake() void {
    // A comment above the statement says nothing about the handler.
    flush() catch {};
    flush() catch {}; // Nor does one behind it.
}
