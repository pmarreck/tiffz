//! Strip decoding and ImageMagick oracles for the basic layouts, PackBits, CCITT G3, LZW, Deflate and Predictor.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const assertOracleMatch = @import("common/decode.zig").assertOracleMatch;
const decodeStripsFromBytes = @import("common/decode.zig").decodeStripsFromBytes;
const ifdScalarU16 = @import("common/io.zig").ifdScalarU16;
const loadFile = @import("common/io.zig").loadFile;


const FixtureProbe = struct {
    strip_count: u32,
    total_bytes: u64,
};

fn decodeAllStrips(allocator: std.mem.Allocator, fixture_path: []const u8) !FixtureProbe {
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);

    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);

    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const dir = try dec.ifd(0);
    const sbc_entry = dir.get(tiffz.tags.strip_byte_counts) orelse return error.Malformed;
    const so_entry = dir.get(tiffz.tags.strip_offsets) orelse return error.Malformed;
    try std.testing.expectEqual(sbc_entry.count, so_entry.count);

    // 1 MB scratch covers any single strip in our small fixtures.
    const scratch = try allocator.alloc(u8, 1 << 20);
    defer allocator.free(scratch);

    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();

    var total: u64 = 0;
    var i: u32 = 0;
    while (i < sbc_entry.count) : (i += 1) {
        const n = try dec.decodeStrip(0, i, scratch, &ws);
        total += n;
    }
    return .{ .strip_count = @intCast(sbc_entry.count), .total_bytes = total };
}

test "rgb-3c-8b.tiff: 157x151 RGB, multi-strip uncompressed" {
    const probe = try decodeAllStrips(
        std.testing.allocator,
        "tests/fixtures/uncompressed/rgb-3c-8b.tiff",
    );
    // From the audit matrix: 157×151 × 3 samples × 1 byte = 71121 raw bytes.
    try std.testing.expectEqual(@as(u64, 71121), probe.total_bytes);
    try std.testing.expect(probe.strip_count > 1);
    try std.testing.expect(probe.strip_count <= 16);
}

test "minisblack-1c-8b.tiff: 157x151 grayscale, multi-strip" {
    const probe = try decodeAllStrips(
        std.testing.allocator,
        "tests/fixtures/uncompressed/minisblack-1c-8b.tiff",
    );
    try std.testing.expectEqual(@as(u64, 23707), probe.total_bytes);
}

test "palette-1c-8b.tiff: 157x151 palette indices, multi-strip" {
    const probe = try decodeAllStrips(
        std.testing.allocator,
        "tests/fixtures/uncompressed/palette-1c-8b.tiff",
    );
    try std.testing.expectEqual(@as(u64, 23707), probe.total_bytes);
}

test "rgb-3c-8b.tiff: photometric-expanded RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/uncompressed/rgb-3c-8b.tiff",
        "tests/fixtures/uncompressed_oracle/rgb-3c-8b.rgba",
    );
}

test "minisblack-1c-8b.tiff: photometric-expanded RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/uncompressed/minisblack-1c-8b.tiff",
        "tests/fixtures/uncompressed_oracle/minisblack-1c-8b.rgba",
    );
}

test "palette-1c-8b.tiff: photometric-expanded RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/uncompressed/palette-1c-8b.tiff",
        "tests/fixtures/uncompressed_oracle/palette-1c-8b.rgba",
    );
}

test "cramps.tif (PackBits, 800x607 MinIsWhite): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/packbits/cramps.tif",
        "tests/fixtures/packbits_oracle/cramps.rgba",
    );
}

test "at3_1m4_01_rgb.tif (PackBits, 640x480 MinIsBlack): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/packbits/at3_1m4_01_rgb.tif",
        "tests/fixtures/packbits_oracle/at3_1m4_01_rgb.rgba",
    );
}

test "fax2d.tif (CCITT G3 1D, 1728x1082 MinIsWhite LSB-first): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/ccitt_g3/fax2d.tif",
        "tests/fixtures/ccitt_g3_oracle/fax2d.rgba",
    );
}

