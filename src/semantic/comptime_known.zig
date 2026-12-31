//! Whether the value of an expression is known at compile time, judged from the syntax tree.
//!
//! No compile-time code is evaluated: an expression counts as known when it names no value that
//! only exists at run time.

const std = @import("std");
const ast_walk = @import("../ast_walk.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const types = @import("types.zig");
const bindings = @import("../bindings.zig");
const Decl = bindings.Decl;
const ResolutionStack = @import("../resolution_stack.zig").ResolutionStack;

const Ast = std.zig.Ast;
const Expr = types.Expr;
const File = types.File;
const max_depth = types.max_depth;

/// What is known about the locals of a file. A constant can name others many times, and each of
/// these others again, so each declaration is asked once.
pub const LocalAnswers = struct {
    /// By the index of the declaration in `Bindings`.
    answers: []Answer,
    open: ResolutionStack(u32, max_nested_locals) = .{},

    /// Bounds the native stack that a chain of constants takes. A longer one counts as run-time.
    const max_nested_locals = 256;

    const Answer = enum { not_asked, comptime_known, runtime };

    pub fn init(allocator: std.mem.Allocator, file: *const File) std.mem.Allocator.Error!LocalAnswers {
        const answers = try allocator.alloc(Answer, file.bindings.declCount());
        @memset(answers, .not_asked);
        return .{ .answers = answers };
    }

    pub fn deinit(self: *LocalAnswers, allocator: std.mem.Allocator) void {
        allocator.free(self.answers);
    }
};

/// The compile-time questions about the body of one function. The function matters because a
/// local of its own may hold a run-time value, while one that it captures from the function
/// around it cannot.
pub const ComptimeKnown = struct {
    file: *const File,
    fn_node: u32,
    /// Shared by the functions of the file. A local has one answer, which is about its own function.
    locals: *LocalAnswers,
    /// What counts when the source does not decide: a member of an import that is not analyzed
    /// (`@import("package").value` is nearly always a constant and can be a `var`), a function
    /// that only its TitleCase name makes a type function (`dep.List(u8)`, but also the C function
    /// `GetModuleHandleW()`), and `@extern`, whose weak symbol can be missing at run time.
    in_doubt: enum { constant, runtime } = .constant,

    /// A literal value name, a `const` of a container, a function, or a `comptime` parameter.
    pub fn isNamedConstant(self: ComptimeKnown, node: u32) bool {
        const tree = self.file.tree;
        if (tree.nodeTag(@enumFromInt(node)) != .identifier) return false;
        const name = tree.tokenSlice(tree.nodeMainToken(@enumFromInt(node)));
        for ([_][]const u8{ "true", "false", "null", "undefined" }) |literal| {
            if (std.mem.eql(u8, name, literal)) return true;
        }
        if (self.isStaticConst(node)) return true;
        if (self.file.paramOf(node)) |param| {
            return tree.tokenTag(param.comptime_noalias orelse return false) == .keyword_comptime;
        }
        const decl = self.file.declOf(node) orelse return false;
        return decl.kind == .container_fn;
    }

    /// A `const` with static storage: one of a container, or one captured from an outer function.
    pub fn isStaticConst(self: ComptimeKnown, node: u32) bool {
        const decl = self.file.varDeclOf(node) orelse return false;
        return self.file.isConst(decl) and !self.file.isLocalOf(node, self.fn_node);
    }

    /// True when the function's local that `node` names is a `comptime var`, or is declared under
    /// a `comptime` of the function. The compiler holds such memory, not the stack frame, so a
    /// pointer to it stays valid after the function returns.
    pub fn isComptimeLocal(self: ComptimeKnown, node: u32) bool {
        if (!self.file.isLocalOf(node, self.fn_node)) return false;
        return self.isComptimeStorage(self.file.declOf(node) orelse return false);
    }

    /// The same for the declaration of a local of the function.
    pub fn isComptimeStorage(self: ComptimeKnown, local: Decl) bool {
        const tree = self.file.tree;
        const full = tree.fullVarDecl(@enumFromInt(local.node)) orelse return false;
        if (full.comptime_token != null) return true;
        // A `comptime` around the function does not run the body of the function.
        const fn_token = tree.firstToken(@enumFromInt(self.fn_node));
        for (self.file.comptime_ranges) |range| {
            if (range.first > fn_token and range.first <= local.name_token and local.name_token <= range.last) return true;
        }
        return false;
    }

    /// True when the function's local `node` is a `const` whose value is known at compile time.
    /// The language reference stores such a `const` in the global constant data section, so its
    /// address stays valid after the function returns.
    pub fn isConstLocal(self: ComptimeKnown, node: u32) bool {
        if (!self.file.isLocalOf(node, self.fn_node)) return false;
        const decl = self.file.varDeclOf(node) orelse return false;
        if (!self.file.isConst(decl)) return false;
        const init_node = decl.ast.init_node.unwrap() orelse return false;
        return !self.isRuntimeOf(node, @intFromEnum(init_node));
    }

    /// Whether `value`, which the local or capture `ident_node` gets its value from, names a
    /// run-time value.
    fn isRuntimeOf(self: ComptimeKnown, ident_node: u32, value: u32) bool {
        const id = @intFromEnum(self.file.bindings.resolve(ident_node) orelse return true);
        switch (self.locals.answers[id]) {
            .not_asked => {},
            .comptime_known => return false,
            .runtime => return true,
        }
        var frame: @FieldType(LocalAnswers, "open").Frame = undefined;
        if (!self.locals.open.enter(&frame, id)) return true;
        defer self.locals.open.leave(&frame);
        const is_runtime = self.mentionsRuntimeValue(value);
        self.locals.answers[id] = if (is_runtime) .runtime else .comptime_known;
        return is_runtime;
    }

    /// True when `node` is a `const` local whose value is known at compile time, or a field or
    /// element of one.
    ///
    /// `through_fields` allows field accesses on the way. That is right for taking an address,
    /// which stays inside the constant or in comptime-known memory reached through a default
    /// field value. It is wrong for slicing a field: `r.target.view[0..]` borrows from whatever
    /// the field points to, and a default `target` pointer may point to memory that holds a
    /// stack slice.
    pub fn isConstLocalProjection(self: ComptimeKnown, node: u32, through_fields: bool) bool {
        const tree = self.file.tree;
        var current: Ast.Node.Index = @enumFromInt(node);
        while (true) {
            switch (tree.nodeTag(current)) {
                .identifier => return self.isConstLocal(@intFromEnum(current)),
                .grouped_expression => current = tree.nodeData(current).node_and_token[0],
                .field_access => {
                    if (!through_fields) return false;
                    current = tree.nodeData(current).node_and_token[0];
                },
                .array_access => current = tree.nodeData(current).node_and_node[0],
                else => return false,
            }
        }
    }

    /// True when the function returns a type. The compiler evaluates each call of it.
    pub fn runsAtComptime(self: ComptimeKnown) bool {
        const tree = self.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, @enumFromInt(self.fn_node)) orelse return false;
        const return_type = proto.ast.return_type.unwrap() orelse return false;
        if (tree.tokenTag(tree.firstToken(return_type) - 1) == .bang) return false;
        return tree.nodeTag(return_type) == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(return_type)), "type");
    }

    /// True for a node of the function in a `comptime` block or expression.
    pub fn isUnderComptime(self: ComptimeKnown, node: u32) bool {
        const tree = self.file.tree;
        const token = tree.nodeMainToken(@enumFromInt(node));
        // A `comptime` around the function does not run the body of the function.
        const fn_token = tree.firstToken(@enumFromInt(self.fn_node));
        for (self.file.comptime_ranges) |range| {
            if (range.first > fn_token and range.first <= token and token <= range.last) return true;
        }
        return false;
    }

    /// True unless an element or a field value of the array or struct literal evaluates a
    /// run-time value. A value that cannot be classified, such as a function in a vtable literal
    /// (`&.{ .alloc = alloc, .free = free }`), does not count as one.
    pub fn isLiteral(self: ComptimeKnown, node: u32) bool {
        const tree = self.file.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        const values = if (tree.fullArrayInit(&buffer, @enumFromInt(node))) |array_init|
            array_init.ast.elements
        else if (tree.fullStructInit(&buffer, @enumFromInt(node))) |struct_init|
            struct_init.ast.fields
        else
            return false;
        for (values) |value| {
            if (self.mentionsRuntimeValue(@intFromEnum(value))) return false;
        }
        return true;
    }

    /// True when `node` names a run-time value: a parameter or capture that is not `comptime`,
    /// a `var` (global or local) that is read, a local `const` whose initializer names a run-time
    /// value, a load through a pointer to a global `var`, a call (outside `comptime` and
    /// `@call(.compile_time, ...)`), inline assembly, or a builtin that reads machine state.
    /// Operands of `@TypeOf` are not evaluated and do not count.
    pub fn mentionsRuntimeValue(self: ComptimeKnown, node: u32) bool {
        var finder: RuntimeValueFinder = .{ .known = self };
        finder.scan(node);
        return finder.found;
    }

    /// True when `node` is a pointer to the storage of a global `var`: `&counter`, a cast of
    /// one, or a global or local `const` initialized with one. Reading through such a pointer
    /// yields a run-time value.
    fn pointsToMutableGlobal(self: ComptimeKnown, node: u32, depth: u32) bool {
        if (depth == 0) return false;
        const tree = self.file.tree;
        const index: Ast.Node.Index = @enumFromInt(node);

        switch (tree.nodeTag(index)) {
            .grouped_expression => return self.pointsToMutableGlobal(@intFromEnum(tree.nodeData(index).node_and_token[0]), depth - 1),
            .address_of => {
                const root = types.storageRoot(tree, @intFromEnum(tree.nodeData(index).node)) orelse return false;
                const decl = self.file.containerVarOf(root) orelse return false;
                return !self.file.isConst(decl);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                // Casts keep the address: `@ptrCast(&counter)` still points to the global.
                const name = type_exprs.builtinCallName(tree, node) orelse return false;
                for ([_][]const u8{ "@ptrCast", "@alignCast", "@constCast", "@volatileCast", "@as" }) |cast| {
                    if (!std.mem.eql(u8, name, cast)) continue;
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = tree.builtinCallParams(&buffer, index) orelse return false;
                    if (params.len == 0) return false;
                    return self.pointsToMutableGlobal(@intFromEnum(params[params.len - 1]), depth - 1);
                }
                return false;
            },
            .identifier => {
                // A `const` alias such as `const p = &counter;` points where its initializer does.
                if (self.file.varDeclOf(node)) |decl| {
                    if (!self.file.isConst(decl)) return false;
                    const init_node = decl.ast.init_node.unwrap() orelse return false;
                    return self.pointsToMutableGlobal(@intFromEnum(init_node), depth - 1);
                }
                const capture = self.inlineForCapture(node) orelse return false;
                return capture.by_pointer and self.pointsToMutableGlobal(capture.input, depth - 1);
            },
            else => return false,
        }
    }

    /// True when `Holder.name` reads a `var` of a container or of an imported file.
    fn readsContainerVar(self: ComptimeKnown, field_access: u32) bool {
        const tree = self.file.tree;
        const base, const name_token = tree.nodeData(@enumFromInt(field_access)).node_and_token;
        const holder = self.file.expr(@intFromEnum(base));
        if (holder.container()) |container| {
            const name = bindings.normalizeName(tree.tokenSlice(name_token));
            const decl = container.varDecl(name) orelse return false;
            return !container.file.isConst(decl);
        }
        return self.in_doubt == .runtime and holder.isUnseenImport();
    }

    const InlineForCapture = struct {
        /// The expression the loop iterates, for this capture.
        input: u32,
        by_pointer: bool,
    };

    /// The capture that the identifier names, when an `inline for` binds it. The loop unrolls at
    /// compile time, so a capture is known when its input is, which includes the index of a range
    /// input such as `0..`.
    fn inlineForCapture(self: ComptimeKnown, ident_node: u32) ?InlineForCapture {
        const tree = self.file.tree;
        const decl = self.file.declOf(ident_node) orelse return null;
        if (decl.kind != .capture) return null;
        const loop = tree.fullFor(@enumFromInt(decl.node)) orelse return null;
        if (loop.inline_token == null) return null;

        var index: usize = 0;
        var token = loop.payload_token;
        while (tree.tokenTag(token) != .pipe) : (token += 1) {
            if (tree.tokenTag(token) != .identifier) continue;
            if (token == decl.name_token) {
                if (index >= loop.ast.inputs.len) return null;
                return .{
                    .input = @intFromEnum(loop.ast.inputs[index]),
                    .by_pointer = tree.tokenTag(token - 1) == .asterisk,
                };
            }
            index += 1;
        }
        return null;
    }
};

