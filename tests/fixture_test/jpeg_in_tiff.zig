//! JPEG-in-TIFF payload failures and DNG CFA lossless JPEG (compression 7).
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const wrapJpegDepth = @import("common/builders.zig").wrapJpegDepth;
const ifdScalarU32 = @import("common/io.zig").ifdScalarU32;
const loadFile = @import("common/io.zig").loadFile;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const validateRecording = @import("common/recorder.zig").validateRecording;


test "JPEG-in-TIFF: corrupt strip surfaces error.JpegInTiffPayload through the product path (was generic Malformed)" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpeg/ycbcr_jpeg.tif");
    defer allocator.free(bytes);

    // Specificity / must-pass member: the pristine fixture validates clean.
    {
        var handle = tiffz.source.BufferHandle.init(bytes);
        const src = tiffz.Source.fromBuffer(&handle);
        var dec = try tiffz.Decoder.open(allocator, src);
        defer dec.deinit();
        var ws = tiffz.Workspace.init(allocator);
        defer ws.deinit();
        try dec.validateAllStripsAndTiles(&ws);
    }

    // Locate the JPEG strip (StripOffsets[0], StripByteCounts[0]) before corrupting.
    const strip: struct { off: usize, len: usize } = blk: {
        var probe = tiffz.source.BufferHandle.init(bytes);
        const psrc = tiffz.Source.fromBuffer(&probe);
        var pdec = try tiffz.Decoder.open(allocator, psrc);
        defer pdec.deinit();
        const dir = try pdec.ifd(0);
        break :blk .{
            .off = ifdScalarU32(dir, tiffz.tags.strip_offsets, pdec.endian) orelse return error.Malformed,
            .len = ifdScalarU32(dir, tiffz.tags.strip_byte_counts, pdec.endian) orelse return error.Malformed,
        };
    };
    const strip_off = strip.off;

    // The abbreviated image datastream begins SOI (FF D8) then SOF0 (FF C0).
    // Guard the assumed layout so a regenerated fixture fails loudly here rather
    // than silently weakening the test.
    try std.testing.expectEqual(@as(u8, 0xFF), bytes[strip_off]);
    try std.testing.expectEqual(@as(u8, 0xD8), bytes[strip_off + 1]);
    try std.testing.expectEqual(@as(u8, 0xFF), bytes[strip_off + 2]);
    try std.testing.expectEqual(@as(u8, 0xC0), bytes[strip_off + 3]);

    // Zero the SOF0 marker + its 17-byte segment: jpegz is left with no frame
    // header, a deterministic JPEG-payload decode failure (not a TIFF-structure
    // defect). Corrupting the frame header, not the entropy data, is what makes
    // the failure deterministic — entropy corruption can decode to garbage
    // without erroring.
    @memset(bytes[strip_off + 2 ..][0..19], 0x00);

    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try std.testing.expectError(error.JpegInTiffPayload, dec.validateAllStripsAndTiles(&ws));
    // Code-16 boundary (Einstein 2026-08-27): a SUPPORTED codec's decode
    // failure keeps its native error and must never be reclassified as an
    // unsupported-compression coverage skip.
    try std.testing.expectEqual(
        @as(usize, 0),
        recorder.count(.unsupported_compression_skipped),
    );

    // The first corrupt jpegz finding is the nested cause. jpegz walks on past
    // a damaged marker (jpegz 86f21e7), so more findings follow it. Each one
    // with a leaf offset must map exactly into the strip. One without a leaf
    // offset reports an absence, here "no SOF marker found", and must not
    // gain an invented host offset or claim exactness.
    var saw_exact_nested_cause = false;
    var unlocated_corrupt: usize = 0;
    var first_corrupt = true;
    for (recorder.findings.items) |finding| {
        if (finding.source != .jpegz or finding.verdict != .corrupt) continue;
        defer first_corrupt = false;
        const leaf = finding.byte_offset orelse {
            try std.testing.expect(!first_corrupt); // the cause has a location
            try std.testing.expectEqual(@as(?u64, null), finding.host_byte_offset);
            try std.testing.expect(!finding.offset_is_exact);
            unlocated_corrupt += 1;
            continue;
        };
        try std.testing.expect(finding.offset_is_exact);
        const host: usize = @intCast(finding.host_byte_offset orelse return error.TestUnexpectedResult);
        // This fixture is Tech Note 2 Mode 2: the leaf offset is in the
        // spliced JPEGTables+strip stream, while the host offset maps back
        // into the strip, past its SOI.
        try std.testing.expect(leaf != host);
        try std.testing.expect(host >= strip_off + 2 and host < strip_off + strip.len);
        if (first_corrupt) {
            // The first corrupted strip byte after its SOI.
            try std.testing.expectEqual(strip_off + 2, host);
            saw_exact_nested_cause = true;
        }
    }
    try std.testing.expect(saw_exact_nested_cause);
    // Keeps the unlocated branch exercised: the zeroed SOF leaves the stream
    // without a frame header, which jpegz reports with no offset.
    try std.testing.expect(unlocated_corrupt >= 1);
}



const lossless_cfa_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01,
    0x00, 0x01, 0x00, 0x00, 0xff, 0xc3, 0x00, 0x0b, 0x08, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x11,
    0x00, 0xff, 0xc4, 0x00, 0x14, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xda, 0x00, 0x08, 0x01, 0x01, 0x00, 0x01, 0x00,
    0x00, 0x00, 0x00, 0xff, 0xd9,
};

