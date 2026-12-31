//! Keeps `zwanzig.schema.json` and the config parser in step. The expected keys, enum values
//! and rule names come from the tables of `config.zig` and the rule registry, and a set of
//! config files must get the same verdict from the schema and from zwanzig.

const std = @import("std");
const compat = @import("compat.zig");
const config = @import("config.zig");
const registry = @import("cli/registry.zig");
const rule_names = @import("cli/rule_names.zig");
const renamed_rules = @import("renamed_rules.zig");
const engine_base = @import("engine/base.zig");
const stack_escape = @import("checkers/stack_escape_engine.zig");

const testing = std.testing;
const Value = std.json.Value;

const schema_path = "zwanzig.schema.json";

fn readJson(path: []const u8) !std.json.Parsed(Value) {
    const content = try compat.readFileAlloc(compat.defaultContext(), testing.allocator, path, 1024 * 1024);
    defer testing.allocator.free(content.ptr[0 .. content.len + 1]);
    return std.json.parseFromSlice(Value, testing.allocator, content, .{ .allocate = .alloc_always });
}

fn member(value: Value, name: []const u8) !Value {
    return value.object.get(name) orelse {
        std.debug.print("the schema has no \"{s}\" where the test expects it\n", .{name});
        return error.MissingMember;
    };
}

fn expectKeys(properties: Value, expected: []const []const u8) !void {
    for (expected) |name| {
        _ = try member(properties, name);
    }
    var entries = properties.object.iterator();
    while (entries.next()) |entry| {
        for (expected) |name| {
            if (std.mem.eql(u8, name, entry.key_ptr.*)) break;
        } else {
            std.debug.print("the schema has \"{s}\", which zwanzig does not know\n", .{entry.key_ptr.*});
            return error.UnknownMember;
        }
    }
}

fn expectEnum(schema: Value, expected: []const []const u8) !void {
    const values = (try member(schema, "enum")).array.items;
    for (expected) |name| {
        for (values) |value| {
            if (std.mem.eql(u8, value.string, name)) break;
        } else {
            std.debug.print("an enum of the schema lacks \"{s}\"\n", .{name});
            return error.MissingEnumValue;
        }
    }
    try testing.expectEqual(expected.len, values.len);
}

test "the schema has the keys, the enum values and the rule names of zwanzig" {
    const parsed = try readJson(schema_path);
    defer parsed.deinit();
    const schema = parsed.value;
    const properties = try member(schema, "properties");
    const definitions = try member(schema, "definitions");

    try expectKeys(properties, &config.top_level_keys);
    const resource_model = try member(try member(definitions, "resourceModel"), "properties");
    try expectKeys(resource_model, &config.resource_model_keys);
    try expectEnum(try member(resource_model, "kind"), std.meta.fieldNames(config.ResourceModelKind));
    const escape_model = try member(try member(definitions, "escapeModel"), "properties");
    try expectKeys(escape_model, &config.escape_model_keys);
    try expectEnum(try member(escape_model, "captures_into"), std.meta.fieldNames(config.EscapeCapture));

    try expectEnum(try member(definitions, "namingStyle"), std.meta.fieldNames(config.NamingStyle));

    var names: [registry.known_names.len + renamed_rules.renamed.len][]const u8 = undefined;
    @memcpy(names[0..registry.known_names.len], &registry.known_names);
    for (renamed_rules.renamed, registry.known_names.len..) |rule, i| names[i] = rule.old;
    try expectEnum(try member(definitions, "ruleName"), &names);

    const rules = try member(try member(properties, "rules"), "properties");
    try expectKeys(rules, &registry.known_names);
    const validator: Validator = .{ .definitions = definitions };
    for (registry.known_names) |name| {
        errdefer std.debug.print("the settings of \"{s}\"\n", .{name});
        const settings = try member(try validator.resolve(try member(rules, name)), "properties");
        try expectKeys(settings, config.keysOfRule(name));
        if (settings.object.get("severity")) |severity| {
            try expectEnum(try validator.resolve(severity), std.meta.fieldNames(config.SeverityName));
        }
        if (settings.object.get("possible")) |possible| {
            try expectEnum(possible, std.meta.fieldNames(config.PossibleSeverity));
        }
    }
}

test "the schema states the defaults of zwanzig" {
    const parsed = try readJson(schema_path);
    defer parsed.deinit();
    const properties = try member(parsed.value, "properties");
    const limits: engine_base.AnalysisLimits = .{};

    var checked: usize = 0;
    inline for (comptime std.meta.fieldNames(engine_base.AnalysisLimits)) |name| {
        const expected = @field(limits, name);
        const default = try member(try member(properties, name), "default");
        if (@TypeOf(expected) == bool) {
            try testing.expectEqual(expected, default.bool);
        } else {
            try testing.expectEqual(@as(i64, @intCast(expected)), default.integer);
        }
        checked += 1;
    }
    const depth = try member(try member(properties, "escape_max_depth"), "default");
    try testing.expectEqual(@as(i64, stack_escape.default_helper_depth), depth.integer);
    checked += 1;

    // A default that nothing above compares could be anything.
    var defaults: usize = 0;
    var entries = properties.object.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.object.get("default") != null) defaults += 1;
    }
    try testing.expectEqual(checked, defaults);
}

