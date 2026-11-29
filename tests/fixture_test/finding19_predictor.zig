//! Finding 19 JPEG segment geometry, Predictor 2 and 3 rules, and unknown field types.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const decodeAllStripsBytes = @import("common/decode.zig").decodeAllStripsBytes;
const loadFile = @import("common/io.zig").loadFile;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const expectFixtureValidates = @import("common/recorder.zig").expectFixtureValidates;
const validateRecording = @import("common/recorder.zig").validateRecording;


// Finding 19 `jpeg_segment_geometry_invalid` (owner-approved 2026-11-04):
// JPEG-in-TIFF segments checked against the fields TIFF Technical Note 2
// binds them to, and in a DNG against the JPEG variant DNG 1.6.0.0 Chapter 3
// requires (rule 6). The expected offsets are found independently of tiffz:
// the SOF is the first FF Cn in the file for the expected SOF type n, and
// TIFF entries are located by walking IFD0 here.
const JpegGeometryCase = struct {
    path: []const u8,
    /// IFD0 tag whose two SHORT values to overwrite before validating.
    patch: ?struct { tag: u16, values: [2]u16 } = null,
    /// null: validation succeeds with no finding 19.
    want: ?struct { rule: u16, entry_tag: u16, tiff_value: u32, required: u32, violating: u32, examined: u32, sof_type: u8 = 0 } = null,
};
const jpeg_geometry_cases = [_]JpegGeometryCase{
    .{ .path = "tests/fixtures/jpeg/rgb-jpeg.tif" },
    .{ .path = "tests/fixtures/jpeg/ycbcr_jpeg.tif" },
    .{ .path = "tests/fixtures/jpeg_geometry/rows-ok.tif" },
    // Rule 1: RowsPerStrip 8 with 2x2 luma sampling (MCU height 16), two strips.
    .{ .path = "tests/fixtures/jpeg_geometry/rows-bad.tif", .want = .{ .rule = 1, .entry_tag = 278, .tiff_value = 8, .required = 16, .violating = 2, .examined = 2 } },
    // Rule 2: TileWidth 16 with 4x1 luma sampling (MCU width 32).
    .{ .path = "tests/fixtures/jpeg_geometry/tile-width-bad.tif", .want = .{ .rule = 2, .entry_tag = 322, .tiff_value = 16, .required = 32, .violating = 1, .examined = 1 } },
    // Rule 4 on a real file: its SOF has luma 2x2 and chroma 1x1, so
    // YCbCrSubSampling [2, 1] disagrees on the vertical axis; component 0
    // (luma, H 2, V 2) is reported.
    .{ .path = "tests/fixtures/jpeg/ycbcr_jpeg.tif", .patch = .{ .tag = 530, .values = .{ 2, 1 } }, .want = .{ .rule = 4, .entry_tag = 530, .tiff_value = 0x0002_0001, .required = 0x0000_0202, .violating = 1, .examined = 1 } },
    // Rule 6, DNG 1.6.0.0 previews: YCbCr 8/8/8 must be baseline DCT (SOF0),
    // RGB 8/8/8 lossless Huffman (SOF3). The non-DNG RGB file above is the
    // control for the DNGVersion gate.
    .{ .path = "tests/fixtures/jpeg_geometry/dng-ycbcr-ok.tif" },
    .{ .path = "tests/fixtures/jpeg_geometry/dng-ycbcr-sof1.tif", .want = .{ .rule = 6, .entry_tag = 259, .tiff_value = 6, .required = 0, .violating = 1, .examined = 1, .sof_type = 1 } },
    .{ .path = "tests/fixtures/jpeg_geometry/dng-rgb-sof0.tif", .want = .{ .rule = 6, .entry_tag = 259, .tiff_value = 2, .required = 3, .violating = 1, .examined = 1 } },
};

