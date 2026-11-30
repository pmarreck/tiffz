# Canon CR2 KNOWN_DEFECT signature: record sets

validate asked on 2026-11-28 for the exact record sets behind the Canon CR2
pattern the owner admitted: IFD0 BitsPerSample [8, 8, 8], count 3, with
SamplesPerPixel absent. This page holds the records tiffz gives at f214bbaa,
the build validate repins to. The output is byte-identical at 7f60ad14 (the
decoder split) and with the truncation fix below, for the 16 bodies and the
near-matches alike.

## Files

There are 16 bodies, all CC0 files from raw.pixls.us. The set is the
November 4 survey's: the EOS 40D sRAW2 (also tests/fixtures/cr2), plus the
smallest CC0 CR2 of each of 15 other bodies. The survey's sixteenth file,
"PowerShot S2 IS", is a CHDK DNG with a .CR2 extension. It has no CR2 header,
so it serves here as a near-match.

Every body has the same layout:
- a CR2 header: bytes 8 to 11 are `CR`, 2, 0, and the u32 at byte 12 is the
  offset of IFD 3;
- IFD 0 at byte 16, Make `Canon`;
- four IFDs in the IFD0 chain:
  - IFD 0 is a Compression 6 preview in one strip. It has BitsPerSample
    [8, 8, 8] (SHORT, count 3), no SamplesPerPixel and no
    PhotometricInterpretation.
  - IFD 1 is a JPEGInterchangeFormat thumbnail. Its presence check is
    deferred (reason 1).
  - IFD 2 is an RGB thumbnail with SamplesPerPixel 3 and
    PhotometricInterpretation 2. It has BitsPerSample count 3 and gets no
    record.
  - IFD 3 is the raw image: Compression 6, one strip, and tags 259, 273, 279,
    50648 and 50656, plus 50752 and 50885 in most bodies. Six bodies also
    carry ImageWidth and ImageLength. No body carries
    PhotometricInterpretation, BitsPerSample or SamplesPerPixel in IFD 3.

## Records at f214bbaa

Every body gives these failure records:

| Finding | IFD | Anchor | Tag | Reason | Other fields |
|---|---|---|---|---|---|
| 18 tag_field_invalid | 0 | entry 2 at byte 42 | 258 | 2 (count) | type 3, count 3, value slot = offset of the three SHORTs |
| 20 tag_presence_invalid | 0 | IFD at byte 16 | 262 | 1 (required_absent) | requirement 1, related tag 0 |
| 20 tag_presence_invalid | 3 | IFD at the header's byte-12 pointer | 262, plus 256 and 257 when IFD 3 lacks them | 1 | requirement 1, related tag 0 |

Its other records do not fail validation:
- finding 2 three times;
- finding 25 for each Compression 6 IFD (IFD 0 and 3, and IFD 2 in the 20D,
  30D, 350D and G9);
- `presence_deferred` for IFD 1, reason 1.

No body has any other failure record.

