const std = @import("std");
const compat = @import("compat.zig");
const RuleFilter = @import("rule_filter.zig").RuleFilter;
const name_suggestion = @import("name_suggestion.zig");
const diagnostic_mod = @import("diagnostic.zig");

const Severity = diagnostic_mod.Severity;
const Confidence = diagnostic_mod.Confidence;

/// Resource model kind matching store.zig ResourceKind
pub const ResourceModelKind = enum {
    alloc,
    free,
    free_owned,
    open,
    close,
};

pub const EscapeCapture = enum {
    @"return",
    receiver,
    global,
    thread,
};

pub const EscapeModel = struct {
    /// Fully qualified function name (e.g., "std.process.Child.init")
    fqn: ?[]const u8 = null,
    /// Method/function name to match (e.g., "append")
    method_name: ?[]const u8 = null,
    /// Receiver type to match (e.g., "std.ArrayList")
    receiver_type: ?[]const u8 = null,
    /// Indices of arguments that are captured
    param_indices: []const u32 = &.{},
    /// Where the captured value escapes to
    captures_into: EscapeCapture,

    pub fn deinit(self: EscapeModel, allocator: std.mem.Allocator) void {
        if (self.fqn) |name| allocator.free(name);
        if (self.method_name) |name| allocator.free(name);
        if (self.receiver_type) |ty| allocator.free(ty);
        allocator.free(self.param_indices);
    }
};

/// A resource model defines how to match resource acquisition/release patterns.
pub const ResourceModel = struct {
    /// The kind of resource operation
    kind: ResourceModelKind,
    /// Method name to match (e.g., "open", "MyPool.open")
    method_name: ?[]const u8 = null,
    /// Receiver type to match (e.g., "MyResource")
    receiver_type: ?[]const u8 = null,
    /// Return type to match (e.g., "std.fs.File")
    return_type: ?[]const u8 = null,
    /// Fully qualified function name (e.g., "mymodule.openResource")
    fqn: ?[]const u8 = null,

    pub fn deinit(self: ResourceModel, allocator: std.mem.Allocator) void {
        if (self.method_name) |name| allocator.free(name);
        if (self.receiver_type) |ty| allocator.free(ty);
        if (self.return_type) |ty| allocator.free(ty);
        if (self.fqn) |name| allocator.free(name);
    }
};

/// A severity as the config file and `--fail-on` write it.
pub const SeverityName = enum {
    @"error",
    warning,
    hint,

    pub fn severity(self: SeverityName) Severity {
        return switch (self) {
            .@"error" => .err,
            .warning => .warning,
            .hint => .hint,
        };
    }
};

/// What the config file can say about the possible findings of a rule.
pub const PossibleSeverity = enum {
    @"error",
    warning,
    hint,
    off,
};

/// A naming style that `identifier-style` can accept.
pub const NamingStyle = enum { PascalCase, camelCase, snake_case, SCREAMING_SNAKE_CASE };

pub const NamingStyles = std.EnumSet(NamingStyle);

/// The styles that `identifier-style` accepts for each kind of name. Null keeps the default of
/// the Zig style guide, and an empty set means that the kind is not checked.
pub const NamingOptions = struct {
    /// Types and functions that return a type.
    types: ?NamingStyles = null,
    /// Functions and other callables.
    functions: ?NamingStyles = null,
    constants: ?NamingStyles = null,
    /// Variables, parameters and payloads.
    variables: ?NamingStyles = null,
};

/// The object of one rule in "rules".
pub const RuleSettings = struct {
    rule: []const u8,
    severity: ?Severity = null,
    possible: ?PossibleSeverity = null,
    /// `swallowed-error`: also report a handler that is one value or one jump.
    report_defaults: bool = false,
    /// `identifier-style`: the accepted styles.
    naming: NamingOptions = .{},

    /// The severity of a finding under these settings, or null when they turn it off.
    /// "severity" is about the definite findings; it can lower a possible one, but it does
    /// not raise it, so that a team can fail on the definite findings only.
    pub fn severityOf(self: RuleSettings, default: Severity, confidence: Confidence) ?Severity {
        switch (confidence) {
            .definite => return self.severity orelse default,
            .possible => {
                if (self.possible) |possible| return switch (possible) {
                    .@"error" => .err,
                    .warning => .warning,
                    .hint => .hint,
                    .off => null,
                };
                const highest = self.severity orelse return default;
                return if (default.atLeast(highest)) highest else default;
            },
        }
    }
};

/// The keys that the object of each rule in "rules" can have. Every rule has "severity"; a rule
/// with more keys is listed here.
const rule_keys = [_]struct { rule: []const u8, keys: []const []const u8 }{
    .{ .rule = "identifier-style", .keys = &([_][]const u8{"severity"} ++ std.meta.fieldNames(NamingOptions).*) },
    .{ .rule = "divide-by-zero-engine", .keys = &.{ "severity", "possible" } },
    .{ .rule = "invalidated-pointer", .keys = &.{ "severity", "possible" } },
    .{ .rule = "slice-bounds-engine", .keys = &.{ "severity", "possible" } },
    .{ .rule = "swallowed-error", .keys = &.{ "severity", "report_defaults" } },
};

pub fn keysOfRule(rule: []const u8) []const []const u8 {
    for (rule_keys) |entry| {
        if (std.mem.eql(u8, entry.rule, rule)) return entry.keys;
    }
    return &.{"severity"};
}

