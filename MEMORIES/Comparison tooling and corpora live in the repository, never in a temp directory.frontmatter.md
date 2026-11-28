---
description: "Scripts, file lists, corpora, logs and old builds that a later check reuses go into the tiffz repository (tracked, or gitignored under .real-corpus/), never into TMPDIR or an agent scratchpad, which are RAM and wiped."
datetime: 2026-11-28T13:45:00-05:00 # EST
tags: [tiffz, corpus, real-corpus, corpus-diff, tmpdir, scratchpad, durability, verification, repin]
---

On 2026-11-28 a cleanup emptied the agent scratchpad that held the
real-file corpus, its 263-file list and the comparison script. The
script's 2026-11-25 fix (compare every finding, not only 17 and up) was
lost with it, and two of the 263 names could not be recovered.

The rule since then:

- Tools a later check reruns are tracked: `tools/real-corpus`,
  `tools/corpus-diff`, `tests/real_corpus/*.list`, under
  `tests/cli/real_corpus_test` in `./test`.
- Bytes that cannot be committed (downloaded corpora, comparison runs,
  saved patches, gate logs) go in `.real-corpus/`, which `.gitignore`
  lists. Not `~/.cache` or any other place outside the project (BDFN,
  2026-11-28: "keep all important work regarding this project, within
  this project").
- TMPDIR holds only what nothing needs once the current command ends.
  No PLAN item, note, commit or handoff points at a temp path.

See `docs/real_corpus.md`.
