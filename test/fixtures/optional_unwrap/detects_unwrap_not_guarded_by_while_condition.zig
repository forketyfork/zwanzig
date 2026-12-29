// The condition of a `while` guards the body up to an assignment, and says nothing when only one
// of its operands decides it or when a `break` can leave the loop.
// EXPECT: line=20 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=30 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=41 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=52 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=63 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=74 rule=optional-unwrap message=forced optional unwrap
const Node = struct { next: ?*Node, value: u8 };

fn next() ?u8 {
    return null;
}

fn afterAssignmentInBody(p: ?u8) u8 {
    var x = p;
    var sum: u8 = 0;
    while (x != null) {
        x = next();
        sum +%= x.?;
    }
    return sum;
}

fn afterFieldAssignmentInBody(list: *Node) u8 {
    var sum: u8 = 0;
    while (list.next != null) {
        sum +%= list.next.?.value;
        list.next = list.next.?.next;
        sum +%= list.next.?.value;
    }
    return sum;
}

fn assignedInInnerLoop(p: ?u8) u8 {
    var x = p;
    var sum: u8 = 0;
    while (x != null) {
        for (0..3) |_| {
            // The second pass of the inner loop unwraps the value assigned below.
            sum +%= x.?;
            x = next();
        }
    }
    return sum;
}

fn eitherOperandKeepsTheLoopRunning(p: ?u8, limit: u8) u8 {
    var x = p;
    var sum: u8 = 0;
    while (x != null or sum < limit) {
        sum +%= x.?;
        x = next();
    }
    return sum;
}

fn afterLoopThatRunsWhileNotNull(p: ?u8) u8 {
    var x = p;
    while (x != null) {
        x = next();
    }
    return x.?;
}

fn afterLoopWithBreak(p: ?u8) u8 {
    var x = p;
    var tries: u8 = 0;
    while (x == null) {
        x = next();
        tries += 1;
        if (tries > 3) break;
    }
    return x.?;
}
