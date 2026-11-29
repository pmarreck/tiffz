//! Audit 1.0 fixes, warning 15, YCbCr extents, the Canon 40D CR2 and embedded sources.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const loadFile = @import("common/io.zig").loadFile;
const replaceClassicIfd0Tag = @import("common/io.zig").replaceClassicIfd0Tag;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const countConformance = @import("common/recorder.zig").countConformance;
const expectFixtureValidates = @import("common/recorder.zig").expectFixtureValidates;
const validateRecording = @import("common/recorder.zig").validateRecording;


// -------------------------------------------------------------------------
// Einstein 1.0 audit (2026-07-23): labeled-good false rejects.
//
// These fixtures are byte-verbatim copies of validate's labeled-good corpus
// at `~/Code/validate_gui/ground_truth_examples/tiff/`. Two of the five —
// cramps-tile.tif and quad-tile.tif — DIFFER byte-for-byte from the
// same-named files under `tests/fixtures/tiled/`, so the pre-existing
// oracle tests do not exercise the exact bytes validate measured.
//
// Each test opens the file, calls the product path
// `Decoder.validateAllStripsAndTiles` (the same call Einstein specified as
// the mandatory reproduction vector), and expects it to succeed. The
// canonical `./test` currently passes; these tests are the failing wedge
// the audit needs. When they eventually go green, per-fixture root causes
// go into CODE_REVIEW.md.
// -------------------------------------------------------------------------

/// Assert `validateAllStripsAndTiles` on a labeled-good fixture returns the
/// WRONG-BUT-CURRENT error. This is a negative characterization test — it
/// keeps `./test` green while documenting the exact regression. When the
/// underlying gate is corrected, this call fires (expected error not
/// produced), demanding the assertion be flipped to a bare positive call.
fn characterizeCurrentReject(
    fixture_path: []const u8,
    expected_err: tiffz.Error,
) !void {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(allocator);
    defer workspace.deinit();
    try std.testing.expectError(expected_err, dec.validateAllStripsAndTiles(&workspace));
}

/// Accept one compatibility fixture and prove its assigned finding fires once,
/// preventing a broad silent relaxation from satisfying the positive test.
fn expectFixtureValidatesWithFinding(
    fixture_path: []const u8,
    finding: tiffz.findings.InfoFinding,
) !void {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    var workspace = tiffz.Workspace.init(allocator);
    defer workspace.deinit();

    try dec.validateAllStripsAndTiles(&workspace);
    try std.testing.expectEqual(@as(usize, 1), recorder.count(finding));
}

/// A libtiff file whose tiles sit in StripOffsets/StripByteCounts beside
/// TileWidth and TileLength. The reader tolerance stays (finding 15 once), and
/// TIFF 6.0 p. 66 ("Do not use both strip-oriented and tile-oriented fields")
/// makes it invalid (validate, 2026-11-05): TileOffsets and TileByteCounts are
/// required_absent, and each strip field is excluded_present, related to
/// TileWidth, the first tile field present. Nothing else is reported.
fn expectTilesInStripTags(fixture_path: []const u8) !void {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &recorder));
    try std.testing.expectEqual(@as(usize, 1), recorder.count(.tiled_geometry_via_strip_tags));
    const Want = struct { tag: u16, reason: u16, related: u16 };
    const want = [_]Want{
        .{ .tag = 324, .reason = 1, .related = 0 },
        .{ .tag = 325, .reason = 1, .related = 0 },
        .{ .tag = 273, .reason = 2, .related = 322 },
        .{ .tag = 278, .reason = 2, .related = 322 },
        .{ .tag = 279, .reason = 2, .related = 322 },
    };
    var got: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz) continue;
        if (f.verdict == .corrupt and f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_presence_invalid)) {
            std.debug.print("{s}: unexpected corrupt finding {d}\n", .{ fixture_path, f.finding_code });
            return error.TestUnexpectedResult;
        }
        if (f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_presence_invalid)) continue;
        const p = f.payload_bytes;
        try std.testing.expectEqual(@as(usize, 24), f.payload_len);
        try std.testing.expect(got < want.len);
        const w = want[got];
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[0..4], .little));
        try std.testing.expectEqual(w.tag, std.mem.readInt(u16, p[16..18], .little));
        try std.testing.expectEqual(w.reason, std.mem.readInt(u16, p[18..20], .little));
        try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, p[20..22], .little)); // tile replacement
        try std.testing.expectEqual(w.related, std.mem.readInt(u16, p[22..24], .little));
        // IFD anchors carry no entry index; entry anchors locate the entry.
        const entry_index = std.mem.readInt(u32, p[4..8], .little);
        const anchor = std.mem.readInt(u64, p[8..16], .little);
        // Both libtiff files are big-endian; read the header as stored.
        const endian: std.builtin.Endian = if (bytes[0] == 'M') .big else .little;
        const ifd0: usize = std.mem.readInt(u32, bytes[4..8], endian);
        if (w.reason == 1) {
            try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), entry_index);
            try std.testing.expectEqual(@as(u64, ifd0), anchor);
        } else {
            const n = std.mem.readInt(u16, bytes[ifd0..][0..2], endian);
            var at: ?usize = null;
            for (0..n) |i| {
                if (std.mem.readInt(u16, bytes[ifd0 + 2 + 12 * i ..][0..2], endian) == w.tag) at = ifd0 + 2 + 12 * i;
            }
            try std.testing.expectEqual(@as(?u64, at), anchor);
        }
        got += 1;
    }
    try std.testing.expectEqual(want.len, got);
}