/// Absolute offset of IFD0's entry for `tag` in a little-endian classic TIFF.
fn ifd0EntryOffset(bytes: []const u8, tag: u16) ?usize {
    const ifd = std.mem.readInt(u32, bytes[4..8], .little);
    const n = std.mem.readInt(u16, bytes[ifd..][0..2], .little);
    for (0..n) |i| {
        const at = ifd + 2 + 12 * i;
        if (std.mem.readInt(u16, bytes[at..][0..2], .little) == tag) return at;
    }
    return null;
}

test "finding 19: JPEG-in-TIFF segment geometry against RowsPerStrip, tile sizes and YCbCrSubSampling" {
    const allocator = std.testing.allocator;
    for (jpeg_geometry_cases) |case| {
        const bytes = try loadFile(allocator, case.path);
        defer allocator.free(bytes);
        try std.testing.expectEqualSlices(u8, "II", bytes[0..2]);
        if (case.patch) |p| {
            const at = ifd0EntryOffset(bytes, p.tag) orelse return error.TestUnexpectedResult;
            std.mem.writeInt(u16, bytes[at + 8 ..][0..2], p.values[0], .little);
            std.mem.writeInt(u16, bytes[at + 10 ..][0..2], p.values[1], .little);
        }
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const result = validateRecording(allocator, bytes, &recorder);
        var records: usize = 0;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz) continue;
            if (f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.ifd_entries_unsorted) or
                f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid))
            {
                std.debug.print("{s}: unexpected directory finding {d}\n", .{ case.path, f.finding_code });
                return error.TestUnexpectedResult;
            }
            if (f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.jpeg_segment_geometry_invalid)) continue;
            records += 1;
            const want = case.want orelse {
                std.debug.print("{s}: unexpected finding 19\n", .{case.path});
                return error.TestUnexpectedResult;
            };
            const p = f.payload_bytes;
            try std.testing.expectEqual(@as(usize, 44), f.payload_len);
            try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, f.verdict);
            const sof = std.mem.indexOf(u8, bytes, &.{ 0xFF, 0xC0 + want.sof_type }) orelse return error.TestUnexpectedResult;
            const entry = ifd0EntryOffset(bytes, want.entry_tag) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[0..4], .little)); // IFD 0
            try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[4..8], .little)); // first segment
            try std.testing.expectEqual(@as(u64, entry), std.mem.readInt(u64, p[8..16], .little));
            try std.testing.expectEqual(@as(u64, sof), std.mem.readInt(u64, p[16..24], .little));
            try std.testing.expectEqual(@as(?u64, sof), f.byte_offset);
            try std.testing.expectEqual(want.rule, std.mem.readInt(u16, p[24..26], .little));
            try std.testing.expectEqual(@as(u16, want.sof_type), std.mem.readInt(u16, p[26..28], .little));
            try std.testing.expectEqual(want.tiff_value, std.mem.readInt(u32, p[28..32], .little));
            try std.testing.expectEqual(want.required, std.mem.readInt(u32, p[32..36], .little));
            try std.testing.expectEqual(want.violating, std.mem.readInt(u32, p[36..40], .little));
            try std.testing.expectEqual(want.examined, std.mem.readInt(u32, p[40..44], .little));
        }
        if (case.want != null) {
            try std.testing.expectEqual(@as(usize, 1), records);
            std.testing.expectError(error.Malformed, result) catch |err| {
                std.debug.print("{s}: not rejected Malformed\n", .{case.path});
                return err;
            };
        } else {
            result catch |err| {
                std.debug.print("{s}: control failed with {s}\n", .{ case.path, @errorName(err) });
                return err;
            };
        }
    }
}

/// Absolute offset of IFD `n`'s entry for `tag`, following the main chain of
/// a little-endian classic TIFF.
fn chainEntryOffset(bytes: []const u8, n: usize, tag: u16) ?usize {
    var ifd: usize = std.mem.readInt(u32, bytes[4..8], .little);
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const count = std.mem.readInt(u16, bytes[ifd..][0..2], .little);
        ifd = std.mem.readInt(u32, bytes[ifd + 2 + 12 * count ..][0..4], .little);
        if (ifd == 0) return null;
    }
    const count = std.mem.readInt(u16, bytes[ifd..][0..2], .little);
    for (0..count) |i| {
        const at = ifd + 2 + 12 * i;
        if (std.mem.readInt(u16, bytes[at..][0..2], .little) == tag) return at;
    }
    return null;
}

