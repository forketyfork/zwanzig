const Kind = enum { a, b };
const Failure = error{ A, B };
const N = struct { kind: Kind, opt: ?u32, next: ?*N, err: anyerror, failure: Failure };

fn compare(n: N, T: type) bool {
    if (n.kind != n.kind) return true;
    if (n.opt == n.opt) return true;
    if (n.next == n.next) return true;
    if (n.err == n.err) return true;
    if (n.failure == n.failure) return true;
    return T == T;
}

fn nested(a: bool, b: bool, x: u8) bool {
    if (b and (a and a)) return true;
    return a or (x != 1 or x != 2);
}

// EXPECT: line=6 rule=suspicious-expression severity=warning message=both operands of '!='
// EXPECT: line=7 rule=suspicious-expression severity=warning message=both operands of '=='
// EXPECT: line=8 rule=suspicious-expression severity=warning message=both operands of '=='
// EXPECT: line=9 rule=suspicious-expression severity=warning message=both operands of '=='
// EXPECT: line=10 rule=suspicious-expression severity=warning message=both operands of '=='
// EXPECT: line=11 rule=suspicious-expression severity=warning message=both operands of '=='
// EXPECT: line=15 rule=suspicious-expression severity=warning message=repeats an earlier operand
// EXPECT: line=16 rule=suspicious-expression severity=warning message=always true