test "audit 1.0 [fixed]: cramps-tile.tif stores tiles in strip tags: finding 15 once, and the tile presence records" {
    try expectTilesInStripTags("tests/fixtures/labeled_good/cramps-tile.tif");
}

test "audit 1.0 [fixed]: bounded final-strip padding is accepted and emits finding 13 exactly once" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/labeled_good/deflate-last-strip.tiff");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    var workspace = tiffz.Workspace.init(allocator);
    defer workspace.deinit();

    try dec.validateAllStripsAndTiles(&workspace);
    try std.testing.expectEqual(
        @as(usize, 1),
        recorder.count(.final_strip_padding_tolerated),
    );
    // validate renders "final strip padded by N bytes": N = written − logical.
    // deflate-last-strip.tiff: 500×500 8-bit 1-sample = 500 B/row; last strip
    // (idx 31) holds 4 real rows (logical 2000) padded to RowsPerStrip=16 (8000),
    // so the excess is 8000 − 2000 = 6000, carried as a 4-byte LE u32.
    try std.testing.expectEqual(
        @as(?u32, 6000),
        recorder.payloadFor(.final_strip_padding_tolerated),
    );
}

test "audit 1.0 [fixed]: exact-extent clean-EOF LZW is accepted and emits finding 14 exactly once" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/labeled_good/lzw-single-strip.tiff");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    var workspace = tiffz.Workspace.init(allocator);
    defer workspace.deinit();

    try dec.validateAllStripsAndTiles(&workspace);
    try std.testing.expectEqual(
        @as(usize, 1),
        recorder.count(.lzw_missing_eod_tolerated),
    );
}

test "audit 1.0 [fixed]: quad-tile.tif stores tiles in strip tags: finding 15 once, and the tile presence records" {
    try expectTilesInStripTags("tests/fixtures/labeled_good/quad-tile.tif");
}

test "warning 15 classifier rejects incomplete fallback arrays and partial canonical precedence" {
    const allocator = std.testing.allocator;
    const pristine = try loadFile(allocator, "tests/fixtures/labeled_good/cramps-tile.tif");
    defer allocator.free(pristine);

    // Remove StripByteCounts while keeping TileWidth/TileLength + StripOffsets.
    // The compatibility shape is incomplete and must remain a hard failure.
    const incomplete = try allocator.dupe(u8, pristine);
    defer allocator.free(incomplete);
    try replaceClassicIfd0Tag(incomplete, tiffz.tags.strip_byte_counts, 65000);
    {
        var handle = tiffz.source.BufferHandle.init(incomplete);
        const source = tiffz.Source.fromBuffer(&handle);
        var dec = try tiffz.Decoder.open(allocator, source);
        defer dec.deinit();
        var workspace = tiffz.Workspace.init(allocator);
        defer workspace.deinit();
        try std.testing.expectError(error.Malformed, dec.validateAllStripsAndTiles(&workspace));
    }

    // Introduce only canonical TileOffsets. Canonical tile tags take
    // precedence, so tiffz rejects the missing TileByteCounts rather than
    // reconciling them with the complete strip arrays.
    const ambiguous = try allocator.dupe(u8, pristine);
    defer allocator.free(ambiguous);
    try replaceClassicIfd0Tag(ambiguous, 32996, tiffz.tags.tile_offsets);
    {
        var handle = tiffz.source.BufferHandle.init(ambiguous);
        const source = tiffz.Source.fromBuffer(&handle);
        var dec = try tiffz.Decoder.open(allocator, source);
        defer dec.deinit();
        var workspace = tiffz.Workspace.init(allocator);
        defer workspace.deinit();
        try std.testing.expectError(error.Malformed, dec.validateAllStripsAndTiles(&workspace));
    }
}

