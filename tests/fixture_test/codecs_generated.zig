//! LZMA, WebP, FillOrder 2 outside CCITT and old-style JPEG, on fixtures from their gen.sh scripts.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const jifThumbnailFile = @import("common/builders.zig").jifThumbnailFile;
const validateAndDecodeStrip = @import("common/decode.zig").validateAndDecodeStrip;
const loadFile = @import("common/io.zig").loadFile;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const validateRecording = @import("common/recorder.zig").validateRecording;


// ---- Compression 34925 (LZMA), fixtures from tests/fixtures/lzma/gen.sh ----
// libtiff 4.7.2 encodes them (`tiffcp -c lzma`: Delta then LZMA2 in an .xz
// stream) and its decodes (`tiffcp -c none`) are the -none oracles, in the
// same strip or tile layout.

/// Decode chunks 0..`chunks` of IFD 0 from `coded_path` and from its oracle
/// and require identical bytes; `tiled` selects decodeTile.
fn expectChunksMatchOracle(coded_path: []const u8, oracle_path: []const u8, tiled: bool, chunks: u32) !void {
    const allocator = std.testing.allocator;
    const coded = try loadFile(allocator, coded_path);
    defer allocator.free(coded);
    const oracle = try loadFile(allocator, oracle_path);
    defer allocator.free(oracle);
    var handles = [_]tiffz.source.BufferHandle{ tiffz.source.BufferHandle.init(coded), tiffz.source.BufferHandle.init(oracle) };
    var dec_coded = try tiffz.Decoder.open(allocator, tiffz.Source.fromBuffer(&handles[0]));
    defer dec_coded.deinit();
    var dec_oracle = try tiffz.Decoder.open(allocator, tiffz.Source.fromBuffer(&handles[1]));
    defer dec_oracle.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try dec_coded.validateAllStripsAndTiles(&ws);
    // 256 KiB holds the largest chunk, fax2d.tif's one 1728x1082 1-bit strip.
    const got = try allocator.alloc(u8, 1 << 18);
    defer allocator.free(got);
    const want = try allocator.alloc(u8, 1 << 18);
    defer allocator.free(want);
    for (0..chunks) |i| {
        const k: u32 = @intCast(i);
        const n = if (tiled) try dec_coded.decodeTile(0, k, got, &ws) else try dec_coded.decodeStrip(0, k, got, &ws);
        const m = if (tiled) try dec_oracle.decodeTile(0, k, want, &ws) else try dec_oracle.decodeStrip(0, k, want, &ws);
        try std.testing.expect(n > 0);
        try std.testing.expectEqualSlices(u8, want[0..m], got[0..n]);
    }
}

test "Compression 34925 (LZMA): libtiff's strips and tiles decode to libtiff's samples" {
    try expectChunksMatchOracle("tests/fixtures/lzma/rgb16-lzma.tif", "tests/fixtures/lzma/rgb16-lzma-none.tif", false, 1);
    try expectChunksMatchOracle("tests/fixtures/lzma/rgb16-be-lzma.tif", "tests/fixtures/lzma/rgb16-be-lzma-none.tif", false, 1);
    try expectChunksMatchOracle("tests/fixtures/lzma/rgb16-tiled-lzma.tif", "tests/fixtures/lzma/rgb16-tiled-lzma-none.tif", true, 1);
    try expectChunksMatchOracle("tests/fixtures/lzma/rgb8-planar-lzma.tif", "tests/fixtures/lzma/rgb8-planar-lzma-none.tif", false, 3);
}

/// The offset of the value field of `tag` in IFD 0 of a classic little-endian
/// file: the value itself for one LONG strip, else the offset of the values.
fn classicStripEntry(bytes: []const u8, tag: u16) !usize {
    const ifd: usize = std.mem.readInt(u32, bytes[4..8], .little);
    const n: usize = std.mem.readInt(u16, bytes[ifd..][0..2], .little);
    for (0..n) |i| {
        const e = ifd + 2 + i * 12;
        if (std.mem.readInt(u16, bytes[e..][0..2], .little) == tag) return e + 8;
    }
    return error.TestExpectedEqual;
}

