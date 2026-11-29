//! Streaming sources and the oracles for JPEG, ZSTD, LERC, GeoTIFF, CMYK, YCbCr, tiles, CCITT G4 and BigTIFF.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const assertOracleMatch = @import("common/decode.zig").assertOracleMatch;
const decodeAllStripsBytes = @import("common/decode.zig").decodeAllStripsBytes;
const decodeFixtureToRgba = @import("common/decode.zig").decodeFixtureToRgba;
const ifdScalarU32 = @import("common/io.zig").ifdScalarU32;
const loadFile = @import("common/io.zig").loadFile;


/// Hash-pinned oracle for fixtures whose .rgba is too large to
/// commit. Decodes + photometric-expands the fixture and compares
/// the SHA-256 of the result to the pinned digest. Mismatch =
/// decoder regression; regenerate by hashing the ImageMagick oracle
/// output and updating the pinned digest.
fn assertOracleHashMatch(
    allocator: std.mem.Allocator,
    fixture_path: []const u8,
    expected_digest: [32]u8,
) !void {
    const got = try decodeFixtureToRgba(allocator, fixture_path);
    defer allocator.free(got);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(got);
    var actual: [32]u8 = undefined;
    hasher.final(&actual);
    try std.testing.expectEqualSlices(u8, &expected_digest, &actual);
}

/// Sequential reader backed by a byte slice. Used as the underlying
/// reader for `Source.fromBufferedReader` end-to-end tests.
const SequentialReader = struct {
    bytes: []const u8,
    pos: usize,

    fn readFn(ctx: *anyopaque, buf: []u8) anyerror!usize {
        const self: *SequentialReader = @ptrCast(@alignCast(ctx));
        const remaining = self.bytes.len - self.pos;
        const n = @min(buf.len, remaining);
        @memcpy(buf[0..n], self.bytes[self.pos .. self.pos + n]);
        self.pos += n;
        return n;
    }
};

test "fromBufferedReader: rgb-3c-8b.tiff decodes via streaming source" {
    // rgb-3c-8b.tiff was written by GraphicsMagick with IFD-at-end
    // layout (header → 71KB of strip data → tag-value block → IFD).
    // For this shape the streaming source has to span the whole file
    // because parsing the IFD needs to seek back into the strip
    // region to read the out-of-line tag values. Cache = 128 KiB
    // > 71 KiB suffices. Files written with IFD-at-start (the more
    // common libtiff default) only need a small cache after the
    // eager-IFD-caching landed in this commit; see the sizing
    // guidance in `Source.fromBufferedReader`.
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/uncompressed/rgb-3c-8b.tiff");
    defer allocator.free(bytes);

    var reader = SequentialReader{ .bytes = bytes, .pos = 0 };
    const cache = try allocator.alloc(u8, 128 * 1024);
    defer allocator.free(cache);
    var handle = tiffz.source.BufferedReaderHandle.init(
        @ptrCast(&reader),
        &SequentialReader.readFn,
        bytes.len,
        cache,
    );
    const src = tiffz.Source.fromBufferedReader(&handle);

    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const dir = try dec.ifd(0);
    const width = ifdScalarU32(dir, tiffz.tags.image_width, dec.endian) orelse return error.Malformed;
    const height = ifdScalarU32(dir, tiffz.tags.image_length, dec.endian) orelse return error.Malformed;
    try std.testing.expectEqual(@as(u32, 157), width);
    try std.testing.expectEqual(@as(u32, 151), height);

    const sbc_entry = dir.get(tiffz.tags.strip_byte_counts) orelse return error.Malformed;
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    const scratch = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(scratch);
    // Decode all strips end-to-end to confirm the streaming source
    // serves both the tag-value re-reads and the strip-data reads
    // without back-seek errors.
    var total: u64 = 0;
    var i: u32 = 0;
    while (i < sbc_entry.count) : (i += 1) {
        const n = try dec.decodeStrip(0, i, scratch, &ws);
        total += n;
    }
    try std.testing.expectEqual(@as(u64, 71121), total);
}