/// Classic little-endian TIFF: 4×4, Compression=7, Photometric=CFA, one strip.
fn wrapCfaJpeg(allocator: std.mem.Allocator, jpeg: []const u8) ![]u8 {
    return wrapJpeg(allocator, jpeg, 4, 4, 1, 32803);
}

/// Classic little-endian TIFF holding `jpeg` as its one Compression=7 strip,
/// with 8-bit samples.
fn wrapJpeg(allocator: std.mem.Allocator, jpeg: []const u8, width: u32, height: u32, spp: u16, photometric: u16) ![]u8 {
    return wrapJpegDepth(allocator, jpeg, width, height, spp, photometric, 8, .little);
}

// jpegz recognizes all-zero Huffman padding as a known encoder defect
// (KNOWN_DEFECT, distinct from its WARN severity). The fixture is jpegz's
// tests/unit/fixtures/zero_pad_16x16_420.jpg, with its pad byte at 293.
test "JPEG-in-TIFF: a known encoder defect validates and keeps jpegz's known_defect verdict" {
    const allocator = std.testing.allocator;
    const jpeg = try loadFile(allocator, "tests/fixtures/jpeg/zero_pad_16x16_420.jpg");
    defer allocator.free(jpeg);
    const bytes = try wrapJpeg(allocator, jpeg, 16, 16, 3, 6);
    defer allocator.free(bytes);
    const strip_off = bytes.len - jpeg.len;

    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try validateRecording(allocator, bytes, &recorder);
    var saw = false;
    for (recorder.findings.items) |finding| {
        if (finding.source != .jpegz) continue;
        try std.testing.expect(finding.verdict != .corrupt);
        if (finding.finding_code != @intFromEnum(tiffz.jpegz.FindingCode.entropy_padding_zero_bits)) continue;
        try std.testing.expectEqual(tiffz.findings.Verdict.known_defect, finding.verdict);
        try std.testing.expectEqual(@as(?u64, strip_off + 293), finding.host_byte_offset);
        saw = true;
    }
    try std.testing.expect(saw);
}

// A strip whose EOI is replaced by an empty COM segment ends without EOI.
// jpegz reports missing_eoi only at WARN severity (the scan is intact), but
// classifies it as corrupt at any severity, so tiffz rejects the strip.
// Simply cutting the EOI off is a FAIL truncated_stream instead, which tiffz
// already rejected.
test "JPEG-in-TIFF: a warning-severity missing EOI is corrupt, not a tolerated warning" {
    const allocator = std.testing.allocator;
    const jpeg = try loadFile(allocator, "tests/fixtures/jpeg/zero_pad_16x16_420.jpg");
    defer allocator.free(jpeg);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xD9 }, jpeg[jpeg.len - 2 ..]);
    const no_eoi = try std.mem.concat(allocator, u8, &.{ jpeg[0 .. jpeg.len - 2], &.{ 0xFF, 0xFE, 0x00, 0x02 } });
    defer allocator.free(no_eoi);
    const bytes = try wrapJpeg(allocator, no_eoi, 16, 16, 3, 6);
    defer allocator.free(bytes);

    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const outcome = validateRecording(allocator, bytes, &recorder);
    var saw = false;
    for (recorder.findings.items) |finding| {
        if (finding.source == .jpegz and finding.verdict == .corrupt and
            finding.finding_code == @intFromEnum(tiffz.jpegz.FindingCode.missing_eoi)) saw = true;
    }
    try std.testing.expectError(error.JpegInTiffPayload, outcome);
    try std.testing.expect(saw);
}

test "DNG CFA compression 7: lossless grayscale JPEG validates as sensor samples, not RGB" {
    const allocator = std.testing.allocator;
    const bytes = try wrapCfaJpeg(allocator, &lossless_cfa_jpeg);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);

    var dest: [64]u8 = undefined;
    const n = try dec.decodeStrip(0, 0, &dest, &ws);
    try std.testing.expectEqual(@as(usize, 16), n);
}

test "DNG CFA compression 7: a damaged scan byte is JpegInTiffPayload with a jpegz finding" {
    const allocator = std.testing.allocator;
    var jpeg = lossless_cfa_jpeg;
    jpeg[jpeg.len - 3] ^= 0xff;
    const bytes = try wrapCfaJpeg(allocator, &jpeg);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try std.testing.expectError(error.JpegInTiffPayload, dec.validateAllStripsAndTiles(&ws));
    var saw = false;
    for (recorder.findings.items) |finding| {
        if (finding.source == .jpegz and finding.verdict == .corrupt) saw = true;
    }
    try std.testing.expect(saw);
    try std.testing.expectEqual(@as(usize, 0), recorder.count(.unsupported_compression_skipped));
}

test "DNG CFA compression 7: a non-mosaic SOF still reaches jpegz instead of a coverage skip" {
    const allocator = std.testing.allocator;
    // SOF2 (progressive) in place of SOF3. jpegz rejects it as a JPEG payload
    // failure. That is the reach record: a nested jpegz finding, not finding 16.
    var jpeg = lossless_cfa_jpeg;
    jpeg[21] = 0xc2;
    const bytes = try wrapCfaJpeg(allocator, &jpeg);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try std.testing.expectError(error.JpegInTiffPayload, dec.validateAllStripsAndTiles(&ws));
    var saw_reach = false;
    for (recorder.findings.items) |finding| {
        if (finding.source == .jpegz) saw_reach = true;
    }
    try std.testing.expect(saw_reach);
    try std.testing.expectEqual(@as(usize, 0), recorder.count(.unsupported_compression_skipped));
}
