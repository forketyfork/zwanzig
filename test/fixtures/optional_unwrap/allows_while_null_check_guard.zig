// The condition of a `while` holds where the code enters the body, and is false after a loop
// that has no `break`.
// EXPECT: none
const Node = struct { next: ?*Node, value: u8 };

fn next() ?u8 {
    return null;
}

fn untilAssigned(p: ?u8) u8 {
    var x = p;
    var sum: u8 = 0;
    while (x != null) {
        sum +%= x.?;
        x = next();
    }
    return sum;
}

fn neverAssigned(p: ?u8, limit: u8) u8 {
    var sum: u8 = 0;
    while (p != null) {
        sum +%= p.?;
        if (sum > limit) return sum;
    }
    return sum;
}

fn assignedFromItself(head: ?*Node) u8 {
    var current = head;
    var sum: u8 = 0;
    while (current != null) {
        sum +%= current.?.value;
        current = current.?.next;
    }
    return sum;
}

fn fieldInCondition(list: *Node) u8 {
    var sum: u8 = 0;
    while (list.next != null) {
        sum +%= list.next.?.value;
        list.next = list.next.?.next;
    }
    return sum;
}

fn withSecondCondition(p: ?u8, limit: u8) u8 {
    var x = p;
    var sum: u8 = 0;
    while (x != null and sum < limit) {
        sum +%= x.?;
        x = next();
    }
    return sum;
}

fn negatedCondition(p: ?u8) u8 {
    var x = p;
    var sum: u8 = 0;
    while (!(x == null)) {
        sum +%= x.?;
        x = next();
    }
    return sum;
}

fn assignedInContinueExpression(p: ?u8) u8 {
    var x = p;
    var sum: u8 = 0;
    while (x != null) : (x = next()) {
        sum +%= x.?;
    }
    return sum;
}

fn afterLoopThatWaitsForValue(p: ?u8) u8 {
    var x = p;
    while (x == null) {
        x = next();
    }
    return x.?;
}

fn inElseOfLoopThatWaitsForValue(p: ?u8) u8 {
    var x = p;
    while (x == null) {
        x = next();
    } else {
        return x.?;
    }
    return 0;
}