test "ycbcr_jpeg.tif (Compression=7 JPEG-in-TIFF, photometric=YCbCr, 16x16): RGBA matches libtiff tiff2rgba oracle" {
    // libtiff's tiffcp writes YCbCr-photometric JPEG-in-TIFF with
    // chroma subsampling 2:2 (the format default for RGB→JPEG). tiffz's
    // decode path hands the JPEG bitstream to libjpeg via jpegz, which
    // performs the YCbCr→RGB conversion + chroma upsampling internally;
    // fixture_test bypasses tiffz's YCbCr photometric expansion via the
    // override in decodeFixtureToRgba. Oracle generated via tiff2rgba
    // because ImageMagick's Q16-internal chroma upsampling differs
    // from libjpeg/libtiff (visibly — not just ±1 LSB), and tiff2rgba
    // is the spec-canonical reference for this codec path.
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/jpeg/ycbcr_jpeg.tif",
        "tests/fixtures/jpeg_oracle/ycbcr_jpeg.rgba",
    );
}

test "rgb_zstd.tif (Compression=50000 ZSTD-in-TIFF, 16x16 RGB 8-bit): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/zstd/rgb_zstd.tif",
        "tests/fixtures/zstd_oracle/rgb_zstd.rgba",
    );
}

test "gray16_lerc.tif (Compression=34887 LERC, 16x16 gray 8-bit, add_compression=0): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/lerc/gray16_lerc.tif",
        "tests/fixtures/lerc_oracle/gray16_lerc.rgba",
    );
}

test "gray16_lerc_deflate.tif (Compression=34887 LERC + Deflate post-filter, 16x16 gray 8-bit): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/lerc/gray16_lerc_deflate.tif",
        "tests/fixtures/lerc_oracle/gray16_lerc_deflate.rgba",
    );
}

test "gray16_lerc_zstd.tif (Compression=34887 LERC + Zstd post-filter, 16x16 gray 8-bit): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/lerc/gray16_lerc_zstd.tif",
        "tests/fixtures/lerc_oracle/gray16_lerc_zstd.rgba",
    );
}

test "rgb16_lerc.tif (Compression=34887 LERC, 16x16 RGB 8-bit chunky): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/lerc/rgb16_lerc.tif",
        "tests/fixtures/lerc_oracle/rgb16_lerc.rgba",
    );
}

test "gray16_geotiff.tif: parse metadata surface (pixel scale, tiepoint, keys, params)" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);

    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const meta = (try tiffz.geotiff.parseFromIfd(dec.ifds.items[0], src, dec.endian, allocator)) orelse return error.TestExpectedEqual;
    defer meta.deinit(allocator);

    // ModelPixelScale (3 doubles)
    try std.testing.expect(meta.pixel_scale != null);
    const ps = meta.pixel_scale.?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.03125), ps[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.03125), ps[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), ps[2], 1e-9);

    // ModelTiepoint (single 6-tuple: image origin at [0,0] → lon=-80.5, lat=40.5)
    try std.testing.expectEqual(@as(usize, 1), meta.tiepoints.len);
    const tp = meta.tiepoints[0];
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), tp[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), tp[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), tp[2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -80.5), tp[3], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 40.5), tp[4], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), tp[5], 1e-9);

    // ModelTransformation absent for tiepoint+scale-shaped GeoTIFFs.
    try std.testing.expect(meta.transformation == null);

    // GeoKeyDirectory header + keys
    try std.testing.expectEqual(@as(u16, 1), meta.key_directory_version);
    try std.testing.expectEqual(@as(u16, 1), meta.key_revision);
    try std.testing.expectEqual(@as(u16, 0), meta.minor_revision);
    try std.testing.expectEqual(@as(usize, 7), meta.keys.len);

    // Spot-check a few keys by ID
    const key_by_id = struct {
        fn get(keys: []const tiffz.geotiff.GeoKey, id: u16) ?tiffz.geotiff.GeoKey {
            for (keys) |k| if (k.id == id) return k;
            return null;
        }
    };

    // GTModelType (1024) = 2 (Geographic)
    const gt_model = key_by_id.get(meta.keys, 1024) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u16, 0), gt_model.tag_location);
    try std.testing.expectEqual(@as(u16, 1), gt_model.count);
    try std.testing.expectEqual(@as(u16, 2), gt_model.value_offset);

    // GeodeticCRSGeoKey (2048) = 4326 (WGS84)
    const crs = key_by_id.get(meta.keys, 2048) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u16, 4326), crs.value_offset);

    // GeodeticCitationGeoKey (2049): references geo_ascii_params [offset 0, count 7]
    const citation = key_by_id.get(meta.keys, 2049) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u16, tiffz.tags.geo_ascii_params), citation.tag_location);
    try std.testing.expectEqual(@as(u16, 7), citation.count);
    try std.testing.expectEqual(@as(u16, 0), citation.value_offset);

    // GeoDoubleParams populated with the two ellipsoid constants
    try std.testing.expectEqual(@as(usize, 2), meta.double_params.len);
    try std.testing.expectApproxEqAbs(@as(f64, 298.257224), meta.double_params[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f64, 6378137.0), meta.double_params[1], 1e-3);

    // GeoAsciiParams contains "WGS 84|" (the '|' terminator is included)
    try std.testing.expect(std.mem.startsWith(u8, meta.ascii_params, "WGS 84"));
}

