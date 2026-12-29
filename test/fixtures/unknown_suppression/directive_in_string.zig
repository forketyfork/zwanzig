// EXPECT: none
const help = "// zwanzig-disable-next-line: no-such-rule";
const example =
    \\// zwanzig-disable: no-such-rule
    \\const x = 1;
;
/// zwanzig-disable-next-line: no-such-rule
const documented = 1;
// See zwanzig-disable-next-line: no-such-rule in the documentation.
const mentioned = 2;
