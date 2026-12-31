# Output formats

Use `--format` to choose the output style.

## Positions

A finding has a range: it starts at the first character that it is about, and its end is the column after the last one. A finding about a whole file has an empty range at the start of the file. Lines and columns start at 1.

| Format | A column counts |
|---|---|
| Text, JSON | bytes, as the messages of the Zig compiler do |
| SARIF | Unicode code points (the run has `"columnKind": "unicodeCodePoints"`) |
| GitHub annotations | Unicode code points in `col` and `endColumn`, bytes in the message |

The text output marks the range with one caret for each character on its first line. A file that is gone or cannot be read at the time of the output has no source line in the text output, and its SARIF and GitHub columns count bytes; zwanzig warns about it on stderr.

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

## GitHub Actions annotations

```bash
zwanzig --format github src/
```

One [workflow command](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands) for each finding, which GitHub shows as an annotation:

```
::warning file=/home/runner/work/repo/repo/src/main.zig,line=10,col=5,title=empty-catch-engine::src/main.zig:10:5: [empty-catch-engine] Empty catch block detected
```

- The severities `error`, `warning` and `hint` become `error`, `warning` and `notice`.
- A file that does not parse gets an `error` annotation with the title `parse-error`.
- A path that cannot be read gets an `error` annotation with the title `read-error` and no line.
- A run without findings writes nothing.
- The `file` property is an absolute path, from which the runner cuts off `GITHUB_WORKSPACE`. The annotations name the right files also when the step has a `working-directory`.
- The repository has to be checked out into the workspace itself, which `actions/checkout` does by default. With its `path` input, the annotations do not appear on the files; use [SARIF](#sarif) then.
- A secondary location is part of the message, as `(related: <line>:<column>)`.

### More findings than annotations

GitHub annotates at most 10 errors, 10 warnings and 10 notices of a step, and limits a job too. The runner takes the first of each level in the order of the output:

1. the paths that cannot be read, as errors;
2. the files that do not parse, as errors;
3. the findings, by file, line and column.

The message of every other finding is in the log of the step, but it has no annotation. The output then ends with the number of these findings for each level and rule. A project with many findings sees all of them on the pull request with [SARIF](#sarif). See [CI.md](CI.md) for a workflow.