pub const Config = struct {
    rule_filter: RuleFilter,
    /// The settings of the rules that "rules" names.
    rules: []const RuleSettings = &.{},
    max_worklist_steps: ?usize = null,
    max_states_per_point: ?u32 = null,
    /// Enable widening for convergence (loop headers and join points)
    use_widening: ?bool = null,
    /// Max helper-call depth for stack escape tracking
    escape_max_depth: ?u32 = null,
    /// Custom resource models for resource tracking
    resource_models: []const ResourceModel = &.{},
    /// Custom escape models for stack escape detection
    escape_models: []const EscapeModel = &.{},
    /// Exclude patterns for the directory scan, as written in the config file
    exclude: []const []const u8 = &.{},

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        switch (self.rule_filter) {
            .allowlist, .blocklist => |list| freeStrings(allocator, list),
            .none => {},
        }
        freeStrings(allocator, self.exclude);
        freeRuleSettings(allocator, self.rules, self.rules);
        freeResourceModels(allocator, self.resource_models, self.resource_models);
        freeEscapeModels(allocator, self.escape_models, self.escape_models);
    }

    pub fn ruleSettings(self: *const Config, rule: []const u8) ?RuleSettings {
        for (self.rules) |settings| {
            if (std.mem.eql(u8, settings.rule, rule)) return settings;
        }
        return null;
    }

    /// Match a call against resource models.
    /// Returns the matching resource kind if found.
    /// Parameters:
    /// - method_name: The method/function name being called
    /// - receiver_type: The name of the receiver's declared type, without a pointer and without
    ///   generic arguments (see `receiverTypeName` in `semantic/types.zig`)
    /// - return_type: The return type of the call
    /// - fqn: Optional fully qualified name (e.g., "mymodule.createResource")
    pub fn matchResourceModel(self: *const Config, method_name: []const u8, receiver_type: ?[]const u8, return_type: ?[]const u8, fqn: ?[]const u8) ?ResourceModelKind {
        for (self.resource_models) |model| {
            const has_match = model.fqn != null or
                model.method_name != null or
                model.receiver_type != null or
                model.return_type != null;
            if (!has_match) continue;

            // Check FQN match first (if model has fqn, it takes precedence)
            if (model.fqn) |expected_fqn| {
                if (fqn) |actual_fqn| {
                    if (std.mem.eql(u8, actual_fqn, expected_fqn)) {
                        return model.kind;
                    }
                }
                // FQN is specified but doesn't match - skip this model
                continue;
            }

            // Check method name match
            if (model.method_name) |expected_method| {
                if (!std.mem.eql(u8, method_name, expected_method)) continue;
            }

            // Check receiver type match (if specified)
            if (model.receiver_type) |expected_receiver| {
                if (receiver_type) |actual| {
                    if (!std.mem.eql(u8, actual, expected_receiver)) continue;
                } else {
                    continue;
                }
            }

            // Check return type match (if specified)
            if (model.return_type) |expected_return| {
                if (return_type) |actual| {
                    if (!std.mem.eql(u8, actual, expected_return)) continue;
                } else {
                    continue;
                }
            }

            // All specified criteria matched
            return model.kind;
        }
        return null;
    }

    /// Whether a call of `method_name` can match only after its receiver type is known. The type
    /// is worth computing only then: this is asked for every call of every analyzed file.
    pub fn comparesReceiver(models: anytype, method_name: []const u8) bool {
        for (models) |model| {
            if (model.receiver_type == null or model.fqn != null) continue;
            const expected = model.method_name orelse return true;
            if (std.mem.eql(u8, expected, method_name)) return true;
        }
        return false;
    }

    pub fn matchEscapeModel(self: *const Config, method_name: []const u8, receiver_type: ?[]const u8, fqn: ?[]const u8) ?*const EscapeModel {
        for (self.escape_models) |*model| {
            const has_match = model.fqn != null or
                model.method_name != null or
                model.receiver_type != null;
            if (!has_match) continue;

            if (model.fqn) |expected_fqn| {
                if (fqn) |actual_fqn| {
                    if (std.mem.eql(u8, actual_fqn, expected_fqn)) {
                        return model;
                    }
                }
                continue;
            }

            if (model.method_name) |expected_method| {
                if (!std.mem.eql(u8, method_name, expected_method)) continue;
            }

            if (model.receiver_type) |expected_receiver| {
                if (receiver_type) |actual| {
                    if (!std.mem.eql(u8, actual, expected_receiver)) continue;
                } else {
                    continue;
                }
            }

            return model;
        }
        return null;
    }
};

pub const ConfigError = error{
    FileNotFound,
    ReadFailed,
    InvalidJson,
    InvalidConfigFormat,
    OutOfMemory,
    MutuallyExclusiveFields,
};

/// What a failed `loadConfig` or `parseConfig` is about.
pub const Diagnostic = struct {
    /// What is wrong with the config file, without its path. Empty for `FileNotFound` and
    /// `OutOfMemory`, which need no detail.
    message: []const u8 = "",

    pub fn deinit(self: Diagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
    }
};

/// Writes the message for a failed `loadConfig` of the file at `path`.
pub fn writeError(writer: *std.Io.Writer, path: []const u8, err: ConfigError, diagnostic: Diagnostic) std.Io.Writer.Error!void {
    switch (err) {
        ConfigError.FileNotFound => try writer.print("Error: config file not found: {s}\n", .{path}),
        ConfigError.ReadFailed => try writer.print("Error: cannot read config file {s}: {s}\n", .{ path, diagnostic.message }),
        ConfigError.InvalidJson => try writer.print("Error: invalid JSON in config file {s}: {s}\n", .{ path, diagnostic.message }),
        ConfigError.InvalidConfigFormat,
        ConfigError.MutuallyExclusiveFields,
        => try writer.print("Error: invalid config file {s}: {s}\n", .{ path, diagnostic.message }),
        ConfigError.OutOfMemory => try writer.writeAll("Error: Out of memory\n"),
    }
}

const max_config_bytes = 1024 * 1024;

pub fn loadConfig(io_context: *compat.Context, allocator: std.mem.Allocator, path: []const u8, diagnostic: *Diagnostic) ConfigError!Config {
    const content = compat.readFileAlloc(io_context, allocator, path, max_config_bytes) catch |err| {
        switch (err) {
            error.FileNotFound => return ConfigError.FileNotFound,
            error.OutOfMemory => return ConfigError.OutOfMemory,
            else => {
                diagnostic.message = try allocator.dupe(u8, @errorName(err));
                return ConfigError.ReadFailed;
            },
        }
    };
    defer allocator.free(content.ptr[0 .. content.len + 1]);

    return parseConfig(allocator, content, diagnostic);
}

pub fn parseConfig(allocator: std.mem.Allocator, content: []const u8, diagnostic: *Diagnostic) ConfigError!Config {
    var scanner = std.json.Scanner.initCompleteInput(allocator, content);
    defer scanner.deinit();
    var position: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&position);

    const parsed = std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{}) catch |err| {
        const problem = switch (err) {
            error.OutOfMemory => return ConfigError.OutOfMemory,
            error.SyntaxError => "syntax error",
            error.UnexpectedEndOfInput => "unexpected end of input",
            else => @errorName(err),
        };
        diagnostic.message = try std.fmt.allocPrint(
            allocator,
            "line {d}, column {d}: {s}",
            .{ position.getLine(), position.getColumn(), problem },
        );
        return ConfigError.InvalidJson;
    };
    defer parsed.deinit();

    var parser: Parser = .{ .allocator = allocator, .diagnostic = diagnostic };
    return parser.config(parsed.value);
}

