# Output formats

Use `--format` to choose the output style.

## Positions

A finding has a range: it starts at the first character that it is about, and its end is the column after the last one. A finding about a whole file has an empty range at the start of the file. Lines and columns start at 1.

| Format | A column counts |
|---|---|
| Text, JSON | bytes, as the messages of the Zig compiler do |
| SARIF | Unicode code points (the run has `"columnKind": "unicodeCodePoints"`) |

The text output marks the range with one caret for each character on its first line. A file that is gone or cannot be read at the time of the output has no source line in the text output, and its SARIF columns count bytes; zwanzig warns about it on stderr.

## Text (default)

```bash
zwanzig --format text src/
# or simply
zwanzig src/
```

Output example:
```
Found 2 issue(s):
src/main.zig:10:5: warning: [empty-catch-engine] Empty catch block detected
src/utils.zig:23:1: warning: [unused-decl] Unused declaration: helper
```

## JSON

```bash
zwanzig --format json src/
```

Example:
```json
{
  "diagnostics": [
    {
      "file": "src/main.zig",
      "rule": "empty-catch-engine",
      "severity": "warning",
      "message": "Empty catch block detected",
      "location": {
        "start": {"line": 10, "column": 5},
        "end": {"line": 10, "column": 20}
      }
    },
    {
      "file": "src/utils.zig",
      "rule": "unused-decl",
      "severity": "warning",
      "message": "Unused declaration: helper",
      "location": {
        "start": {"line": 23, "column": 1},
        "end": {"line": 23, "column": 25}
      }
    }
  ],
  "total": 2,
  "parse_failures": [
    {"file": "src/newer.zig", "line": 4, "column": 9, "message": "expected ';' after statement"}
  ],
  "read_failures": [
    {"file": "src/closed.zig", "message": "access denied"}
  ]
}
```

`parse_failures` and `read_failures` list the files that the run could not check. Both are empty when there are none.

JSON works well with CI pipelines and editor integrations.

Diagnostics may include an optional `related` location when an issue has a secondary source range (e.g., escape origin).

## SARIF

```bash
zwanzig --format sarif src/
```

[SARIF 2.1.0](https://docs.oasis-open.org/sarif/sarif/v2.1.0/sarif-v2.1.0.html) format, supported by GitHub code scanning, VS Code's SARIF extension, and SonarQube.

Secondary locations are emitted as `relatedLocations` when available.
