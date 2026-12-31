const std = @import("std");
const ParseFailure = @import("parse_failure.zig").ParseFailure;
const syntax = @import("syntax.zig");
const diagnostic = @import("diagnostic.zig");
const types_mod = @import("types.zig");
const bindings_mod = @import("bindings.zig");
const semantic_types = @import("semantic/types.zig");
const ArenaParams = @import("semantic/acquisitions.zig").ArenaParams;
const unseen_writes = @import("semantic/unseen_writes.zig");
const Project = @import("semantic/project.zig").Project;
const log = std.log.scoped(.source);

pub const Location = diagnostic.Location;
pub const SourceRange = diagnostic.SourceRange;
pub const LocationMapper = diagnostic.LocationMapper;
pub const DeclIndex = types_mod.DeclIndex;
pub const TypeInfo = types_mod.TypeInfo;
pub const DeclInfo = types_mod.DeclInfo;
pub const Bindings = bindings_mod.Bindings;

pub const Source = struct {
    allocator: std.mem.Allocator,
    file_path: []const u8,
    content: [:0]const u8,
    /// The config file of the run, for the options of a rule. Null without one.
    config: ?*const @import("config.zig").Config = null,

    cached_syntax: ?syntax.Syntax = null,
    cached_location_mapper: ?LocationMapper = null,
    cached_decl_index: ?DeclIndex = null,
    decl_index_load_attempted: bool = false,
    cached_bindings: ?Bindings = null,
    cached_semantics: ?semantic_types.File = null,
    cached_arena_params: ?ArenaParams = null,
    cached_address_taken: ?unseen_writes.AddressTaken = null,
    /// The files that are analyzed together with this one; its imports resolve among them.
    project: ?*Project = null,

    pub fn init(allocator: std.mem.Allocator, file_path: []const u8, content: [:0]const u8) Source {
        return Source{
            .allocator = allocator,
            .file_path = file_path,
            .content = content,
            .cached_location_mapper = null,
            .cached_decl_index = null,
            .decl_index_load_attempted = false,
        };
    }

    pub fn deinit(self: *Source) void {
        if (self.cached_syntax) |*cached| {
            cached.tree.deinit(self.allocator);
        }
        if (self.cached_location_mapper) |*mapper| {
            mapper.deinit();
        }
        if (self.cached_decl_index) |*decl_index| {
            decl_index.deinit();
        }
        if (self.cached_arena_params) |*cached| {
            cached.deinit(self.allocator);
        }
        if (self.cached_address_taken) |*cached| {
            cached.deinit(self.allocator);
        }
        if (self.cached_semantics) |*cached| {
            cached.deinit(self.allocator);
        }
        if (self.cached_bindings) |*cached| {
            cached.deinit();
        }
    }

    pub fn getContent(self: *const Source) []const u8 {
        return self.content;
    }

    pub fn getFilePath(self: *const Source) []const u8 {
        return self.file_path;
    }

    pub fn tokens(self: *Source) !std.zig.Ast.TokenList.Slice {
        const ast_result = try self.ast();
        return ast_result.tokens;
    }

    pub fn ast(self: *Source) !*const std.zig.Ast {
        if (self.cached_syntax == null) {
            self.cached_syntax = try syntax.parse(self.allocator, self.content);
        }
        return &self.cached_syntax.?.tree;
    }

    /// Why the file does not have a complete syntax tree, or null when it has one.
    pub fn parseFailure(self: *Source, allocator: std.mem.Allocator) std.mem.Allocator.Error!?ParseFailure {
        const tree = try self.ast();
        const cached = self.cached_syntax orelse unreachable;
        if (cached.too_deep_at) |token| return try ParseFailure.tooDeep(allocator, self.file_path, tree, token);
        return ParseFailure.fromTree(allocator, self.file_path, tree);
    }

    /// The name bindings of the file: what each identifier refers to. They are built on the
    /// first call and shared by every rule and checker that runs on this source.
    pub fn bindings(self: *Source) std.mem.Allocator.Error!*const Bindings {
        if (self.cached_bindings == null) {
            const tree = try self.ast();
            self.cached_bindings = try Bindings.init(self.allocator, tree);
        }
        return &self.cached_bindings.?;
    }

    /// The variables of the file that code can change through a pointer; see
    /// `semantic/unseen_writes.zig`. Shared like the bindings.
    pub fn addressTaken(self: *Source) std.mem.Allocator.Error!*const unseen_writes.AddressTaken {
        if (self.cached_address_taken == null) {
            self.cached_address_taken = try .init(self.allocator, try self.semantics());
        }
        return &self.cached_address_taken.?;
    }

    /// The declared types of the file; see `semantic/types.zig`. Like the bindings, they are
    /// shared by every rule and checker that runs on this source.
    pub fn semantics(self: *Source) std.mem.Allocator.Error!*const semantic_types.File {
        if (self.cached_semantics == null) {
            const location = if (self.project) |project| project.locate(self.file_path) else null;
            self.cached_semantics = try .init(self.allocator, try self.ast(), try self.bindings(), location);
        }
        return &self.cached_semantics.?;
    }

    /// The parameters of the file that get an arena; see `semantic/acquisitions.zig`.
    pub fn arenaParams(self: *Source) std.mem.Allocator.Error!*const ArenaParams {
        if (self.cached_arena_params == null) {
            self.cached_arena_params = try .init(self.allocator, try self.semantics());
        }
        return &self.cached_arena_params.?;
    }

    pub fn locationMapper(self: *Source) !*const LocationMapper {
        if (self.cached_location_mapper == null) {
            self.cached_location_mapper = try LocationMapper.init(self.allocator, self.content);
        }
        return &self.cached_location_mapper.?;
    }

    pub fn byteToLocation(self: *Source, byte_offset: usize) !Location {
        const mapper = try self.locationMapper();
        return mapper.byteToLocation(byte_offset);
    }

    pub fn byteRangeToSourceRange(self: *Source, start_byte: usize, end_byte: usize) !SourceRange {
        const mapper = try self.locationMapper();
        return mapper.byteRangeToSourceRange(start_byte, end_byte);
    }

    /// The range of a token.
    pub fn tokenRange(self: *Source, token: std.zig.Ast.TokenIndex) !SourceRange {
        return self.tokensRange(token, token);
    }

    /// The range from the first token of a node to its last.
    pub fn nodeRange(self: *Source, node: std.zig.Ast.Node.Index) !SourceRange {
        const tree = try self.ast();
        return self.tokensRange(tree.firstToken(node), tree.lastToken(node));
    }

    /// The range of `node` for a finding at `token`, one of its tokens: from the first token
    /// of the node on the line of `token`, so that the finding stays on that line.
    pub fn nodeRangeOnLine(self: *Source, node: std.zig.Ast.Node.Index, token: std.zig.Ast.TokenIndex) !SourceRange {
        const tree = try self.ast();
        const line = (try self.tokenRange(token)).start.line;
        var first = tree.firstToken(node);
        while (first < token and (try self.tokenRange(first)).start.line < line) first += 1;
        return self.tokensRange(first, tree.lastToken(node));
    }

    /// The range of a finding that is known by one token only. The `(` of a call says nothing
    /// by itself, so it stands for the call; every other token stands for itself.
    pub fn rangeAtToken(self: *Source, token: std.zig.Ast.TokenIndex) !SourceRange {
        const tree = try self.ast();
        if (token >= tree.tokens.len) return error.TokenOutsideOfFile;
        if (tree.tokens.items(.tag)[token] == .l_paren) {
            for (tree.nodes.items(.main_token), 0..) |main_token, index| {
                if (main_token != token) continue;
                const node: std.zig.Ast.Node.Index = @enumFromInt(index);
                var buffer: [1]std.zig.Ast.Node.Index = undefined;
                if (tree.fullCall(&buffer, node) != null) return self.nodeRangeOnLine(node, token);
            }
        }
        return self.tokenRange(token);
    }

    /// The range from the first byte of token `first` to the last byte of token `last`.
    pub fn tokensRange(self: *Source, first: std.zig.Ast.TokenIndex, last: std.zig.Ast.TokenIndex) !SourceRange {
        const tree = try self.ast();
        if (first >= tree.tokens.len or last >= tree.tokens.len) return error.TokenOutsideOfFile;
        return self.byteRangeToSourceRange(tree.tokens.items(.start)[first], tokenEnd(tree, last));
    }

    /// The offset after the last byte of a token. The line ending that the token of a
    /// multiline string line can hold is not a part of it.
    fn tokenEnd(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) usize {
        const text = tree.tokenSlice(token);
        var length = text.len;
        while (length > 0 and (text[length - 1] == '\n' or text[length - 1] == '\r')) length -= 1;
        return tree.tokens.items(.start)[token] + length;
    }

    // =========================================================================
    // Type Information API (DeclIndex)
    // =========================================================================

    /// The index of this source's root declarations and their syntactic type information.
    /// It is built on the first call and cached. Returns null if the source has syntax
    /// errors, including syntax this binary's embedded Zig parser does not support.
    pub fn declIndex(self: *Source) ?*const DeclIndex {
        if (!self.decl_index_load_attempted) {
            self.decl_index_load_attempted = true;
            self.loadDeclIndex();
        }
        if (self.cached_decl_index) |*decl_index| {
            return decl_index;
        }
        return null;
    }

    /// Builds the declaration index (internal use).
    fn loadDeclIndex(self: *Source) void {
        var decl_index = DeclIndex.init(self.allocator);
        decl_index.loadFromSource(self) catch |err| {
            // Expected for files with parse errors or syntax this binary's
            // embedded Zig parser does not support; typed analysis is
            // disabled for this file and AST/token rules still run.
            log.debug("declaration index unavailable for {s}: {s}", .{ self.file_path, @errorName(err) });
            decl_index.deinit();
            return;
        };
        self.cached_decl_index = decl_index;
    }

    /// Check if type information is available for this source.
    pub fn hasTypeInfo(self: *Source) bool {
        return self.declIndex() != null;
    }

    /// Find type information for a declaration by name.
    /// Returns null if type information is not available or the declaration is not found.
    pub fn findDeclType(self: *Source, name: []const u8) ?TypeInfo {
        const decl_index = self.declIndex() orelse return null;
        const decl = decl_index.findDeclByName(name) orelse return null;
        return decl.type_info;
    }

    /// Find full declaration information by name.
    /// Returns null if type information is not available or the declaration is not found.
    pub fn findDecl(self: *Source, name: []const u8) ?DeclInfo {
        const decl_index = self.declIndex() orelse return null;
        return decl_index.findDeclByName(name);
    }

    /// Get the number of root declarations.
    pub fn getDeclCount(self: *Source) usize {
        const decl_index = self.declIndex() orelse return 0;
        return decl_index.getDeclCount();
    }

    /// Get declaration info by index.
    pub fn getDecl(self: *Source, index: usize) ?DeclInfo {
        const decl_index = self.declIndex() orelse return null;
        return decl_index.getDecl(index);
    }

    /// Check if a declaration is a function.
    pub fn isDeclFunction(self: *Source, name: []const u8) bool {
        const decl = self.findDecl(name) orelse return false;
        return decl.is_fn;
    }

    /// Check if a declaration is a type (struct, enum, union).
    pub fn isDeclType(self: *Source, name: []const u8) bool {
        const decl = self.findDecl(name) orelse return false;
        return switch (decl.type_info.kind) {
            .@"struct", .@"enum", .@"union", .type_type => true,
            else => false,
        };
    }

    /// Check if a declaration is public.
    pub fn isDeclPublic(self: *Source, name: []const u8) bool {
        const decl = self.findDecl(name) orelse return false;
        return decl.is_pub;
    }

    /// Check if a declaration is a constant.
    pub fn isDeclConst(self: *Source, name: []const u8) bool {
        const decl = self.findDecl(name) orelse return false;
        return decl.is_const;
    }
};