const RuntimeValueFinder = struct {
    known: ComptimeKnown,
    /// Operand of the `&` being walked: the address of a global names static memory, whereas
    /// reading a mutable global yields a run-time value.
    address_operand: u32 = 0,
    found: bool = false,

    fn scan(self: *RuntimeValueFinder, node: u32) void {
        if (self.found or node == 0) return;
        const tree = self.known.file.tree;
        const data = tree.nodeData(@enumFromInt(node));

        switch (tree.nodeTag(@enumFromInt(node))) {
            .identifier => {
                if (self.namesRuntimeValue(node)) self.found = true;
                return;
            },
            .address_of => self.address_operand = @intFromEnum(data.node),
            // Everything under `comptime` is evaluated by the compiler.
            .@"comptime" => return,
            .call, .call_comma, .call_one, .call_one_comma => {
                // The arguments of a type function are comptime-known.
                const call = self.known.file.expr(node);
                const gives_type = switch (self.known.in_doubt) {
                    .constant => isTypeFunctionCall(call),
                    .runtime => blk: {
                        var buffer: [1]Ast.Node.Index = undefined;
                        const full = tree.fullCall(&buffer, @enumFromInt(node)) orelse break :blk false;
                        break :blk call.at(full.ast.fn_expr).calleeReturnsType() orelse false;
                    },
                };
                if (!gives_type) self.found = true;
                return;
            },
            .asm_simple, .@"asm" => {
                self.found = true;
                return;
            },
            // A load from a mutable global is a run-time value although the address is not.
            .deref => if (self.known.pointsToMutableGlobal(@intFromEnum(data.node), max_depth)) {
                self.found = true;
                return;
            },
            .field_access => if (self.known.pointsToMutableGlobal(@intFromEnum(data.node_and_token[0]), max_depth) or
                (node != self.address_operand and self.known.readsContainerVar(node)))
            {
                self.found = true;
                return;
            },
            .array_access => if (self.known.pointsToMutableGlobal(@intFromEnum(data.node_and_node[0]), max_depth)) {
                self.found = true;
                return;
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                // `@TypeOf` does not evaluate its operands.
                const name = type_exprs.builtinCallName(tree, node) orelse "";
                if (std.mem.eql(u8, name, "@TypeOf")) return;
                if (self.known.in_doubt == .runtime and std.mem.eql(u8, name, "@extern")) {
                    self.found = true;
                    return;
                }
                if (isRuntimeBuiltin(name) or isRuntimeBuiltinCall(tree, node, name)) {
                    self.found = true;
                    return;
                }
            },
            else => {},
        }
        ast_walk.walkChildren(RuntimeValueFinder, tree, node, self, visitChild) catch unreachable;
    }

    fn visitChild(_: *const Ast, child: u32, self: *RuntimeValueFinder) error{}!void {
        self.scan(child);
    }

    fn namesRuntimeValue(self: *RuntimeValueFinder, ident_node: u32) bool {
        const known = self.known;
        const file = known.file;
        const decl = file.declOf(ident_node) orelse return false;
        if (known.isNamedConstant(ident_node) or known.isConstLocal(ident_node)) return false;
        if (file.expr(ident_node).isTypeValued()) return false;

        switch (decl.kind) {
            .container_fn => return false,
            .param => return true,
            .capture => {
                const capture = known.inlineForCapture(ident_node) orelse return true;
                // A function can capture only comptime-known values from the one around it.
                const is_own = file.bindings.enclosingFunction(decl.scope) == known.fn_node;
                if (is_own and known.isRuntimeOf(ident_node, capture.input)) return true;
                // A value read from a mutable global array is a run-time value; a pointer to it is not.
                return !capture.by_pointer and known.pointsToMutableGlobal(capture.input, max_depth);
            },
            // A `const` of a container is a named constant, so this is a `var`.
            .container_var => return ident_node != self.address_operand,
            .local_var => {
                const full = file.varDeclOf(ident_node) orelse return true;
                return full.comptime_token == null;
            },
        }
    }
};

