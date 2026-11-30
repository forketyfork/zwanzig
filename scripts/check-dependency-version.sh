#!/usr/bin/env bash
# Builds zwanzig as a dependency of test/dependency_version and checks that
# `zwanzig --version` reports zwanzig's own version, not the consumer's.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
consumer="$repo_root/test/dependency_version"

manifest_version() {
    sed -nE 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$1" | head -n1
}

expected="$(manifest_version "$repo_root/build.zig.zon")"
consumer_version="$(manifest_version "$consumer/build.zig.zon")"
if [ -z "$expected" ] || [ -z "$consumer_version" ] || [ "$expected" = "$consumer_version" ]; then
    echo "cannot tell zwanzig ('$expected') and consumer ('$consumer_version') versions apart" >&2
    exit 1
fi

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

(cd "$consumer" && zig build --cache-dir "$work_dir/cache" --prefix "$work_dir/out")

actual="$("$work_dir/out/bin/zwanzig" --version)"
case "$actual" in
    "zwanzig $expected "*)
        echo "Dependency build reports: $actual"
        ;;
    *)
        echo "expected 'zwanzig $expected ...' from a dependency build, got '$actual'" >&2
        exit 1
        ;;
esac
