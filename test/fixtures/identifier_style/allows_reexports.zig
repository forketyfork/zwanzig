// EXPECT: none
// A re-export keeps the name of the declaration, which is checked where it is declared.
const c = @import("c");

pub const uint8_T = c.uint8_T;
pub const Elf_Symndx = c.Elf_Symndx;
pub const Sha3_256 = c.Sha3(256);
