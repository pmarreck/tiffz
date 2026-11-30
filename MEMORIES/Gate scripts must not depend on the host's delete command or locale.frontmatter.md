---
description: "Scripts whose output a test pins must not call the host's delete command (a wrapper on PATH may report to stderr) or sort without LC_ALL=C (locale collation reorders names with punctuation); use find -depth -delete and LC_ALL=C sort."
datetime: 2026-11-29T22:55:00-05:00 # EST
tags: [tiffz, tests, gates, stderr, locale, sort, collation, wrapper, path, determinism, isolation]
---

./test runs several shell gates outside the Nix sandbox, with the
developer's PATH and locale. Two of them broke on 2026-11-29 without any
tiffz change:

- **Stderr contracts.** The corruption-coverage tool removed its scratch
  directories with the delete command found on PATH. The owner's
  recoverable-delete wrapper began reporting outright deletions inside the
  temp directory on stderr that evening. The scorer's tests pin "silent on
  stderr", so they failed. The fix is `find "$dir" -depth -delete`, which
  tests/cli/test_roots_test already used: no wrapper intercepts find, and it
  removes the same tree.
- **Sorted output.** tools/check-test-roots listed files with a plain
  `sort -z`. Under en_US.UTF-8, collation ignores punctuation at first
  level, so `ifd_test.zig` sorted before `ifd.zig`; under C it sorts after.
  The control's pinned list held only while no two names differed by
  punctuation, so adding src/ifd_test.zig exposed it. `LC_ALL=C sort` makes
  the order a property of the bytes.

Check both whenever a gate pins a script's stderr or its sorted output, and
run such a control under two locales.

Since rm_safe 367e84c (2026-11-30), `RM_SAFE_NOTICE=0` mutes the shim's
outcome notices for one command or script; errors, refusals and the
OBLITERATE warning still print. Hosts with an older shim ignore it, so
`find -depth -delete` stays the portable choice in tracked scripts.