test "finding 19 reads markers only: records do not wait for the entropy data to decode" {
    // Validate, 2026-11-05: rules 1 to 6 read marker segments, so a segment
    // whose markers parse is examined whether or not its entropy data
    // decodes, and IFDs a stopping error leaves unreached are checked too.
    const allocator = std.testing.allocator;
    const Case = struct {
        path: []const u8,
        ifd: u32,
        /// The record's SOF is the (sof_index + 1)th FF C(sof_type) in the file.
        sof_index: usize,
        sof_type: u8 = 0,
        rule: u16,
        entry_tag: u16,
        tiff_value: u32,
        required: u32,
        violating: u32,
        examined: u32,
    };
    const cases = [_]Case{
        // The second strip's entropy data is cut short: both strips count.
        .{ .path = "tests/fixtures/jpeg_geometry/rows-bad-cut.tif", .ifd = 0, .sof_index = 0, .rule = 1, .entry_tag = 278, .tiff_value = 8, .required = 16, .violating = 2, .examined = 2 },
        // IFD 0's strip is cut short and stops the walk; IFD 1 still reports.
        .{ .path = "tests/fixtures/jpeg_geometry/stop-then-rows-bad.tif", .ifd = 1, .sof_index = 1, .rule = 1, .entry_tag = 278, .tiff_value = 8, .required = 16, .violating = 2, .examined = 2 },
        // Rule 6 in a DNG 1.2.0.0 CFA raw IFD whose DCT data does not decode
        // (the shape of a pre-1.4 lossy CinemaDNG raw): lossless required.
        .{ .path = "tests/fixtures/jpeg_geometry/dng-cfa-sof0-cut.tif", .ifd = 0, .sof_index = 0, .rule = 6, .entry_tag = 259, .tiff_value = 32803, .required = 3, .violating = 1, .examined = 1 },
    };
    // Every case is checked before failing, so a regression names them all.
    var silent: usize = 0;
    for (cases) |case| {
        const bytes = try loadFile(allocator, case.path);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const result = validateRecording(allocator, bytes, &recorder);
        std.testing.expectError(error.JpegInTiffPayload, result) catch |err| {
            std.debug.print("{s}: expected the decode to fail\n", .{case.path});
            return err;
        };
        var sof: usize = 0;
        var from: usize = 0;
        for (0..case.sof_index + 1) |_| {
            sof = std.mem.indexOfPos(u8, bytes, from, &.{ 0xFF, 0xC0 + case.sof_type }) orelse return error.TestUnexpectedResult;
            from = sof + 2;
        }
        const entry = chainEntryOffset(bytes, case.ifd, case.entry_tag) orelse return error.TestUnexpectedResult;
        var records: usize = 0;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.jpeg_segment_geometry_invalid)) continue;
            records += 1;
            const p = f.payload_bytes;
            try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, f.verdict);
            try std.testing.expectEqual(case.ifd, std.mem.readInt(u32, p[0..4], .little));
            try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[4..8], .little));
            try std.testing.expectEqual(@as(u64, entry), std.mem.readInt(u64, p[8..16], .little));
            try std.testing.expectEqual(@as(u64, sof), std.mem.readInt(u64, p[16..24], .little));
            try std.testing.expectEqual(case.rule, std.mem.readInt(u16, p[24..26], .little));
            try std.testing.expectEqual(@as(u16, case.sof_type), std.mem.readInt(u16, p[26..28], .little));
            try std.testing.expectEqual(case.tiff_value, std.mem.readInt(u32, p[28..32], .little));
            try std.testing.expectEqual(case.required, std.mem.readInt(u32, p[32..36], .little));
            try std.testing.expectEqual(case.violating, std.mem.readInt(u32, p[36..40], .little));
            try std.testing.expectEqual(case.examined, std.mem.readInt(u32, p[40..44], .little));
        }
        if (records != 1) {
            std.debug.print("{s}: {d} finding-19 records, want 1\n", .{ case.path, records });
            silent += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), silent);
}