pub const top_level_keys = [_][]const u8{
    "$schema",
    "enabled_rules",
    "disabled_rules",
    "rules",
    "exclude",
    "max_worklist_steps",
    "max_states_per_point",
    "use_widening",
    "escape_max_depth",
    "resource_models",
    "escape_models",
};

pub const resource_model_keys = [_][]const u8{ "kind", "method_name", "receiver_type", "return_type", "fqn" };

pub const escape_model_keys = [_][]const u8{ "fqn", "method_name", "receiver_type", "param_indices", "captures_into" };

/// The place of a value in the config file, as the messages print it: `"exclude"`,
/// `"exclude[1]"`, `"resource_models[1]"`, `"resource_models[1].kind"`, `"rules.todo.severity"`.
const KeyPath = struct {
    key: []const u8,
    /// The name of an entry of an object, such as a rule in "rules".
    name: ?[]const u8 = null,
    index: ?usize = null,
    field: ?[]const u8 = null,

    fn at(self: KeyPath, index: usize) KeyPath {
        return .{ .key = self.key, .index = index };
    }

    fn in(self: KeyPath, field: []const u8) KeyPath {
        return .{ .key = self.key, .name = self.name, .index = self.index, .field = field };
    }

    pub fn format(self: KeyPath, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("\"{s}", .{self.key});
        if (self.name) |name| try writer.print(".{s}", .{name});
        if (self.index) |index| try writer.print("[{d}]", .{index});
        if (self.field) |field| try writer.print(".{s}", .{field});
        try writer.writeByte('"');
    }
};

/// `"alloc", "free" or "close"` for the values of an enum that the config file names.
fn quotedTags(comptime E: type) []const u8 {
    comptime {
        const names = std.meta.fieldNames(E);
        var text: []const u8 = "";
        for (names, 0..) |name, i| {
            if (i > 0) text = text ++ (if (i + 1 == names.len) " or " else ", ");
            text = text ++ "\"" ++ name ++ "\"";
        }
        return text;
    }
}

