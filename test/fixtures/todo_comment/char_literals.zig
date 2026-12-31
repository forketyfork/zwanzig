// EXPECT: line=4 rule=todo end_col=58 message=after slashes
// EXPECT: line=5 rule=todo message=after a double quote
// EXPECT: line=6 rule=todo message=after a single quote
const slashes = [_]u8{ '/', '/' }; // TODO: after slashes
const double_quote = '"'; // TODO: after a double quote
const single_quote = '\''; // TODO: after a single quote
const text = "'";
const more = "// TODO: in a string";