/// True when the call returns a type, which the compiler knows at compile time: `Make(u8)`,
/// `std.ArrayList(u8)`. The return type is read from the declaration of the callee, following
/// aliases. A callee whose declaration is not known (`std.ArrayList`) is judged by its name: the
/// style guide, which `identifier-style` enforces, makes a function that returns `type` TitleCase.
fn isTypeFunctionCall(call: Expr) bool {
    const tree = call.file.tree;
    var buffer: [1]Ast.Node.Index = undefined;
    const full = tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
    const callee = call.at(full.ast.fn_expr);
    if (callee.calleeReturnsType()) |returns_type| return returns_type;

    const name_token = switch (callee.tag()) {
        .identifier => tree.nodeMainToken(full.ast.fn_expr),
        .field_access => callee.data().node_and_token[1],
        else => return false,
    };
    return std.ascii.isUpper(tree.tokenSlice(name_token)[0]);
}

/// Builtins that yield a run-time value even when every operand is known at compile time:
/// `@intFromPtr(&global)` waits for the linker, and the others read the machine state.
fn isRuntimeBuiltin(name: []const u8) bool {
    const names = [_][]const u8{
        "@intFromPtr",
        "@atomicLoad",
        "@atomicRmw",
        "@cmpxchgStrong",
        "@cmpxchgWeak",
        "@returnAddress",
        "@frameAddress",
        "@errorReturnTrace",
        "@cVaArg",
        "@wasmMemorySize",
        "@wasmMemoryGrow",
    };
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// `@call` runs at run time unless its modifier is `.compile_time`.
fn isRuntimeBuiltinCall(tree: *const Ast, node: u32, name: []const u8) bool {
    if (!std.mem.eql(u8, name, "@call")) return false;
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, @enumFromInt(node)) orelse return true;
    if (params.len == 0 or tree.nodeTag(params[0]) != .enum_literal) return true;
    return !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(params[0])), "compile_time");
}