test "Source basic functionality" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    try testing.expectEqualStrings("test.zig", source.getFilePath());
    try testing.expectEqualStrings(code, source.getContent());
}

test "Source tokens caching via AST" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const tokens1 = try source.tokens();
    const tokens2 = try source.tokens();

    try testing.expect(tokens1.len == tokens2.len);
    try testing.expect(tokens1.len > 0);
    try testing.expect(source.cached_syntax != null);
}

test "Source AST caching" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const ast1 = try source.ast();
    const ast2 = try source.ast();

    try testing.expect(ast1 == ast2);
    try testing.expect(ast1.nodes.len == ast2.nodes.len);
    try testing.expect(ast1.tokens.len == ast2.tokens.len);
}

test "Source builds the name bindings once" {
    const testing = std.testing;

    const code: [:0]const u8 =
        \\const limit = 4;
        \\fn f() u32 {
        \\    return limit;
        \\}
    ;
    var source = Source.init(testing.allocator, "test.zig", code);
    defer source.deinit();

    const first = try source.bindings();
    const second = try source.bindings();
    try testing.expect(first == second);
    try testing.expectEqual(@as(u32, 2), first.declCount());
}

test "Source AST parsing valid code" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\
        \\pub fn main() void {
        \\    const x = 42;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const parsed_ast = try source.ast();
    try testing.expect(parsed_ast.nodes.len > 0);
    try testing.expect(parsed_ast.tokens.len > 0);
}

