//! CCITT modified Huffman, NeXT, ThunderScan, SGILog and SGILog24, and LZW EOD before the declared extent.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const lossless_flat8_jpeg = @import("common/builders.zig").lossless_flat8_jpeg;
const wrapJpegDepth = @import("common/builders.zig").wrapJpegDepth;
const validateAndDecodeStrip = @import("common/decode.zig").validateAndDecodeStrip;
const loadFile = @import("common/io.zig").loadFile;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const validateRecording = @import("common/recorder.zig").validateRecording;


/// tests/fixtures/ccitt_mh/gen.c's pixel rule for mh-300x4.tif.
fn mhBlack(x: usize, y: usize) bool {
    return switch (y) {
        0 => false,
        1 => true,
        2 => x % 2 == 1,
        else => x % 97 < 70,
    };
}

test "Compression 2 (CCITT modified Huffman): a libtiff-encoded strip decodes to its source rule" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/ccitt_mh/mh-300x4.tif");
    defer allocator.free(bytes);
    var dest: [4 * 38]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, bytes, &dest);
    try std.testing.expectEqual(@as(usize, 4 * 38), n);
    for (0..4) |y| {
        for (0..300) |x| {
            const bit = (dest[y * 38 + x / 8] >> @intCast(7 - x % 8)) & 1;
            if ((bit == 1) != mhBlack(x, y)) {
                std.debug.print("pixel ({d}, {d}): got {d}\n", .{ x, y, bit });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "Compression 2 (CCITT modified Huffman): a damaged code stream fails" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/ccitt_mh/mh-300x4.tif");
    defer allocator.free(bytes);
    // The strip starts at 8 (libtiff writes the IFD after it). Eight zero
    // bits are no T.4 run code.
    @memset(bytes[8 + 10 .. 8 + 12], 0);
    var dest: [4 * 38]u8 = undefined;
    const outcome = validateAndDecodeStrip(allocator, bytes, &dest);
    try std.testing.expect(std.meta.isError(outcome));
}

/// Decode a one-strip coded fixture and its libtiff `tiffcp -c none` oracle,
/// and require the same samples. The coded strip is decoded directly, apart
/// from the directory rules (see the NeXT Compression value test).
fn expectMatchesOracle(coded_path: []const u8, oracle_path: []const u8) !void {
    const allocator = std.testing.allocator;
    const coded = try loadFile(allocator, coded_path);
    defer allocator.free(coded);
    const oracle = try loadFile(allocator, oracle_path);
    defer allocator.free(oracle);
    var got: [2048]u8 = undefined;
    var want: [2048]u8 = undefined;
    var handle = tiffz.source.BufferHandle.init(coded);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    const n = try dec.decodeStrip(0, 0, &got, &ws);
    const m = try validateAndDecodeStrip(allocator, oracle, &want);
    try std.testing.expectEqualSlices(u8, want[0..m], got[0..n]);
}

// Fixtures from tests/fixtures/next_thunder/gen.pl; the -none files are
// libtiff 4.7.2's decodes of them.
test "Compression 32766 (NeXT): every row code decodes to libtiff's samples" {
    try expectMatchesOracle("tests/fixtures/next_thunder/next-8x3.tif", "tests/fixtures/next_thunder/next-8x3-none.tif");
}

test "Compression 32809 (ThunderScan): every code decodes to libtiff's samples" {
    try expectMatchesOracle("tests/fixtures/next_thunder/thunder-8x2.tif", "tests/fixtures/next_thunder/thunder-8x2-none.tif");
}

test "Compressions 32766 and 32809: a run past the end of its row is Malformed" {
    const allocator = std.testing.allocator;
    const Case = struct { path: []const u8, from: u8, to: u8 };
    const cases = [_]Case{
        // NeXT run byte 0x83 (3 of gray 2) becomes 0xBF (63 of gray 2).
        .{ .path = "tests/fixtures/next_thunder/next-8x3.tif", .from = 0x83, .to = 0xBF },
        // ThunderScan's final run of 2 becomes a run of 63.
        .{ .path = "tests/fixtures/next_thunder/thunder-8x2.tif", .from = 0x02, .to = 0x3F },
    };
    for (cases) |case| {
        const bytes = try loadFile(allocator, case.path);
        defer allocator.free(bytes);
        const at = std.mem.lastIndexOfScalar(u8, bytes, case.from) orelse return error.TestUnexpectedResult;
        bytes[at] = case.to;
        var handle = tiffz.source.BufferHandle.init(bytes);
        const src = tiffz.Source.fromBuffer(&handle);
        var dec = try tiffz.Decoder.open(allocator, src);
        defer dec.deinit();
        var ws = tiffz.Workspace.init(allocator);
        defer ws.deinit();
        var dest: [64]u8 = undefined;
        try std.testing.expectError(error.Malformed, dec.decodeStrip(0, 0, &dest, &ws));
    }
}

// No published specification defines Compression 32766: the Compression row
// takes TIFF 6.0's 1-7, Photoshop's 8 and RFC 3949's 9-10, and leaves the
// private range from 32768 unchecked. So a NeXT file decodes and still carries
// a finding 18 value fault on Compression; whether 32766 counts as specified
// is validate's question (asked 2026-11-06). ThunderScan's 32809 is private.
test "Compression 32766 (NeXT): the strip decodes and the Compression value is still a finding 18 fault" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/next_thunder/next-8x3.tif");
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &recorder));
    try std.testing.expectEqual(@as(usize, 1), recorder.count(.tag_field_invalid));
}