/// Whether the initializer of `name` in `code` names a run-time value; `name` is declared in the
/// function `f`.
fn testMentionsRuntimeValue(code: [:0]const u8, name: []const u8) !bool {
    const known, const local = try testLocal(std.testing.allocator, code, name);
    defer known.deinit();
    const full = known.file.tree.fullVarDecl(@enumFromInt(local.node)) orelse return error.TestUnexpectedResult;
    const init_node = full.ast.init_node.unwrap() orelse return error.TestUnexpectedResult;
    return known.known().mentionsRuntimeValue(@intFromEnum(init_node));
}

const TestKnown = struct {
    source: *Source,
    file: *const File,
    fn_node: u32,
    locals: *LocalAnswers,

    const Source = @import("../source.zig").Source;

    fn known(self: TestKnown) ComptimeKnown {
        return .{ .file = self.file, .fn_node = self.fn_node, .locals = self.locals };
    }

    fn deinit(self: TestKnown) void {
        self.locals.deinit(std.testing.allocator);
        std.testing.allocator.destroy(self.locals);
        self.source.deinit();
        std.testing.allocator.destroy(self.source);
    }
};

fn testLocal(allocator: std.mem.Allocator, code: [:0]const u8, name: []const u8) !struct { TestKnown, Decl } {
    const source = try allocator.create(TestKnown.Source);
    source.* = TestKnown.Source.init(allocator, "test.zig", code);
    errdefer {
        source.deinit();
        allocator.destroy(source);
    }
    const file = try source.semantics();
    for (0..file.bindings.declCount()) |index| {
        const decl = file.bindings.decl(@enumFromInt(index));
        if (decl.kind != .local_var or !std.mem.eql(u8, file.tree.tokenSlice(decl.name_token), name)) continue;
        const fn_node = file.bindings.enclosingFunction(decl.scope) orelse continue;
        const locals = try allocator.create(LocalAnswers);
        errdefer allocator.destroy(locals);
        locals.* = try LocalAnswers.init(allocator, file);
        return .{ .{ .source = source, .file = file, .fn_node = fn_node, .locals = locals }, decl };
    }
    return error.TestUnexpectedResult;
}