test "finding 19 rule 7: a hierarchical stream in a DNG, orthogonal to rule 6" {
    // Validate, 2026-11-05: T.81 Annex J hierarchical mode against the
    // non-hierarchical processes DNG 1.6.0.0 p. 19 names. The record's SOF
    // offset is the DHP marker's; its SOF type is the first frame's and its
    // required value rule 6's required type.
    const allocator = std.testing.allocator;
    const Case = struct { path: []const u8, sof_type: u8, photometric: u32, required: u32, rule6: bool, rule7: bool };
    const cases = [_]Case{
        // Lossless required, SOF3-first hierarchical: the process is right, the mode is not.
        .{ .path = "tests/fixtures/jpeg_geometry/dng-cfa-hier-sof3.tif", .sof_type = 3, .photometric = 32803, .required = 3, .rule6 = false, .rule7 = true },
        // Baseline required, SOF1-first hierarchical: two faults.
        .{ .path = "tests/fixtures/jpeg_geometry/dng-ycbcr-hier-sof1.tif", .sof_type = 1, .photometric = 6, .required = 0, .rule6 = true, .rule7 = true },
        // Not a DNG: neither rule.
        .{ .path = "tests/fixtures/jpeg_geometry/ycbcr-hier-sof1.tif", .sof_type = 1, .photometric = 6, .required = 0, .rule6 = false, .rule7 = false },
    };
    var wrong: usize = 0;
    for (cases) |case| {
        const bytes = try loadFile(allocator, case.path);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        validateRecording(allocator, bytes, &recorder) catch {};
        const dhp = std.mem.indexOf(u8, bytes, "\xFF\xDE") orelse return error.TestUnexpectedResult;
        const sof = std.mem.indexOf(u8, bytes, &.{ 0xFF, 0xC0 + case.sof_type }) orelse return error.TestUnexpectedResult;
        const entry = chainEntryOffset(bytes, 0, 259) orelse return error.TestUnexpectedResult;
        var seen6 = false;
        var seen7 = false;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.jpeg_segment_geometry_invalid)) continue;
            const p = f.payload_bytes;
            const rule = std.mem.readInt(u16, p[24..26], .little);
            if (rule == 6) seen6 = true else if (rule == 7) seen7 = true else {
                std.debug.print("{s}: unexpected rule {d}\n", .{ case.path, rule });
                wrong += 1;
                continue;
            }
            try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[0..4], .little));
            try std.testing.expectEqual(@as(u64, entry), std.mem.readInt(u64, p[8..16], .little));
            try std.testing.expectEqual(@as(u64, if (rule == 7) dhp else sof), std.mem.readInt(u64, p[16..24], .little));
            try std.testing.expectEqual(@as(u16, case.sof_type), std.mem.readInt(u16, p[26..28], .little));
            try std.testing.expectEqual(case.photometric, std.mem.readInt(u32, p[28..32], .little));
            try std.testing.expectEqual(case.required, std.mem.readInt(u32, p[32..36], .little));
            try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, p[36..40], .little));
            try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, p[40..44], .little));
        }
        if (seen6 != case.rule6 or seen7 != case.rule7) {
            std.debug.print("{s}: rule 6 {}, rule 7 {}; want {}, {}\n", .{ case.path, seen6, seen7, case.rule6, case.rule7 });
            wrong += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

// Predictor 3 needs whole-byte samples: "This predictor should only be
// applied to floating point data that has BitsPerSample equal to a multiple
// of 8" (Adobe Photoshop TIFF Technical Note 3, 2005, p. 2). The transform
// splits each sample into bytes, so a width that is not whole bytes has no
// defined decode, and that half of the sentence is a fault (validate,
// 2026-11-05). The SampleFormat half is a should-row. Fixtures from
// tests/fixtures/predictor/gen.pl; libtiff decodes the FP16 one to the same
// half floats and refuses the 12-bit one ("not supported with 12-bit
// samples").
test "Predictor 3: whole-byte float samples are clean, and FP16 decodes to its half floats" {
    const allocator = std.testing.allocator;
    try expectFixtureValidates("tests/fixtures/predictor/predictor3_deflate_fp32.tif");
    try expectFixtureValidates("tests/fixtures/predictor/predictor3_deflate_fp16.tif");
    // Pixel k holds k/64, which binary16 represents exactly.
    const got = try decodeAllStripsBytes(allocator, "tests/fixtures/predictor/predictor3_deflate_fp16.tif");
    defer allocator.free(got);
    try std.testing.expectEqual(@as(usize, 64 * 2), got.len);
    for (0..64) |k| {
        const want: u16 = @bitCast(@as(f16, @floatFromInt(k)) / 64.0);
        try std.testing.expectEqual(want, std.mem.readInt(u16, got[k * 2 ..][0..2], .little));
    }
}

test "Predictor 3: a 12-bit sample is a value fault on Predictor" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor3_deflate_bps12.tif");
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    // The decoder refuses the strip too; the record is what names the fault.
    try std.testing.expectError(error.UnsupportedBitDepth, validateRecording(allocator, bytes, &recorder));
    const entry = ifd0EntryOffset(bytes, 317) orelse return error.TestUnexpectedResult;
    var records: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.verdict != .corrupt) continue;
        const p = f.payload_bytes;
        try std.testing.expectEqual(@intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid), @as(u32, @intCast(f.finding_code)));
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[0..4], .little));
        try std.testing.expectEqual(@as(u64, entry), std.mem.readInt(u64, p[8..16], .little));
        try std.testing.expectEqual(@as(u16, 317), std.mem.readInt(u16, p[16..18], .little));
        try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, p[18..20], .little));
        records += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), records);
}

