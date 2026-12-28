# Release procedure

1. Update `build.zig.zon` to the target version (e.g. `0.3.0`).
2. Update version-pinned examples in `README.md` and `docs/USAGE.md`. Regular CI checks tagged source URLs and `ZWANZIG_VERSION` against `build.zig.zon`.
3. Run the scripted checklist:

   ```bash
   just release-check v0.3.0
   ```

   If `just` is not available:

   ```bash
   ./scripts/release-check.sh v0.3.0
   ```

4. Tag and publish the release from the checked commit.

## Frontend artifacts

The release workflow builds one archive per supported platform for each
embedded frontend: Zig 0.15.2, Zig 0.16.0, and Zig 0.17.1. The frontend is part of every
archive name (`zig-0.15.2`, `zig-0.16.0`, or `zig-0.17.1`), and the workflow validates all
frontends before publishing any assets.

The Zig 0.15.2 artifact is maintained through v0.17.x. v0.18.0 is the first
planned release that drops it; users who still analyze Zig 0.15.2 projects
should remain on the latest v0.17.x release.

## CPU compatibility

Release binaries are built with `-Dcpu=baseline`. Without it, Zig targets the CPU of
the build machine, and GitHub-hosted runners do not all have the same one: a binary
built on a runner with AVX-512 crashes with an illegal instruction on a runner
without it.

`scripts/check-baseline-cpu.sh` guards the Linux binaries, both in the release
workflow and on pull requests. It rejects AVX and BMI instructions in the
disassembly and runs the binary on an emulated CPU without them. The macOS and
Windows binaries use the same build flag but have no such check.

The default CPU in `build.zig` stays native: a source build normally runs on the
machine that built it.