// Fixtures from tests/fixtures/sgilog/gen.sh: libtiff 4.7.2 encodes them
// (`tiffcp -c sgilog`) and its decodes are the -none oracles.
test "Compression 34676 (SGILog): LogL decodes to libtiff's 16-bit samples and validates" {
    try expectMatchesOracle("tests/fixtures/sgilog/logl-37x5.tif", "tests/fixtures/sgilog/logl-37x5-none.tif");
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/sgilog/logl-37x5.tif");
    defer allocator.free(bytes);
    var dest: [512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 37 * 5 * 2), try validateAndDecodeStrip(allocator, bytes, &dest));
}

test "Compression 34676 (SGILog): LogLuv decodes to libtiff's L, u and v and validates" {
    try expectMatchesOracle("tests/fixtures/sgilog/logluv-37x5.tif", "tests/fixtures/sgilog/logluv-37x5-none.tif");
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/sgilog/logluv-37x5.tif");
    defer allocator.free(bytes);
    var dest: [2048]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 37 * 5 * 6), try validateAndDecodeStrip(allocator, bytes, &dest));
}

test "Compression 34676 (SGILog): a strip cut short fails" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/sgilog/logl-37x5.tif");
    defer allocator.free(bytes);
    // Shrink StripByteCounts (tag 279, one LONG, as libtiff writes it) by 20:
    // the strip ends before its last row is complete.
    const at = std.mem.indexOf(u8, bytes, &.{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00 }) orelse return error.TestUnexpectedResult;
    const count_at = at + 8;
    const count = std.mem.readInt(u32, bytes[count_at..][0..4], .little);
    std.mem.writeInt(u32, bytes[count_at..][0..4], count - 20, .little);
    var dest: [512]u8 = undefined;
    try std.testing.expect(std.meta.isError(validateAndDecodeStrip(allocator, bytes, &dest)));
}

// Fixtures from tests/fixtures/sgilog/gen24.c: libtiff 4.7.2's own SGILog24
// encoder writes them (tiffcp has no option for it) and its decodes are the
// -none oracles. libtiff's L carries bit 12 of the uv index (a 0xffd mask
// where 0xffc fits the documented form, src/compressions/sgilog.zig), so
// its L may be 1 above tiffz's; u and v must match exactly.
fn expectLogLuv24MatchesOracle(coded_path: []const u8, oracle_path: []const u8) !void {
    const allocator = std.testing.allocator;
    const coded = try loadFile(allocator, coded_path);
    defer allocator.free(coded);
    const oracle = try loadFile(allocator, oracle_path);
    defer allocator.free(oracle);
    var got: [2048]u8 = undefined;
    var want: [2048]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, coded, &got);
    const m = try validateAndDecodeStrip(allocator, oracle, &want);
    try std.testing.expectEqual(@as(usize, 37 * 5 * 6), n);
    try std.testing.expectEqual(m, n);
    // Samples come out in each file's own byte order; tiffcp writes its
    // oracle in the host's, so the two can differ.
    const got_order: std.builtin.Endian = if (coded[0] == 'I') .little else .big;
    const want_order: std.builtin.Endian = if (oracle[0] == 'I') .little else .big;
    var off_by_one: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 6) {
        const got_l = std.mem.readInt(i16, got[i..][0..2], got_order);
        const want_l = std.mem.readInt(i16, want[i..][0..2], want_order);
        try std.testing.expect(want_l - got_l == 0 or want_l - got_l == 1);
        if (want_l != got_l) off_by_one += 1;
        for ([_]usize{ 2, 4 }) |at| {
            try std.testing.expectEqual(std.mem.readInt(i16, want[i + at ..][0..2], want_order), std.mem.readInt(i16, got[i + at ..][0..2], got_order));
        }
    }
    // The ramp crosses squares with and without bit 12 set, so both cases run.
    try std.testing.expect(off_by_one > 0 and off_by_one < n / 6);
}