test "cmyk.tif (uncompressed 16x16 CMYK 8-bit): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/photometric/cmyk.tif",
        "tests/fixtures/photometric_oracle/cmyk.rgba",
    );
}

test "ycbcr.tif (uncompressed 16x16 YCbCr 8-bit, subsampling 1:1): RGBA matches libtiff tiff2rgba oracle" {
    // Oracle generated via `tiff2rgba` (libtiff's own conversion) rather
    // than `magick`. Reason: tiffz's BT.601 inverse matches libtiff's
    // byte-exact, but ImageMagick's YCbCr round-trip uses slightly
    // different intermediate precision and drifts ±1 LSB in some
    // pixels. Since tiff2rgba is the spec-canonical TIFF tool, that's
    // the more authoritative oracle.
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/photometric/ycbcr.tif",
        "tests/fixtures/photometric_oracle/ycbcr.rgba",
    );
}

test "predictor3_deflate_fp32.tif: FP32 byte-plane interleaved diff matches Predictor=1 oracle" {
    // Both fixtures were transcoded from the same 8x8 FP32 plasma seed
    // via gdal_translate. The Predictor=1 variant has no transform, so
    // its post-decode bytes ARE the raw FP32 pixels. The Predictor=3
    // variant uses TN3 byte-plane interleaved differencing — if tiffz's
    // applyInverse is correct, the post-decode + post-predictor bytes
    // must match the Predictor=1 oracle byte-exact.
    const allocator = std.testing.allocator;
    const oracle = try decodeAllStripsBytes(allocator, "tests/fixtures/predictor/predictor1_deflate_fp32.tif");
    defer allocator.free(oracle);
    const got = try decodeAllStripsBytes(allocator, "tests/fixtures/predictor/predictor3_deflate_fp32.tif");
    defer allocator.free(got);
    // 8 × 8 × 3 channels × 4 bytes = 768 bytes.
    try std.testing.expectEqual(@as(usize, 768), oracle.len);
    try std.testing.expectEqualSlices(u8, oracle, got);
}

test "cramps-tile.tif (uncompressed tiled, 800x607 MinIsWhite, 256x256 tiles): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/tiled/cramps-tile.tif",
        "tests/fixtures/tiled_oracle/cramps-tile.rgba",
    );
}

test "quad-tile.tif (LZW tiled, 512x384 RGB, 128x128 tiles): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/tiled/quad-tile.tif",
        "tests/fixtures/tiled_oracle/quad-tile.rgba",
    );
}

