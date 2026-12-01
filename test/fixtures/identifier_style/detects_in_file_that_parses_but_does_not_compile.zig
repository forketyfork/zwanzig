// EXPECT: line=5 rule=identifier-style
// EXPECT: line=6 rule=identifier-style
// The file parses and the compiler rejects it. The syntax tree gives the declaration kinds, so
// the rule reports a misnamed type and a misnamed function as in a file that compiles.
const my_type = struct { value: u8 };
pub fn BadName() u8 {
    const unused: u8 = undefinedIdentifier;
    return missing_decl;
}
const duplicate = 1;
const duplicate = 2;
