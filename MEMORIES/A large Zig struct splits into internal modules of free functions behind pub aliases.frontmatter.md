---
description: "To split a Zig struct whose methods share private helpers, move the methods into internal modules as free functions over *T and keep one pub alias per public method on T: a non-pub decl cannot cross files, and method-call syntax works through an alias."
datetime: 2026-11-28T16:45:00-05:00 # EST
tags: [tiffz, zig, refactor, split, line-limit, decoder, visibility, pub, alias, modules, tests, shadowing]
---

`src/decoder.zig` was still 2098 code lines in November 2026 because
Decoder's methods shared a dozen private helpers. Zig has no partial
structs, and a non-pub decl is invisible from another file, so moving
methods out one by one would have made those helpers `pub` on Decoder,
part of the public API.

What worked (BDFN chose the restructure, 2026-11-28):

- Each internal module (`src/decoder/*.zig`) holds free functions taking
  `self: *Decoder`, and modules call one another by module name
  (`report.emitDetailed(self, ...)`). A function is `pub` only when another
  module calls it. The package root never re-exports these files, so
  nothing new became public.
- `Decoder` keeps its fields, constructors and `deinit`, plus one
  `pub const name = module.name;` per public method. `dec.decodeStrip(...)`
  still works: method-call syntax resolves through an alias whose first
  parameter is `*Decoder`.
- A module's import name must not match any local variable in the files
  that import it, since Zig forbids shadowing. `chunks` and `layout` were
  locals, hence `chunk_decode` and `chunk_geometry`.
- The move was generated from line ranges with a coverage check (every
  non-blank line landed exactly once), then verified four ways: public
  names, signatures and fields compared old against new; a two-failure
  control showing the same test total (524/526); the comptime FillOrder
  check provoked in its new file; and `tools/corpus-diff` for behavior.

The same pattern fits the next file over 500 code lines
(`src/ifd_conformance.zig`).

A test file split the same way (`tests/fixture_test.zig`, 2026-11-29)
added three lessons:

- Bind shared helpers by name, `const loadFile =
  @import("common/io.zig").loadFile;`, not through a module name. A
  name like `recorder` for the module would shadow the many test locals
  of that name, a compile error.
- A struct moved into a shared file needs `pub` on the methods and
  nested decls other files use; its fields are already visible.
- The root imports each file in an unnamed `test {}` block, which Zig
  counts as one test. A file left out of that block compiles and never
  runs, so the root also has a test that lists the directory and fails
  on any file it does not import.
