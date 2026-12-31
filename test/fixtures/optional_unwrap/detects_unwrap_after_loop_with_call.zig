// The call in the loop changes what the condition checks, or the loop would not end. So the path
// through the end of the loop is as good as any other.
// EXPECT: line=19 rule=optional-unwrap severity=warning
const Node = struct { value: u8 };
const List = struct {
    head: ?*Node,
    last: ?*Node,

    extern fn removeHead(self: *List) void;

    pub fn drain(self: *List, keep: bool) u8 {
        if (self.head == null or self.last == null) return 0;
        if (!keep) {
            while (self.head != null) {
                self.removeHead();
            }
            self.last = null;
        }
        const last = self.last.?;
        return last.value;
    }
};
