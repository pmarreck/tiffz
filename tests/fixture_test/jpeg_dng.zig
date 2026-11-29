//! DNG LinearRaw lossless JPEG, 12-bit baseline strips and DNG lossy JPEG (34892).
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const lossless_flat8_jpeg = @import("common/builders.zig").lossless_flat8_jpeg;
const wrapJpegDepth = @import("common/builders.zig").wrapJpegDepth;
const wrapJpegFull = @import("common/builders.zig").wrapJpegFull;
const validateAndDecodeStrip = @import("common/decode.zig").validateAndDecodeStrip;
const loadFile = @import("common/io.zig").loadFile;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const validateRecording = @import("common/recorder.zig").validateRecording;


// Lossless JPEG streams from libjpeg-turbo 3.1.4 `cjpeg -lossless 1
// -precision P -rgb` over a binary PPM whose sample i (raster order, R G B
// interleaved) is (i * 4099 + 517) mod 2^P; `djpeg -pnm` returns the PPM
// byte for byte. linear16 and linear12 are 4x2 frames, flat8 a 2x2 frame.
const lossless_linear16_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xee, 0x00, 0x0e, 0x41, 0x64, 0x6f, 0x62, 0x65, 0x00, 0x64, 0x00, 0x00, 0x00,
    0x00, 0x00, 0xff, 0xc3, 0x00, 0x11, 0x10, 0x00, 0x02, 0x00, 0x04, 0x03, 0x52, 0x11, 0x00, 0x47,
    0x11, 0x00, 0x42, 0x11, 0x00, 0xff, 0xc4, 0x00, 0x15, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0e, 0x0f, 0xff, 0xda, 0x00, 0x0c,
    0x03, 0x52, 0x00, 0x47, 0x00, 0x42, 0x00, 0x01, 0x00, 0x00, 0x81, 0x02, 0x44, 0x81, 0xe4, 0x41,
    0x4c, 0x02, 0x58, 0x04, 0xb0, 0x09, 0x60, 0x12, 0xc0, 0x25, 0x80, 0x4b, 0x00, 0x96, 0x01, 0x2c,
    0x02, 0x40, 0x11, 0x80, 0x23, 0x00, 0x46, 0xc0, 0x25, 0x80, 0x4b, 0x00, 0x96, 0x01, 0x2c, 0x02,
    0x58, 0x04, 0xb0, 0x09, 0x60, 0x12, 0xc0, 0x27, 0xff, 0xd9,
};
const lossless_linear12_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xee, 0x00, 0x0e, 0x41, 0x64, 0x6f, 0x62, 0x65, 0x00, 0x64, 0x00, 0x00, 0x00,
    0x00, 0x00, 0xff, 0xc3, 0x00, 0x11, 0x0c, 0x00, 0x02, 0x00, 0x04, 0x03, 0x52, 0x11, 0x00, 0x47,
    0x11, 0x00, 0x42, 0x11, 0x00, 0xff, 0xc4, 0x00, 0x16, 0x00, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x06, 0x0b, 0xff, 0xda, 0x00,
    0x0c, 0x03, 0x52, 0x00, 0x47, 0x00, 0x42, 0x00, 0x01, 0x00, 0x00, 0xc8, 0x13, 0x20, 0x7c, 0x82,
    0x92, 0x94, 0xa5, 0x29, 0x4a, 0x53, 0x49, 0x49, 0x48, 0x94, 0xa5, 0x29, 0x4a, 0x52, 0x9f, 0xff,
    0xd9,
};

// The DNG CFA idiom: a 2x4 frame of two components, 16 samples for a 4x4
// mosaic tile. Hand-built from lossless_cfa_jpeg's table (one 1-bit code
// for difference 0) and SOS predictor 1, so every sample decodes to 128.
const lossless_two_component_jpeg = [_]u8{
    0xff, 0xd8,
    0xff, 0xc3, 0x00, 0x0e, 0x08, 0x00, 0x04, 0x00, 0x02, 0x02, 0x01, 0x11, 0x00, 0x02, 0x11, 0x00,
    0xff, 0xc4, 0x00, 0x14, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0xff, 0xda, 0x00, 0x0a, 0x02, 0x01, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00,
    0x00, 0x00, // sixteen 1-bit codes, no padding
    0xff, 0xd9,
};