test "Compression 34925 (LZMA): a strip one byte short of its stream, or without the xz magic, is Malformed" {
    const allocator = std.testing.allocator;
    {
        const bytes = try loadFile(allocator, "tests/fixtures/lzma/rgb16-lzma.tif");
        defer allocator.free(bytes);
        const at = try classicStripEntry(bytes, tiffz.tags.strip_byte_counts);
        const count = std.mem.readInt(u32, bytes[at..][0..4], .little);
        std.mem.writeInt(u32, bytes[at..][0..4], count - 1, .little);
        var dest: [4096]u8 = undefined;
        try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
    }
    {
        const bytes = try loadFile(allocator, "tests/fixtures/lzma/rgb16-lzma.tif");
        defer allocator.free(bytes);
        const at = try classicStripEntry(bytes, tiffz.tags.strip_offsets);
        const strip: usize = std.mem.readInt(u32, bytes[at..][0..4], .little);
        try std.testing.expectEqualSlices(u8, &.{ 0xFD, '7', 'z', 'X', 'Z', 0x00 }, bytes[strip..][0..6]);
        bytes[strip + 1] ^= 0x01;
        var dest: [4096]u8 = undefined;
        try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
    }
}

// ---- Compression 50001 (WebP), fixtures from tests/fixtures/webp/gen.sh ----
// libtiff 4.7.2 encodes them with libwebp 1.6.0, and its decodes (`tiffcp -c
// none`) are the -none oracles, in the same strip or tile layout. The lossy
// oracle is exact too: libtiff decodes through the same libwebp release.

test "Compression 50001 (WebP): lossless, lossy, strip, tile and RGBA layouts decode to libtiff's samples" {
    try expectChunksMatchOracle("tests/fixtures/webp/rgb8-lossless.tif", "tests/fixtures/webp/rgb8-lossless-none.tif", false, 1);
    try expectChunksMatchOracle("tests/fixtures/webp/rgb8-lossy.tif", "tests/fixtures/webp/rgb8-lossy-none.tif", false, 1);
    try expectChunksMatchOracle("tests/fixtures/webp/rgb8-strips.tif", "tests/fixtures/webp/rgb8-strips-none.tif", false, 4);
    try expectChunksMatchOracle("tests/fixtures/webp/rgb8-tiled.tif", "tests/fixtures/webp/rgb8-tiled-none.tif", true, 1);
    try expectChunksMatchOracle("tests/fixtures/webp/rgba8-lossless.tif", "tests/fixtures/webp/rgba8-lossless-none.tif", false, 1);
}

test "Compression 50001 (WebP): a strip one byte short of its WebP file is Malformed" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/webp/rgb8-lossless.tif");
    defer allocator.free(bytes);
    const at = try classicStripEntry(bytes, tiffz.tags.strip_byte_counts);
    const count = std.mem.readInt(u32, bytes[at..][0..4], .little);
    std.mem.writeInt(u32, bytes[at..][0..4], count - 1, .little);
    var dest: [4096]u8 = undefined;
    try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
}

test "Compression 50001 (WebP): an 8-bit WebP strip relabeled BitsPerSample 16 is Malformed" {
    // libtiff accepts only 8-bit WebP rasters. The strip's WebP file still
    // decodes; validation would also refuse the short extent, so this calls
    // decodeStrip directly to reach the decoder's BitsPerSample guard alone.
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/webp/rgb8-lossless.tif");
    defer allocator.free(bytes);
    var dest: [4096]u8 = undefined;
    _ = try validateAndDecodeStrip(allocator, bytes, &dest);
    const at = try classicStripEntry(bytes, tiffz.tags.bits_per_sample);
    const values: usize = std.mem.readInt(u32, bytes[at..][0..4], .little);
    for (0..3) |i| {
        try std.testing.expectEqual(@as(u16, 8), std.mem.readInt(u16, bytes[values + 2 * i ..][0..2], .little));
        std.mem.writeInt(u16, bytes[values + 2 * i ..][0..2], 16, .little);
    }
    var handle = tiffz.source.BufferHandle.init(bytes);
    var dec = try tiffz.Decoder.open(allocator, tiffz.Source.fromBuffer(&handle));
    defer dec.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try std.testing.expectError(error.Malformed, dec.decodeStrip(0, 0, &dest, &ws));
}