test "warning 15 classifier does not fire for canonical tile arrays" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/photometric/ycbcr_tiled_uncompressed_sub2x2.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    var workspace = tiffz.Workspace.init(allocator);
    defer workspace.deinit();
    try dec.validateAllStripsAndTiles(&workspace);
    try std.testing.expectEqual(
        @as(usize, 0),
        recorder.count(.tiled_geometry_via_strip_tags),
    );
}

test "audit 1.0 [fixed]: ycbcr-cat.tif ACCEPTED via subsampling-aware extent gate — 250x325 LZW YCbCr subsampling 2:2" {
    try expectFixtureValidates("tests/fixtures/labeled_good/ycbcr-cat.tif");
}

// Canon EOS 40D sRAW2 CR2 (byte-identical to validate's ground-truth file).
// Since 2026-08-15 tiffz must accept its structure with partial coverage. Since
// 2026-11-04 its IFD0 BitsPerSample count is a tag_field_invalid finding, so
// the original is corrupt, and the must-accept contract is held by a copy
// repaired in memory.
/// A SHORT entry for `withEntriesInIfd`.
const Insert = struct { tag: u16, val: u16 };

/// A copy of little-endian classic TIFF `bytes` whose main-chain IFD
/// `chain_index` is rebuilt at the end of the file with the SHORT entries
/// `inserts` merged in tag order, and the header (IFD 0) or the previous IFD's
/// next-offset pointed at it. Every value keeps its absolute offset. Repairs
/// the Canon CR2 IFDs in memory at test time.
fn withEntriesInIfd(allocator: std.mem.Allocator, bytes: []const u8, chain_index: usize, inserts: []const Insert) ![]u8 {
    std.debug.assert(bytes[0] == 'I' and bytes[1] == 'I');
    var link: usize = 4;
    var ifd: usize = std.mem.readInt(u32, bytes[4..8], .little);
    for (0..chain_index) |_| {
        const count: usize = std.mem.readInt(u16, bytes[ifd..][0..2], .little);
        link = ifd + 2 + 12 * count;
        ifd = std.mem.readInt(u32, bytes[link..][0..4], .little);
        std.debug.assert(ifd != 0);
    }
    const n: usize = std.mem.readInt(u16, bytes[ifd..][0..2], .little);
    const pad = bytes.len % 2;
    const at = bytes.len + pad;
    const out = try allocator.alloc(u8, at + 2 + (n + inserts.len) * 12 + 4);
    @memcpy(out[0..bytes.len], bytes);
    if (pad == 1) out[bytes.len] = 0;
    std.mem.writeInt(u16, out[at..][0..2], @intCast(n + inserts.len), .little);
    var next: usize = 0;
    var w: usize = at + 2;
    for (0..n + 1) |i| {
        const tag: u32 = if (i < n) std.mem.readInt(u16, bytes[ifd + 2 + 12 * i ..][0..2], .little) else 0x10000;
        while (next < inserts.len and inserts[next].tag < tag) : (next += 1) {
            std.mem.writeInt(u16, out[w..][0..2], inserts[next].tag, .little);
            std.mem.writeInt(u16, out[w + 2 ..][0..2], 3, .little);
            std.mem.writeInt(u32, out[w + 4 ..][0..4], 1, .little);
            std.mem.writeInt(u32, out[w + 8 ..][0..4], inserts[next].val, .little);
            w += 12;
        }
        if (i == n) break;
        std.debug.assert(next >= inserts.len or inserts[next].tag != tag);
        @memcpy(out[w..][0..12], bytes[ifd + 2 + 12 * i ..][0..12]);
        w += 12;
    }
    std.debug.assert(next == inserts.len);
    @memcpy(out[w..][0..4], bytes[ifd + 2 + 12 * n ..][0..4]);
    std.mem.writeInt(u32, out[link..][0..4], @intCast(at), .little);
    return out;
}

