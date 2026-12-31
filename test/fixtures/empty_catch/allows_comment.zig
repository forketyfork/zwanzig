// EXPECT: none
// A comment in the block gives the reason (#322).
fn flush() error{Full}!void {
    return error.Full;
}

const at_file_scope = flush() catch {
    // The buffer is empty before the first write.
};

pub fn wake() void {
    flush() catch {
        // The reader polls again after a second, so a lost wakeup is harmless.
    };
}
