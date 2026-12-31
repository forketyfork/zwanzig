// EXPECT: line=15 rule=identifier-style message=constant 'Primary' should use snake_case
// EXPECT: line=16 rule=identifier-style message=constant 'Wide' should use snake_case
// EXPECT: line=17 rule=identifier-style message=constant 'Made' should use snake_case
// The declarations tell that each of these is a value, although the name of what it refers to
// is TitleCase.
const Color = enum { Red, Green };
const Size = struct { Width: u32 };
const size: Size = .{ .Width = 1 };

fn make() u32 {
    return 1;
}

pub fn run() void {
    const Primary = Color.Red;
    const Wide = size.Width;
    const Made = make();
    _ = .{ Primary, Wide, Made };
}