test "scan_petes_book.tif (CCITT G4 marquee, 11059x15671): RGBA matches pinned ImageMagick oracle SHA-256" {
    // Marquee target for M4-E: 1-bit fax-style scan that drifts after
    // row 1030 in zigimg PR #321. ~1.3 MB compressed → ~693 MB RGBA
    // when expanded; oracle isn't committed (way too big) — pinned
    // SHA-256 4514c30c… captured from a known-good `magick … RGBA:`
    // run on 2026-05-13.
    const expected_digest: [32]u8 = .{
        0x45, 0x14, 0xc3, 0x0c, 0x83, 0xb6, 0x32, 0xe1,
        0x7f, 0xff, 0xff, 0x95, 0xba, 0x72, 0xd4, 0x1e,
        0x01, 0x97, 0xdd, 0x2d, 0xf9, 0x9c, 0xa7, 0x0d,
        0x5e, 0xa4, 0xb3, 0x68, 0x47, 0xe1, 0x13, 0x7c,
    };
    try assertOracleHashMatch(
        std.testing.allocator,
        "tests/fixtures/ccitt_g4/scan_petes_book.tif",
        expected_digest,
    );
}

test "deflate-last-strip.tiff (Deflate, 500x500 MinIsBlack, little-endian): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/deflate/deflate-last-strip.tiff",
        "tests/fixtures/deflate_oracle/deflate-last-strip.rgba",
    );
}

test "bali.btf (BigTIFF + LZW, 725x489 palette, multi-strip with LONG8 offsets): RGBA matches ImageMagick oracle" {
    // Stresses the BigTIFF + compressed path with an out-of-line
    // LONG8 StripOffsets array (45 strips × 8 bytes = 360 bytes,
    // far beyond the 8-byte inline cap). LZW codec + palette
    // photometric + ColorMap out-of-line read all go through the
    // BigTIFF entry/value resolver.
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/bigtiff/bali.btf",
        "tests/fixtures/bigtiff_oracle/bali.rgba",
    );
}

test "rgb-jpeg.tif (Compression=7 JPEG-in-TIFF, 157x151 RGB, JPEGTables Mode 2): RGBA matches ImageMagick oracle" {
    // ImageMagick-generated JPEG-in-TIFF fixture. Photometric=RGB (2),
    // single strip, JPEGTables (tag 347) carries the shared DQT/DHT
    // headers (TIFF Tech Note 2 Mode 2 — the dominant real-world
    // variant). Decoder must splice JPEGTables + strip bytes before
    // handing to jpegz. JPEG is lossy, so the byte-exact assertion
    // works because both tiffz and the magick oracle route through
    // libjpeg-turbo internally — when jpegz Phase 2 (cleanroom) lands,
    // this oracle becomes the regression gate that the cleanroom must
    // also satisfy.
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/jpeg/rgb-jpeg.tif",
        "tests/fixtures/jpeg_oracle/rgb-jpeg.rgba",
    );
}

test "rgb-3c-8b.btf (BigTIFF, 157x151 RGB, LONG8 StripOffsets): RGBA matches ImageMagick oracle" {
    // Produced via `tiffcp -8 -c none rgb-3c-8b.tiff rgb-3c-8b.btf`.
    // Magic = 0x002B (BigTIFF), OffsetSize = 8, StripOffsets type 16 (LONG8),
    // StripByteCounts type 3 (SHORT). Validates the whole BigTIFF wire path:
    // 16-byte header, u64 entry_count, 20-byte entries with [8]u8 slot,
    // 8-byte inline-fit cap, LONG8 array-element reads.
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/bigtiff/rgb-3c-8b.btf",
        "tests/fixtures/bigtiff_oracle/rgb-3c-8b.rgba",
    );
}

test "bali.tif (LZW, 725x489 palette, big-endian): RGBA matches ImageMagick oracle" {
    try assertOracleMatch(
        std.testing.allocator,
        "tests/fixtures/lzw/bali.tif",
        "tests/fixtures/lzw_oracle/bali.rgba",
    );
}