/// Turns the JSON value of a config file into a `Config`. Every failure leaves the reason in
/// `diagnostic`.
const Parser = struct {
    allocator: std.mem.Allocator,
    diagnostic: *Diagnostic,

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) ConfigError {
        self.diagnostic.message = std.fmt.allocPrint(self.allocator, fmt, args) catch return ConfigError.OutOfMemory;
        return ConfigError.InvalidConfigFormat;
    }

    fn config(self: *Parser, root: std.json.Value) ConfigError!Config {
        if (root != .object) return self.fail("the top level must be an object", .{});
        const obj = root.object;
        try self.rejectUnknownKeys(obj, &top_level_keys, null);
        // Editors read the schema that the file names. Zwanzig only checks that it is a name.
        if (obj.get("$schema")) |value| {
            if (value != .string) return self.fail("\"$schema\" must be a string", .{});
        }

        const enabled_rules = obj.get("enabled_rules");
        const disabled_rules = obj.get("disabled_rules");
        if (enabled_rules != null and disabled_rules != null) {
            self.diagnostic.message = try self.allocator.dupe(u8, "\"enabled_rules\" and \"disabled_rules\" are mutually exclusive");
            return ConfigError.MutuallyExclusiveFields;
        }

        var result: Config = .{ .rule_filter = .none };
        errdefer result.deinit(self.allocator);

        if (obj.get("max_worklist_steps")) |value| {
            result.max_worklist_steps = try self.positiveInteger(usize, value, .{ .key = "max_worklist_steps" });
        }
        if (obj.get("max_states_per_point")) |value| {
            result.max_states_per_point = try self.positiveInteger(u32, value, .{ .key = "max_states_per_point" });
        }
        if (obj.get("escape_max_depth")) |value| {
            result.escape_max_depth = try self.positiveInteger(u32, value, .{ .key = "escape_max_depth" });
        }
        if (obj.get("use_widening")) |value| {
            if (value != .bool) return self.fail("\"use_widening\" must be true or false", .{});
            result.use_widening = value.bool;
        }
        if (obj.get("rules")) |value| {
            result.rules = try self.ruleSettingsList(value, .{ .key = "rules" });
        }
        if (obj.get("resource_models")) |value| {
            result.resource_models = try self.resourceModels(value, .{ .key = "resource_models" });
        }
        if (obj.get("escape_models")) |value| {
            result.escape_models = try self.escapeModels(value, .{ .key = "escape_models" });
        }
        if (obj.get("exclude")) |value| {
            result.exclude = try self.stringArray(value, .{ .key = "exclude" });
        }
        // The list goes into a local first: a union initializer writes the tag before it
        // evaluates the payload, so a failing `try` inside it would leave `result` with the
        // tag of a list that does not exist, for the `errdefer` above to free.
        if (enabled_rules) |value| {
            const rules = try self.stringArray(value, .{ .key = "enabled_rules" });
            result.rule_filter = .{ .allowlist = rules };
        } else if (disabled_rules) |value| {
            const rules = try self.stringArray(value, .{ .key = "disabled_rules" });
            result.rule_filter = .{ .blocklist = rules };
        }
        return result;
    }

    /// A key that zwanzig does not know is an error: a mistyped key would otherwise change
    /// what a run analyzes without a message.
    fn rejectUnknownKeys(self: *Parser, obj: std.json.ObjectMap, known: []const []const u8, parent: ?KeyPath) ConfigError!void {
        var entries = obj.iterator();
        while (entries.next()) |entry| {
            const key = entry.key_ptr.*;
            const is_known = for (known) |known_key| {
                if (std.mem.eql(u8, known_key, key)) break true;
            } else false;
            if (is_known) continue;

            var message: std.Io.Writer.Allocating = .init(self.allocator);
            defer message.deinit();
            self.writeUnknownKey(&message.writer, key, known, parent) catch return ConfigError.OutOfMemory;
            self.diagnostic.message = try message.toOwnedSlice();
            return ConfigError.InvalidConfigFormat;
        }
    }

    fn writeUnknownKey(_: *Parser, writer: *std.Io.Writer, key: []const u8, known: []const []const u8, parent: ?KeyPath) std.Io.Writer.Error!void {
        try writer.print("unknown key \"{s}\"", .{key});
        if (parent) |path| try writer.print(" in {f}", .{path});
        if (name_suggestion.closest(known, key)) |suggestion| {
            try writer.print("; did you mean \"{s}\"?", .{suggestion});
            return;
        }
        try writer.writeAll("; the known keys are ");
        for (known, 0..) |known_key, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("\"{s}\"", .{known_key});
        }
    }

    fn positiveInteger(self: *Parser, comptime T: type, value: std.json.Value, path: KeyPath) ConfigError!T {
        if (value != .integer or value.integer <= 0) return self.fail("{f} must be a positive integer", .{path});
        return std.math.cast(T, value.integer) orelse
            self.fail("{f} must be at most {d}", .{ path, std.math.maxInt(T) });
    }

    fn string(self: *Parser, value: std.json.Value, path: KeyPath) ConfigError![]const u8 {
        if (value != .string) return self.fail("{f} must be a string", .{path});
        return self.allocator.dupe(u8, value.string);
    }

    fn optionalString(self: *Parser, obj: std.json.ObjectMap, parent: KeyPath, field: []const u8) ConfigError!?[]const u8 {
        const value = obj.get(field) orelse return null;
        return try self.string(value, parent.in(field));
    }

    fn stringArray(self: *Parser, value: std.json.Value, path: KeyPath) ConfigError![]const []const u8 {
        if (value != .array) return self.fail("{f} must be an array of strings", .{path});
        const items = value.array.items;

        const strings = try self.allocator.alloc([]const u8, items.len);
        var filled: usize = 0;
        errdefer {
            for (strings[0..filled]) |item| self.allocator.free(item);
            self.allocator.free(strings);
        }
        for (items, 0..) |item, i| {
            strings[filled] = try self.string(item, path.at(i));
            filled += 1;
        }
        return strings;
    }

    fn enumTag(self: *Parser, comptime E: type, obj: std.json.ObjectMap, parent: KeyPath, field: []const u8) ConfigError!E {
        const expected = comptime quotedTags(E);
        const value = obj.get(field) orelse
            return self.fail("{f} is required; it must be " ++ expected, .{parent.in(field)});
        if (value == .string) {
            if (std.meta.stringToEnum(E, value.string)) |tag| return tag;
        }
        return self.fail("{f} must be " ++ expected, .{parent.in(field)});
    }

    fn ruleSettingsList(self: *Parser, value: std.json.Value, path: KeyPath) ConfigError![]const RuleSettings {
        if (value != .object) return self.fail("{f} must be an object with a key for each rule", .{path});

        const list = try self.allocator.alloc(RuleSettings, value.object.count());
        var filled: usize = 0;
        errdefer freeRuleSettings(self.allocator, list[0..filled], list);
        var entries = value.object.iterator();
        while (entries.next()) |entry| {
            list[filled] = try self.ruleSettings(entry.key_ptr.*, entry.value_ptr.*, path);
            filled += 1;
        }
        return list;
    }

    fn ruleSettings(self: *Parser, rule: []const u8, value: std.json.Value, parent: KeyPath) ConfigError!RuleSettings {
        const path: KeyPath = .{ .key = parent.key, .name = rule };
        if (value != .object) return self.fail("{f} must be an object", .{path});
        const obj = value.object;
        try self.rejectUnknownKeys(obj, keysOfRule(rule), path);

        var settings: RuleSettings = .{ .rule = "" };
        if (obj.get("severity") != null) {
            settings.severity = (try self.enumTag(SeverityName, obj, path, "severity")).severity();
        }
        if (obj.get("possible") != null) {
            settings.possible = try self.enumTag(PossibleSeverity, obj, path, "possible");
        }
        if (obj.get("report_defaults")) |flag| {
            if (flag != .bool) return self.fail("{f} must be true or false", .{path.in("report_defaults")});
            settings.report_defaults = flag.bool;
        }
        inline for (comptime std.meta.fieldNames(NamingOptions)) |name| {
            if (obj.get(name)) |styles| {
                @field(settings.naming, name) = try self.namingStyles(styles, path.in(name));
            }
        }
        settings.rule = try self.allocator.dupe(u8, rule);
        return settings;
    }

    fn namingStyles(self: *Parser, value: std.json.Value, path: KeyPath) ConfigError!NamingStyles {
        const expected = "{f} must be an array of " ++ comptime quotedTags(NamingStyle);
        if (value != .array) return self.fail(expected, .{path});
        var styles: NamingStyles = .{};
        for (value.array.items) |item| {
            if (item != .string) return self.fail(expected, .{path});
            styles.insert(std.meta.stringToEnum(NamingStyle, item.string) orelse return self.fail(expected, .{path}));
        }
        return styles;
    }

    fn resourceModels(self: *Parser, value: std.json.Value, path: KeyPath) ConfigError![]const ResourceModel {
        if (value != .array) return self.fail("{f} must be an array of objects", .{path});
        const items = value.array.items;

        const models = try self.allocator.alloc(ResourceModel, items.len);
        var filled: usize = 0;
        errdefer freeResourceModels(self.allocator, models[0..filled], models);
        for (items, 0..) |item, i| {
            models[filled] = try self.resourceModel(item, path.at(i));
            filled += 1;
        }
        return models;
    }

    fn resourceModel(self: *Parser, value: std.json.Value, path: KeyPath) ConfigError!ResourceModel {
        if (value != .object) return self.fail("{f} must be an object", .{path});
        const obj = value.object;
        try self.rejectUnknownKeys(obj, &resource_model_keys, path);

        var model: ResourceModel = .{ .kind = try self.enumTag(ResourceModelKind, obj, path, "kind") };
        errdefer model.deinit(self.allocator);
        model.method_name = try self.optionalString(obj, path, "method_name");
        model.receiver_type = try self.receiverType(obj, path);
        model.return_type = try self.optionalString(obj, path, "return_type");
        model.fqn = try self.optionalString(obj, path, "fqn");
        return model;
    }

    fn escapeModels(self: *Parser, value: std.json.Value, path: KeyPath) ConfigError![]const EscapeModel {
        if (value != .array) return self.fail("{f} must be an array of objects", .{path});
        const items = value.array.items;

        const models = try self.allocator.alloc(EscapeModel, items.len);
        var filled: usize = 0;
        errdefer freeEscapeModels(self.allocator, models[0..filled], models);
        for (items, 0..) |item, i| {
            models[filled] = try self.escapeModel(item, path.at(i));
            filled += 1;
        }
        return models;
    }

    fn escapeModel(self: *Parser, value: std.json.Value, path: KeyPath) ConfigError!EscapeModel {
        if (value != .object) return self.fail("{f} must be an object", .{path});
        const obj = value.object;
        try self.rejectUnknownKeys(obj, &escape_model_keys, path);

        var model: EscapeModel = .{ .captures_into = try self.enumTag(EscapeCapture, obj, path, "captures_into") };
        errdefer model.deinit(self.allocator);
        model.param_indices = try self.paramIndices(obj, path.in("param_indices"));
        model.fqn = try self.optionalString(obj, path, "fqn");
        model.method_name = try self.optionalString(obj, path, "method_name");
        model.receiver_type = try self.receiverType(obj, path);

        if (model.fqn == null and model.method_name == null and model.receiver_type == null) {
            return self.fail("{f} needs \"fqn\", \"method_name\" or \"receiver_type\" to say which calls it matches", .{path});
        }
        return model;
    }

    /// A receiver is compared by the name of its type, without a pointer and generic arguments,
    /// so a model for any other type expression matches nothing.
    fn receiverType(self: *Parser, obj: std.json.ObjectMap, path: KeyPath) ConfigError!?[]const u8 {
        const name = try self.optionalString(obj, path, "receiver_type") orelse return null;
        errdefer self.allocator.free(name);
        const is_quoted = std.mem.indexOf(u8, name, "@\"") != null;
        if (name.len == 0 or (!is_quoted and std.mem.indexOfNone(u8, name, type_name_chars) != null)) {
            return self.fail("{f} must be the name of a type without a pointer and without arguments, such as \"Sink\" or \"std.ArrayList\"", .{path.in("receiver_type")});
        }
        return name;
    }

    const type_name_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.";

    fn paramIndices(self: *Parser, obj: std.json.ObjectMap, path: KeyPath) ConfigError![]const u32 {
        const expected = "{f} must be a non-empty array of non-negative integers";
        const value = obj.get("param_indices") orelse return self.fail("{f} is required", .{path});
        if (value != .array or value.array.items.len == 0) return self.fail(expected, .{path});
        const items = value.array.items;

        const indices = try self.allocator.alloc(u32, items.len);
        errdefer self.allocator.free(indices);
        for (items, indices) |item, *index| {
            if (item != .integer) return self.fail(expected, .{path});
            index.* = std.math.cast(u32, item.integer) orelse return self.fail(expected, .{path});
        }
        return indices;
    }
};

