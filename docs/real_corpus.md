# Real-file comparison corpus

Every dependency bump (jpegz, libjxlz, corruption-reader) and every change
that could move a verdict is compared over the same set of real files, old
build against new, and the result is reported to validate as a corpus
statement. This page says what the set is, how to rebuild it, and how to
compare.

## What it holds

296 files, listed from tracked sources:

| Source | Count | Where it is pinned |
|---|---|---|
| raw.pixls.us camera files (CC0) | 46 | `docs/plan_context/real_corpus_manifest.tsv`, by sha256 |
| GDAL autotest data at commit fa1fc3c | 104 | `tests/real_corpus/gdal.list` |
| libtiff pics-3.8.0 | 53 | `tests/real_corpus/libtiffpic.list` |
| DNG mutation controls | 4 | recipes in `tools/real-corpus` |
| tiffz fixtures and validate ground truth | 89 | `tests/real_corpus/local.list` |

The four controls are copies of two raw.pixls.us DNGs with one IFD field
patched: Sigma fp CFALayout 10, MakerNoteSafety 2 and ColorMatrix1 count 6,
and the iPhone 12 Pro semantic mask's PhotometricInterpretation set to 1.

The downloaded bytes are not ours to commit, so they live in `.real-corpus/`
in this repository, which `.gitignore` lists. Only the lists, the manifest
and the tools are tracked.

## Rebuild and compare

```bash
tools/real-corpus                 # fetch what is missing, verify, write .real-corpus/corpus.list
tools/corpus-diff OLD/bin/tiffz NEW/bin/tiffz
```

`tools/real-corpus` checks every raw.pixls.us file against the manifest's
sha256 and rebuilds the controls byte for byte. `tools/corpus-diff`
compares status and every finding, from every source and of every code,
and names each finding removed or added. `./test` runs
`tests/cli/real_corpus_test`, which checks the lists offline and proves the
comparison catches a lost finding 16 and an added jpegz finding.

## History

Until 2026-11-28 the corpus, its list and the comparison script lived only in
a session's scratch directory, which a cleanup emptied. That copy compared
only tiffz findings 17 and up until 2026-11-22 (then also other sources), so
it missed finding 16 going away when WebP landed. Both faults are fixed by
keeping the tools here, under test.

The list was rebuilt from the manifest and the session record. It contains
261 of the earlier 263 files for certain. Two earlier local names could not
be recovered: one of the ten tests/fixtures/predictor files not otherwise
named, and one file from a directory that held only that file. Corpus
statements from 2026-11-28 on use this 296-file list.