/// Sample i of the PPMs the lossless fixtures were encoded from.
fn ppmSample(i: usize, precision: u5) u16 {
    return @intCast((i * 4099 + 517) % (@as(usize, 1) << precision));
}

test "DNG LinearRaw compression 7: a 16-bit three-component lossless strip is the encoded samples, in the file's byte order" {
    const allocator = std.testing.allocator;
    for ([_]std.builtin.Endian{ .little, .big }) |order| {
        const bytes = try wrapJpegDepth(allocator, &lossless_linear16_jpeg, 4, 2, 3, 34892, 16, order);
        defer allocator.free(bytes);
        var dest: [64]u8 = undefined;
        const n = try validateAndDecodeStrip(allocator, bytes, &dest);
        try std.testing.expectEqual(@as(usize, 48), n);
        for (0..24) |i| {
            try std.testing.expectEqual(ppmSample(i, 16), std.mem.readInt(u16, dest[i * 2 ..][0..2], order));
        }
    }
}

/// lossless_linear16_jpeg with `extra` unused codes of length 2 added to
/// its DHT (BITS[2] 1 -> 1 + extra, symbols 0x00 and 0x01 appended). Its
/// table has one 1-bit and one 2-bit code, so one extra code fills the code
/// space exactly (the last code is the all-ones codeword, as in Pentax,
/// Ricoh and DJI DNGs) and two oversubscribe it. The scan never starts a
/// code with 11, so the decode is unchanged.
fn linear16WithExtraCodes(allocator: std.mem.Allocator, extra: u8) ![]u8 {
    const src = &lossless_linear16_jpeg;
    const dht = std.mem.indexOf(u8, src, &.{ 0xff, 0xc4, 0x00, 0x15 }) orelse return error.TestUnexpectedResult;
    const values_end = dht + 2 + 0x15; // marker, then the 0x15-byte segment
    const out = try allocator.alloc(u8, src.len + extra);
    @memcpy(out[0..values_end], src[0..values_end]);
    for (0..extra) |k| out[values_end + k] = @intCast(k);
    @memcpy(out[values_end + extra ..], src[values_end..]);
    out[dht + 3] += extra; // segment length
    try std.testing.expectEqual(@as(u8, 1), out[dht + 6]); // BITS[2]
    out[dht + 6] += extra;
    return out;
}

// jpegz 71 huffman_table_full_all_ones (validate approved 2026-11-06; the
// owner admitted the pattern): an exactly full DHT is a known defect that
// still decodes, and an oversubscribed one stays corrupt.
test "DNG LinearRaw compression 7: an exactly full Huffman table is a known defect and decodes; one code more is corrupt" {
    const allocator = std.testing.allocator;
    const full = try linear16WithExtraCodes(allocator, 1);
    defer allocator.free(full);
    const bytes = try wrapJpegDepth(allocator, full, 4, 2, 3, 34892, 16, .little);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try validateRecording(allocator, bytes, &recorder);
    var saw = false;
    for (recorder.findings.items) |finding| {
        if (finding.source != .jpegz) continue;
        try std.testing.expect(finding.verdict != .corrupt);
        if (finding.finding_code == @intFromEnum(tiffz.jpegz.FindingCode.huffman_table_full_all_ones)) {
            try std.testing.expectEqual(tiffz.findings.Verdict.known_defect, finding.verdict);
            saw = true;
        }
    }
    try std.testing.expect(saw);
    var dest: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 48), try validateAndDecodeStrip(allocator, bytes, &dest));
    for (0..24) |i| try std.testing.expectEqual(ppmSample(i, 16), std.mem.readInt(u16, dest[i * 2 ..][0..2], .little));

    const over = try linear16WithExtraCodes(allocator, 2);
    defer allocator.free(over);
    const over_bytes = try wrapJpegDepth(allocator, over, 4, 2, 3, 34892, 16, .little);
    defer allocator.free(over_bytes);
    var over_recorder = FindingRecorder.init(allocator);
    defer over_recorder.deinit();
    try std.testing.expect(std.meta.isError(validateRecording(allocator, over_bytes, &over_recorder)));
    for (over_recorder.findings.items) |finding| {
        if (finding.source == .jpegz) try std.testing.expect(finding.finding_code != @intFromEnum(tiffz.jpegz.FindingCode.huffman_table_full_all_ones));
    }
}