test "Source tokens and AST share data" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const parsed_ast = try source.ast();
    const tok = try source.tokens();

    try testing.expect(tok.len == parsed_ast.tokens.len);
}

test "Source byteToLocation single line" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const loc0 = try source.byteToLocation(0);
    try testing.expectEqual(@as(usize, 1), loc0.line);
    try testing.expectEqual(@as(usize, 1), loc0.column);

    const loc6 = try source.byteToLocation(6);
    try testing.expectEqual(@as(usize, 1), loc6.line);
    try testing.expectEqual(@as(usize, 7), loc6.column);
}

test "Source byteToLocation multiple lines" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x = 1;\nconst y = 2;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const loc_line1 = try source.byteToLocation(0);
    try testing.expectEqual(@as(usize, 1), loc_line1.line);
    try testing.expectEqual(@as(usize, 1), loc_line1.column);

    const loc_line2 = try source.byteToLocation(13);
    try testing.expectEqual(@as(usize, 2), loc_line2.line);
    try testing.expectEqual(@as(usize, 1), loc_line2.column);
}

test "Source locationMapper caching" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    try testing.expect(source.cached_location_mapper == null);

    const mapper1 = try source.locationMapper();
    try testing.expect(source.cached_location_mapper != null);

    const mapper2 = try source.locationMapper();
    try testing.expect(mapper1 == mapper2);
}

