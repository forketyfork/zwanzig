# Inline suppressions

Suppress diagnostics directly in your code using special comments.

## Suppress all rules on the next line

```zig
// zwanzig-disable-next-line
const x = problematic_code();  // No diagnostics reported for this line
```

## Suppress specific rules on the next line

```zig
// zwanzig-disable-next-line: empty-catch-engine, todo
foo() catch {};  // Only empty-catch-engine and todo suppressed
```

## Suppress rules for a region of the file

```zig
// zwanzig-disable: unused-decl
const unused1 = 1;  // Suppressed
const unused2 = 2;  // Suppressed
// zwanzig-enable: unused-decl
const unused3 = 3;  // Reported again
```

## Suppress all rules for a region

```zig
// zwanzig-disable
// Everything here is suppressed
// zwanzig-enable
```

## Suppression comment format

| Comment | Effect |
|---------|--------|
| `// zwanzig-disable-next-line` | Suppress all rules on the next line |
| `// zwanzig-disable-next-line: <rule>, <rule>` | Suppress specific rules on the next line |
| `// zwanzig-disable` | Suppress all rules until end of file or `enable` |
| `// zwanzig-disable: <rule>, <rule>` | Suppress specific rules until end of file or `enable` |
| `// zwanzig-enable` | Re-enable all rules |
| `// zwanzig-enable: <rule>, <rule>` | Re-enable specific rules |

A suppression comment is a `//` comment that starts with the directive; a doc comment (`/// zwanzig-disable`) counts too. The same text in a string literal, such as `"// zwanzig-disable"`, or in the middle of a comment has no effect. The directive is a whole word: `// zwanzig-disabled` is an ordinary comment.

## Rule names

A `<rule>` is the name of a rule or checker, as [RULES.md](RULES.md) lists them and as the diagnostic prints it in brackets. The names are separated by commas, and the comment has no other text after the colon.

A name that zwanzig does not know suppresses nothing. The `unknown-suppression` rule reports each such name at its place in the comment, with the nearest known name if there is one:

```zig
// zwanzig-disable-next-line: todo-comment
// TODO: remove
```

```
src/main.zig:1:31: warning: [unknown-suppression] Suppression comment names the unknown rule 'todo-comment'; did you mean 'todo'?
src/main.zig:2:1: hint: [todo] remove
```

The old name of a rule that is now part of another one stays valid for one release and suppresses that rule; [RULES.md](RULES.md) mentions it at the rule.

`unknown-suppression` is a rule like the others: it is on by default, its diagnostics are in the `text`, `json` and `sarif` outputs, and a run that has them exits with status 1. To turn it off, for example for code that is also checked with a newer zwanzig that knows more rules, use `--skip unknown-suppression`, `disabled_rules`, or a suppression comment that names `unknown-suppression`.