pub fn freeStrings(allocator: std.mem.Allocator, strings: []const []const u8) void {
    for (strings) |string| allocator.free(string);
    allocator.free(strings);
}

pub fn freeRuleSettings(allocator: std.mem.Allocator, list: []const RuleSettings, storage: []const RuleSettings) void {
    for (list) |settings| allocator.free(settings.rule);
    allocator.free(storage);
}

/// Frees `models` and the strings of its entries. `storage` is the allocation that holds
/// them; it is longer than `models` only while a list is being filled.
pub fn freeResourceModels(allocator: std.mem.Allocator, models: []const ResourceModel, storage: []const ResourceModel) void {
    for (models) |model| model.deinit(allocator);
    allocator.free(storage);
}

pub fn freeEscapeModels(allocator: std.mem.Allocator, models: []const EscapeModel, storage: []const EscapeModel) void {
    for (models) |model| model.deinit(allocator);
    allocator.free(storage);
}

fn parseForTest(content: []const u8) ConfigError!Config {
    var diagnostic: Diagnostic = .{};
    defer diagnostic.deinit(std.testing.allocator);
    return parseConfig(std.testing.allocator, content, &diagnostic);
}

test "parseConfig: empty config" {
    const allocator = std.testing.allocator;
    const content = "{}";
    var config = try parseForTest(content);
    defer config.deinit(allocator);

    try std.testing.expectEqual(RuleFilter.none, config.rule_filter);
}

test "parseConfig: enabled_rules" {
    const allocator = std.testing.allocator;
    const content =
        \\{
        \\  "enabled_rules": ["empty-catch", "dupe-import"]
        \\}
    ;
    var config = try parseForTest(content);
    defer config.deinit(allocator);

    switch (config.rule_filter) {
        .allowlist => |list| {
            try std.testing.expectEqual(@as(usize, 2), list.len);
            try std.testing.expectEqualStrings("empty-catch", list[0]);
            try std.testing.expectEqualStrings("dupe-import", list[1]);
        },
        else => return error.UnexpectedFilterType,
    }
}

test "parseConfig: disabled_rules" {
    const allocator = std.testing.allocator;
    const content =
        \\{
        \\  "disabled_rules": ["todo", "unused-decl"]
        \\}
    ;
    var config = try parseForTest(content);
    defer config.deinit(allocator);

    switch (config.rule_filter) {
        .blocklist => |list| {
            try std.testing.expectEqual(@as(usize, 2), list.len);
            try std.testing.expectEqualStrings("todo", list[0]);
            try std.testing.expectEqualStrings("unused-decl", list[1]);
        },
        else => return error.UnexpectedFilterType,
    }
}

test "parseConfig: mutual exclusion" {
    const content =
        \\{
        \\  "enabled_rules": ["empty-catch"],
        \\  "disabled_rules": ["todo"]
        \\}
    ;
    const result = parseForTest(content);
    try std.testing.expectError(ConfigError.MutuallyExclusiveFields, result);
}

test "parseConfig: invalid JSON" {
    const content = "{invalid json}";
    const result = parseForTest(content);
    try std.testing.expectError(ConfigError.InvalidJson, result);
}

test "parseConfig: not an object" {
    const content = "[]";
    const result = parseForTest(content);
    try std.testing.expectError(ConfigError.InvalidConfigFormat, result);
}

test "parseConfig: enabled_rules not an array" {
    const content =
        \\{
        \\  "enabled_rules": "empty-catch"
        \\}
    ;
    const result = parseForTest(content);
    try std.testing.expectError(ConfigError.InvalidConfigFormat, result);
}

test "parseConfig: enabled_rules contains non-string" {
    const content =
        \\{
        \\  "enabled_rules": ["empty-catch", 42]
        \\}
    ;
    const result = parseForTest(content);
    try std.testing.expectError(ConfigError.InvalidConfigFormat, result);
}

test "parseConfig: exclude keeps the patterns as written, next to a rule filter" {
    const allocator = std.testing.allocator;
    const content =
        \\{
        \\  "disabled_rules": ["todo"],
        \\  "exclude": [".tmp", "vendor/", "src/generated/**"]
        \\}
    ;
    var cfg = try parseForTest(content);
    defer cfg.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 3), cfg.exclude.len);
    try std.testing.expectEqualStrings(".tmp", cfg.exclude[0]);
    try std.testing.expectEqualStrings("vendor/", cfg.exclude[1]);
    try std.testing.expectEqualStrings("src/generated/**", cfg.exclude[2]);
    try std.testing.expectEqual(@as(usize, 1), cfg.rule_filter.blocklist.len);
}