/// The Canon 40D CR2 with every IFD the walk checks made consistent, in
/// memory: IFD0 gains SamplesPerPixel 3 and PhotometricInterpretation 6 (the
/// YCbCr readers already assume for it), and the sRAW IFD3 gains ImageWidth
/// and ImageLength from its own SOF3 frame header (1944 x 1296) and
/// PhotometricInterpretation 1. That photometric is a placeholder consistent
/// with the defaulted SamplesPerPixel and BitsPerSample, not a claim about
/// the camera's data: IFD3 is Compression 6, which tiffz skips. If a later
/// rule checks PhotometricInterpretation against the data, this control must
/// switch to an honest value or stop being a passing control (validate,
/// 2026-11-05).
fn repairedCr2(allocator: std.mem.Allocator, original: []const u8) ![]u8 {
    const step = try withEntriesInIfd(allocator, original, 0, &.{ .{ .tag = 262, .val = 6 }, .{ .tag = 277, .val = 3 } });
    defer allocator.free(step);
    return withEntriesInIfd(allocator, step, 3, &.{ .{ .tag = 256, .val = 1944 }, .{ .tag = 257, .val = 1296 }, .{ .tag = 262, .val = 1 } });
}

/// The old-style JPEG contract for the Canon 40D CR2: IFDs 0 (full-size JPEG
/// preview) and 3 (Canon sRAW) are Compression 6, read best-effort, each with
/// one finding 25 (owner and validate, 2026-11-07), in IFD order. IFD1 has no
/// strip arrays and is not Compression 6; IFD2 is uncompressed RGB and decodes
/// and gates normally. IFD0's strip holds a complete baseline JPEG (header in
/// the first strip), which decodes once SamplesPerPixel says 3 (`ifd0_decodes`);
/// IFD3's holds a lossless 15-bit stream, which libtiff's reader refuses
/// (8-bit only), so no header is assembled.
fn expectCr2PartialCoverage(recorder: *const FindingRecorder, ifd0_decodes: bool) !void {
    try std.testing.expectEqual(@as(usize, 0), recorder.count(.unsupported_compression_skipped));
    try std.testing.expectEqual(@as(usize, 2), recorder.count(.ojpeg_best_effort));
    const Want = struct { ifd: u32, stage: u16, decoded: u32 };
    const want = [2]Want{ .{ .ifd = 0, .stage = if (ifd0_decodes) 2 else 0, .decoded = @intFromBool(ifd0_decodes) }, .{ .ifd = 3, .stage = 0, .decoded = 0 } };
    var seen: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.ojpeg_best_effort)) continue;
        const p = f.payload_bytes;
        try std.testing.expectEqual(@as(usize, tiffz.Decoder.ojpeg_payload_len), f.payload_len);
        try std.testing.expectEqual(tiffz.findings.Verdict.valid, f.verdict);
        try std.testing.expectEqual(want[seen].ifd, std.mem.readInt(u32, p[0..4], .little));
        try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, p[16..18], .little)); // header in the first strip
        try std.testing.expectEqual(want[seen].stage, std.mem.readInt(u16, p[18..20], .little));
        try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, p[20..24], .little));
        try std.testing.expectEqual(want[seen].decoded, std.mem.readInt(u32, p[24..28], .little));
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
}

test "CR2: the Canon 40D is corrupt for its IFD0 BitsPerSample count, and still names its partial coverage" {
    // IFD0 gives BitsPerSample three values but omits SamplesPerPixel, whose
    // default is 1: N = SamplesPerPixel (TIFF 6.0 p. 29, default p. 39). Every
    // CC0 Canon CR2 surveyed does this (validate, 2026-11-04: corrupt pending
    // its known-defect review).
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/cr2/canon_eos_40d_sraw2.cr2");
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &recorder));
    try expectCr2PartialCoverage(&recorder, false);
    try std.testing.expectEqual(@as(usize, 1), countConformance(&recorder));
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
        try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, f.verdict);
        const p = f.payload_bytes;
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[0..4], .little)); // IFD0
        try std.testing.expectEqual(@as(u64, 42), std.mem.readInt(u64, p[8..16], .little)); // entry offset
        try std.testing.expectEqual(@as(?u64, 42), f.byte_offset);
        try std.testing.expectEqual(@as(u16, 258), std.mem.readInt(u16, p[16..18], .little)); // BitsPerSample
        try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, p[18..20], .little)); // count
        try std.testing.expectEqual(@as(u64, 3), std.mem.readInt(u64, p[22..30], .little));
    }
}