test "DNG LinearRaw compression 7: 12-bit lossless samples are packed high bit first, rows on byte boundaries" {
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &lossless_linear12_jpeg, 4, 2, 3, 34892, 12, .little);
    defer allocator.free(bytes);
    var dest: [64]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, bytes, &dest);
    // 12 samples of 12 bits per row is 18 bytes, already byte-aligned.
    try std.testing.expectEqual(@as(usize, 36), n);
    var bit: usize = 0;
    for (0..24) |i| {
        const v = ppmSample(i, 12);
        var b: u4 = 12;
        while (b > 0) {
            b -= 1;
            const want: u1 = @intCast((v >> b) & 1);
            const got: u1 = @intCast((dest[bit / 8] >> @intCast(7 - bit % 8)) & 1);
            try std.testing.expectEqual(want, got);
            bit += 1;
        }
    }
}

test "DNG CFA compression 7: a lossless frame of another shape fills the strip by total sample count" {
    // A 2x2 three-component frame is 12 samples: two rows of a 6-wide mosaic
    // ("Only the total sample counts need to match", DNG 1.6.0.0 p. 20).
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &lossless_flat8_jpeg, 6, 2, 1, 32803, 8, .little);
    defer allocator.free(bytes);
    var dest: [64]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, bytes, &dest);
    try std.testing.expectEqual(@as(usize, 12), n);
    for (0..12) |i| try std.testing.expectEqual(@as(u8, @intCast(ppmSample(i, 8))), dest[i]);
}

test "DNG CFA compression 7: a total sample count other than the strip's is Malformed" {
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &lossless_flat8_jpeg, 6, 3, 1, 32803, 8, .little);
    defer allocator.free(bytes);
    var dest: [64]u8 = undefined;
    try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
}

test "DNG LinearRaw compression 7: a sample wider than BitsPerSample is Malformed" {
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &lossless_linear16_jpeg, 4, 2, 3, 34892, 12, .little);
    defer allocator.free(bytes);
    var dest: [64]u8 = undefined;
    try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
}

test "DNG LinearRaw compression 7: a lossy three-component frame is not stored samples" {
    // Baseline YCbCr: jpegz converts it to RGB, so its output is not the
    // file's samples. Reach, not a verdict on the file.
    const allocator = std.testing.allocator;
    const jpeg = try loadFile(allocator, "tests/fixtures/jpeg/zero_pad_16x16_420.jpg");
    defer allocator.free(jpeg);
    const bytes = try wrapJpegDepth(allocator, jpeg, 16, 16, 3, 34892, 8, .little);
    defer allocator.free(bytes);
    var dest: [1024]u8 = undefined;
    try std.testing.expectError(error.UnsupportedCompression, validateAndDecodeStrip(allocator, bytes, &dest));
}

test "DNG CFA compression 7: a two-component lossless frame fills a mosaic tile twice its width" {
    // jpegz decodes two components from a41db55; before that this was
    // unsupported. Sixteen samples of 128 fill the 4x4 mosaic.
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &lossless_two_component_jpeg, 4, 4, 1, 32803, 8, .little);
    defer allocator.free(bytes);
    var dest: [64]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, bytes, &dest);
    try std.testing.expectEqual(@as(usize, 16), n);
    for (dest[0..n]) |sample| try std.testing.expectEqual(@as(u8, 128), sample);
}

