# Configuration

Create `.zwanzig.json` for persistent settings. It loads automatically from the current directory, or specify a path with `--config`.

## Example `.zwanzig.json`

```json
{
  "enabled_rules": ["empty-catch-engine", "dupe-import", "todo"],
  "max_worklist_steps": 400000,
  "max_states_per_point": 50
}
```

Or to disable specific rules:

```json
{
  "disabled_rules": ["todo", "unused-decl"],
  "max_worklist_steps": 400000,
  "max_states_per_point": 50
}
```

## Editor support

[`zwanzig.schema.json`](../zwanzig.schema.json) is the [JSON Schema](https://json-schema.org) of the config file. An editor that knows JSON Schema completes the keys and rule names and marks an unknown key or rule name and a value of the wrong type or out of range. Two things only zwanzig checks: the form of the `exclude` patterns, and that a number is written as a whole number (`5`, not `5.0`). Name the schema in the config file:

```json
{
  "$schema": "https://raw.githubusercontent.com/forketyfork/zwanzig/main/zwanzig.schema.json",
  "enabled_rules": ["unused-decl"]
}
```

The URL above describes the development version. To match a release, use its tag in place of `main`. The schema and the `$schema` key need a release after 0.21.0: an older zwanzig rejects the key as unknown. Zwanzig does not read the schema.

## Configuration precedence

1. CLI flags (`--do` and `--skip`) always override config file settings
2. If no CLI flags are provided, config file settings are used (if present)
3. If no config file exists and no CLI flags are provided, the default blocklist applies (`sentinel-alloc`)
4. If a config file exists but does not include `enabled_rules`/`disabled_rules`, all rules and checkers run

## Rule names

Each name in `enabled_rules`, `disabled_rules`, `--do` and `--skip` must be the name of a rule or checker of the zwanzig version that runs; [RULES.md](RULES.md) lists them. A name that zwanzig does not know is an error: zwanzig prints the name, the key or flag that has it, the nearest known name if there is one and the list of known names, and exits with status 1. It does not analyze any file. The old name of a rule that is now part of another one gives a warning for one release; [RULES.md](RULES.md) mentions it at the rule.

The config file is checked on every run, also when `--do` or `--skip` replaces its rule selection. A config file that is shared between zwanzig versions can therefore only name the rules that all of these versions know.

## Using a custom config file

```bash
zwanzig --config path/to/custom.json src/
```

## Override limits via CLI

```bash
zwanzig --max-steps 300000 --max-states-per-point 100 src/
```

## Enable loop-header widening

```bash
zwanzig --use-widening src/
```

Widening is on by default. Use `--use-widening` to force it on from the CLI (overriding config), or set `use_widening: false` in config to disable it. Where a loop goes back to its start, widening replaces the values that differ between the iterations with an unknown one, so that the analysis of the loop ends. It does not merge the paths of an `if` or a `switch`, and it keeps an iteration that holds a resource apart from one that does not. The per-point state cap (`--max-states-per-point`) remains as a safety net.

## Config file format

- `$schema`: The JSON Schema of the file, for editors (string, see [Editor support](#editor-support))
- `enabled_rules`: Array of rule names to run (allowlist mode)
- `disabled_rules`: Array of rule names to skip (blocklist mode)
- `max_worklist_steps`: Maximum worklist steps per engine run (positive integer)
- `max_states_per_point`: Maximum unique states per CFG point (positive integer)
- `use_widening`: Enable loop-header widening for convergence (boolean, default: true)
- `resource_models`: Array of custom resource model definitions (see below)
- `escape_models`: Array of escape model definitions for `stack-escape-engine` (see below)
- `escape_max_depth`: Max helper-call depth for stack escape tracking (positive integer, default: 3)
- `exclude`: Array of patterns for files and directories that a directory scan skips (see below)
- `rules`: Object with the settings of single rules (see [Settings of a rule](#settings-of-a-rule))
- `enabled_rules` and `disabled_rules` are mutually exclusive - only one can be present

Sample config: [docs/zwanzig.sample.json](zwanzig.sample.json)

## Settings of a rule

`rules` has an object for each rule that it changes. The key is the name of the rule.

```json
{
  "rules": {
    "unused-parameter": { "severity": "error" },
    "identifier-style": { "severity": "hint" },
    "divide-by-zero-engine": { "severity": "error", "possible": "off" }
  }
}
```

- `severity`: `"error"`, `"warning"` or `"hint"`. It replaces the severity of the findings of the rule, in every output format. `rules` does not turn a rule on or off; `enabled_rules`, `disabled_rules`, `--do` and `--skip` do.
- `possible`: `"error"`, `"warning"`, `"hint"` or `"off"`, for `divide-by-zero-engine`, `invalidated-pointer` and `slice-bounds-engine`. These rules tell a *definite* finding, which holds on every path where zwanzig knows the value, from a *possible* one, which holds on some of them or on a value that may be in range. `possible` sets the severity of the possible findings or turns them off.

- `report_defaults`: `true` or `false` (the default), for `swallowed-error`. With `true` the rule also reports a handler that is one value or one jump, such as `catch null` or `catch continue` (see [RULES.md](RULES.md#swallowed-error)).
- `types`, `functions`, `constants`, `variables`: lists of styles, for `identifier-style` (see [identifier-style naming styles](#identifier-style-naming-styles)).

`severity` can lower a possible finding, but it does not raise it: with `"severity": "error"` a possible finding keeps its own severity unless `possible` says otherwise.

The names in `rules` must be current rule names; an old name of a rule is an error. A config file with `rules` and without `enabled_rules` or `disabled_rules` runs all rules, as every config file does.

To adopt a rule without failing CI, give it the severity `warning` and run `zwanzig --fail-on error` (see [USAGE.md](USAGE.md#exit-status)).

## identifier-style naming styles

By default `identifier-style` follows the Zig style guide. Each of these options replaces the accepted styles of one kind of name with a list of `"PascalCase"`, `"camelCase"`, `"snake_case"` and `"SCREAMING_SNAKE_CASE"`. An empty list turns the check of that kind off.

| Option | Default | Covers |
|---|---|---|
| `types` | `["PascalCase"]` | types and functions that return a type |
| `functions` | `["camelCase"]` | functions and other callables |
| `constants` | `["snake_case"]` | constants |
| `variables` | `["snake_case"]` | variables, parameters and payloads |

Where the rule cannot tell which kind a name is, it accepts the styles of each kind that the name may be. A parameter, payload or constant that holds a function may follow the `functions` styles or those of its own kind.

Some conventions hold whatever the options say: a namespace may be snake_case or PascalCase, an alias of a type-returning function may be camelCase, and a function that returns a namespace may be camelCase or follow the `functions` styles.

For C or OS bindings, which keep the names of the C headers:

```json
{
  "rules": {
    "identifier-style": {
      "constants": ["snake_case", "SCREAMING_SNAKE_CASE"],
      "types": ["PascalCase", "snake_case", "SCREAMING_SNAKE_CASE"],
      "functions": ["camelCase", "snake_case", "SCREAMING_SNAKE_CASE"]
    }
  }
}
```

For a project that writes functions in snake_case:

```json
{
  "rules": {
    "identifier-style": { "functions": ["snake_case"] }
  }
}
```

## Errors in the config file

Zwanzig checks the whole config file before it analyzes a file. Each of these is an error: zwanzig prints the path of the config file and what is wrong, and exits with status 1.

- **The file is not JSON.** The message has the line and the column where the parser stopped.
- **A key that zwanzig does not know**, at the top level, in an entry of `resource_models` or `escape_models`, or in the object of a rule in `rules`. The message has the nearest known key, or the list of known keys.
- **A value of the wrong type or out of range.** The message has the key, with the index of the entry for a list, and what the value must be.
- **A file that `--config` names and that does not exist or cannot be read.** A missing `.zwanzig.json` in the current directory is not an error.

```
$ zwanzig src/
Error: invalid config file .zwanzig.json: unknown key "enabled_rule"; did you mean "enabled_rules"?

$ zwanzig --config ci/zwanzig.json src/
Error: invalid config file ci/zwanzig.json: "resource_models[1].kind" must be "alloc", "free", "free_owned", "open" or "close"

$ zwanzig src/
Error: invalid JSON in config file .zwanzig.json: line 3, column 3: syntax error
```

An unknown key is an error and not a warning for the same reason as an unknown rule name: a mistyped key, such as `enabled_rule` or `excludes`, would otherwise change what a run analyzes while the run looks normal. A config file that is shared between zwanzig versions can therefore only have the keys that all of these versions know.

## Exclude paths

`exclude` keeps files and directories out of a directory scan:

```json
{
  "exclude": [".tmp", "vendor", "src/generated/", "*.gen.zig"]
}
```

A name without `/` matches at any depth. A pattern with `/` is a path relative to the directory of the config file, not to the current directory or the scanned path. The `--exclude` flag adds patterns to this list; its path patterns are relative to the current directory. A path that you name on the command line is analyzed even when a pattern matches it. An invalid pattern is an error.

[USAGE.md](USAGE.md#exclude-paths) has the full pattern syntax.

## Custom resource models

Define custom resource acquisition/release patterns for `store-violations-engine`. Useful for project-specific APIs or third-party libraries.

### Example `.zwanzig.json` with resource models

```json
{
  "resource_models": [
    {
      "kind": "open",
      "method_name": "acquire",
      "return_type": "MyResource"
    },
    {
      "kind": "close",
      "method_name": "release",
      "receiver_type": "MyResource"
    },
    {
      "kind": "alloc",
      "fqn": "my_pool.allocate"
    },
    {
      "kind": "free",
      "fqn": "my_pool.deallocate"
    },
    {
      "kind": "free_owned",
      "method_name": "deinit",
      "receiver_type": "MyType"
    }
  ]
}
```

### Resource model fields

| Field | Description |
|-------|-------------|
| `kind` | Resource operation type: `alloc`, `free`, `free_owned`, `open`, or `close` |
| `method_name` | Method name to match (e.g., `"acquire"`) |
| `receiver_type` | Type of the receiver object (e.g., `"MyResource"`), see [How `receiver_type` is compared](#how-receiver_type-is-compared) |
| `return_type` | Return type of the function (e.g., `"FileHandle"`) |
| `fqn` | Fully-qualified name pattern (e.g., `"my_module.create"`) |

### Match precedence

1. Config-defined models (checked first, in order)
2. Built-in patterns (`alloc`/`free`, `create`/`destroy`, `open`/`close`)
3. Type-based detection (return types like `File`, `Dir`, etc.)

### `free_owned`

Use `free_owned` for APIs like `deinit` that free resources *owned by* a value but do not free the value itself. For example, `std.ArrayList.deinit` frees its buffer but not the list struct.

## Stack escape models

Define escape/capture rules for `stack-escape-engine`.
`resource_models` entries with `kind: "alloc"` are also used to classify heap-backed values.

### Example `.zwanzig.json` with escape models

```json
{
  "escape_max_depth": 3,
  "escape_models": [
    {
      "fqn": "std.process.Child.init",
      "param_indices": [0],
      "captures_into": "return"
    },
    {
      "method_name": "register",
      "receiver_type": "Registry",
      "param_indices": [0],
      "captures_into": "receiver"
    }
  ]
}
```

### Escape model fields

| Field | Description |
|-------|-------------|
| `fqn` | Fully-qualified name pattern (e.g., `"std.process.Child.init"`) |
| `method_name` | Method name to match (e.g., `"register"`) |
| `receiver_type` | Type of the receiver object (e.g., `"Registry"`), see [How `receiver_type` is compared](#how-receiver_type-is-compared) |
| `param_indices` | Indices of arguments that are captured (0-based) |
| `captures_into` | Where the capture escapes: `return`, `receiver`, `global`, or `thread` |

A `receiver` capture is reported only when the receiver outlives the function: it is reached through a parameter or a container-level variable. A capture into a local receiver is not reported.

The standard containers have built-in models (see `stack-escape-engine` in [RULES.md](RULES.md)). A configured model that matches a call takes precedence over them.

## How `receiver_type` is compared

Resource models and escape models compare `receiver_type` in the same way. The receiver is the value before the dot of a method call, such as a variable, a parameter, a field, a capture or the result of a call. Zwanzig finds its type through the declarations of the analyzed files. The type must be equal to `receiver_type` as the source spells it, with two parts removed:

- The pointer: `sink: *Sink` and `sink: Sink` are both a `Sink`.
- The arguments of a generic type: `list: *std.ArrayList(T)` is a `std.ArrayList`.

A `receiver_type` that is not a plain type name, such as `"*Sink"` or `"std.ArrayList(u8)"`, matches nothing and is therefore an error.

`@This()` and an alias of it stand for the name of the struct: inside `const Sink = struct { const Self = @This(); ... };` a parameter `self: *Self` is a `Sink`, and inside a function `Pool(T)` with `return struct { ... };` it is a `Pool`. A file has no name of its own, so in a file that is a struct `self: *Self` is a `Self`.

No other alias is resolved: `file: fs.File` is an `fs.File`, not a `std.fs.File`. Add one model for each spelling that the code uses.

A receiver whose type zwanzig does not find matches no model that has a `receiver_type`. Examples are an `anytype` parameter, the capture of a `switch`, and the result of a function that is not in the analyzed files. Declare the type of the variable to make the model match.