/// The part of JSON Schema that the schema uses. A keyword that it does not implement is an
/// error, so that the verdicts below cannot silently leave a constraint out.
const Validator = struct {
    definitions: Value,

    const Error = error{ UnknownKeyword, UnknownPattern, MissingMember };

    const annotations = [_][]const u8{ "$schema", "$id", "title", "description", "default", "definitions" };
    const type_name_pattern = "^([A-Za-z0-9_.]+|.*@\".*)$";

    fn resolve(self: Validator, schema: Value) Error!Value {
        const reference = schema.object.get("$ref") orelse return schema;
        const prefix = "#/definitions/";
        if (!std.mem.startsWith(u8, reference.string, prefix)) return error.UnknownKeyword;
        return member(self.definitions, reference.string[prefix.len..]);
    }

    fn accepts(self: Validator, unresolved: Value, value: Value) Error!bool {
        const schema = try self.resolve(unresolved);
        var entries = schema.object.iterator();
        while (entries.next()) |entry| {
            if (!try self.satisfies(schema, entry.key_ptr.*, entry.value_ptr.*, value)) return false;
        }
        return true;
    }

    fn satisfies(self: Validator, schema: Value, keyword: []const u8, argument: Value, value: Value) Error!bool {
        const Keyword = enum { type, @"enum", required, properties, additionalProperties, items, minimum, maximum, minItems, pattern, not, anyOf };
        const known = std.meta.stringToEnum(Keyword, keyword) orelse {
            for (annotations) |annotation| {
                if (std.mem.eql(u8, annotation, keyword)) return true;
            }
            std.debug.print("the test does not implement the schema keyword \"{s}\"\n", .{keyword});
            return error.UnknownKeyword;
        };
        switch (known) {
            .type => {
                const Type = enum { object, array, string, integer, boolean };
                const expected = std.meta.stringToEnum(Type, argument.string) orelse return error.UnknownKeyword;
                return switch (expected) {
                    .object => value == .object,
                    .array => value == .array,
                    .string => value == .string,
                    .integer => value == .integer,
                    .boolean => value == .bool,
                };
            },
            .@"enum" => {
                if (value != .string) return false;
                for (argument.array.items) |item| {
                    if (std.mem.eql(u8, item.string, value.string)) return true;
                }
                return false;
            },
            .required => {
                if (value != .object) return true;
                for (argument.array.items) |name| {
                    if (value.object.get(name.string) == null) return false;
                }
                return true;
            },
            .properties => {
                if (value != .object) return true;
                var entries = value.object.iterator();
                while (entries.next()) |entry| {
                    const property = argument.object.get(entry.key_ptr.*) orelse continue;
                    if (!try self.accepts(property, entry.value_ptr.*)) return false;
                }
                return true;
            },
            .additionalProperties => {
                if (argument != .bool or argument.bool) return error.UnknownKeyword;
                if (value != .object) return true;
                const properties = try member(schema, "properties");
                var entries = value.object.iterator();
                while (entries.next()) |entry| {
                    if (properties.object.get(entry.key_ptr.*) == null) return false;
                }
                return true;
            },
            .items => {
                if (value != .array) return true;
                for (value.array.items) |item| {
                    if (!try self.accepts(argument, item)) return false;
                }
                return true;
            },
            .minimum => return value != .integer or value.integer >= argument.integer,
            .maximum => return value != .integer or value.integer <= argument.integer,
            .minItems => return value != .array or value.array.items.len >= argument.integer,
            .pattern => {
                if (!std.mem.eql(u8, argument.string, type_name_pattern)) return error.UnknownPattern;
                if (value != .string) return true;
                if (std.mem.indexOf(u8, value.string, "@\"") != null) return true;
                if (value.string.len == 0) return false;
                for (value.string) |byte| {
                    if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '.') return false;
                }
                return true;
            },
            .not => return !try self.accepts(argument, value),
            .anyOf => {
                for (argument.array.items) |alternative| {
                    if (try self.accepts(alternative, value)) return true;
                }
                return false;
            },
        }
    }
};

/// Whether zwanzig starts an analysis with this config file.
fn zwanzigAccepts(content: []const u8) !bool {
    var diagnostic: config.Diagnostic = .{};
    defer diagnostic.deinit(testing.allocator);
    var parsed = config.parseConfig(testing.allocator, content, &diagnostic) catch |err| switch (err) {
        error.InvalidConfigFormat, error.MutuallyExclusiveFields => return false,
        else => return err,
    };
    defer parsed.deinit(testing.allocator);
    return rule_names.firstUnknown(&registry.known_names, parsed.rule_filter) == null and
        rule_names.firstNotCurrent(&registry.known_names, parsed.rules) == null;
}

