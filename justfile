default:
    @just --list

build:
    zig build

test:
    zig build test
    ./scripts/check-dependency-version.sh
    ./scripts/check-cli-warnings.sh
    ./scripts/check-cli-usage.sh

run:
    zig build run

run-release:
    zig build run -Doptimize=ReleaseFast

fmt:
    #!/usr/bin/env bash
    set -euo pipefail

    zig_version="$(zig version)"
    if [ "$zig_version" != "0.15.2" ]; then
        echo "zig fmt is canonical under Zig 0.15.2; use 'nix develop .#zig015 -c just fmt'" >&2
        exit 1
    fi
    zig fmt src

lint:
    #!/usr/bin/env bash
    set -euo pipefail
    shopt -s globstar

    if [ -f validate.sh ]; then
        shellcheck validate.sh
    fi
    shellcheck scripts/*.sh
    ./scripts/check-doc-versions.sh
    ./scripts/check-doc-rule-names.sh
    ./scripts/check-test-roots.sh
    ./scripts/check-compat-apis.sh

    zig_version="$(zig version)"
    case "$zig_version" in
        0.15.2)
            zig fmt --check src/
            ;;
        0.16.0 | 0.17.1)
            ;;
        *)
            echo "unsupported Zig formatter version: $zig_version" >&2
            exit 1
            ;;
    esac

    if [ -n "${CI:-}" ]; then
        # Findings are uploaded as code-scanning alerts, so their exit status is ignored. A
        # source that does not parse is not an alert: the SARIF run reports it as an
        # unsuccessful invocation, and so does an empty file for a crashed run.
        zig build run -- --use-widening --format sarif src/**/*.zig > results.sarif || true
        if [ ! -s results.sarif ] || grep -q '"executionSuccessful": false' results.sarif; then
            echo "zwanzig did not analyze its own sources; see results.sarif" >&2
            exit 1
        fi
    else
        zig build run -- --use-widening src/**/*.zig
    fi

validate:
    ./validate.sh

ci: build test lint

# Compare the diagnostics of BASE and the working tree on the standard library, or on DIRS
[positional-arguments]
corpus-diff BASE="origin/main" *DIRS:
    ./scripts/corpus-diff.sh "$@"

release-check TAG:
    ./scripts/release-check.sh {{TAG}}
