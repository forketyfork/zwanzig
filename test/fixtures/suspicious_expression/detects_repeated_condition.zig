fn kind(x: u32, ready: bool) u32 {
    if (x == 1) return 1 else if (x == 2) return 2 else if (x == 1) return 3;
    if (ready) {
        return 4;
    } else if (x > 7) {
        return 5;
    } else if (ready) {
        return 6;
    }
    return 0;
}

fn captured(p: ?u32) u32 {
    return if (p) |x| x else if (p) |x| x + 1 else 0;
}

// EXPECT: line=2 col=61 end_col=67 rule=suspicious-expression severity=warning message=repeats an earlier one
// EXPECT: line=7 rule=suspicious-expression severity=warning message=repeats an earlier one
// EXPECT: line=14 rule=suspicious-expression severity=warning message=repeats an earlier one