// A lossless frame whose first component is sampled 2x1: jpegz validates it,
// but its decoder takes 1x1 sampling only (decode/lossless.zig). Twelve
// samples, every difference 0, then four 1-bit pads.
const lossless_subsampled_jpeg = [_]u8{
    0xff, 0xd8,
    0xff, 0xc3, 0x00, 0x0e, 0x08, 0x00, 0x04, 0x00, 0x02, 0x02, 0x01, 0x21, 0x00, 0x02, 0x11, 0x00,
    0xff, 0xc4, 0x00, 0x14, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0xff, 0xda, 0x00, 0x0a, 0x02, 0x01, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00,
    0x00, 0x0f,
    0xff, 0xd9,
};

// A stream jpegz validates but has no decoder for is a limit of the checker,
// so the strip is unsupported, never invalid.
test "DNG CFA compression 7: a validated lossless frame jpegz cannot decode is unsupported, not invalid" {
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &lossless_subsampled_jpeg, 4, 3, 1, 32803, 8, .little);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.UnsupportedCompression, validateRecording(allocator, bytes, &recorder));
    for (recorder.findings.items) |finding| {
        if (finding.source == .jpegz) try std.testing.expect(finding.verdict != .corrupt);
    }
}

test "RGB compression 7: a validated stream jpegz has no decoder for is unsupported, not a payload failure" {
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &lossless_subsampled_jpeg, 2, 2, 3, 2, 8, .little);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    var dest: [64]u8 = undefined;
    try std.testing.expectError(error.UnsupportedCompression, dec.decodeStrip(0, 0, &dest, &ws));
}

// 12-bit extended baseline (SOF1), JFIF YCbCr without subsampling: libjpeg-turbo
// 3.1.4 `cjpeg -precision 12 -quality 100 -sample 1x1` over an 8x8 PPM whose
// sample (x, y, c) is 256x + 128y + 512c + 100. `djpeg -pnm` returns each value
// within 1.
const baseline12_ycbcr_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01,
    0x00, 0x01, 0x00, 0x00, 0xff, 0xdb, 0x00, 0x43, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0xff, 0xdb, 0x00, 0x43, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0xff, 0xc1,
    0x00, 0x11, 0x0c, 0x00, 0x08, 0x00, 0x08, 0x03, 0x01, 0x11, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11,
    0x01, 0xff, 0xc4, 0x00, 0x14, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0b, 0xff, 0xc4, 0x00, 0x1c, 0x10, 0x00, 0x00, 0x06, 0x03,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0c, 0x0d, 0x28,
    0x39, 0x47, 0x58, 0x65, 0x76, 0xff, 0xc4, 0x00, 0x14, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0c, 0xff, 0xc4, 0x00, 0x14, 0x11,
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0xff, 0xda, 0x00, 0x0c, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3f, 0x00, 0x22,
    0x74, 0xdc, 0x62, 0xdc, 0x50, 0x2e, 0xc2, 0xf1, 0xb6, 0xb6, 0xe6, 0xb5, 0xa1, 0x56, 0x03, 0x57,
    0xbf, 0xff, 0xd9,
};


test "YCbCr compression 7: a 12-bit baseline strip validates and unpacks to the encoded samples" {
    // An uncompressed 12-bit RGB row of 8 pixels is 36 bytes (TIFF 6.0 p. 30),
    // not jpegz's 48 bytes of host-order u16, so a copy of jpegz's buffer
    // fails the strip's extent and made a valid file read invalid.
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegFull(allocator, &baseline12_ycbcr_jpeg, 8, 8, 3, 6, 12, .little, .{ 1, 1 }, 7);
    defer allocator.free(bytes);
    var dest: [512]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, bytes, &dest);
    try std.testing.expectEqual(@as(usize, 8 * 36), n);
    // libjpeg is within 1; allow jpegz two more steps of rounding.
    try expectPackedRamp12(dest[0..n], 3);
}

