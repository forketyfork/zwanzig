// EXPECT: none
const help = "// zwanzig-disable-next-line: no-such-rule";
const example =
    \\// zwanzig-disable: no-such-rule
    \\const x = 1;
;
// See zwanzig-disable-next-line: no-such-rule in the documentation.
const mentioned = 2;
// zwanzig-disabled: no-such-rule
const longer_word = 3;