| Body | Mode | sha256 | IFD 0 BitsPerSample values at | IFD 3 anchor | IFD 3 presence tags | Other failure records |
|---|---|---|---|---|---|---|
| EOS 40D | sRAW2 (sRAW) (3:2) | `ba644e7dd2abe74eca260e67f0206ff113bf0f62e710f8130611e964d6be5bf1` | 202 | 42330 | 256, 257, 262 | 0 |
| EOS 20D | RAW (3:2) | `db78660d48589130d99e0bc621424851eb0f84df052634fb5bc89c7a02fe7033` | 190 | 563216 | 256, 257, 262 | 0 |
| EOS 30D | RAW (3:2) | `fb216f8df8d7abca4eb9d9f8dc594c1d2b69d0a6369fb8b4107743343c37144f` | 190 | 76606 | 256, 257, 262 | 0 |
| EOS 350D | RAW (3:2) | `8cbb84e04d93b005fe082da9c954122a612b5281af00aa088d767850f343fd38` | 190 | 3655634 | 256, 257, 262 | 0 |
| EOS 50D | sRAW2 (sRAW) (3:2) | `1f8521e21d53e8df6c5f6b390aa4e0e9928e87412e94d0d0a6f34f4848c18304` | 226 | 44338 | 256, 257, 262 | 0 |
| EOS 5D Mark III | sRAW2 (sRAW) | `a79065e78a6c5bdbc8726e786ade02d54a7d496cc3cb4504d804c924a3d999da` | 238 | 72036 | 256, 257, 262 | 0 |
| EOS 5D Mark IV | sRAW2 (sRAW) (3:2) | `25d928f9e9a65525ac796bdff13e93b7b36b627568d7a17338e12dc44424078a` | 238 | 45830 | 262 | 0 |
| EOS 60D | sRAW2 (sRAW) (3:2) | `248945210b1edd43073499f8211707e06adf5a66e416ca9d1c86196e3f941d19` | 226 | 46868 | 256, 257, 262 | 0 |
| EOS 6D | sRAW2 (sRAW) | `a4f71895b4c5087791ed2cb97b30790ae9d52a9e7b66f0c9ea91cf3e4a12335b` | 238 | 71732 | 262 | 0 |
| EOS 6D Mark II | sRAW2 (sRAW) (3:2) | `a4bf9842c2222b2eeb95ec71065f9d981c9b5be619b96db7f121e395968a119b` | 238 | 46110 | 262 | 0 |
| EOS 70D | sRAW2 (sRAW) | `dd166060ef873a2356f9a41a991b875d09229692cf219073e65dc906e42e042f` | 238 | 72286 | 262 | 0 |
| EOS 7D | sRAW2 (sRAW) (3:2) | `3789b1ba5d880613104637c40a06619cd9f3b54b0cf62d2d95b9f9e885edcf6e` | 238 | 48966 | 256, 257, 262 | 0 |
| EOS 80D | sRAW2 (sRAW) (3:2) | `f9c5404b57248c21e9b269721aa0d721c3b1281c94ebdee3c50bf32db42613a8` | 238 | 45026 | 262 | 0 |
| EOS-1D Mark III | RAW (3:2) | `860b5c9791548db8081823e3852c436a439e648ea863b0def05e99aac6e9e726` | 202 | 36310 | 256, 257, 262 | 0 |
| EOS-1D X Mark II | sRAW2 (sRAW) (3:2) | `35b66b2fc26a015ee622af7269eaf3e694fa6f5b6126ade27d910957d417d81a` | 238 | 45462 | 262 | 0 |
| PowerShot G9 | RAW (4:3) | `ad27a4d751984cd709380e3be274a4a5243d36ca89c5fc711736ba8a9f5c932f` | 190 | 25232 | 256, 257, 262 | 0 |

In each body, the IFD 3 presence tags are exactly the members of {256, 257,
262} that IFD 3's bytes lack.

## What the pattern explains

- **The finding 18 record** (IFD 0, tag 258, reason 2, count 3) is the
  admitted pattern itself. A record tuple alone cannot establish it: the
  [8, 8, 16] near-match gives the same tuple. A match must read the three
  SHORTs at the value slot and see 8, 8, 8, and must see SamplesPerPixel
  absent, Compression 6, IFD 0 of the main chain and the CR2 header.
- **The IFD 0 PhotometricInterpretation record** comes with the same IFD 0
  layout in all 16 bodies.
- **The IFD 3 records** are a second producer choice. Canon describes the raw
  geometry in the lossless JPEG frame header and in tags 50752 and 50648
  rather than in ImageWidth, ImageLength and PhotometricInterpretation. The
  November 5 notes and the severity audit record that the admitted entry
  absorbs these presence sets. Whether it does is validate's call, since
  these records sit outside the IFD the owner named.
- **Anything else would be damage, or at least outside the signature:**
  - any other failure record in any IFD;
  - an IFD 0 BitsPerSample with another count, type or value;
  - SamplesPerPixel or PhotometricInterpretation present in IFD 0;
  - a presence record for a tag the IFD's bytes hold;
  - a finding 23 (extent past the end of the file).

## Near-matches

| File | sha256 | Records |
|---|---|---|
| PowerShot S2 IS, CHDK DNG named .CR2 (raw.pixls.us, CC0) | `445764716df165a1facd37c01d67ede44ca49671ed1a6112dd8ff7426324c757` | IFD 0 BitsPerSample [8, 8, 8] count 3 with SamplesPerPixel 3: no BitsPerSample or presence record; one 18 reason 3 on DateTime (306), outside the pattern |
| IFD 2 of every body above | as above | BitsPerSample count 3 with SamplesPerPixel 3: no record |
| tests/fixtures/known_defect/canon-cr2-ifd0-bps-exemplar.tif | `474ab9b1f7ac06b615e6b8676e8ab78f1d3e6ffe97706847817b1f0afff2752f` | IFD 0 {18 r2 258, 20 r1 262}; no CR2 header (IFD 0 at byte 12) |
| canon-cr2-ifd0-bps-near-8-8-16.tif | `55f12666e991326b3ebbe56bfcc491db60c0bfb67e9a2e3d17375cfc44e415c3` | the exemplar's records exactly; only the values differ |
| canon-cr2-ifd0-bps-near-count2.tif | `5b81f7b50b41a0e11afc10c44a9b7abbeb74091d6dbb91a716e22f9cbd63f8c2` | 18 r2 258 count 2, 20 r1 262 |
| canon-cr2-ifd0-bps-near-subifd.tif | `f337ccff7a4dba023672314bfa73e24c2ad717bd33dcfd23fb04829ae0a911e8` | the pair in IFD 1 (a SubIFD); IFD 0 complete |
| canon-cr2-ifd0-bps-control-spp-present.tif | `119d9852dd6735f38a1211c035bbef15241c896dbfbedd2922390df705cbfc69` | 20 r1 262 only |

