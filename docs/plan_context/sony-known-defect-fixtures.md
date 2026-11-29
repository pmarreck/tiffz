# Sony ARW KNOWN_DEFECT synthetic controls

On 2026-11-28 the owner admitted the Sony ARW raw SubIFD layouts L1, L2 and
L3 as known defects. validate then asked for synthetic exemplars and
near-matches the same day, as evidence item 5 of its 2026-11-04 request.
Validate's matcher is built from tiffz's records, and it can commit only one
real exemplar (ILCE-7S, L1). Small files built from the specification are an
independent check on that matcher, and validate vendors them.

## The layouts

A layout is the set of out-of-order (tag, previous tag) pairs in the raw
SubIFD, as finding 17 reports them, together with Compression 32767 there
(finding 18 reason 3):

| Layout | Firmware | Pairs |
|---|---|---|
| L1 | ARW 2.1 to 2.3.2 | (011A,011C) (7000,828E) (0111,7020) |
| L2 | ARW 2.3.3, 2.3.5 | L1 plus (7316,C61D) (74C7,C620) |
| L3 | ARW 4.0, 4.0.1 | L1 plus (74C7,C620) (0102,C61D) |

Each layout was read from the real files: all 16 exemplars are in
.real-corpus/rpu, and .real-corpus/runs/sony-subifd-order.pl dumps their raw
SubIFD order.

## The files

tests/fixtures/known_defect/gen.pl builds the files. Each has the same two
IFDs:
- **IFD 0** is a sound 8x8 gray image with Make `SONY` and a SubIFDs entry.
- **The raw SubIFD** is an 8x8 12-bit CFA image. Its entries follow the real
  order, trimmed to the tags that matter, with Compression 32767 (SHORT,
  count 1) and an arbitrary 96-byte payload.

The `*-repaired` files apply validate's repair-to-pass: the SubIFD sorted and
Compression 32768. They pass.

src/decoder/sony_known_defect_test.zig pins each file to:
- its exact verdict-corrupt records;
- its finding 16, which marks the raw image skipped as partial coverage;
- its walk outcome (`walkCompleted`): complete for every file except the
  32766 near-match.

Records in the table are (finding, IFD, tag, previous tag or reason). The
raw SubIFD is IFD 1.

| File | sha256 | Bytes | Records | Finding 16 |
|---|---|---|---|---|
| sony-arw-l1-exemplar.tif | `b9cbf01e55d92b9ed536781dd109929acbe86e935f6c66b81a611fc36c1c6bd7` | 644 | L1 pairs, 18 (1, 259, 3) | 1 |
| sony-arw-l2-exemplar.tif | `e9bb9996fd41bdf4b12569f4b0bca89fb1c14bcd7ab0a7d0fdf36fb6a45ad2e5` | 788 | L2 pairs, 18 (1, 259, 3) | 1 |
| sony-arw-l3-exemplar.tif | `95d505ab4035abcc30c949c15aacb53e92b43d9c72a6af05247fb84f18114b5e` | 788 | L3 pairs, 18 (1, 259, 3) | 1 |
| sony-arw-l1-repaired.tif | `ab7c6406e6513497dfff742e0f55f8a5a7f6a5608d2a9a308d431bd36bb15612` | 644 | none (ok) | 1 |
| sony-arw-l2-repaired.tif | `d5e06d55f1f7956e8590f7e53e7c929f277014bb0d9ef5cb3d8d1d5b410dad8c` | 788 | none (ok) | 1 |
| sony-arw-l3-repaired.tif | `256895733ba474ff286931b6f749fcf79eaf78c15441c7b2dee1840b87b92580` | 788 | none (ok) | 1 |
| sony-arw-near-pair-missing.tif | `6d5bc10d942e9b994e49e8318235d6892b8331e1a8383e487ae1b1bef7d98b33` | 640 | (011A,011C) (7000,828E), 18 (1, 259, 3) | 1 |
| sony-arw-near-extra-pair.tif | `ff1516f47d90b5cd63c5367338775e2d4392c43a3f3d37f1b9b4157731a4ff90` | 640 | L1 pairs plus (0116,0117), 18 (1, 259, 3) | 1 |
| sony-arw-near-pair-outside.tif | `e473f350c239b932d0b482533056686eaa2a1827780479b0af3d4c2d5417969c` | 652 | (011A,011C) in IFD 0; (7000,828E) (0111,7020) in IFD 1; 18 (1, 259, 3) | 1 |
| sony-arw-near-compression-32766.tif | `dc58b3d58319594417d0bd78faa849efcdde75d109bd169b1e5248c988955cfa` | 640 | L1 pairs, 18 (1, 259, 3) for 32766 | 0 |
| sony-arw-near-32767-in-ifd0.tif | `a74c98592f3d9fc8b3ef7570de3dd79f7f5929f708a689715389c3b09fdbe4cf` | 640 | L1 pairs, 18 (0, 259, 3) | 1 |
| sony-arw-near-make-not-sony.tif | `7820300a1a7214543d3f89dd68677188907f55c112874b8707ac598804126ef6` | 642 | L1 pairs, 18 (1, 259, 3) | 1 |
| sony-arw-near-pairs-without-32767.tif | `c4ff4c6e16c665707056c113fa97577bffb7f18c8a5baee2536722906832bd1e` | 640 | L1 pairs only | 1 |
| sony-arw-near-32767-without-pairs.tif | `b167c96bcd7fe694c9fce9eb33b4fc260e7226b1f410e0b58ce67f8fe6294d07` | 640 | 18 (1, 259, 3) only | 1 |

Details of three near-matches:
- **pairs-without-32767** uses Compression 32769, a private value, which is
  never a fault.
- **compression-32766** is read rather than skipped: NeXT is a codec tiffz
  supports, so the file has no finding 16. 32766 is in no published
  specification, so finding 18 stays. NeXT has no 12-bit form, so the strip
  stops the walk with UnsupportedBitDepth (reach) after the directory
  records, and `walkCompleted` is false. The CLI still reports the file
  invalid, with exit 1, because of those records.
- **32767-in-ifd0** keeps the L1 pairs in the SubIFD as an uncompressed 12-bit
  raster.

Every file also carries findings 2 and 7, both verdict-valid. Finding 7 is
for the CFA photometric.

A controlled red pinned the L3 exemplar to L2's pairs. The test failed on that
file alone, naming the missing (7316,C61D).