test "Source ranges of tokens and nodes end after their last byte" {
    var source = Source.init(std.testing.allocator, "test.zig", "const name = a +\n    \"é\";\n");
    defer source.deinit();

    const tree = try source.ast();
    const name = try source.tokenRange(1);
    try std.testing.expectEqual(Location.init(1, 7), name.start);
    try std.testing.expectEqual(Location.init(1, 11), name.end);

    const decl = tree.fullVarDecl(tree.rootDecls()[0]) orelse return error.TestUnexpectedResult;
    const value = decl.ast.init_node.unwrap() orelse return error.TestUnexpectedResult;
    const sum = try source.nodeRange(value);
    try std.testing.expectEqual(Location.init(1, 14), sum.start);
    // The end counts the two bytes of the non-ASCII character.
    try std.testing.expectEqual(Location.init(2, 9), sum.end);
}

test "Source ranges for a finding at one token keep its line" {
    var source = Source.init(std.testing.allocator, "test.zig", "const a = list\n    .dupe(u8, s);\nconst b = f(1);\n");
    defer source.deinit();

    const tree = try source.ast();
    const tags = tree.tokens.items(.tag);
    var parens: [2]u32 = undefined;
    var found: usize = 0;
    for (tags, 0..) |tag, token| {
        if (tag != .l_paren) continue;
        parens[found] = @intCast(token);
        found += 1;
    }

    // The call starts on line 1, and the finding at its `(` is on line 2.
    const chained = try source.rangeAtToken(parens[0]);
    try std.testing.expectEqual(Location.init(2, 5), chained.start);
    try std.testing.expectEqual(Location.init(2, 17), chained.end);

    const call = try source.rangeAtToken(parens[1]);
    try std.testing.expectEqual(Location.init(3, 11), call.start);
    try std.testing.expectEqual(Location.init(3, 15), call.end);

    const name = try source.rangeAtToken(1);
    try std.testing.expectEqual(Location.init(1, 8), name.end);
}

test "Source byteRangeToSourceRange" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const range = try source.byteRangeToSourceRange(6, 7);
    try testing.expectEqual(@as(usize, 1), range.start.line);
    try testing.expectEqual(@as(usize, 7), range.start.column);
    try testing.expectEqual(@as(usize, 1), range.end.line);
    try testing.expectEqual(@as(usize, 8), range.end.column);
}