## Mutated copies of the 40D

Run at f214bbaa on copies of tests/fixtures/cr2/canon_eos_40d_sraw2.cr2:

| Mutation | Records |
|---|---|
| IFD 0 BitsPerSample [8, 8, 16] | same five records as the original |
| CR2 magic zeroed (byte 8, 2 bytes) | same five records |
| IFD 0 ImageWidth retagged 254 | adds 18 r1 tag 254 and 20 r1 tag 256 in IFD 0 |
| IFD 0 BitsPerSample count 4 | 18 r2 count 4; the presence records unchanged |
| Truncated to half its length | same five records at f214bbaa (the gap below); with the fix, adds finding 23 on IFD 3's strip |

The first two give the original's exact records, so a matcher on records
alone would admit them. The match must check the bytes.

## Truncation gap, found here and fixed

At f214bbaa the truncated copy gave the intact file's records. IFD 3's one
strip (offset 1,353,650, 4,452,300 bytes) ran 2.9 MB past the cut. IFD 0 and
IFD 3 each have a directory fault, so the old-style JPEG walk
(`validateOjpegIfd`, src/decoder/ojpeg.zig) skipped their strips without
reading the declared extents. That broke the function's own contract: a strip
past the end of the file stays the fault it is for any codec. An exact-set
match would therefore have absorbed a truncated CR2.

The fix checks a skipped chunk's declared extent, which needs no geometry.
Such a file now gives finding 23 (kind 3, anchored on StripOffsets) and stops
with SourceShortRead. The truncated 40D adds one record: 23, IFD 3, kind 3,
tag 273, start 1353650, length 4452300, file size 2902975, entry offset
42344. IFD 3's finding 25 is gone because the walk stops there.

The regression test is src/decoder/ojpeg_test.zig. It covers the IFD 0 shape
and the IFD 3 shape, each against a control with the strip inside the file.
It failed before the fix (Malformed, no finding 23) and passes after. No file
in the 296-file corpus changes.

## validate's ruling and the walk-completed gate (2026-11-28)

validate repins to a525a246 or later, not f214bbaa. It puts the IFD 3
presence records inside the signature, since the owner's ruling covers
Canon's CR2 layout as a whole. The match requires all of the following:
- the CR2 header;
- IFD 0 at byte 16 and Make `Canon`;
- IFD 0 Compression 6, with SamplesPerPixel and PhotometricInterpretation
  absent;
- IFD 0 BitsPerSample SHORT, count 3, reading 8, 8, 8;
- the records exactly as listed above, and nothing else.

validate builds its own synthetic exemplar with the header.

Sony and the Nikon Scan DateTime match by repair-to-pass. Canon's records
are missing tags, which a repair cannot add in place, so validate also gates
the match on `Decoder.walkCompleted()`. That call is true only when the last
`validateAllStripsAndTiles` reached its final line, whatever it then
returned. It is false before any walk and after any early return.
src/decoder/walk_test.zig pins both sides:
- a conforming page and a page failing only on a presence record read
  true;
- a Malformed strip mid-walk reads false;
- a walk that stops on a limit after a completed one reads false;
- the real 40D reads true, with Malformed, and its half-length copy reads
  false, with SourceShortRead.

Two controlled reds back these tests. With the flag never set, the four
true-side checks failed. With the flag set at the start of the walk, the
three false-side checks failed.

## Cut-point sweep (2026-11-29)

A note relayed on 2026-11-29 said the half-length copy still gave the
intact file's records. That was the f214bbaa run above, fixed by a525a246
before validate repinned (validate pins 8b6d4727). To test the rest of the
file, the 40D was cut at 30 points, at least one per structure: the header,
each IFD's count, entries and pointer, the IFD 0, 2 and 3 value arrays, and
each strip, with a tiffz built at 3b79b712. The sweep script and its output
are kept outside version control (.real-corpus/explore/canon-truncation/).

Every cut gave records that differ from the intact file's, so an exact-set
match would absorb none of them. Nine cuts, though, added no record: each
left an IFD's count at or past the end of the file (cuts at 8, 16, 300,
20000, 34042, 34072, 40000, 42146 and 42330). tiffz stopped with
SourceTooShort, which validate reads as a file too short for its header,
and the rest of the chain's records just went missing. Such a cut now gives
finding 23 kind 1 on that IFD (docs/plan_context/extent-past-eof.md), and
every one of the 30 cuts adds exactly one finding 23, on the first
structure it shortens. tests/fixture_test/audit.zig pins 15 of them, with
the expected offsets read from the file's layout without tiffz.