// An exploration case outside the pinned gate (validate, 2026-11-05):
// corruption-reader bolter, master 0x20261105, round 389, XORs offset 143,
// the high byte of SampleFormat's tag ID (0x0153 to 0xFE53, a private tag).
// SampleFormat falls back to 1, leaving Predictor 3 on 32-bit integer data:
// libtiff refuses it, but TN3's "should" makes it a should-row, not a fault.
// It is accepted with only the seed's own records today; when the INFO
// should-row lands, this replay gains exactly that record.
test "corruption replay: predictor3_deflate_fp32.tif bolter master 0x20261105 round 389 is accepted with one should-row (Predictor 3 on integer data, rule 17)" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor3_deflate_fp32.tif");
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x53, 0x01, 0x03, 0x00 }, bytes[142..146]);
    var seed = FindingRecorder.init(allocator);
    defer seed.deinit();
    try validateRecording(allocator, bytes, &seed);
    bytes[143] ^= 0xFF;
    var mutated = FindingRecorder.init(allocator);
    defer mutated.deinit();
    try validateRecording(allocator, bytes, &mutated);
    // SampleFormat's tag moves to the private range, so the samples default to
    // integers under Predictor 3: the replay gains exactly one should-row,
    // rule 17 on Predictor (validate, 2026-11-07), and nothing else changes.
    var rows: usize = 0;
    var kept: std.ArrayListUnmanaged(FindingRecorder.Record) = .empty;
    defer kept.deinit(allocator);
    for (mutated.findings.items) |f| {
        if (f.source == .tiffz and f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.should_deviation)) {
            rows += 1;
            try std.testing.expectEqual(tiffz.findings.Verdict.valid, f.verdict);
            try std.testing.expectEqual(@as(u16, 317), std.mem.readInt(u16, f.payload_bytes[16..18], .little));
            try std.testing.expectEqual(@as(u16, 17), std.mem.readInt(u16, f.payload_bytes[18..20], .little));
        } else try kept.append(allocator, f);
    }
    try std.testing.expectEqual(@as(usize, 1), rows);
    try std.testing.expectEqual(seed.findings.items.len, kept.items.len);
    for (seed.findings.items, kept.items) |a, b| {
        try std.testing.expectEqual(a.source, b.source);
        try std.testing.expectEqual(a.finding_code, b.finding_code);
        try std.testing.expectEqual(a.verdict, b.verdict);
        try std.testing.expectEqual(a.payload_len, b.payload_len);
        try std.testing.expectEqualSlices(u8, &a.payload_bytes, &b.payload_bytes);
    }
}