// ---- FillOrder 2 outside CCITT, fixtures from tests/fixtures/fillorder/gen.sh ----
// libtiff stores every coded byte bit-reversed under FillOrder 2 and reverses
// it again before any codec but CCITT, JPEG and JBIG; tiffz reads them the
// same way (validate, 2026-11-07). TIFF 6.0 p. 32 says FillOrder 2 "should be
// used only when BitsPerSample = 1 and the data is either uncompressed or
// compressed using CCITT 1D or 2D compression", so anything else carries one
// should-row, finding 22 rule 19, on the FillOrder entry.

/// Validate `path` (it must pass) and count its finding 22 rule 19 records,
/// each anchored on FillOrder (266) with verdict valid.
fn fillOrderRows(path: []const u8) !usize {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, path);
    defer allocator.free(bytes);
    var rec = FindingRecorder.init(allocator);
    defer rec.deinit();
    try validateRecording(allocator, bytes, &rec);
    var rows: usize = 0;
    for (rec.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.should_deviation)) continue;
        if (std.mem.readInt(u16, f.payload_bytes[18..20], .little) != 19) continue;
        try std.testing.expectEqual(tiffz.findings.Verdict.valid, f.verdict);
        try std.testing.expectEqual(@as(u16, 266), std.mem.readInt(u16, f.payload_bytes[16..18], .little));
        rows += 1;
    }
    return rows;
}

test "FillOrder 2: libtiff's LZW, Deflate, ZSTD and LZMA copies of fax2d.tif decode to its FillOrder 1 copy, each with one rule 19 record" {
    const oracle = "tests/fixtures/fillorder/fax2d-msb-lzw.tif";
    for ([_][]const u8{
        "tests/fixtures/fillorder/fax2d-lzw.tif",
        "tests/fixtures/fillorder/fax2d-zip.tif",
        "tests/fixtures/fillorder/fax2d-zstd.tif",
        "tests/fixtures/fillorder/fax2d-lzma.tif",
    }) |path| {
        try expectChunksMatchOracle(path, oracle, false, 1);
        try std.testing.expectEqual(@as(usize, 1), try fillOrderRows(path));
    }
    // The CCITT original and the FillOrder 1 oracle carry none.
    try std.testing.expectEqual(@as(usize, 0), try fillOrderRows("tests/fixtures/ccitt_g3/fax2d.tif"));
    try std.testing.expectEqual(@as(usize, 0), try fillOrderRows(oracle));
}

test "FillOrder 2: uncompressed data is bit-reversed too; 1-bit carries no rule 19 record, 8-bit carries one" {
    try expectChunksMatchOracle("tests/fixtures/fillorder/crop-fo2.tif", "tests/fixtures/fillorder/crop-msb.tif", false, 1);
    try std.testing.expectEqual(@as(usize, 0), try fillOrderRows("tests/fixtures/fillorder/crop-fo2.tif"));
    try expectChunksMatchOracle("tests/fixtures/fillorder/cmyk-fo2.tif", "tests/fixtures/photometric/cmyk.tif", false, 1);
    try std.testing.expectEqual(@as(usize, 1), try fillOrderRows("tests/fixtures/fillorder/cmyk-fo2.tif"));
}

// ---- Compression 6 (old-style JPEG), fixtures from tests/fixtures/ojpeg/gen.sh ----
// One cjpeg JPEG (32x32 RGB, 4:2:0, a restart marker every MCU row) wrapped
// in the layouts libtiff's tif_ojpeg.c reads, all of which libtiff's
// tiff2rgba reads. djpeg's decode of that JPEG is the oracle. Every
// Compression 6 IFD gets one finding 25 (WARN) whatever its decode gives
// (owner 2026-11-07; validate 2026-11-07).