test "parseConfig: exclude must be an array of strings" {
    try expectInvalid("\"exclude\" must be an array of strings",
        \\{ "exclude": "vendor" }
    );
    try expectInvalid("\"exclude[1]\" must be a string",
        \\{ "exclude": ["vendor", 1] }
    );
    try expectInvalid("\"enabled_rules[0]\" must be a string",
        \\{ "exclude": ["vendor"], "enabled_rules": [1] }
    );
}

test "loadConfig: file not found" {
    const allocator = std.testing.allocator;
    var diagnostic: Diagnostic = .{};
    defer diagnostic.deinit(allocator);
    const result = loadConfig(compat.defaultContext(), allocator, "nonexistent.json", &diagnostic);
    try std.testing.expectError(ConfigError.FileNotFound, result);
}

test "parseConfig: resource_models" {
    const allocator = std.testing.allocator;
    const content =
        \\{
        \\  "resource_models": [
        \\    {"kind": "open", "method_name": "MyPool.open", "return_type": "MyResource"},
        \\    {"kind": "close", "method_name": "close", "receiver_type": "MyResource"}
        \\  ]
        \\}
    ;
    var config = try parseForTest(content);
    defer config.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), config.resource_models.len);

    const open_model = config.resource_models[0];
    try std.testing.expectEqual(ResourceModelKind.open, open_model.kind);
    try std.testing.expectEqualStrings("MyPool.open", open_model.method_name.?);
    try std.testing.expectEqualStrings("MyResource", open_model.return_type.?);
    try std.testing.expect(open_model.receiver_type == null);

    const close_model = config.resource_models[1];
    try std.testing.expectEqual(ResourceModelKind.close, close_model.kind);
    try std.testing.expectEqualStrings("close", close_model.method_name.?);
    try std.testing.expectEqualStrings("MyResource", close_model.receiver_type.?);
    try std.testing.expect(close_model.return_type == null);
}

test "parseConfig: resource_models with fqn" {
    const allocator = std.testing.allocator;
    const content =
        \\{
        \\  "resource_models": [
        \\    {"kind": "alloc", "fqn": "mymodule.createResource"}
        \\  ]
        \\}
    ;
    var config = try parseForTest(content);
    defer config.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), config.resource_models.len);
    try std.testing.expectEqual(ResourceModelKind.alloc, config.resource_models[0].kind);
    try std.testing.expectEqualStrings("mymodule.createResource", config.resource_models[0].fqn.?);
}

test "parseConfig: resource_models free_owned" {
    const allocator = std.testing.allocator;
    const content =
        \\{
        \\  "resource_models": [
        \\    {"kind": "free_owned", "method_name": "deinit", "receiver_type": "MyType"}
        \\  ]
        \\}
    ;
    var config = try parseForTest(content);
    defer config.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), config.resource_models.len);
    try std.testing.expectEqual(ResourceModelKind.free_owned, config.resource_models[0].kind);
    try std.testing.expectEqualStrings("deinit", config.resource_models[0].method_name.?);
    try std.testing.expectEqualStrings("MyType", config.resource_models[0].receiver_type.?);
}

test "parseConfig: escape_models" {
    const allocator = std.testing.allocator;
    const content =
        \\{
        \\  "escape_models": [
        \\    {"fqn": "std.process.Child.init", "param_indices": [0], "captures_into": "return"},
        \\    {"method_name": "append", "receiver_type": "std.ArrayList", "param_indices": [0], "captures_into": "receiver"}
        \\  ]
        \\}
    ;
    var config = try parseForTest(content);
    defer config.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), config.escape_models.len);
    const first = config.escape_models[0];
    try std.testing.expectEqualStrings("std.process.Child.init", first.fqn.?);
    try std.testing.expectEqual(@as(usize, 1), first.param_indices.len);
    try std.testing.expectEqual(@as(u32, 0), first.param_indices[0]);
    try std.testing.expectEqual(EscapeCapture.@"return", first.captures_into);

    const second = config.escape_models[1];
    try std.testing.expectEqualStrings("append", second.method_name.?);
    try std.testing.expectEqualStrings("std.ArrayList", second.receiver_type.?);
    try std.testing.expectEqual(EscapeCapture.receiver, second.captures_into);
}

test "parseConfig: resource_models invalid kind" {
    const content =
        \\{
        \\  "resource_models": [
        \\    {"kind": "invalid_kind"}
        \\  ]
        \\}
    ;
    const result = parseForTest(content);
    try std.testing.expectError(ConfigError.InvalidConfigFormat, result);
}

test "Config.matchResourceModel" {
    var cfg = Config{
        .rule_filter = .none,
        .resource_models = &.{
            ResourceModel{ .kind = .open, .method_name = "acquire" },
            ResourceModel{ .kind = .close, .method_name = "release", .receiver_type = "MyHandle" },
            ResourceModel{ .kind = .alloc, .fqn = "mymodule.createResource" },
            ResourceModel{ .kind = .free_owned, .method_name = "deinit", .receiver_type = "MyType" },
        },
    };

    // Match by method name only
    const open_match = cfg.matchResourceModel("acquire", null, null, null);
    try std.testing.expectEqual(ResourceModelKind.open, open_match.?);

    // Match by method name + receiver type
    const close_match = cfg.matchResourceModel("release", "MyHandle", null, null);
    try std.testing.expectEqual(ResourceModelKind.close, close_match.?);

    // No match - wrong receiver type
    const no_match = cfg.matchResourceModel("release", "OtherHandle", null, null);
    try std.testing.expect(no_match == null);

    // No match - unknown method
    const unknown_match = cfg.matchResourceModel("unknown", null, null, null);
    try std.testing.expect(unknown_match == null);

    // Match by FQN
    const fqn_match = cfg.matchResourceModel("createResource", null, null, "mymodule.createResource");
    try std.testing.expectEqual(ResourceModelKind.alloc, fqn_match.?);

    // Match by receiver type + method name
    const free_owned_match = cfg.matchResourceModel("deinit", "MyType", null, null);
    try std.testing.expectEqual(ResourceModelKind.free_owned, free_owned_match.?);

    // No FQN match - wrong FQN
    const no_fqn_match = cfg.matchResourceModel("createResource", null, null, "othermodule.createResource");
    try std.testing.expect(no_fqn_match == null);

    // FQN match takes precedence - even if method name alone would match
    // (the model with fqn should only match when fqn is provided and matches)
}