// Mixed sample widths in chunky data (validate, 2026-11-05). Both predictors
// difference a chunky row at one width: TIFF 6.0 p. 65 says for Predictor 2
// "We require that BitsPerSample be the same for all 3 components", and
// TN3's DecodeFPDelta takes a single bytesPerSample. So mixed widths are a
// value fault on Predictor, and the decoder refuses them rather than
// decoding every sample at the first width. Fixtures from
// tests/fixtures/predictor/gen.pl; libtiff refuses both ("Cannot handle
// different values per sample for BitsPerSample").
fn expectChunkyMixedWidthFault(path: []const u8) !void {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, path);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.UnsupportedBitDepth, validateRecording(allocator, bytes, &recorder));
    const entry = ifd0EntryOffset(bytes, 317) orelse return error.TestUnexpectedResult;
    var records: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.verdict != .corrupt) continue;
        const p = f.payload_bytes;
        try std.testing.expectEqual(@intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid), @as(u32, @intCast(f.finding_code)));
        try std.testing.expectEqual(@as(u64, entry), std.mem.readInt(u64, p[8..16], .little));
        try std.testing.expectEqual(@as(u16, 317), std.mem.readInt(u16, p[16..18], .little));
        try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, p[18..20], .little));
        records += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), records);
    try std.testing.expectError(error.UnsupportedBitDepth, decodeAllStripsBytes(allocator, path));
}

// An unassigned field-type code, or a BigTIFF type in a classic file, is a
// damaged type field: the file fails with exactly one finding 18 reason 1
// record at that entry, carrying the stored code (validate, 2026-11-05).
// Before, the parser refused the IFD as Malformed and named nothing.
test "an unknown or BigTIFF-only field type fails with one type record at its entry" {
    const allocator = std.testing.allocator;
    for ([_]struct { tag: u16, code: u16 }{
        .{ .tag = 273, .code = 0 }, // StripOffsets
        .{ .tag = 273, .code = 19 },
        .{ .tag = 262, .code = 16 }, // PhotometricInterpretation as LONG8
        .{ .tag = 339, .code = 255 }, // SampleFormat
    }) |case| {
        const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor3_deflate_fp16.tif");
        defer allocator.free(bytes);
        const at = ifd0EntryOffset(bytes, case.tag) orelse return error.TestUnexpectedResult;
        std.mem.writeInt(u16, bytes[at + 2 ..][0..2], case.code, .little);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        if (validateRecording(allocator, bytes, &recorder)) |_| return error.TestUnexpectedResult else |_| {}
        var records: usize = 0;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz or f.verdict != .corrupt) continue;
            const p = f.payload_bytes;
            try std.testing.expectEqual(@intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid), @as(u32, @intCast(f.finding_code)));
            try std.testing.expectEqual(@as(u64, at), std.mem.readInt(u64, p[8..16], .little));
            try std.testing.expectEqual(case.tag, std.mem.readInt(u16, p[16..18], .little));
            try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, p[18..20], .little));
            try std.testing.expectEqual(case.code, std.mem.readInt(u16, p[20..22], .little));
            records += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), records);
    }
}

test "Predictor 3 at 32,32,16 is a value fault on Predictor and never decodes" {
    try expectChunkyMixedWidthFault("tests/fixtures/predictor/predictor3_deflate_mixed.tif");
}

test "Predictor 2 at 8,8,16 chunky is a value fault on Predictor (TIFF 6.0 p. 65) and never decodes" {
    try expectChunkyMixedWidthFault("tests/fixtures/predictor/predictor2_deflate_mixed.tif");
}

