// An assignment to another field, or to a variable that only shares a name prefix, keeps the
// null check on a field.
// EXPECT: none
const Inner = struct { value: ?u8 };
const Box = struct { value: ?u8, inner: Inner };

fn siblingField(first: Box, second: Box) u8 {
    var box = first;
    if (box.value == null) return 0;
    box.inner = second.inner;
    return box.value.?;
}

fn fieldBelowTheCheckedOne(first: Box) u8 {
    var box = first;
    if (box.inner.value == null) return 0;
    box.value = null;
    return box.inner.value.?;
}

fn otherVariable(first: Box, second: Box) u8 {
    const box = first;
    var box2 = first;
    if (box.value == null) return 0;
    box2 = second;
    return box.value.? + (box2.value orelse 0);
}

fn baseAssignedBeforeTheCheck(first: Box, second: Box) u8 {
    var box = first;
    box = second;
    if (box.value == null) return 0;
    return box.value.?;
}

fn baseAssignedAndReturned(first: Box, second: Box, reset: bool) u8 {
    var box = first;
    if (box.value == null) return 0;
    if (reset) {
        box = second;
        return 0;
    }
    return box.value.?;
}
