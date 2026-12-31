# Output formats

Use `--format` to choose the output style.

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
  "total": 2
}
```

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
- A run without findings writes nothing.
- The `file` property is an absolute path, from which the runner cuts off `GITHUB_WORKSPACE`. The annotations name the right files also when the step has a `working-directory`.
- The repository has to be checked out into the workspace itself, which `actions/checkout` does by default. With its `path` input, the annotations do not appear on the files; use [SARIF](#sarif) then.
- A secondary location is part of the message, as `(related: <line>:<column>)`.

GitHub shows only a limited number of annotations for each step and job, so a project with many findings sees more of them with [SARIF](#sarif). See [CI.md](CI.md) for a workflow.