const Verdicts = struct {
    validator: Validator,
    schema: Value,
    differences: usize = 0,
    accepted: usize = 0,
    rejected: usize = 0,

    fn compare(self: *Verdicts, comptime format: []const u8, args: anytype) !void {
        const content = try std.fmt.allocPrint(testing.allocator, format, args);
        defer testing.allocator.free(content);
        const parsed = try std.json.parseFromSlice(Value, testing.allocator, content, .{});
        defer parsed.deinit();

        const by_zwanzig = try zwanzigAccepts(content);
        const by_schema = try self.validator.accepts(self.schema, parsed.value);
        if (by_zwanzig) self.accepted += 1 else self.rejected += 1;
        if (by_zwanzig == by_schema) return;
        self.differences += 1;
        std.debug.print("zwanzig accepts: {}, the schema accepts: {}: {s}\n", .{ by_zwanzig, by_schema, content });
    }
};

/// Values of every JSON type, and the strings that one of the keys takes.
const probes = [_][]const u8{
    "true",                   "null",                "0",                              "1",                                                   "-1",         "4294967295",
    "4294967296",             "9223372036854775808", "1.5",                            "\"\"",                                                "\"x\"",      "\"todo\"",
    "\"error\"",              "\"warning\"",         "\"hint\"",                       "\"off\"",                                             "\"alloc\"",  "\"free_owned\"",
    "\"return\"",             "\"Sink\"",            "\"std.Sink\"",                   "\"*T\"",                                              "\"a(u8)\"",  "\"@\\\"a b\\\"\"",
    "[]",                     "[1]",                 "[0]",                            "[-1]",                                                "[\"todo\"]", "[\"x\"]",
    "[4294967296]",           "[\"todos\"]",         "[{}]",                           "{}",                                                  "{\"x\":1}",  "{\"todo\":{}}",
    "[\"return-local-ptr\"]", "[\"PascalCase\"]",    "[\"snake_case\",\"camelCase\"]", "[\"SCREAMING_SNAKE_CASE\",\"SCREAMING_SNAKE_CASE\"]",
};

test "the schema and zwanzig accept the same config files" {
    const parsed = try readJson(schema_path);
    defer parsed.deinit();
    var verdicts: Verdicts = .{
        .validator = .{ .definitions = try member(parsed.value, "definitions") },
        .schema = parsed.value,
    };

    try verdicts.compare("{{}}", .{});
    try verdicts.compare("[]", .{});
    try verdicts.compare("{{\"enabled_rules\": [], \"disabled_rules\": []}}", .{});
    for (probes) |probe| {
        try verdicts.compare("{{\"unknown\": {s}}}", .{probe});
        for (config.top_level_keys) |key| try verdicts.compare("{{\"{s}\": {s}}}", .{ key, probe });

        // A model that is valid but for the key that the probe replaces.
        for (config.resource_model_keys ++ .{"unknown"}) |key| {
            const kind = if (std.mem.eql(u8, key, "kind")) "" else "\"kind\": \"alloc\", ";
            try verdicts.compare("{{\"resource_models\": [{{{s}\"{s}\": {s}}}]}}", .{ kind, key, probe });
        }
        for (config.escape_model_keys ++ .{"unknown"}) |key| {
            const captures = if (std.mem.eql(u8, key, "captures_into")) "" else "\"captures_into\": \"return\", ";
            const indices = if (std.mem.eql(u8, key, "param_indices")) "" else "\"param_indices\": [0], ";
            const method = if (std.mem.eql(u8, key, "method_name")) "" else "\"method_name\": \"put\", ";
            try verdicts.compare("{{\"escape_models\": [{{{s}{s}{s}\"{s}\": {s}}}]}}", .{ captures, indices, method, key, probe });
            // Also without another way to match a call.
            if (std.mem.eql(u8, key, "method_name")) continue;
            try verdicts.compare("{{\"escape_models\": [{{{s}{s}\"{s}\": {s}}}]}}", .{ captures, indices, key, probe });
        }

        for (registry.known_names ++ .{ "todos", "return-local-ptr" }) |rule| {
            try verdicts.compare("{{\"rules\": {{\"{s}\": {s}}}}}", .{ rule, probe });
            // The keys of the rule, and keys that it does not have.
            for ([_][]const []const u8{ config.keysOfRule(rule), &.{ "possible", "unknown" } }) |keys| {
                for (keys) |key| {
                    try verdicts.compare("{{\"rules\": {{\"{s}\": {{\"{s}\": {s}}}}}}}", .{ rule, key, probe });
                }
            }
        }
    }

    try testing.expectEqual(@as(usize, 0), verdicts.differences);
    // Guards against a probe set that only ever gets one verdict.
    try testing.expect(verdicts.accepted > 100);
    try testing.expect(verdicts.rejected > 100);
}

test "the sample config file is valid" {
    const parsed = try readJson(schema_path);
    defer parsed.deinit();
    const sample = try readJson("docs/zwanzig.sample.json");
    defer sample.deinit();
    const validator: Validator = .{ .definitions = try member(parsed.value, "definitions") };
    try testing.expect(try validator.accepts(parsed.value, sample.value));
}
