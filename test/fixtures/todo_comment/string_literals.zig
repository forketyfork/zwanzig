// EXPECT: line=8 rule=todo message=after a string
// EXPECT: line=9 rule=todo message=after an escaped quote
// EXPECT: line=12 rule=todo message=after the literals
const glob = "src/**";
const name = "todo";
const url = "http://todo/y";
const text = "// TODO: in a string";
const fine = "http://x/y"; // TODO: after a string
const escaped = "a\"// TODO: in a string"; // TODO: after an escaped quote
const closed = "*/";
const @"// TODO: in an identifier" = 1;
const last = "\\"; // TODO: after the literals