test "Config.matchResourceModel with return_type" {
    var cfg = Config{
        .rule_filter = .none,
        .resource_models = &.{
            ResourceModel{ .kind = .open, .return_type = "MyResource" },
        },
    };

    // Match by return type
    const rt_match = cfg.matchResourceModel("customAcquire", null, "MyResource", null);
    try std.testing.expectEqual(ResourceModelKind.open, rt_match.?);

    // No match - different return type
    const no_rt_match = cfg.matchResourceModel("customAcquire", null, "OtherType", null);
    try std.testing.expect(no_rt_match == null);
}

fn expectConfigError(expected_error: ConfigError, expected_message: []const u8, content: []const u8) !void {
    const allocator = std.testing.allocator;
    var diagnostic: Diagnostic = .{};
    defer diagnostic.deinit(allocator);
    try std.testing.expectError(expected_error, parseConfig(allocator, content, &diagnostic));
    try std.testing.expectEqualStrings(expected_message, diagnostic.message);
}

fn expectInvalid(expected_message: []const u8, content: []const u8) !void {
    try expectConfigError(ConfigError.InvalidConfigFormat, expected_message, content);
}

test "parseConfig: an unknown top-level key is an error with the closest key" {
    try expectInvalid("unknown key \"enabled_rule\"; did you mean \"enabled_rules\"?",
        \\{"enabled_rule": ["dupe-import"], "excludes": 1}
    );
    try expectInvalid("unknown key \"excludes\"; did you mean \"exclude\"?",
        \\{"enabled_rules": ["dupe-import"], "excludes": ["vendor"]}
    );
    try expectInvalid("unknown key \"models\"; the known keys are \"$schema\", \"enabled_rules\", \"disabled_rules\", \"rules\", \"exclude\", " ++
        "\"max_worklist_steps\", \"max_states_per_point\", \"use_widening\", \"escape_max_depth\", " ++
        "\"resource_models\", \"escape_models\"",
        \\{"models": {}}
    );
}

test "parseConfig: an unknown key of a model is an error that names the entry" {
    try expectInvalid("unknown key \"methodName\" in \"resource_models[1]\"; did you mean \"method_name\"?",
        \\{"resource_models": [
        \\  {"kind": "open", "method_name": "acquire"},
        \\  {"kind": "close", "methodName": "release"}
        \\]}
    );
    try expectInvalid("unknown key \"return_type\" in \"escape_models[0]\"; the known keys are \"fqn\", \"method_name\", " ++
        "\"receiver_type\", \"param_indices\", \"captures_into\"",
        \\{"escape_models": [
        \\  {"fqn": "a.b", "param_indices": [0], "captures_into": "return", "return_type": "T"}
        \\]}
    );
}

test "parseConfig: a value of the wrong type names the key and what it must be" {
    try expectInvalid("the top level must be an object", "[]");
    try expectInvalid("\"enabled_rules\" must be an array of strings",
        \\{"enabled_rules": "dupe-import"}
    );
    try expectInvalid("\"disabled_rules[1]\" must be a string",
        \\{"disabled_rules": ["dupe-import", 42]}
    );
    try expectInvalid("\"exclude\" must be an array of strings",
        \\{"exclude": {"vendor": true}}
    );
    try expectInvalid("\"max_worklist_steps\" must be a positive integer",
        \\{"max_worklist_steps": "200000"}
    );
    try expectInvalid("\"max_states_per_point\" must be a positive integer",
        \\{"max_states_per_point": 0}
    );
    try expectInvalid("\"escape_max_depth\" must be at most 4294967295",
        \\{"escape_max_depth": 4294967296}
    );
    try expectInvalid("\"use_widening\" must be true or false",
        \\{"use_widening": "yes"}
    );
}

test "parseConfig: errors in resource_models name the entry and the field" {
    try expectInvalid("\"resource_models\" must be an array of objects",
        \\{"resource_models": {"kind": "open"}}
    );
    try expectInvalid("\"resource_models[0]\" must be an object",
        \\{"resource_models": ["open"]}
    );
    try expectInvalid("\"resource_models[0].kind\" is required; it must be \"alloc\", \"free\", \"free_owned\", \"open\" or \"close\"",
        \\{"resource_models": [{"method_name": "acquire"}]}
    );
    try expectInvalid("\"resource_models[1].kind\" must be \"alloc\", \"free\", \"free_owned\", \"open\" or \"close\"",
        \\{"resource_models": [{"kind": "open"}, {"kind": "release"}]}
    );
    try expectInvalid("\"resource_models[0].receiver_type\" must be a string",
        \\{"resource_models": [{"kind": "open", "method_name": "acquire", "receiver_type": 1, "fqn": "a.b"}]}
    );
    try expectInvalid("\"resource_models[0].receiver_type\" must be the name of a type without a pointer and without arguments, such as \"Sink\" or \"std.ArrayList\"",
        \\{"resource_models": [{"kind": "free_owned", "method_name": "deinit", "receiver_type": "*const Pool"}]}
    );
}

test "parseConfig: errors in escape_models name the entry and the field" {
    try expectInvalid("\"escape_models[0].captures_into\" must be \"return\", \"receiver\", \"global\" or \"thread\"",
        \\{"escape_models": [{"fqn": "a.b", "param_indices": [0], "captures_into": "heap"}]}
    );
    try expectInvalid("\"escape_models[0].param_indices\" is required",
        \\{"escape_models": [{"fqn": "a.b", "captures_into": "return"}]}
    );
    try expectInvalid("\"escape_models[0].param_indices\" must be a non-empty array of non-negative integers",
        \\{"escape_models": [{"fqn": "a.b", "param_indices": [0, -1], "captures_into": "return"}]}
    );
    try expectInvalid("\"escape_models[0].param_indices\" must be a non-empty array of non-negative integers",
        \\{"escape_models": [{"fqn": "a.b", "param_indices": [], "captures_into": "return"}]}
    );
    try expectInvalid("\"escape_models[1].method_name\" must be a string",
        \\{"escape_models": [
        \\  {"fqn": "a.b", "param_indices": [0], "captures_into": "return"},
        \\  {"fqn": "a.c", "method_name": 7, "param_indices": [0], "captures_into": "return"}
        \\]}
    );
    try expectInvalid("\"escape_models[0].receiver_type\" must be the name of a type without a pointer and without arguments, such as \"Sink\" or \"std.ArrayList\"",
        \\{"escape_models": [{"receiver_type": "*Sink", "param_indices": [0], "captures_into": "receiver"}]}
    );
    inline for (.{ "", "?*Sink", "[]Sink", " Sink", "std.ArrayList(u8)" }) |name| {
        try expectInvalid("\"escape_models[0].receiver_type\" must be the name of a type without a pointer and without arguments, such as \"Sink\" or \"std.ArrayList\"", "{\"escape_models\": [{\"receiver_type\": \"" ++ name ++ "\", \"param_indices\": [0], \"captures_into\": \"receiver\"}]}");
    }
    try expectInvalid("\"escape_models[0]\" needs \"fqn\", \"method_name\" or \"receiver_type\" to say which calls it matches",
        \\{"escape_models": [{"param_indices": [0], "captures_into": "return"}]}
    );
}