const OjpegRecord = struct {
    count: usize = 0,
    ifd: u32 = 0,
    anchor: u64 = 0,
    header: u16 = 0,
    stage: u16 = 0,
    chunks: u32 = 0,
    decoded: u32 = 0,
};

/// Validate `bytes` (it must pass) and read its finding 25 records: each is
/// verdict valid, 28 bytes, cited at its anchor. Returns the last one and the
/// count.
fn ojpegRecords(bytes: []const u8) !OjpegRecord {
    const allocator = std.testing.allocator;
    var rec = FindingRecorder.init(allocator);
    defer rec.deinit();
    try validateRecording(allocator, bytes, &rec);
    return ojpegRecordsIn(&rec);
}

fn ojpegRecordsIn(rec: *const FindingRecorder) !OjpegRecord {
    var out: OjpegRecord = .{};
    for (rec.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.ojpeg_best_effort)) continue;
        try std.testing.expectEqual(tiffz.findings.Verdict.valid, f.verdict);
        try std.testing.expectEqual(@as(usize, tiffz.Decoder.ojpeg_payload_len), f.payload_len);
        const p = f.payload_bytes;
        out = .{
            .count = out.count + 1,
            .ifd = std.mem.readInt(u32, p[0..4], .little),
            .anchor = std.mem.readInt(u64, p[8..16], .little),
            .header = std.mem.readInt(u16, p[16..18], .little),
            .stage = std.mem.readInt(u16, p[18..20], .little),
            .chunks = std.mem.readInt(u32, p[20..24], .little),
            .decoded = std.mem.readInt(u32, p[24..28], .little),
        };
        try std.testing.expectEqual(@as(?u64, out.anchor), f.byte_offset);
    }
    return out;
}

/// The file offset of IFD 0's Compression entry in a classic little-endian file.
fn classicEntryOffset(bytes: []const u8, tag: u16) !u64 {
    const ifd: usize = std.mem.readInt(u32, bytes[4..8], .little);
    const n: usize = std.mem.readInt(u16, bytes[ifd..][0..2], .little);
    for (0..n) |i| {
        const e = ifd + 2 + i * 12;
        if (std.mem.readInt(u16, bytes[e..][0..2], .little) == tag) return e;
    }
    return error.TestExpectedEqual;
}

test "Compression 6: the JPEGInterchangeFormat, table-tag and whole-JPEG-strip layouts decode to djpeg's samples, each with one finding 25" {
    const allocator = std.testing.allocator;
    const oracle = try loadFile(allocator, "tests/fixtures/ojpeg/ojpeg-oracle.rgb");
    defer allocator.free(oracle);
    try std.testing.expectEqual(@as(usize, 32 * 32 * 3), oracle.len);
    const Case = struct { path: []const u8, strips: u32, header: u16 };
    for ([_]Case{
        .{ .path = "tests/fixtures/ojpeg/ojpeg-jif.tif", .strips = 1, .header = 1 },
        .{ .path = "tests/fixtures/ojpeg/ojpeg-strip.tif", .strips = 1, .header = 2 },
        .{ .path = "tests/fixtures/ojpeg/ojpeg-tables.tif", .strips = 2, .header = 3 },
    }) |case| {
        const bytes = try loadFile(allocator, case.path);
        defer allocator.free(bytes);
        var handle = tiffz.source.BufferHandle.init(bytes);
        var dec = try tiffz.Decoder.open(allocator, tiffz.Source.fromBuffer(&handle));
        defer dec.deinit();
        var ws = tiffz.Workspace.init(allocator);
        defer ws.deinit();
        var got: [32 * 32 * 3]u8 = undefined;
        var at: usize = 0;
        for (0..case.strips) |k| at += try dec.decodeStrip(0, @intCast(k), got[at..], &ws);
        try std.testing.expectEqual(oracle.len, at);
        try std.testing.expectEqualSlices(u8, oracle, &got);
        try std.testing.expectEqual(tiffz.tags.photometric_rgb, try dec.photometricAfterDecode(0));

        const r = try ojpegRecords(bytes);
        try std.testing.expectEqual(@as(usize, 1), r.count);
        try std.testing.expectEqual(@as(u32, 0), r.ifd);
        try std.testing.expectEqual(try classicEntryOffset(bytes, tiffz.tags.compression), r.anchor);
        try std.testing.expectEqual(case.header, r.header);
        try std.testing.expectEqual(@as(u16, 2), r.stage);
        try std.testing.expectEqual(case.strips, r.chunks);
        try std.testing.expectEqual(case.strips, r.decoded);
    }
}