// The same 8x8 source as 12-bit RGB: `cjpeg -precision 12 -quality 100 -rgb`
// writes Adobe APP14 transform 0 and component IDs R, G, B, and `djpeg -pnm`
// returns every value exactly. jpegz passes such a frame through from eac37d3;
// before that it converted every 12-bit frame from YCbCr.
const baseline12_rgb_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xee, 0x00, 0x0e, 0x41, 0x64, 0x6f, 0x62, 0x65, 0x00, 0x64, 0x00, 0x00, 0x00,
    0x00, 0x00, 0xff, 0xdb, 0x00, 0x43, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0xff, 0xc1, 0x00, 0x11, 0x0c, 0x00, 0x08, 0x00, 0x08,
    0x03, 0x52, 0x11, 0x00, 0x47, 0x11, 0x00, 0x42, 0x11, 0x00, 0xff, 0xc4, 0x00, 0x16, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0a,
    0x0c, 0x0d, 0xff, 0xc4, 0x00, 0x1c, 0x10, 0x00, 0x00, 0x06, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0c, 0x0d, 0x28, 0x39, 0x47, 0x58, 0x65, 0x76,
    0xff, 0xda, 0x00, 0x0c, 0x03, 0x52, 0x00, 0x47, 0x00, 0x42, 0x00, 0x00, 0x3f, 0x00, 0x9a, 0x3e,
    0x9b, 0x8c, 0x5b, 0x8a, 0x05, 0xd8, 0x5e, 0x36, 0xd6, 0xdc, 0xd6, 0xb4, 0x08, 0xfa, 0x6e, 0x31,
    0x6e, 0x28, 0x17, 0x61, 0x78, 0xdb, 0x5b, 0x73, 0x5a, 0xd0, 0xe9, 0x02, 0x6e, 0x31, 0x6e, 0x28,
    0x17, 0x61, 0x78, 0xdb, 0x5b, 0x73, 0x5a, 0xd1, 0xff, 0xd9,
};

test "RGB compression 7: a 12-bit RGB baseline strip unpacks to exactly the encoded samples" {
    const allocator = std.testing.allocator;
    const bytes = try wrapJpegDepth(allocator, &baseline12_rgb_jpeg, 8, 8, 3, 2, 12, .little);
    defer allocator.free(bytes);
    var dest: [512]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, bytes, &dest);
    try std.testing.expectEqual(@as(usize, 8 * 36), n);
    try expectPackedRamp12(dest[0..n], 0);
}

