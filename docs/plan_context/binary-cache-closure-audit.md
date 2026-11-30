# Binary-cache closure audit (2026-11-29)

The orchestrator asked every project for an audit-only inventory of what
the fleet's binary cache would push for its CI targets, and whether any of
it must stay private. tiffz audited all 11 targets in
.mechatron-prime/targets at e4e27b72 (x86_64-linux) and replied on
2026-11-29.

## Findings

- **Private: compiled code or source.**
  - **packages.default.** bin/tiffz and lib/libtiffz.a carry compiled
    code from the private libjxlz repository (JPEG XL).
  - **checks.explore-parity.** bin/tiffz-explore carries compiled code
    from the private corruption_reader repository.
  - **checks.corruption-coverage.** It keeps all of packages.default in
    its closure, through one store path in its report.
  - **The tiffz-zig-deps fixed-output derivation.** Its Zig package cache
    holds libjxlz's source. flake.nix already says never to publish it to
    a public cache.
- **Unknown.** checks.jpeg-validation-closure. Its proof binary is
  stripped and calls jpegz's validator through the full tiffz module.
- **Clean.**
  - checks.parser-closure: the parser module's source graph is proven by
    tests/parser_closure_test.
  - The six checks whose output is a single marker file.
- **Credentials.** None in any derivation or output. SSH is used only by
  the evaluating Nix to fetch the two git+ssh inputs.

## Closure hygiene (on hold)

packages.default ships an unstripped bin/tiffz and static archives whose
debug strings name the Zig toolchain's and zlib's store paths. That pulls
Zig (395 MiB), glibc, gcc-lib and coreutils into a runtime closure of
453 MiB, though a static musl binary needs none of them. The
corruption-coverage report adds the whole package to that check's
closure by printing the binary's store path.

Proposed fixes:
1. strip bin/tiffz and drop the debug paths from the archives;
2. have the report name the build without its store path.

The orchestrator asked on 2026-11-29 to hold both. The same bloat appears
in ocrz, jpegz and validate, and it is going to mechatron-prime as one
fleet pattern, to be fixed once after the cache plan settles. The audit
also forbids artifact changes while it runs.

mechatron-prime's rule, relayed by the orchestrator on 2026-11-29: "Please
do not strip objects or change build behavior solely to make cache
publication pass; any reference removal must preserve semantics and have
an independent control." A change made later for its own sake must say
why it is worth doing beyond the cache. It also needs an independent
control: the same test results and fixture outputs before and after, and
a check that fails if the reference returns.
