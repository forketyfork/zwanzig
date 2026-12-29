// EXPECT: line=7 rule=todo message=after the literal
const text =
    \\// TODO: in a multiline string
    \\ text // TODO: in a multiline string
    \\ "open
    \\/* todo
; // TODO: after the literal
const next = 1;
