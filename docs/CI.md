# GitHub Actions integration

There are two ways to see the findings on a pull request. Annotations need no permission and no setup. Code scanning keeps the history of the alerts and shows all of them.

## Annotations

```yaml
- name: Run zwanzig
  run: zwanzig --format github src/
```

The step fails when zwanzig finds an issue. With `--fail-on error`, only an error fails it, and warnings are still annotated. GitHub annotates only the first 10 errors and 10 warnings of a step; the log has all findings. See [OUTPUT.md](OUTPUT.md#github-actions-annotations).

## Code scanning

Publish zwanzig results to GitHub code scanning to see issues in pull requests.

### 1. Add the required permission to your workflow

```yaml
permissions:
  contents: read
  security-events: write  # Required for uploading SARIF
```

### 2. Add steps to run zwanzig and upload results

```yaml
- name: Run zwanzig analysis
  run: |
    zwanzig --format sarif src/ > results.sarif || true

- name: Upload SARIF results
  uses: github/codeql-action/upload-sarif@v3
  with:
    sarif_file: results.sarif
```

The `|| true` ensures the workflow continues even if zwanzig finds issues, so results are always uploaded.

### 3. Optional: run on every push, even if other steps fail

```yaml
- name: Run zwanzig analysis
  if: always()
  run: |
    zwanzig --format sarif src/ > results.sarif || true

- name: Upload SARIF results
  if: always()
  uses: github/codeql-action/upload-sarif@v3
  with:
    sarif_file: results.sarif
```

Results appear in:

- Security tab > Code scanning alerts
- Pull requests > Checks > Code scanning results
- Inline annotations on changed files