test "parseConfig: a JSON syntax error has the line and the column" {
    try expectConfigError(ConfigError.InvalidJson, "line 3, column 3: syntax error",
        \\{
        \\  "enabled_rules": ["dupe-import"],
        \\  exclude: []
        \\}
    );
    try expectConfigError(ConfigError.InvalidJson, "line 1, column 34: unexpected end of input",
        \\{"enabled_rules": ["dupe-import"]
    );
}

test "parseConfig: enabled_rules with disabled_rules says that they are mutually exclusive" {
    try expectConfigError(ConfigError.MutuallyExclusiveFields, "\"enabled_rules\" and \"disabled_rules\" are mutually exclusive",
        \\{"enabled_rules": ["dupe-import"], "disabled_rules": []}
    );
}

test "parseConfig: empty lists are valid" {
    var cfg = try parseForTest(
        \\{"disabled_rules": [], "exclude": [], "resource_models": [], "escape_models": []}
    );
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), cfg.rule_filter.blocklist.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.resource_models.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.escape_models.len);
}

fn expectErrorMessage(expected: []const u8, path: []const u8, err: ConfigError, message: []const u8) !void {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeError(&output.writer, path, err, .{ .message = message });
    try std.testing.expectEqualStrings(expected, output.written());
}

test "writeError: names the config file" {
    try expectErrorMessage(
        "Error: invalid config file .zwanzig.json: \"enabled_rules\" must be an array of strings\n",
        ".zwanzig.json",
        ConfigError.InvalidConfigFormat,
        "\"enabled_rules\" must be an array of strings",
    );
    try expectErrorMessage(
        "Error: invalid JSON in config file ci/zwanzig.json: line 3, column 3: syntax error\n",
        "ci/zwanzig.json",
        ConfigError.InvalidJson,
        "line 3, column 3: syntax error",
    );
    try expectErrorMessage("Error: config file not found: custom.json\n", "custom.json", ConfigError.FileNotFound, "");
    try expectErrorMessage("Error: cannot read config file conf: IsDir\n", "conf", ConfigError.ReadFailed, "IsDir");
}

test "parseConfig: the settings of rules" {
    const allocator = std.testing.allocator;
    var diagnostic: Diagnostic = .{};
    defer diagnostic.deinit(allocator);
    var parsed = try parseConfig(allocator,
        \\{"rules": {
        \\  "todo": {"severity": "error"},
        \\  "identifier-style": {},
        \\  "divide-by-zero-engine": {"severity": "warning", "possible": "off"}
        \\}}
    , &diagnostic);
    defer parsed.deinit(allocator);

    const todo = parsed.ruleSettings("todo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?Severity, .err), todo.severity);
    const identifier_style = parsed.ruleSettings("identifier-style") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?Severity, null), identifier_style.severity);
    const divide = parsed.ruleSettings("divide-by-zero-engine") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?Severity, .warning), divide.severity);
    try std.testing.expectEqual(@as(?PossibleSeverity, .off), divide.possible);
    try std.testing.expect(parsed.ruleSettings("unused-decl") == null);
}

test "parseConfig: invalid settings of rules say where they are wrong" {
    try expectInvalid("\"rules\" must be an object with a key for each rule",
        \\{"rules": ["todo"]}
    );
    try expectInvalid("\"rules.todo\" must be an object",
        \\{"rules": {"todo": "error"}}
    );
    try expectInvalid("\"rules.todo.severity\" must be \"error\", \"warning\" or \"hint\"",
        \\{"rules": {"todo": {"severity": "off"}}}
    );
    try expectInvalid("unknown key \"severty\" in \"rules.todo\"; did you mean \"severity\"?",
        \\{"rules": {"todo": {"severty": "hint"}}}
    );
    // Only a rule that tells definite and possible findings apart has "possible".
    try expectInvalid("unknown key \"possible\" in \"rules.todo\"; the known keys are \"severity\"",
        \\{"rules": {"todo": {"possible": "off"}}}
    );
    // The entries before the invalid one are freed.
    try expectInvalid("\"rules.slice-bounds-engine.possible\" must be \"error\", \"warning\", \"hint\" or \"off\"",
        \\{"rules": {"todo": {"severity": "hint"}, "slice-bounds-engine": {"severity": "hint", "possible": "never"}}}
    );
}

test "RuleSettings: \"severity\" sets the definite findings and never raises the possible ones" {
    const expect = std.testing.expectEqual;
    const none: RuleSettings = .{ .rule = "r" };
    try expect(@as(?Severity, .warning), none.severityOf(.warning, .definite));
    try expect(@as(?Severity, .warning), none.severityOf(.warning, .possible));

    const to_error: RuleSettings = .{ .rule = "r", .severity = .err };
    try expect(@as(?Severity, .err), to_error.severityOf(.warning, .definite));
    try expect(@as(?Severity, .warning), to_error.severityOf(.warning, .possible));

    const to_hint: RuleSettings = .{ .rule = "r", .severity = .hint };
    try expect(@as(?Severity, .hint), to_hint.severityOf(.err, .definite));
    try expect(@as(?Severity, .hint), to_hint.severityOf(.err, .possible));

    const own: RuleSettings = .{ .rule = "r", .severity = .hint, .possible = .@"error" };
    try expect(@as(?Severity, .err), own.severityOf(.warning, .possible));
    const off: RuleSettings = .{ .rule = "r", .possible = .off };
    try expect(@as(?Severity, null), off.severityOf(.warning, .possible));
    try expect(@as(?Severity, .err), off.severityOf(.err, .definite));
}