// =========================================================================
// Type Information (DeclIndex) Tests
// =========================================================================

test "Source declIndex caching" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x: i32 = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    try testing.expect(!source.decl_index_load_attempted);
    try testing.expect(source.cached_decl_index == null);

    const first = source.declIndex();
    try testing.expect(source.decl_index_load_attempted);
    try testing.expect(first != null);

    const second = source.declIndex();
    try testing.expect(first == second);
}

test "Source hasTypeInfo" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x: i32 = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    try testing.expect(source.hasTypeInfo());
}

test "Source findDeclType" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 = "const x: i32 = 42;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const type_info = source.findDeclType("x");
    try testing.expect(type_info != null);
    if (type_info) |ti| {
        try testing.expectEqual(TypeInfo.TypeKind.int, ti.kind);
        try testing.expectEqual(@as(u16, 32), ti.size_bits);
        try testing.expect(ti.is_signed);
    }

    // Non-existent declaration
    try testing.expect(source.findDeclType("nonexistent") == null);
}

test "Source findDecl" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\pub const MY_CONST: u64 = 100;
        \\var my_var: i32 = 0;
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const const_decl = source.findDecl("MY_CONST");
    try testing.expect(const_decl != null);
    if (const_decl) |d| {
        try testing.expect(d.is_pub);
        try testing.expect(d.is_const);
        try testing.expectEqual(TypeInfo.TypeKind.uint, d.type_info.kind);
        try testing.expectEqual(@as(u16, 64), d.type_info.size_bits);
    }

    const var_decl = source.findDecl("my_var");
    try testing.expect(var_decl != null);
    if (var_decl) |d| {
        try testing.expect(!d.is_pub);
        try testing.expect(!d.is_const);
        try testing.expectEqual(TypeInfo.TypeKind.int, d.type_info.kind);
    }
}

test "Source isDeclFunction" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\pub fn myFunc() void {}
        \\const x: i32 = 42;
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    try testing.expect(source.isDeclFunction("myFunc"));
    try testing.expect(!source.isDeclFunction("x"));
    try testing.expect(!source.isDeclFunction("nonexistent"));
}

test "Source isDeclPublic and isDeclConst" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\pub const public_const: i32 = 1;
        \\const private_const: i32 = 2;
        \\pub var public_var: i32 = 3;
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    try testing.expect(source.isDeclPublic("public_const"));
    try testing.expect(source.isDeclConst("public_const"));

    try testing.expect(!source.isDeclPublic("private_const"));
    try testing.expect(source.isDeclConst("private_const"));

    try testing.expect(source.isDeclPublic("public_var"));
    try testing.expect(!source.isDeclConst("public_var"));
}

test "Source getDeclCount and getDecl" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const a: i32 = 1;
        \\const b: i32 = 2;
        \\const c: i32 = 3;
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const count = source.getDeclCount();
    try testing.expect(count >= 3);

    // Check we can access declarations by index
    var found_a = false;
    var found_b = false;
    var found_c = false;
    for (0..count) |i| {
        if (source.getDecl(i)) |decl| {
            if (std.mem.eql(u8, decl.name, "a")) found_a = true;
            if (std.mem.eql(u8, decl.name, "b")) found_b = true;
            if (std.mem.eql(u8, decl.name, "c")) found_c = true;
        }
    }
    try testing.expect(found_a);
    try testing.expect(found_b);
    try testing.expect(found_c);
}

test "Source type info with parse errors returns null" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Invalid Zig code
    const code: [:0]const u8 = "const x = ;";
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    // Should not crash, just return null
    try testing.expect(!source.hasTypeInfo());
    try testing.expect(source.findDeclType("x") == null);
}

test "a token outside of the file has no range" {
    var source = Source.init(std.testing.allocator, "test.zig", "const a = 1;\n");
    defer source.deinit();
    const outside: u32 = @intCast((try source.ast()).tokens.len);
    try std.testing.expectError(error.TokenOutsideOfFile, source.tokenRange(outside));
    try std.testing.expectError(error.TokenOutsideOfFile, source.rangeAtToken(outside));
    try std.testing.expectError(error.TokenOutsideOfFile, source.tokensRange(0, std.math.maxInt(u32)));
}
