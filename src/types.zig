//! Facade for the type information read from the syntax tree (`src/types/`).

const decl_index = @import("types/decl_index.zig");

pub const TypeInfo = decl_index.TypeInfo;
pub const DeclInfo = decl_index.DeclInfo;
pub const DeclIndexError = decl_index.DeclIndexError;
pub const DeclIndex = decl_index.DeclIndex;