test "an expression is run-time when it names a run-time value" {
    const code =
        \\const limit = 4;
        \\var counter: u32 = 0;
        \\fn read() u32 { return 1; }
        \\fn f(comptime n: u32, m: u32) void {
        \\    const a = limit + n;
        \\    const b = a * 2;
        \\    const c = m;
        \\    const d = c + 1;
        \\    const e = counter;
        \\    const g = &counter;
        \\    const h = read();
        \\    const i = comptime read();
        \\}
    ;
    for ([_][]const u8{ "a", "b", "g", "i" }) |name| try std.testing.expect(!try testMentionsRuntimeValue(code, name));
    for ([_][]const u8{ "c", "d", "e", "h" }) |name| try std.testing.expect(try testMentionsRuntimeValue(code, name));
}

test "constants that name each other are asked once and may be a long chain" {
    comptime var code: [:0]const u8 = "fn f(m: u32) void {\n const a0 = 1;\n const r0 = m;\n";
    inline for (0..40) |i| {
        code = code ++ std.fmt.comptimePrint(" const a{d} = .{{ a{d}, a{d}, a{d}, a{d} }};\n const r{d} = .{{ a{d}, a{d}, a{d}, r{d} }};\n", .{ i + 1, i, i, i, i, i + 1, i, i, i, i });
    }
    code = code ++ "}";
    try std.testing.expect(!try testMentionsRuntimeValue(code, "a40"));
    try std.testing.expect(try testMentionsRuntimeValue(code, "r40"));
}

test "a local under comptime of its own function is not in the stack frame" {
    const code =
        \\fn f(comptime n: usize) void {
        \\    comptime var a: [n]u8 = undefined;
        \\    comptime {
        \\        var b: [n]u8 = undefined;
        \\    }
        \\    var c: [n]u8 = undefined;
        \\}
        \\comptime {
        \\    _ = struct {
        \\        fn g() void {
        \\            var d: [4]u8 = undefined;
        \\        }
        \\    };
        \\}
    ;
    for ([_][]const u8{ "a", "b", "c", "d" }, [_]bool{ true, true, false, false }) |name, expected| {
        const known, const local = try testLocal(std.testing.allocator, code, name);
        defer known.deinit();
        try std.testing.expectEqual(expected, known.known().isComptimeStorage(local));
    }
}