test "CR2 must-accept: the Canon 40D with its IFDs made consistent validates, with one finding 25 per old-style JPEG IFD" {
    const allocator = std.testing.allocator;
    const original = try loadFile(allocator, "tests/fixtures/cr2/canon_eos_40d_sraw2.cr2");
    defer allocator.free(original);
    const bytes = try repairedCr2(allocator, original);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    // The walk must ACCEPT (per Peter's 2026-08-27 partial-coverage ruling)…
    try validateRecording(allocator, bytes, &recorder);
    // ...and pass for the right reason. The control is pinned to its exact
    // findings (validate, 2026-11-05), so a new finding of any kind fails here
    // and is re-pinned on purpose: multi_ifd_chain for IFDs 1-3 (payload: the
    // IFD count so far) and one finding 25 for each Compression 6 IFD, 0 and
    // 3 (re-pinned 2026-11-21 when old-style JPEG replaced the code-16
    // skips). No directory-rule or presence finding.
    try expectCr2PartialCoverage(&recorder, true);
    const Pinned = struct { code: tiffz.findings.InfoFinding, first: u32 };
    const pinned = [_]Pinned{
        .{ .code = .multi_ifd_chain, .first = 2 },
        .{ .code = .multi_ifd_chain, .first = 3 },
        .{ .code = .multi_ifd_chain, .first = 4 },
        .{ .code = .ojpeg_best_effort, .first = 0 },
        .{ .code = .ojpeg_best_effort, .first = 3 },
    };
    if (recorder.findings.items.len != pinned.len) {
        for (recorder.findings.items) |f| std.debug.print("repaired 40D finding: source {s} code {d}\n", .{ @tagName(f.source), f.finding_code });
        return error.TestUnexpectedResult;
    }
    for (recorder.findings.items, pinned) |f, want| {
        try std.testing.expectEqual(tiffz.findings.SourceDecoder.tiffz, f.source);
        try std.testing.expectEqual(@as(i32, @intCast(@intFromEnum(want.code))), f.finding_code);
        try std.testing.expectEqual(@as(?u32, want.first), f.payload_u32);
    }
}

test "YCbCr tiled chunky subsampled 2:2 (uncompressed 16x16, one tile) validates via .tile extent branch" {
    // Real libtiff-authored fixture (LIBTIFF 4.7.1): PHOTOMETRIC_YCBCR,
    // YCBCRSUBSAMPLING 2,2, COMPRESSION_NONE, PLANARCONFIG_CONTIG, one 16x16 tile.
    // The tile stores ceil(16/2)*ceil(16/2)=64 data units * (2*2+2)=6 B = 384 B,
    // half the flat-model 16*16*3 = 768; acceptance proves the .tile branch of
    // expectedChunkBytes applies the TIFF 6.0 subsampling extent end-to-end (not
    // formula-only). Regenerate: TIFFWriteRawTile(t, 0, <384 pseudo-bytes>, 384)
    // with the tags above (see docs; niche uncompressed subsampled tiling — tiffcp
    // cannot copy subsampled images, so raw-tile authoring is required).
    try expectFixtureValidates("tests/fixtures/photometric/ycbcr_tiled_uncompressed_sub2x2.tif");
}

/// Metamorphic embedding proof for `Source.fromSubrange`: a labeled-good TIFF
/// must validate identically whether opened at base 0 or embedded at a nonzero
/// base inside junk padding (the real use case — a TIFF stream living inside a
/// DNG/RAW/container). The padding is 0xAB (a non-TIFF, nonzero pattern); the
/// sub-view being oblivious to it proves reads never leave [base, base+len).
fn expectEmbeddedFixtureValidates(fixture_path: []const u8, prefix_len: usize, suffix_len: usize) !void {
    const allocator = std.testing.allocator;
    const tiff = try loadFile(allocator, fixture_path);
    defer allocator.free(tiff);

    const host = try allocator.alloc(u8, prefix_len + tiff.len + suffix_len);
    defer allocator.free(host);
    @memset(host, 0xAB);
    @memcpy(host[prefix_len..][0..tiff.len], tiff);

    var inner_handle = tiffz.source.BufferHandle.init(host);
    const inner = tiffz.Source.fromBuffer(&inner_handle);
    var sub_handle = tiffz.source.SubSourceHandle.init(&inner, prefix_len, tiff.len);
    const source = tiffz.Source.fromSubrange(&sub_handle);

    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(allocator);
    defer workspace.deinit();
    try dec.validateAllStripsAndTiles(&workspace);
}

test "fromSubrange: labeled-good TIFF validates embedded at a nonzero base in junk (metamorphic vs base 0)" {
    const fx = "tests/fixtures/photometric/ycbcr_tiled_uncompressed_sub2x2.tif";
    // base 0, no padding — parity with the fromBuffer path.
    try expectEmbeddedFixtureValidates(fx, 0, 0);
    // Embedded at a nonzero, unaligned base with leading + trailing junk — the
    // real container shape. Identical outcome (success) proves the validation
    // is invariant under the embedding offset AND that no strip/tile/tag/IFD
    // offset spills into the 0xAB padding on either side.
    try expectEmbeddedFixtureValidates(fx, 37, 19);
}