test "predictor1_lzw.tif (LZW + Predictor=1 no-op, 32x32 RGB): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/predictor/predictor1_lzw.tif",
        "tests/fixtures/predictor_oracle/predictor1_lzw.rgba",
    );
}

test "predictor2_lzw.tif (LZW + Predictor=2 horizontal, 32x32 RGB): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/predictor/predictor2_lzw.tif",
        "tests/fixtures/predictor_oracle/predictor2_lzw.rgba",
    );
}

test "predictor2_deflate.tif (Deflate + Predictor=2 horizontal, 32x32 RGB): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/predictor/predictor2_deflate.tif",
        "tests/fixtures/predictor_oracle/predictor2_deflate.rgba",
    );
}

/// Rewrite inline SHORT tag values. Returns how many slots changed.
fn patchInlineShort(bytes: []u8, tag: u16, from: u16, to: u16) !u32 {
    if (bytes.len < 8 or bytes[0] != 'I' or bytes[1] != 'I') return error.Malformed;
    var offset: u32 = std.mem.readInt(u32, bytes[4..8], .little);
    var patched: u32 = 0;
    var guard: u32 = 0;
    while (offset != 0) {
        guard += 1;
        if (guard > 64 or offset + 2 > bytes.len) return error.Malformed;
        const count = std.mem.readInt(u16, bytes[offset..][0..2], .little);
        var i: u16 = 0;
        while (i < count) : (i += 1) {
            const at: usize = @as(usize, offset) + 2 + @as(usize, i) * 12;
            if (at + 12 > bytes.len) return error.Malformed;
            const got = std.mem.readInt(u16, bytes[at..][0..2], .little);
            const typ = std.mem.readInt(u16, bytes[at + 2 ..][0..2], .little);
            const n = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
            if (got == tag and typ == 3 and n == 1) {
                const val = std.mem.readInt(u16, bytes[at + 8 ..][0..2], .little);
                if (val == from) {
                    std.mem.writeInt(u16, bytes[at + 8 ..][0..2], to, .little);
                    patched += 1;
                }
            }
        }
        const next_at: usize = @as(usize, offset) + 2 + @as(usize, count) * 12;
        if (next_at + 4 > bytes.len) return error.Malformed;
        offset = std.mem.readInt(u32, bytes[next_at..][0..4], .little);
    }
    if (patched == 0) return error.Malformed;
    return patched;
}

test "compression 32946 decodes with the same zlib arm as compression 8" {
    const allocator = std.testing.allocator;
    const raw = try loadFile(allocator, "tests/fixtures/predictor/predictor2_deflate.tif");
    defer allocator.free(raw);
    const patched = try allocator.dupe(u8, raw);
    defer allocator.free(patched);
    const n = try patchInlineShort(patched, tiffz.tags.compression, 8, tiffz.tags.compression_deflate_adobe);
    try std.testing.expect(n >= 1);

    const original = try decodeStripsFromBytes(allocator, raw);
    defer allocator.free(original);
    const adobe = try decodeStripsFromBytes(allocator, patched);
    defer allocator.free(adobe);
    try std.testing.expectEqualSlices(u8, original, adobe);

    var handle = tiffz.source.BufferHandle.init(patched);
    var dec = try tiffz.Decoder.open(allocator, tiffz.Source.fromBuffer(&handle));
    defer dec.deinit();
    const dir = try dec.ifd(0);
    try std.testing.expectEqual(@as(?u16, 32946), ifdScalarU16(dir, tiffz.tags.compression, dec.endian));
}

test "rgb16.tif (uncompressed 16x16 RGB 16-bit-per-sample): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/photometric/rgb16.tif",
        "tests/fixtures/photometric_oracle/rgb16.rgba",
    );
}

test "rgb_separate.tif (uncompressed 16x16 RGB 8-bit, planar=separate): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/photometric/rgb_separate.tif",
        "tests/fixtures/photometric_oracle/rgb_separate.rgba",
    );
}