test "Compression 34677 (SGILog24): LogLuv24 decodes to libtiff's L, u and v and validates" {
    try expectLogLuv24MatchesOracle("tests/fixtures/sgilog/logluv24-37x5.tif", "tests/fixtures/sgilog/logluv24-37x5-none.tif");
    try expectLogLuv24MatchesOracle("tests/fixtures/sgilog/logluv24-37x5-be.tif", "tests/fixtures/sgilog/logluv24-37x5-be-none.tif");
}

test "Compression 34677 (SGILog24): an index past the table and a short strip fail" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/sgilog/logluv24-37x5.tif");
    defer allocator.free(bytes);
    var dest: [2048]u8 = undefined;
    // The strip starts at offset 8 (StripOffsets, one LONG). The first
    // pixel's 14-bit index becomes 0x3FFF, past the table's 16289 squares.
    const so = std.mem.indexOf(u8, bytes, &.{ 0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00 }) orelse return error.TestUnexpectedResult;
    const strip = std.mem.readInt(u32, bytes[so + 8 ..][0..4], .little);
    const saved = bytes[strip + 1 ..][0..2].*;
    bytes[strip + 1] |= 0x3F;
    bytes[strip + 2] = 0xFF;
    try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
    bytes[strip + 1 ..][0..2].* = saved;
    // StripByteCounts shrunk by 4: the last pixel is incomplete.
    const at = std.mem.indexOf(u8, bytes, &.{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00 }) orelse return error.TestUnexpectedResult;
    const count = std.mem.readInt(u32, bytes[at + 8 ..][0..4], .little);
    std.mem.writeInt(u32, bytes[at + 8 ..][0..4], count - 4, .little);
    try std.testing.expect(std.meta.isError(validateAndDecodeStrip(allocator, bytes, &dest)));
}

test "Compression 34677 (SGILog24): a LogL directory is not decoded" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/sgilog/logl-37x5.tif");
    defer allocator.free(bytes);
    // Compression (tag 259, one SHORT) 34676 becomes 34677.
    const at = std.mem.indexOf(u8, bytes, &.{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x74, 0x87 }) orelse return error.TestUnexpectedResult;
    bytes[at + 8] = 0x75;
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    var dest: [512]u8 = undefined;
    try std.testing.expectError(error.UnsupportedCompression, dec.decodeStrip(0, 0, &dest, &ws));
}

test "BlackIsZero compression 7: a three-component frame stays outside the gray path" {
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &lossless_flat8_jpeg, 6, 2, 1, 1, 8, .little);
    defer allocator.free(bytes);
    var dest: [64]u8 = undefined;
    try std.testing.expectError(error.UnsupportedCompression, validateAndDecodeStrip(allocator, bytes, &dest));
}

test "validateAllStripsAndTiles rejects LZW EOD before declared pixel extent" {
    // Same 8×1 bilevel layout as the positive integration fixture, but its
    // LZW strip is CLEAR + EOD. The terminator is valid; its zero decoded
    // bytes are not enough for the one declared image byte. Deep validation
    // must reject that mismatch rather than treating any successful codec
    // return as complete coverage.
    const bytes = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0,
        8, 0,
        0x00, 0x01, 0x04, 0x00, 1, 0, 0, 0, 8, 0, 0, 0,
        0x01, 0x01, 0x04, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        0x02, 0x01, 0x03, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        0x03, 0x01, 0x03, 0x00, 1, 0, 0, 0, 5, 0, 0, 0,
        0x06, 0x01, 0x03, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        0x11, 0x01, 0x04, 0x00, 1, 0, 0, 0, 110, 0, 0, 0,
        0x16, 0x01, 0x04, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        0x17, 0x01, 0x04, 0x00, 1, 0, 0, 0, 3, 0, 0, 0,
        0, 0, 0, 0,
        // CLEAR(256) + EOD(257), MSB-packed; zero decoded pixels.
        0x80, 0x40, 0x40,
    };

    var handle = tiffz.source.BufferHandle.init(&bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(std.testing.allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(std.testing.allocator);
    defer workspace.deinit();

    try std.testing.expectError(error.Malformed, dec.validateAllStripsAndTiles(&workspace));
}