test "Compression 6: a cut strip still validates, and its finding 25 counts it undecoded" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/ojpeg/ojpeg-cut.tif");
    defer allocator.free(bytes);
    const r = try ojpegRecords(bytes);
    try std.testing.expectEqual(@as(usize, 1), r.count);
    try std.testing.expectEqual(@as(u16, 3), r.header);
    try std.testing.expectEqual(@as(u32, 2), r.chunks);
    try std.testing.expect(r.decoded < r.chunks);
}

test "Compression 6: an IFD with only a JPEGInterchangeFormat stream is checked as a whole JPEG and gets no finding 25" {
    // IFD 1 of `jifThumbnailFile` is the EXIF thumbnail form: Compression 6
    // with only JPEGInterchangeFormat (513) and its length (514), entries 7
    // and 8, holding a real JPEG.
    const allocator = std.testing.allocator;
    const bytes = try jifThumbnailFile(allocator, 1, &.{ 0x10, 0xf0 }, 1);
    defer allocator.free(bytes);
    {
        var rec = FindingRecorder.init(allocator);
        defer rec.deinit();
        try validateRecording(allocator, bytes, &rec);
        try std.testing.expectEqual(@as(usize, 0), (try ojpegRecordsIn(&rec)).count);
        for (rec.findings.items) |f| try std.testing.expect(f.verdict != .corrupt);
    }
    // A cut stream is jpegz's corrupt finding and the file fails; still no
    // finding 25 (validate, 2026-11-22).
    const ifd0: usize = std.mem.readInt(u32, bytes[4..8], .little);
    const ifd1: usize = std.mem.readInt(u32, bytes[ifd0 + 2 + 9 * 12 ..][0..4], .little);
    const jif_entry = ifd1 + 2 + 7 * 12;
    const len_entry = ifd1 + 2 + 8 * 12;
    try std.testing.expectEqual(tiffz.tags.jpeg_interchange_format, std.mem.readInt(u16, bytes[jif_entry..][0..2], .little));
    try std.testing.expectEqual(tiffz.tags.jpeg_interchange_format_length, std.mem.readInt(u16, bytes[len_entry..][0..2], .little));
    const jif: u64 = std.mem.readInt(u32, bytes[jif_entry + 8 ..][0..4], .little);
    const len = std.mem.readInt(u32, bytes[len_entry + 8 ..][0..4], .little);
    std.mem.writeInt(u32, bytes[len_entry + 8 ..][0..4], len / 2, .little);
    var rec = FindingRecorder.init(allocator);
    defer rec.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &rec));
    try std.testing.expectEqual(@as(usize, 0), (try ojpegRecordsIn(&rec)).count);
    var corrupt: usize = 0;
    for (rec.findings.items) |f| {
        if (f.verdict != .corrupt) continue;
        // Only jpegz grades the file: the directory is sound.
        try std.testing.expectEqual(@TypeOf(f.source).jpegz, f.source);
        corrupt += 1;
        if (f.host_byte_offset) |at| try std.testing.expect(at >= jif and at <= jif + len);
    }
    try std.testing.expect(corrupt > 0);
}