/// Unpack an 8x8 three-sample chunk of 12-bit samples, high bit first, and
/// compare each with the fixtures' source, 256x + 128y + 512c + 100.
fn expectPackedRamp12(packed_samples: []const u8, tolerance: u32) !void {
    var bit: usize = 0;
    for (0..8) |y| {
        for (0..8) |x| {
            for (0..3) |c| {
                var v: u16 = 0;
                for (0..12) |_| {
                    v = (v << 1) | ((packed_samples[bit / 8] >> @intCast(7 - bit % 8)) & 1);
                    bit += 1;
                }
                const want: i32 = @intCast(256 * x + 128 * y + 512 * c + 100);
                if (@abs(@as(i32, v) - want) > tolerance) {
                    std.debug.print("sample (x {d}, y {d}, c {d}): got {d}, want {d}\n", .{ x, y, c, v, want });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

/// Compare an 8-bit chunk with the DNG lossy fixtures' source,
/// 4x + 2y + 30c + 20 over a 16-pixel-wide grid of `channels` samples.
fn expectRamp8(samples: []const u8, channels: usize, tolerance: u8) !void {
    for (samples, 0..) |got, i| {
        const c = i % channels;
        const x = (i / channels) % 16;
        const y = i / (channels * 16);
        const want: u8 = @intCast(4 * x + 2 * y + 30 * c + 20);
        if (@max(got, want) - @min(got, want) > tolerance) {
            std.debug.print("sample (x {d}, y {d}, c {d}): got {d}, want {d}\n", .{ x, y, c, got, want });
            return error.TestUnexpectedResult;
        }
    }
}

// DNG Lossy JPEG (Compression 34892, DNG 1.4.0.0): a baseline stream read with
// a lossy decoder. Fixtures from tests/fixtures/jpeg/gen-dng-lossy.sh.
test "DNG lossy JPEG 34892: a LinearRaw strip decodes through the color-converting path" {
    const allocator = std.testing.allocator;
    const jpeg = try loadFile(allocator, "tests/fixtures/jpeg/dng-lossy-linear-16x16.jpg");
    defer allocator.free(jpeg);
    const bytes = try wrapJpegFull(allocator, jpeg, 16, 16, 3, 34892, 8, .little, null, 34892);
    defer allocator.free(bytes);
    var dest: [1024]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, bytes, &dest);
    try std.testing.expectEqual(@as(usize, 16 * 16 * 3), n);
    // libjpeg-turbo is within 2 of the source; allow jpegz two more steps.
    try expectRamp8(dest[0..n], 3, 4);
}

test "DNG lossy JPEG 34892: a semantic mask strip is a one-component gray decode" {
    const allocator = std.testing.allocator;
    const jpeg = try loadFile(allocator, "tests/fixtures/jpeg/dng-lossy-mask-16x16.jpg");
    defer allocator.free(jpeg);
    const bytes = try wrapJpegFull(allocator, jpeg, 16, 16, 1, 52527, 8, .little, null, 34892);
    defer allocator.free(bytes);
    var dest: [512]u8 = undefined;
    const n = try validateAndDecodeStrip(allocator, bytes, &dest);
    try std.testing.expectEqual(@as(usize, 16 * 16), n);
    try expectRamp8(dest[0..n], 1, 3);
}

test "DNG lossy JPEG 34892: a damaged scan is JpegInTiffPayload with a corrupt jpegz finding" {
    const allocator = std.testing.allocator;
    const jpeg = try loadFile(allocator, "tests/fixtures/jpeg/dng-lossy-mask-16x16.jpg");
    defer allocator.free(jpeg);
    // Cut the scan short, keeping EOI: the entropy-coded data ends early.
    const sos = std.mem.indexOf(u8, jpeg, &.{ 0xFF, 0xDA }) orelse return error.TestUnexpectedResult;
    const scan_start = sos + 2 + std.mem.readInt(u16, jpeg[sos + 2 ..][0..2], .big);
    const damaged = try std.mem.concat(allocator, u8, &.{ jpeg[0 .. scan_start + 8], &.{ 0xFF, 0xD9 } });
    defer allocator.free(damaged);
    const bytes = try wrapJpegFull(allocator, damaged, 16, 16, 1, 52527, 8, .little, null, 34892);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.JpegInTiffPayload, validateRecording(allocator, bytes, &recorder));
    var saw = false;
    for (recorder.findings.items) |finding| {
        if (finding.source == .jpegz and finding.verdict == .corrupt) saw = true;
    }
    try std.testing.expect(saw);
}

test "DNG lossy JPEG 34892: another photometric is not decoded" {
    // DNG 1.6.0.0 p. 20 allows 34892 under LinearRaw and PhotometricMask
    // only; ifd_conformance names the fault in a DNG. The decoder does not
    // guess what a gray or RGB 34892 stream means.
    const allocator = std.testing.allocator;
    const jpeg = try loadFile(allocator, "tests/fixtures/jpeg/dng-lossy-mask-16x16.jpg");
    defer allocator.free(jpeg);
    const bytes = try wrapJpegFull(allocator, jpeg, 16, 16, 1, 1, 8, .little, null, 34892);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    var dest: [512]u8 = undefined;
    try std.testing.expectError(error.UnsupportedCompression, dec.decodeStrip(0, 0, &dest, &ws));
}