// Planar-separate data is differenced plane by plane: "If PlanarConfiguration
// is 2, there is no problem. Differencing works the same as it does for
// grayscale data" (TIFF 6.0 p. 65). So planes may differ in width, and each
// is decoded at its own. libtiff refuses mixed widths outright, so the
// decode is checked against the values tests/fixtures/predictor/gen.pl
// wrote, one strip per plane.
test "planar mixed widths decode plane by plane under Predictor 2 and 3" {
    const allocator = std.testing.allocator;
    {
        const path = "tests/fixtures/predictor/predictor2_deflate_planar_mixed.tif";
        try expectFixtureValidates(path);
        const got = try decodeAllStripsBytes(allocator, path);
        defer allocator.free(got);
        try std.testing.expectEqual(@as(usize, 64 + 64 + 128), got.len);
        for (0..64) |k| {
            try std.testing.expectEqual(@as(u8, @truncate(5 * k)), got[k]);
            try std.testing.expectEqual(@as(u8, @truncate(7 * k + 40)), got[64 + k]);
            try std.testing.expectEqual(@as(u16, @intCast(1000 * k + 7)), std.mem.readInt(u16, got[128 + 2 * k ..][0..2], .little));
        }
    }
    {
        const path = "tests/fixtures/predictor/predictor3_deflate_planar_mixed.tif";
        try expectFixtureValidates(path);
        const got = try decodeAllStripsBytes(allocator, path);
        defer allocator.free(got);
        try std.testing.expectEqual(@as(usize, 256 + 256 + 128), got.len);
        for (0..64) |k| {
            const x: f32 = @floatFromInt(k);
            try std.testing.expectEqual(@as(u32, @bitCast(x / 64.0)), std.mem.readInt(u32, got[4 * k ..][0..4], .little));
            try std.testing.expectEqual(@as(u32, @bitCast(1.0 + x / 32.0)), std.mem.readInt(u32, got[256 + 4 * k ..][0..4], .little));
            const h: u16 = @bitCast(@as(f16, @floatCast(x)) / 64.0);
            try std.testing.expectEqual(h, std.mem.readInt(u16, got[512 + 2 * k ..][0..2], .little));
        }
    }
}

// Predictor 2 at 32 bits is defined (TIFF 6.0 p. 65 widens components as
// needed, and libtiff decodes the fixture) but tiffz's horizontal predictor
// handles 8 and 16 bits only: reach, with no corrupt record.
test "Predictor 2 at 32 bits is refused before decoding, as reach, with no corrupt record" {
    const allocator = std.testing.allocator;
    const path = "tests/fixtures/predictor/predictor2_deflate_bps32.tif";
    const bytes = try loadFile(allocator, path);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.UnsupportedBitDepth, validateRecording(allocator, bytes, &recorder));
    for (recorder.findings.items) |f| try std.testing.expect(f.verdict != .corrupt);
    try std.testing.expectError(error.UnsupportedBitDepth, decodeAllStripsBytes(allocator, path));
}

// 8-bit Predictor 3 conforms: TN3 allows any width that is a multiple of 8,
// and with one-byte samples its byte shuffle is the identity (validate,
// 2026-11-05). Pixel k holds 3k mod 256, as tests/fixtures/predictor/gen.pl
// wrote it before TN3's forward transform. libtiff refuses both files, so the
// decode is checked against those values directly. The integer file is the
// SampleFormat should-row: clean today, an INFO record once that row lands.
test "Predictor 3 at 8 bits decodes, as float and as integer data" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "tests/fixtures/predictor/predictor3_deflate_8bit_float.tif",
        "tests/fixtures/predictor/predictor3_deflate_8bit_uint.tif",
    }) |path| {
        try expectFixtureValidates(path);
        const got = try decodeAllStripsBytes(allocator, path);
        defer allocator.free(got);
        try std.testing.expectEqual(@as(usize, 64), got.len);
        for (got, 0..) |b, k| try std.testing.expectEqual(@as(u8, @truncate(3 * k)), b);
    }
}
