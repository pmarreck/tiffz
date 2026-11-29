//! Oracle tests against real TIFF fixtures from validate's
//! ground_truth corpus (committed into tests/fixtures/ so they're
//! reproducible in the Nix sandbox).
//!
//! M3 oracle: open + IFD-parse + decode every strip; verify that
//! the per-strip byte counts emitted by decodeStrip match the
//! StripByteCounts metadata, and that the cumulative size matches
//! the sum.
//!
//! That proves the open→IFD→tag-dictionary→strip-decode pipeline
//! works on real TIFFs, without yet needing photometric expansion.
//! Hash-pinned regression assertions land alongside photometric
//! expansion (tiff2rgba oracle) in a later step.

const std = @import("std");
const tiffz = @import("tiffz");

fn loadFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const buf = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(buf);
    var read_buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    try file_reader.interface.readSliceAll(buf);
    return buf;
}

/// Read scalar u16 tag (count==1, SHORT or LONG-tolerant).
fn ifdScalarU16(dir: *const tiffz.ifd.Ifd, tag: u16, endian: tiffz.header.Endian) ?u16 {
    const e = dir.get(tag) orelse return null;
    if (e.count != 1) return null;
    return switch (e.field_type) {
        .short => tiffz.header.readU16(e.raw_value_or_offset[0..2], endian),
        .long => @intCast(tiffz.header.readU32(&e.raw_value_or_offset, endian)),
        else => null,
    };
}

fn ifdScalarU32(dir: *const tiffz.ifd.Ifd, tag: u16, endian: tiffz.header.Endian) ?u32 {
    const e = dir.get(tag) orelse return null;
    if (e.count != 1) return null;
    return switch (e.field_type) {
        .short => @intCast(tiffz.header.readU16(e.raw_value_or_offset[0..2], endian)),
        .long => tiffz.header.readU32(&e.raw_value_or_offset, endian),
        else => null,
    };
}

/// Decode all strips of IFD0, photometric-expand to RGBA, return the
/// fresh allocation. Caller frees.
fn decodeFixtureToRgba(allocator: std.mem.Allocator, fixture_path: []const u8) ![]u8 {
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);

    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);

    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const dir = try dec.ifd(0);

    const width = ifdScalarU32(dir, tiffz.tags.image_width, dec.endian) orelse return error.Malformed;
    const height = ifdScalarU32(dir, tiffz.tags.image_length, dec.endian) orelse return error.Malformed;
    const photometric = ifdScalarU16(dir, tiffz.tags.photometric, dec.endian) orelse return error.Malformed;
    const samples_per_pixel = ifdScalarU16(dir, tiffz.tags.samples_per_pixel, dec.endian) orelse 1;
    // RowsPerStrip = (uint32)-1 means "all rows in one strip" (the
    // fax convention via the "(infinite)" tiffinfo display). Clamp to
    // the image height so downstream allocations don't try to reserve
    // 4 GB × bytes-per-row.
    const rps_raw = ifdScalarU32(dir, tiffz.tags.rows_per_strip, dec.endian) orelse height;
    const rows_per_strip: u32 = if (rps_raw > height) height else rps_raw;

    // BitsPerSample: per-sample SHORT array. Take the first; assume
    // uniform across samples (SamplesPerPixel ≤ 4).
    var bits_per_sample: u16 = 8;
    if (dir.get(tiffz.tags.bits_per_sample)) |bps_entry| {
        var buf: [16]u8 = undefined;
        const need: usize = @as(usize, bps_entry.field_type.elementBytes()) * @as(usize, bps_entry.count);
        if (need > buf.len) return error.Malformed;
        try dir.readEntryValueCached(tiffz.tags.bits_per_sample, dec.endian, src, buf[0..need]);
        bits_per_sample = tiffz.header.readU16(buf[0..2], dec.endian);
    }

    // ColorMap (palette only) — 3 × 2^bits_per_sample u16 values.
    var cmap_buf: ?[]u16 = null;
    defer if (cmap_buf) |c| allocator.free(c);
    if (photometric == tiffz.tags.photometric_palette) {
        const cmap_entry = dir.get(tiffz.tags.colormap) orelse return error.Malformed;
        const palette_size: usize = @as(usize, 1) << @intCast(bits_per_sample);
        const expected_count: u32 = @intCast(3 * palette_size);
        if (cmap_entry.count != expected_count) return error.Malformed;
        const need_bytes: usize = @as(usize, expected_count) * 2;
        const raw = try allocator.alloc(u8, need_bytes);
        defer allocator.free(raw);
        try dir.readEntryValueCached(tiffz.tags.colormap, dec.endian, src, raw);
        const cmap16 = try allocator.alloc(u16, expected_count);
        for (cmap16, 0..) |*v, i| {
            v.* = tiffz.header.readU16(raw[i * 2 ..][0..2], dec.endian);
        }
        cmap_buf = cmap16;
    }

    // JPEG-in-TIFF with photometric=YCbCr quirk: libjpeg performs the
    // YCbCr→RGB conversion internally during decode, so the bytes
    // emitted by Decoder.decodeStrip are RGB regardless of the TIFF
    // photometric tag. Override here so expandRowsToRgba treats the
    // strip as RGB rather than re-applying a (now-incorrect) YCbCr→RGB
    // matrix. Mirrors libtiff TIFFReadRGBAImage behavior.
    const compression = ifdScalarU16(dir, tiffz.tags.compression, dec.endian) orelse tiffz.tags.compression_none;
    const effective_photometric: u16 = if (compression == tiffz.tags.compression_jpeg and photometric == tiffz.tags.photometric_ycbcr)
        tiffz.tags.photometric_rgb
    else
        photometric;

    const fmt: tiffz.photometrics.PixelFormat = .{
        .photometric = effective_photometric,
        .bits_per_sample = bits_per_sample,
        .samples_per_pixel = samples_per_pixel,
        .width = width,
        .colormap = cmap_buf,
        .endian = dec.endian,
    };

    // Output buffer: width × height × 4 (RGBA).
    const rgba_total: usize = @as(usize, width) * @as(usize, height) * 4;
    const rgba = try allocator.alloc(u8, rgba_total);
    errdefer allocator.free(rgba);

    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();

    // Detect tile vs strip layout. TIFF doesn't allow both.
    const is_tiled = dir.get(tiffz.tags.tile_offsets) != null;
    if (is_tiled) {
        try decodeTiledIntoRgba(allocator, &dec, fmt, rgba, &ws, width, height, samples_per_pixel, bits_per_sample);
    } else {
        try decodeStrippedIntoRgba(allocator, &dec, fmt, rgba, &ws, width, height, samples_per_pixel, bits_per_sample, rows_per_strip);
    }

    return rgba;
}

fn decodeStrippedIntoRgba(
    allocator: std.mem.Allocator,
    dec: *tiffz.Decoder,
    fmt: tiffz.photometrics.PixelFormat,
    rgba: []u8,
    ws: *tiffz.Workspace,
    width: u32,
    height: u32,
    samples_per_pixel: u16,
    bits_per_sample: u16,
    rows_per_strip: u32,
) !void {
    const dir = try dec.ifd(0);
    const planar = ifdScalarU16(dir, tiffz.tags.planar_configuration, dec.endian) orelse tiffz.tags.planar_chunky;
    if (planar == tiffz.tags.planar_separate) {
        return decodeStrippedSeparateIntoRgba(
            allocator,
            dec,
            fmt,
            rgba,
            ws,
            width,
            height,
            samples_per_pixel,
            bits_per_sample,
            rows_per_strip,
        );
    }

    const row_bits: usize = @as(usize, width) * @as(usize, samples_per_pixel) * @as(usize, bits_per_sample);
    const row_bytes: usize = (row_bits + 7) / 8;
    const strip_max: usize = row_bytes * rows_per_strip;
    const strip_buf = try allocator.alloc(u8, strip_max);
    defer allocator.free(strip_buf);

    const sbc_entry = dir.get(tiffz.tags.strip_byte_counts) orelse return error.Malformed;
    var rgba_offset: usize = 0;
    var strip_index: u32 = 0;
    var rows_done: u32 = 0;
    while (strip_index < sbc_entry.count) : (strip_index += 1) {
        const n = try dec.decodeStrip(0, strip_index, strip_buf, ws);
        const this_strip_rows: u32 = blk: {
            const remaining = height - rows_done;
            break :blk @min(rows_per_strip, remaining);
        };
        try tiffz.photometrics.expandRowsToRgba(
            strip_buf[0..n],
            this_strip_rows,
            fmt,
            rgba[rgba_offset..],
        );
        rgba_offset += @as(usize, this_strip_rows) * width * 4;
        rows_done += this_strip_rows;
    }
}

/// Separate-planar decode path. TIFF separate-planar layout:
///   strips_per_plane = ceil(height / rows_per_strip)
///   total strips = strips_per_plane * samples_per_pixel
///   strip k of plane p has index = p * strips_per_plane + k
/// For each row band we decode N plane buffers, interleave them via
/// `interleavePlanesToChunky`, then run expansion.
fn decodeStrippedSeparateIntoRgba(
    allocator: std.mem.Allocator,
    dec: *tiffz.Decoder,
    fmt: tiffz.photometrics.PixelFormat,
    rgba: []u8,
    ws: *tiffz.Workspace,
    width: u32,
    height: u32,
    samples_per_pixel: u16,
    bits_per_sample: u16,
    rows_per_strip: u32,
) !void {
    const sample_bytes: usize = bits_per_sample / 8;
    if (bits_per_sample != 8 and bits_per_sample != 16) return error.UnsupportedBitDepth;

    const strips_per_plane: u32 = (height + rows_per_strip - 1) / rows_per_strip;

    const plane_strip_bytes: usize = @as(usize, width) * @as(usize, rows_per_strip) * sample_bytes;
    const plane_bufs = try allocator.alloc([]u8, samples_per_pixel);
    defer allocator.free(plane_bufs);
    for (plane_bufs) |*pb| {
        pb.* = try allocator.alloc(u8, plane_strip_bytes);
    }
    defer for (plane_bufs) |pb| allocator.free(pb);

    const chunky_strip_bytes: usize = plane_strip_bytes * samples_per_pixel;
    const chunky_buf = try allocator.alloc(u8, chunky_strip_bytes);
    defer allocator.free(chunky_buf);

    var plane_views: []const []const u8 = undefined;
    const plane_views_storage = try allocator.alloc([]const u8, samples_per_pixel);
    defer allocator.free(plane_views_storage);

    var rgba_offset: usize = 0;
    var rows_done: u32 = 0;
    var band: u32 = 0;
    while (band < strips_per_plane) : (band += 1) {
        const this_band_rows: u32 = @min(rows_per_strip, height - rows_done);
        for (0..samples_per_pixel) |p| {
            const strip_index: u32 = @as(u32, @intCast(p)) * strips_per_plane + band;
            const n = try dec.decodeStrip(0, strip_index, plane_bufs[p], ws);
            plane_views_storage[p] = plane_bufs[p][0..n];
        }
        plane_views = plane_views_storage;
        try tiffz.photometrics.interleavePlanesToChunky(
            plane_views,
            this_band_rows,
            width,
            bits_per_sample,
            chunky_buf,
        );
        try tiffz.photometrics.expandRowsToRgba(
            chunky_buf[0 .. @as(usize, this_band_rows) * @as(usize, width) * @as(usize, samples_per_pixel) * sample_bytes],
            this_band_rows,
            fmt,
            rgba[rgba_offset..],
        );
        rgba_offset += @as(usize, this_band_rows) * width * 4;
        rows_done += this_band_rows;
    }
}

fn decodeTiledIntoRgba(
    allocator: std.mem.Allocator,
    dec: *tiffz.Decoder,
    fmt: tiffz.photometrics.PixelFormat,
    rgba: []u8,
    ws: *tiffz.Workspace,
    width: u32,
    height: u32,
    samples_per_pixel: u16,
    bits_per_sample: u16,
) !void {
    const dir = try dec.ifd(0);
    const tile_w = ifdScalarU32(dir, tiffz.tags.tile_width, dec.endian) orelse return error.Malformed;
    const tile_h = ifdScalarU32(dir, tiffz.tags.tile_length, dec.endian) orelse return error.Malformed;

    // Per-tile scratch buffers: decoded bytes + RGBA expansion.
    const tile_row_bits: usize = @as(usize, tile_w) * @as(usize, samples_per_pixel) * @as(usize, bits_per_sample);
    const tile_row_bytes: usize = (tile_row_bits + 7) / 8;
    const tile_decoded_bytes: usize = tile_row_bytes * tile_h;
    const tile_buf = try allocator.alloc(u8, tile_decoded_bytes);
    defer allocator.free(tile_buf);

    const tile_rgba_bytes: usize = @as(usize, tile_w) * tile_h * 4;
    const tile_rgba = try allocator.alloc(u8, tile_rgba_bytes);
    defer allocator.free(tile_rgba);

    // PixelFormat for tile expansion — same as image fmt but width
    // is tile_w (so expandRowsToRgba knows the per-row pixel count).
    var tile_fmt = fmt;
    tile_fmt.width = tile_w;

    const tiles_across: u32 = (width + tile_w - 1) / tile_w;
    const tiles_down: u32 = (height + tile_h - 1) / tile_h;

    var ty: u32 = 0;
    while (ty < tiles_down) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < tiles_across) : (tx += 1) {
            const tile_index = ty * tiles_across + tx;
            const n = try dec.decodeTile(0, tile_index, tile_buf, ws);
            try tiffz.photometrics.expandRowsToRgba(
                tile_buf[0..n],
                tile_h,
                tile_fmt,
                tile_rgba,
            );
            // Copy in-image portion of the tile RGBA into the full
            // image RGBA. Edge tiles may have less than tile_w/tile_h
            // pixels visible.
            const origin_x = tx * tile_w;
            const origin_y = ty * tile_h;
            const visible_w: u32 = @min(tile_w, width - origin_x);
            const visible_h: u32 = @min(tile_h, height - origin_y);
            var row: u32 = 0;
            while (row < visible_h) : (row += 1) {
                const src_off = @as(usize, row) * tile_w * 4;
                const dst_off = (@as(usize, origin_y + row) * width + origin_x) * 4;
                @memcpy(rgba[dst_off..][0 .. @as(usize, visible_w) * 4], tile_rgba[src_off..][0 .. @as(usize, visible_w) * 4]);
            }
        }
    }
}

fn assertOracleMatch(allocator: std.mem.Allocator, fixture_path: []const u8, oracle_path: []const u8) !void {
    const got = try decodeFixtureToRgba(allocator, fixture_path);
    defer allocator.free(got);
    const expected = try loadFile(allocator, oracle_path);
    defer allocator.free(expected);

    if (got.len != expected.len) {
        std.debug.print("\n[mismatch-len] {s}: got_len={d} exp_len={d}\n", .{ fixture_path, got.len, expected.len });
        return error.TestExpectedEqual;
    }
    if (!std.mem.eql(u8, got, expected)) {
        var first_diff: usize = 0;
        while (first_diff < got.len and got[first_diff] == expected[first_diff]) first_diff += 1;
        std.debug.print("\n[mismatch] {s}: len={d} first_diff={d} (0x{x})\n", .{ fixture_path, got.len, first_diff, first_diff });
        const cs = first_diff -| 4;
        const ce = @min(first_diff + 24, got.len);
        std.debug.print("  got     [{d}..{d}]: ", .{ cs, ce });
        for (got[cs..ce]) |b| std.debug.print("{x:0>2} ", .{b});
        std.debug.print("\n  expected[{d}..{d}]: ", .{ cs, ce });
        for (expected[cs..ce]) |b| std.debug.print("{x:0>2} ", .{b});
        std.debug.print("\n", .{});
        return error.TestExpectedEqual;
    }
}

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

/// Decode every strip of `fixture_path` and concatenate the
/// post-codec, post-predictor bytes into a freshly-allocated slice.
/// Caller frees. Used for fixtures whose photometric expansion isn't
/// supported yet (e.g. FP32) but whose post-decode bytes are still
/// meaningfully verifiable.
fn decodeStripsFromBytes(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {

    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);

    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const dir = try dec.ifd(0);
    const sbc_entry = dir.get(tiffz.tags.strip_byte_counts) orelse return error.Malformed;

    // 64 KB scratch is plenty for any single strip in our small test fixtures.
    const scratch = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(scratch);

    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();

    var collected: std.ArrayListUnmanaged(u8) = .empty;
    errdefer collected.deinit(allocator);

    var i: u32 = 0;
    while (i < sbc_entry.count) : (i += 1) {
        const n = try dec.decodeStrip(0, i, scratch, &ws);
        try collected.appendSlice(allocator, scratch[0..n]);
    }
    return try collected.toOwnedSlice(allocator);
}

fn decodeAllStripsBytes(allocator: std.mem.Allocator, fixture_path: []const u8) ![]u8 {
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);
    return decodeStripsFromBytes(allocator, bytes);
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

// ---- finding-callback tests ----

/// Per-test accumulator for INFO findings emitted via the callback API.
/// Lives in a thread-local-friendly shape (the callback gets a pointer
/// to one of these via userdata).
const FindingRecorder = struct {
    findings: std.ArrayListUnmanaged(Record),
    allocator: std.mem.Allocator,

    const Record = struct {
        source: tiffz.findings.SourceDecoder,
        finding_code: i32,
        mapped_finding_code: ?i32,
        verdict: tiffz.findings.Verdict,
        byte_offset: ?u64,
        host_byte_offset: ?u64,
        offset_is_exact: bool,
        after_stop: bool,
        presence_deferred: bool,
        payload_u32: ?u32, // decoded from a 4-byte little-endian payload, else null
        payload_u32_2: ?u32, // second LE u32 (bytes 4..8) for 8-byte payloads, else null
        payload_len: usize,
        /// The first `payload_bytes.len` payload bytes, zero-filled past `payload_len`.
        payload_bytes: [64]u8,
    };

    fn init(allocator: std.mem.Allocator) FindingRecorder {
        return .{ .findings = .empty, .allocator = allocator };
    }

    fn deinit(self: *FindingRecorder) void {
        self.findings.deinit(self.allocator);
    }

    fn callback(
        userdata: ?*anyopaque,
        source_decoder: i32,
        finding_id: i32,
        mapped_finding_id: i32,
        verdict: i32,
        byte_offset: u64,
        host_byte_offset: u64,
        metadata_flags: u32,
        payload: ?[*]const u8,
        payload_len: usize,
    ) callconv(.c) void {
        const self: *FindingRecorder = @ptrCast(@alignCast(userdata.?));
        const payload_u32: ?u32 = if (payload_len >= 4 and payload != null) blk: {
            const slice = payload.?[0..4];
            break :blk std.mem.readInt(u32, slice, .little);
        } else null;
        const payload_u32_2: ?u32 = if (payload_len >= 8 and payload != null) blk: {
            const slice = payload.?[4..8];
            break :blk std.mem.readInt(u32, slice, .little);
        } else null;
        var payload_bytes = [_]u8{0} ** 64;
        if (payload) |p| {
            const n = @min(payload_len, payload_bytes.len);
            @memcpy(payload_bytes[0..n], p[0..n]);
        }
        self.findings.append(self.allocator, .{
            .source = @enumFromInt(source_decoder),
            .finding_code = finding_id,
            .mapped_finding_code = if ((metadata_flags & tiffz.findings.MetadataFlags.mapped_code_present) != 0)
                mapped_finding_id
            else
                null,
            .verdict = @enumFromInt(verdict),
            .byte_offset = if ((metadata_flags & tiffz.findings.MetadataFlags.byte_offset_present) != 0)
                byte_offset
            else
                null,
            .host_byte_offset = if ((metadata_flags & tiffz.findings.MetadataFlags.host_offset_present) != 0)
                host_byte_offset
            else
                null,
            .offset_is_exact = (metadata_flags & tiffz.findings.MetadataFlags.offset_is_exact) != 0,
            .after_stop = (metadata_flags & tiffz.findings.MetadataFlags.after_stop) != 0,
            .presence_deferred = (metadata_flags & tiffz.findings.MetadataFlags.presence_deferred) != 0,
            .payload_u32 = payload_u32,
            .payload_u32_2 = payload_u32_2,
            .payload_len = payload_len,
            .payload_bytes = payload_bytes,
        }) catch unreachable;
    }

    fn has(self: *const FindingRecorder, finding: tiffz.findings.InfoFinding) bool {
        for (self.findings.items) |r| {
            if (r.source == .tiffz and r.finding_code == @intFromEnum(finding)) return true;
        }
        return false;
    }

    fn count(self: *const FindingRecorder, finding: tiffz.findings.InfoFinding) usize {
        var total: usize = 0;
        for (self.findings.items) |r| {
            if (r.source == .tiffz and r.finding_code == @intFromEnum(finding)) total += 1;
        }
        return total;
    }

    fn payloadFor(self: *const FindingRecorder, finding: tiffz.findings.InfoFinding) ?u32 {
        for (self.findings.items) |r| {
            if (r.source == .tiffz and r.finding_code == @intFromEnum(finding)) return r.payload_u32;
        }
        return null;
    }
};

test "finding ABI identity is source plus code and preserves unknown sources" {
    var recorder = FindingRecorder.init(std.testing.allocator);
    defer recorder.deinit();
    FindingRecorder.callback(
        @ptrCast(&recorder),
        @intFromEnum(tiffz.findings.SourceDecoder.tiffz),
        1,
        0,
        @intFromEnum(tiffz.findings.Verdict.valid),
        0,
        0,
        0,
        null,
        0,
    );
    FindingRecorder.callback(
        @ptrCast(&recorder),
        @intFromEnum(tiffz.findings.SourceDecoder.jpegz),
        1,
        0,
        @intFromEnum(tiffz.findings.Verdict.corrupt),
        7,
        107,
        tiffz.findings.MetadataFlags.byte_offset_present |
            tiffz.findings.MetadataFlags.host_offset_present |
            tiffz.findings.MetadataFlags.offset_is_exact,
        null,
        0,
    );
    FindingRecorder.callback(
        @ptrCast(&recorder),
        99,
        1,
        0,
        @intFromEnum(tiffz.findings.Verdict.indeterminate),
        0,
        0,
        0,
        null,
        0,
    );

    try std.testing.expectEqual(@as(usize, 3), recorder.findings.items.len);
    try std.testing.expect(recorder.findings.items[0].source != recorder.findings.items[1].source);
    try std.testing.expectEqual(recorder.findings.items[0].finding_code, recorder.findings.items[1].finding_code);
    try std.testing.expectEqual(@as(i32, 99), @intFromEnum(recorder.findings.items[2].source));
    try std.testing.expectEqual(@as(?u64, 107), recorder.findings.items[1].host_byte_offset);
    try std.testing.expect(recorder.findings.items[1].offset_is_exact);
}

test "strict JPEG-family forwarding preserves mapped code offsets and four-way outcomes" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpeg/ycbcr_jpeg.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));

    var strict = tiffz.jpegz.StrictValidationResult{
        .verdict = .unsupported,
        .format = .jpeg2000,
    };
    defer strict.deinit(allocator);
    try strict.findings.append(allocator, .{
        .source = .jp2z,
        .leaf_code = 177,
        .code = .jp2_unsupported_marker_ignored,
        .severity = .warn,
        .offset = 12,
        .host_offset = 212,
        .offset_is_exact = true,
    });
    try strict.findings.append(allocator, .{
        .source = .libjxlz,
        .leaf_code = 99,
        .code = null,
        .severity = .warn,
        .offset = 7,
        .host_offset = null,
        .offset_is_exact = false,
    });
    // jpegz's own T.81/T.87 leg (validateAny, added 2026-08-06). Classify the
    // whole jpegz verdict range: .fail → corrupt; a recovered deviation
    // (.warn/.info) → valid; the validator-meta code → indeterminate. Mirrors
    // jpegz.strictFromReport + validateAny's unknown/unavailable branches.
    try strict.findings.append(allocator, .{
        .source = .jpegz,
        .leaf_code = 3,
        .code = null,
        .severity = .fail,
        .offset = 5,
        .host_offset = 300,
        .offset_is_exact = true,
    });
    try strict.findings.append(allocator, .{
        .source = .jpegz,
        .leaf_code = 1,
        .code = null,
        .severity = .warn,
    });
    try strict.findings.append(allocator, .{
        .source = .jpegz,
        .leaf_code = @intFromEnum(tiffz.jpegz.FindingCode.unrecognized_container),
        .code = .unrecognized_container,
        .severity = .warn,
    });

    dec.emitStrictValidationFindings(&strict);
    try std.testing.expectEqual(@as(usize, 5), recorder.findings.items.len);
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.jp2z, recorder.findings.items[0].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.unsupported, recorder.findings.items[0].verdict);
    try std.testing.expect(recorder.findings.items[0].mapped_finding_code != null);
    try std.testing.expectEqual(@as(?u64, 212), recorder.findings.items[0].host_byte_offset);
    try std.testing.expect(recorder.findings.items[0].offset_is_exact);
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.libjxlz, recorder.findings.items[1].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.indeterminate, recorder.findings.items[1].verdict);
    try std.testing.expect(recorder.findings.items[1].mapped_finding_code == null);
    // jpegz source identity + verdict split.
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.jpegz, recorder.findings.items[2].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, recorder.findings.items[2].verdict);
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.jpegz, recorder.findings.items[3].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.valid, recorder.findings.items[3].verdict);
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.jpegz, recorder.findings.items[4].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.indeterminate, recorder.findings.items[4].verdict);
}

test "findings: bali.btf fires bigtiff_format finding" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/bigtiff/bali.btf");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.bigtiff_format));
}

test "findings: predictor2_lzw.tif fires predictor_applied=2" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor2_lzw.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.predictor_applied));
    try std.testing.expectEqual(@as(?u32, 2), recorder.payloadFor(.predictor_applied));
}

test "findings: gray16_lerc.tif fires lerc_compression" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/lerc/gray16_lerc.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.lerc_compression));
}

test "findings: ycbcr_jpeg.tif fires jpeg_in_tiff" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/jpeg/ycbcr_jpeg.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.jpeg_in_tiff));
}

test "findings: cramps-tile.tif fires tiled_layout" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/tiled/cramps-tile.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.tiled_layout));
}

test "findings: rgb_separate.tif fires planar_separate" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/photometric/rgb_separate.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.planar_separate));
}

test "findings: predictor3_deflate_fp32.tif fires predictor_applied=3" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor3_deflate_fp32.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.predictor_applied));
    try std.testing.expectEqual(@as(?u32, 3), recorder.payloadFor(.predictor_applied));
}

test "findings: rgb-3c-8b.tiff (uncompressed, no special tags) fires no findings" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/uncompressed/rgb-3c-8b.tiff");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expectEqual(@as(usize, 0), recorder.findings.items.len);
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

// quad-lzw.tif: deferred. Triggers ImageMagick's "Old-style LZW codes,
// convert file" warning. Both my new-style (MSB-first + early-change)
// and old-style (LSB-first + late-change) decode paths return Malformed
// on this file. Likely needs an additional variant combination or a
// libtiff-style pre-decode header sniff (the LZWFixupTags path in
// tif_lzw.c) to pick the right combo. Deferred to a follow-up; bali
// + strike's other-issue prove the basic LZW path works.
//
// strike.tif: deferred. Has ExtraSamples=1 (assoc-alpha = pre-multiplied
// alpha per TIFF 6.0 §18). My LZW decode produces the literal stored
// bytes (e.g. R = 0x80 × A = 0x02 / 255 ≈ 0x01); ImageMagick's RGBA:
// output un-pre-multiplies (so R = 0x80 stays 0x80). Need un-pre-multiply
// step keyed on ExtraSamples tag. Deferred to M9 (Pro photometrics)
// where assoc/unassoc alpha lands properly.

// ── #H: IFD chain cycle detection ─────────────────────────────────
//
// Adversarial TIFF: IFD0's next_ifd_offset points back to itself.
// Currently the decoder walks the same IFD up to max_ifds (1024)
// times before failing with LimitExceededIfdCount. With cycle
// detection it should fail immediately with IfdChainCycle the
// moment a previously-seen offset reappears in the chain.

test "ifd chain cycle: self-loop fails with IfdChainCycle not LimitExceededIfdCount" {
    const allocator = std.testing.allocator;

    // Minimal classic TIFF, little-endian, IFD0 at offset 8,
    // entry_count = 0, next_ifd_offset = 8 (back to itself).
    const cyclic = [_]u8{
        'I', 'I',             // little-endian magic
        0x2A, 0x00,           // TIFF version 42
        0x08, 0x00, 0x00, 0x00, // IFD0 offset = 8
        0x00, 0x00,           // entry_count = 0
        0x08, 0x00, 0x00, 0x00, // next_ifd_offset = 8 (CYCLE)
    };

    var handle = tiffz.source.BufferHandle.init(&cyclic);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    // Reach for IFD index 1 — forces the walker to follow the
    // cycle. With cycle detection, this fires IfdChainCycle on
    // first reappearance. Without it, max_ifds is hit after 1024
    // redundant parses.
    const result = dec.ifd(1);
    try std.testing.expectError(error.IfdChainCycle, result);
}

// ── #C: photometricAfterDecode public-API getter ─────────────────
//
// JPEG-in-TIFF case: jpegz silently converts YCbCr→RGB internally
// (matching libjpeg-turbo default). The IFD photometric tag says
// YCbCr but the bytes returned from decodeStrip are RGB-ordered.
// Without an API to surface this, callers either get wrong colors
// or have to know about the quirk and hardcode the override. The
// new Decoder.photometricAfterDecode(ifd_index) returns the
// effective photometric the caller should pass to expansion.

test "photometricAfterDecode: Compression=7 + YCbCr returns RGB override" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpeg/ycbcr_jpeg.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const effective = try dec.photometricAfterDecode(0);
    try std.testing.expectEqual(tiffz.tags.photometric_rgb, effective);
}

test "photometricAfterDecode: non-JPEG passes IFD photometric through unchanged" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/uncompressed/rgb-3c-8b.tiff");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const effective = try dec.photometricAfterDecode(0);
    try std.testing.expectEqual(tiffz.tags.photometric_rgb, effective);
}

test "photometricAfterDecode: PackBits MinIsWhite returns MinIsWhite" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/packbits/cramps.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const effective = try dec.photometricAfterDecode(0);
    try std.testing.expectEqual(tiffz.tags.photometric_white_is_zero, effective);
}

// ── #2: True u16 CMYK composition ─────────────────────────────────
//
// Current path downscales each u16 channel to u8 before subtractive
// composition: `(255-C)*(255-K)/255`. True u16 path keeps the full
// precision: `(65535-C)*(65535-K)/65535` and downscales the final
// RGB to u8 at the end. For values where the high byte of K is N
// but K (as u16) has lower-byte contribution, the two paths differ
// by 1 LSB.
//
// Test case: 1 pixel, C=K=0x8000, M=Y=0.
//   u8-first: sampleU8(0x8000)=128. R = (255-128)*(255-128)/255 = 63
//   true u16: (65535-32768)*(65535-32768)/65535 = 16383
//             downscale: (16383*255+32767)/65535 = 64
// → assert R=64 (the spec-precise answer). Test fails under the
// current u8-first path (which returns 63); passes after the fix.
// G and B are unaffected (M=Y=0 means the C channel quirk doesn'''t apply).

test "expandCmyk u16: high-precision composition diverges by 1 LSB from u8-first" {
    const allocator = std.testing.allocator;

    // One pixel of 16-bit CMYK, little-endian: C=0x8000, M=0, Y=0, K=0x8000.
    const src = [_]u8{
        0x00, 0x80, // C=0x8000
        0x00, 0x00, // M=0
        0x00, 0x00, // Y=0
        0x00, 0x80, // K=0x8000
    };

    var dest: [4]u8 = .{ 0xAA, 0xAA, 0xAA, 0xAA };

    const fmt: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_separated_cmyk,
        .bits_per_sample = 16,
        .samples_per_pixel = 4,
        .width = 1,
        .colormap = null,
        .endian = .little,
    };

    try tiffz.photometrics.expandRowsToRgba(&src, 1, fmt, &dest);
    _ = allocator;

    // u8-first path (current): R=63, G=127, B=127. Asserts true-u16: R=64.
    try std.testing.expectEqual(@as(u8, 64), dest[0]); // R (diverges)
    try std.testing.expectEqual(@as(u8, 127), dest[1]); // G (M=0 → no divergence)
    try std.testing.expectEqual(@as(u8, 127), dest[2]); // B (Y=0 → no divergence)
    try std.testing.expectEqual(@as(u8, 0xFF), dest[3]); // A (opaque, no extra sample)
}

test "expandCmyk u8: 8-bit input behavior unchanged after u16 fix" {
    const allocator = std.testing.allocator;
    _ = allocator;

    // One pixel: C=0, M=0, Y=0, K=128 (matches the u16 sample's
    // sampleU8(0x8000)=127 quantization, but the u8 input is exact).
    const src = [_]u8{ 0, 0, 0, 128 };
    var dest: [4]u8 = .{ 0xAA, 0xAA, 0xAA, 0xAA };

    const fmt: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_separated_cmyk,
        .bits_per_sample = 8,
        .samples_per_pixel = 4,
        .width = 1,
        .colormap = null,
        .endian = .little,
    };

    try tiffz.photometrics.expandRowsToRgba(&src, 1, fmt, &dest);

    // u8 path: (255-0)*(255-128)/255 = 255*127/255 = 127 (with +127 rounding)
    // → 32512/255 = 127. Path unchanged by u16 fix.
    try std.testing.expectEqual(@as(u8, 127), dest[0]);
    try std.testing.expectEqual(@as(u8, 127), dest[1]);
    try std.testing.expectEqual(@as(u8, 127), dest[2]);
}

// ── #4: photometric=9 (ICCLab) — TIFF Tech Note 3 variant ────────
//
// CIELAB (photometric=8): a/b stored as signed two's-complement bytes
//   (-128..127 maps to L*a*b* a/b in roughly -127..127 spec range).
// ICCLab  (photometric=9): a/b stored as UNSIGNED bytes with bias 128
//   (so a_star = a_byte - 128). Same L* encoding either way.
//
// For an achromatic mid-gray pixel:
//   CIELAB encoding: a_byte=0, b_byte=0 → a_star=0, b_star=0
//   ICCLab encoding: a_byte=128, b_byte=128 → a_star=0, b_star=0
// Both should produce the same RGB. The dispatch needs to switch on
// fmt.photometric or the result differs by ~100 LSBs in each channel.

test "expandIccLab photometric=9 mid-gray matches photometric=8 mid-gray" {
    const allocator = std.testing.allocator;
    _ = allocator;

    // Mid-gray pixel encoded both ways.
    const src_cielab = [_]u8{ 128, 0, 0 }; // L=50%, a=0, b=0 (signed)
    const src_icclab = [_]u8{ 128, 128, 128 }; // L=50%, a=0, b=0 (biased)

    var dest_cielab: [4]u8 = .{ 0, 0, 0, 0 };
    var dest_icclab: [4]u8 = .{ 0, 0, 0, 0 };

    const fmt_cielab: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_cielab,
        .bits_per_sample = 8,
        .samples_per_pixel = 3,
        .width = 1,
        .colormap = null,
    };
    const fmt_icclab: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_icclab,
        .bits_per_sample = 8,
        .samples_per_pixel = 3,
        .width = 1,
        .colormap = null,
    };

    try tiffz.photometrics.expandRowsToRgba(&src_cielab, 1, fmt_cielab, &dest_cielab);
    try tiffz.photometrics.expandRowsToRgba(&src_icclab, 1, fmt_icclab, &dest_icclab);

    try std.testing.expectEqual(dest_cielab[0], dest_icclab[0]); // R
    try std.testing.expectEqual(dest_cielab[1], dest_icclab[1]); // G
    try std.testing.expectEqual(dest_cielab[2], dest_icclab[2]); // B
}

test "expandIccLab photometric=9 max-positive-a encodes a*=127 (red shift)" {
    const allocator = std.testing.allocator;
    _ = allocator;

    // ICCLab a=255 → a_star = 255-128 = 127 (max positive a → red shift)
    const src = [_]u8{ 128, 255, 128 }; // L=50%, a=+127, b=0
    var dest: [4]u8 = .{ 0, 0, 0, 0 };

    const fmt: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_icclab,
        .bits_per_sample = 8,
        .samples_per_pixel = 3,
        .width = 1,
        .colormap = null,
    };

    try tiffz.photometrics.expandRowsToRgba(&src, 1, fmt, &dest);
    // Strong red shift: R should be substantially higher than G and B.
    try std.testing.expect(dest[0] > dest[1]);
    try std.testing.expect(dest[0] > dest[2]);
}

// The 1-bit LZW route must stay in the general TIFF decoder. Validate used
// to carry a duplicate TIFF parser/decoder solely for this case; this compact
// TIFF proves `Decoder.decodeStrip` handles a packed bilevel LZW strip before
// that fallback is removed.
test "Decoder decodes inline 1-bit LZW strip through the general path" {
    // Little-endian classic TIFF: 8×1, 1-bit MinisBlack, LZW, one strip.
    // Payload codes are CLEAR(256), literal 0xAA, EOD(257), MSB-packed.
    const bytes = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0,
        8, 0,
        // ImageWidth = 8
        0x00, 0x01, 0x04, 0x00, 1, 0, 0, 0, 8, 0, 0, 0,
        // ImageLength = 1
        0x01, 0x01, 0x04, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        // BitsPerSample = 1
        0x02, 0x01, 0x03, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        // Compression = LZW (5)
        0x03, 0x01, 0x03, 0x00, 1, 0, 0, 0, 5, 0, 0, 0,
        // PhotometricInterpretation = MinisBlack (1)
        0x06, 0x01, 0x03, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        // StripOffsets = 110 (after this IFD)
        0x11, 0x01, 0x04, 0x00, 1, 0, 0, 0, 110, 0, 0, 0,
        // RowsPerStrip = 1
        0x16, 0x01, 0x04, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        // StripByteCounts = 4
        0x17, 0x01, 0x04, 0x00, 1, 0, 0, 0, 4, 0, 0, 0,
        0, 0, 0, 0, // no next IFD
        0x80, 0x2A, 0xA0, 0x20,
    };

    var handle = tiffz.source.BufferHandle.init(&bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(std.testing.allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(std.testing.allocator);
    defer workspace.deinit();
    var decoded: [1]u8 = undefined;

    const written = try dec.decodeStrip(0, 0, &decoded, &workspace);
    try std.testing.expectEqual(@as(usize, 1), written);
    try std.testing.expectEqual(@as(u8, 0xAA), decoded[0]);
}

test "Decoder maps an LZW strip without EOD to SourceTooShort" {
    // Same valid 8×1 bilevel directory as the positive integration fixture,
    // but CLEAR + literal 0xAA reaches physical EOF without TIFF's required
    // EOD code. This locks the tiffz adapter's mapping to its public error
    // vocabulary while the shared lzwz core owns the actual LZW state machine.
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
        // CLEAR(256), literal 0xAA, no EOD(257).
        0x80, 0x2A, 0x80,
    };

    var handle = tiffz.source.BufferHandle.init(&bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(std.testing.allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(std.testing.allocator);
    defer workspace.deinit();
    var decoded: [1]u8 = undefined;

    try std.testing.expectError(error.SourceTooShort, dec.decodeStrip(0, 0, &decoded, &workspace));
}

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

/// Assert `validateAllStripsAndTiles` ACCEPTS a labeled-good fixture through
/// the product path — the positive form of `characterizeCurrentReject`, used
/// once a gate is corrected and the characterization assertion is flipped.
fn expectFixtureValidates(fixture_path: []const u8) !void {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(allocator);
    defer workspace.deinit();
    try dec.validateAllStripsAndTiles(&workspace);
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

/// Replace exactly one classic-TIFF IFD0 tag while preserving its value. Test
/// mutations use this to classify layout presence/absence without fabricating
/// unrelated decoder state.
fn replaceClassicIfd0Tag(bytes: []u8, old_tag: u16, new_tag: u16) !void {
    if (bytes.len < 8) return error.Malformed;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, bytes[0..2], "II"))
        .little
    else if (std.mem.eql(u8, bytes[0..2], "MM"))
        .big
    else
        return error.Malformed;
    const ifd_offset: usize = switch (endian) {
        .little => std.mem.readInt(u32, bytes[4..8], .little),
        .big => std.mem.readInt(u32, bytes[4..8], .big),
    };
    if (ifd_offset > bytes.len - 2) return error.Malformed;
    const count: usize = switch (endian) {
        .little => std.mem.readInt(u16, bytes[ifd_offset..][0..2], .little),
        .big => std.mem.readInt(u16, bytes[ifd_offset..][0..2], .big),
    };
    var replacements: usize = 0;
    for (0..count) |index| {
        const tag_offset = ifd_offset + 2 + index * 12;
        if (tag_offset > bytes.len - 12) return error.Malformed;
        const tag = switch (endian) {
            .little => std.mem.readInt(u16, bytes[tag_offset..][0..2], .little),
            .big => std.mem.readInt(u16, bytes[tag_offset..][0..2], .big),
        };
        if (tag != old_tag) continue;
        switch (endian) {
            .little => std.mem.writeInt(u16, bytes[tag_offset..][0..2], new_tag, .little),
            .big => std.mem.writeInt(u16, bytes[tag_offset..][0..2], new_tag, .big),
        }
        replacements += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), replacements);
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

fn putU16(buf: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, buf[at..][0..2], v, .little);
}

fn putU32(buf: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, buf[at..][0..4], v, .little);
}

/// Classic little-endian TIFF: 4×4, Compression=7, Photometric=CFA, one strip.
fn wrapCfaJpeg(allocator: std.mem.Allocator, jpeg: []const u8) ![]u8 {
    return wrapJpeg(allocator, jpeg, 4, 4, 1, 32803);
}

/// Classic little-endian TIFF holding `jpeg` as its one Compression=7 strip,
/// with 8-bit samples.
fn wrapJpeg(allocator: std.mem.Allocator, jpeg: []const u8, width: u32, height: u32, spp: u16, photometric: u16) ![]u8 {
    return wrapJpegDepth(allocator, jpeg, width, height, spp, photometric, 8, .little);
}

/// Classic TIFF in either byte order holding `jpeg` as its one Compression=7
/// strip with `bps`-bit samples. BitsPerSample moves out of line past two
/// samples; a SHORT pair sits in the entry's first four bytes.
fn wrapJpegDepth(
    allocator: std.mem.Allocator,
    jpeg: []const u8,
    width: u32,
    height: u32,
    spp: u16,
    photometric: u16,
    bps: u16,
    order: std.builtin.Endian,
) ![]u8 {
    return wrapJpegFull(allocator, jpeg, width, height, spp, photometric, bps, order, null, 7);
}

/// wrapJpegDepth with an optional YCbCrSubSampling (530) entry and a chosen
/// Compression (7, or 34892 for DNG Lossy JPEG).
fn wrapJpegFull(
    allocator: std.mem.Allocator,
    jpeg: []const u8,
    width: u32,
    height: u32,
    spp: u16,
    photometric: u16,
    bps: u16,
    order: std.builtin.Endian,
    ycbcr_subsampling: ?[2]u16,
    compression: u16,
) ![]u8 {
    const ntags: usize = if (ycbcr_subsampling == null) 9 else 10;
    const ifd_bytes = 2 + ntags * 12 + 4;
    const bps_off: u32 = @intCast(8 + ifd_bytes);
    const bps_bytes: u32 = if (spp > 2) 2 * @as(u32, spp) else 0;
    const strip_off: u32 = bps_off + bps_bytes;
    const buf = try allocator.alloc(u8, strip_off + jpeg.len);
    @memset(buf, 0);
    const mark: u8 = if (order == .little) 'I' else 'M';
    buf[0] = mark;
    buf[1] = mark;
    std.mem.writeInt(u16, buf[2..4], 42, order);
    std.mem.writeInt(u32, buf[4..8], 8, order);
    std.mem.writeInt(u16, buf[8..10], @intCast(ntags), order);
    const Entry = struct { tag: u16, typ: u16, count: u32 = 1, val: u32 = 0, shorts: ?[2]u16 = null };
    const all = [_]Entry{
        .{ .tag = 256, .typ = 4, .val = width },
        .{ .tag = 257, .typ = 4, .val = height },
        if (spp > 2)
            .{ .tag = 258, .typ = 3, .count = spp, .val = bps_off }
        else
            .{ .tag = 258, .typ = 3, .count = spp, .shorts = .{ bps, if (spp == 2) bps else 0 } },
        .{ .tag = 259, .typ = 3, .shorts = .{ compression, 0 } },
        .{ .tag = 262, .typ = 3, .shorts = .{ photometric, 0 } },
        .{ .tag = 273, .typ = 4, .val = strip_off },
        .{ .tag = 277, .typ = 3, .shorts = .{ spp, 0 } },
        .{ .tag = 278, .typ = 4, .val = height },
        .{ .tag = 279, .typ = 4, .val = @intCast(jpeg.len) },
        .{ .tag = 530, .typ = 3, .count = 2, .shorts = ycbcr_subsampling orelse .{ 0, 0 } },
    };
    for (all[0..ntags], 0..) |entry, i| {
        const at = 10 + i * 12;
        std.mem.writeInt(u16, buf[at..][0..2], entry.tag, order);
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], entry.typ, order);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], entry.count, order);
        if (entry.shorts) |pair| {
            std.mem.writeInt(u16, buf[at + 8 ..][0..2], pair[0], order);
            std.mem.writeInt(u16, buf[at + 10 ..][0..2], pair[1], order);
        } else {
            std.mem.writeInt(u32, buf[at + 8 ..][0..4], entry.val, order);
        }
    }
    var sample: u32 = 0;
    while (sample < bps_bytes / 2) : (sample += 1) {
        std.mem.writeInt(u16, buf[bps_off + 2 * sample ..][0..2], bps, order);
    }
    @memcpy(buf[strip_off..], jpeg);
    return buf;
}

/// Validate every strip of `bytes`, recording findings. Returns the
/// validation error, if any.
fn validateRecording(allocator: std.mem.Allocator, bytes: []const u8, recorder: *FindingRecorder) !void {
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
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
const lossless_flat8_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xee, 0x00, 0x0e, 0x41, 0x64, 0x6f, 0x62, 0x65, 0x00, 0x64, 0x00, 0x00, 0x00,
    0x00, 0x00, 0xff, 0xc3, 0x00, 0x11, 0x08, 0x00, 0x02, 0x00, 0x02, 0x03, 0x52, 0x11, 0x00, 0x47,
    0x11, 0x00, 0x42, 0x11, 0x00, 0xff, 0xc4, 0x00, 0x16, 0x00, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x05, 0x07, 0xff, 0xda, 0x00,
    0x0c, 0x03, 0x52, 0x00, 0x47, 0x00, 0x42, 0x00, 0x01, 0x00, 0x00, 0xc1, 0x30, 0x7c, 0x29, 0x29,
    0x4d, 0x2a, 0x54, 0x92, 0x94, 0xff, 0x00, 0xff, 0xd9,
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

/// Validate a one-strip file, then decode its strip into `dest`.
fn validateAndDecodeStrip(allocator: std.mem.Allocator, bytes: []const u8, dest: []u8) !usize {
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
    return dec.decodeStrip(0, 0, dest, &ws);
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

// The C header spells each verdict and source value by hand. Every named Zig
// value must have its TIFFZ_ constant with the same number, so appending a
// value without its #define fails here.
test "C header defines every finding verdict and source with the Zig value" {
    const allocator = std.testing.allocator;
    const header = try loadFile(allocator, "include/tiffz.h");
    defer allocator.free(header);
    inline for (.{
        .{ tiffz.findings.Verdict, "TIFFZ_VERDICT_", "tiffz_finding_verdict_t" },
        .{ tiffz.findings.SourceDecoder, "TIFFZ_SOURCE_", "tiffz_source_decoder_t" },
    }) |spec| {
        inline for (@typeInfo(spec[0]).@"enum".fields) |field| {
            const upper = comptime blk: {
                var u: [field.name.len]u8 = undefined;
                for (field.name, 0..) |c, i| u[i] = std.ascii.toUpper(c);
                break :blk u;
            };
            const line = std.fmt.comptimePrint("#define {s}{s} (({s}){d})", .{ spec[1], &upper, spec[2], field.value });
            std.testing.expect(std.mem.indexOf(u8, header, line) != null) catch |err| {
                std.debug.print("include/tiffz.h lacks: {s}\n", .{line});
                return err;
            };
        }
    }
}

// Single-byte IFD-entry faults from the master-42 corruption campaign
// (docs/plan_context/ifd_fault_cases.md). validate ruled them all corrupt
// (2026-11-03 and 2026-11-04). Each is rebuilt from its seed. It must fail Malformed
// with the expected finding, and that finding's entry offset must contain the
// mutated byte: the offset comes from the case table, not from tiffz.
const IfdFaultCase = struct {
    seed: []const u8,
    offset: usize,
    new_byte: u8,
    finding: tiffz.findings.InfoFinding,
    /// For tag_field_invalid: the tag and reason. For ifd_entries_unsorted:
    /// the corrupted tag ID, which is either the entry's tag or the one before.
    tag: u16,
    reason: u16 = 0,
};

const ifd_fault_cases = [_]IfdFaultCase{
    .{ .seed = "tests/fixtures/zstd/rgb_zstd.tif", .offset = 134, .new_byte = 0x10, .finding = .tag_field_invalid, .tag = 301, .reason = 2 },
    .{ .seed = "tests/fixtures/lerc/gray16_lerc.tif", .offset = 134, .new_byte = 0x21, .finding = .tag_field_invalid, .tag = 339, .reason = 2 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 119, .new_byte = 0x21, .finding = .ifd_entries_unsorted, .tag = 8476 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 139, .new_byte = 0x01, .finding = .tag_field_invalid, .tag = 339, .reason = 3 },
    .{ .seed = "tests/fixtures/photometric/ycbcr.tif", .offset = 911, .new_byte = 0x11, .finding = .ifd_entries_unsorted, .tag = 4380 },
    .{ .seed = "tests/fixtures/photometric/ycbcr.tif", .offset = 871, .new_byte = 0x01, .finding = .tag_field_invalid, .tag = 274, .reason = 3 },
    .{ .seed = "tests/fixtures/photometric/cmyk.tif", .offset = 1096, .new_byte = 0x0b, .finding = .tag_field_invalid, .tag = 266, .reason = 1 },
    .{ .seed = "tests/fixtures/photometric/rgb16.tif", .offset = 1583, .new_byte = 0x21, .finding = .ifd_entries_unsorted, .tag = 8451 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 83, .new_byte = 0xfe, .finding = .ifd_entries_unsorted, .tag = 65045 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 191, .new_byte = 0x78, .finding = .ifd_entries_unsorted, .tag = 30897 },
    .{ .seed = "tests/fixtures/photometric/cmyk.tif", .offset = 1102, .new_byte = 0xfe, .finding = .tag_field_invalid, .tag = 266, .reason = 3 },
    .{ .seed = "tests/fixtures/predictor/predictor3_deflate_fp32.tif", .offset = 119, .new_byte = 0xfe, .finding = .ifd_entries_unsorted, .tag = 65052 },
    // Pinned after the value sets moved the sniper draw (validate, 2026-11-04).
    .{ .seed = "tests/fixtures/photometric/rgb16.tif", .offset = 1603, .new_byte = 0x04, .finding = .tag_field_invalid, .tag = 262, .reason = 3 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 55, .new_byte = 0x40, .finding = .tag_field_invalid, .tag = 259, .reason = 3 },
};

fn countConformance(recorder: *const FindingRecorder) usize {
    var n: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz) continue;
        if (f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.ifd_entries_unsorted) or
            f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) n += 1;
    }
    return n;
}

/// Classic little-endian 2x1 8-bit grayscale TIFF, uncompressed, with one
/// extra field `tag` of type `typ` holding `values`, placed in sorted order.
/// The field is inline when it fits in 4 bytes. `tag` must not be one of
/// the nine baseline tags the builder writes itself.
fn grayWithField(allocator: std.mem.Allocator, tag: u16, typ: u16, values: []const u32) ![]u8 {
    const width: usize = switch (typ) {
        1 => 1,
        3 => 2,
        4 => 4,
        else => unreachable,
    };
    var raw: [4096]u8 = undefined;
    for (values, 0..) |v, i| switch (width) {
        1 => raw[i] = @intCast(v),
        2 => std.mem.writeInt(u16, raw[2 * i ..][0..2], @intCast(v), .little),
        else => std.mem.writeInt(u32, raw[4 * i ..][0..4], v, .little),
    };
    return grayWithRaw(allocator, tag, typ, @intCast(values.len), raw[0 .. width * values.len]);
}

/// As `grayWithField`, with the field given as its type, count and raw
/// little-endian value bytes (inline when at most 4 bytes).
fn grayWithRaw(allocator: std.mem.Allocator, tag: u16, typ: u16, count: u32, raw: []const u8) ![]u8 {
    // A DNG row's field goes in a DNG 1.6.0.0 preview IFD: NewSubFileType 1
    // and DNGVersion 1, 6, 0, 0, unless the field is DNGVersion itself.
    const dng = isDngTag(tag);
    const extra: usize = if (!dng) 0 else if (tag == 50706) 1 else 2;
    const ntags: usize = 10 + extra;
    const field_off: u32 = @intCast(8 + 2 + ntags * 12 + 4);
    const out_of_line = raw.len > 4;
    const strip_off: u32 = field_off + (if (out_of_line) @as(u32, @intCast(raw.len)) else 0);
    const buf = try allocator.alloc(u8, strip_off + 2);
    @memset(buf, 0);
    buf[0] = 'I';
    buf[1] = 'I';
    putU16(buf, 2, 42);
    putU32(buf, 4, 8);
    putU16(buf, 8, @intCast(ntags));
    var slot = [_]u8{0} ** 4;
    if (out_of_line) @memcpy(buf[field_off..strip_off], raw) else @memcpy(slot[0..raw.len], raw);
    const Built = struct { tag: u16, typ: u16, count: u32 = 1, val: u32 };
    var all = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 },
        .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },
        .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 262, .typ = 3, .val = 1 },
        .{ .tag = 273, .typ = 4, .val = strip_off },
        .{ .tag = 277, .typ = 3, .val = 1 },
        .{ .tag = 278, .typ = 4, .val = 1 },
        .{ .tag = 279, .typ = 4, .val = 2 },
        .{ .tag = tag, .typ = typ, .count = count, .val = if (out_of_line) field_off else std.mem.readInt(u32, &slot, .little) },
        .{ .tag = 254, .typ = 4, .val = 1 },
        .{ .tag = 50706, .typ = 1, .count = 4, .val = 0x0000_0601 },
    };
    const entries = all[0..ntags];
    std.mem.sort(Built, entries, {}, struct {
        fn lt(_: void, a: Built, b: Built) bool {
            return a.tag < b.tag;
        }
    }.lt);
    for (entries[1..], 0..) |entry, i| std.debug.assert(entry.tag != entries[i].tag);
    for (entries, 0..) |entry, i| {
        const at = 10 + i * 12;
        putU16(buf, at, entry.tag);
        putU16(buf, at + 2, entry.typ);
        putU32(buf, at + 4, entry.count);
        putU32(buf, at + 8, entry.val);
    }
    buf[strip_off] = 0x10;
    buf[strip_off + 1] = 0xf0;
    return buf;
}

test "IFD-entry rules: SampleFormat and TransferFunction are SHORT: SHORT validates clean, BYTE and LONG are type faults" {
    // Strict type reading (owner, 2026-11-04): TIFF 6.0 p. 16's "readers
    // should accept BYTE, SHORT, or LONG" does not let a writer store them.
    const allocator = std.testing.allocator;
    var table: [256]u32 = undefined;
    for (&table, 0..) |*v, i| v.* = @intCast(i * 257);
    var small: [256]u32 = undefined;
    for (&small, 0..) |*v, i| v.* = @intCast(i);
    const cases = [_]struct { tag: u16, typ: u16, values: []const u32, corrupt: bool }{
        .{ .tag = 339, .typ = 3, .values = &.{1}, .corrupt = false },
        .{ .tag = 301, .typ = 3, .values = &table, .corrupt = false },
        .{ .tag = 339, .typ = 1, .values = &.{1}, .corrupt = true },
        .{ .tag = 339, .typ = 4, .values = &.{1}, .corrupt = true },
        .{ .tag = 301, .typ = 1, .values = &small, .corrupt = true },
        .{ .tag = 301, .typ = 4, .values = &table, .corrupt = true },
    };
    for (cases) |case| {
        const bytes = try grayWithField(allocator, case.tag, case.typ, case.values);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const result = validateRecording(allocator, bytes, &recorder);
        if (!case.corrupt) {
            result catch |err| {
                std.debug.print("tag {d} type {d}: {s}\n", .{ case.tag, case.typ, @errorName(err) });
                return err;
            };
            try std.testing.expectEqual(@as(usize, 0), countConformance(&recorder));
            continue;
        }
        try std.testing.expectError(error.Malformed, result);
        var matched: usize = 0;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
            const p = f.payload_bytes;
            try std.testing.expectEqual(case.tag, std.mem.readInt(u16, p[16..18], .little));
            try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, p[18..20], .little)); // type
            try std.testing.expectEqual(case.typ, std.mem.readInt(u16, p[20..22], .little));
            matched += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), matched);
    }
}

/// Every single-value enumerated rule, written out independently of
/// `ifd_conformance.rules` so that dropping or narrowing a row fails here.
/// `seen` counts the classic-TIFF IFDs (next chain and SubIFDs) carrying the
/// tag across the 70 distinct real_world files of the pinned corpus
/// (class real_world in docs/plan_context/real_corpus_manifest.tsv; validate,
/// 2026-11-05: only real_world counts); 0 means no producer in the wild was
/// seen writing it, and the row rests on the text alone.
const enumerated_rows = [_]struct { tag: u16, ranges: []const [2]u16, citation: []const u8, seen: u32, drives_decoding: bool = false, max: u32 = 65535, dng: bool = false }{
    .{ .tag = 255, .ranges = &.{.{ 1, 3 }}, .citation = "SubfileType, TIFF 6.0 pp. 40-41", .seen = 0 },
    .{ .tag = 259, .ranges = &.{.{ 1, 10 }}, .citation = "Compression, TIFF 6.0, Photoshop notes, RFC 3949", .seen = 0, .drives_decoding = true },
    .{ .tag = 262, .ranges = &.{ .{ 0, 6 }, .{ 8, 10 } }, .citation = "PhotometricInterpretation, TIFF 6.0, Photoshop notes, RFC 3949", .seen = 0, .drives_decoding = true },
    .{ .tag = 263, .ranges = &.{.{ 1, 3 }}, .citation = "Threshholding, TIFF 6.0 p. 41", .seen = 0 },
    .{ .tag = 266, .ranges = &.{.{ 1, 2 }}, .citation = "FillOrder, TIFF 6.0 p. 32", .seen = 0 },
    .{ .tag = 274, .ranges = &.{.{ 1, 8 }}, .citation = "Orientation, TIFF 6.0 pp. 36-37", .seen = 0 },
    .{ .tag = 284, .ranges = &.{.{ 1, 2 }}, .citation = "PlanarConfiguration, TIFF 6.0 p. 38", .seen = 0, .drives_decoding = true },
    .{ .tag = 290, .ranges = &.{.{ 1, 5 }}, .citation = "GrayResponseUnit, TIFF 6.0 pp. 33-34", .seen = 0 },
    .{ .tag = 317, .ranges = &.{.{ 1, 3 }}, .citation = "Predictor, TIFF 6.0 p. 64; Adobe TN3 (2005)", .seen = 0, .drives_decoding = true },
    .{ .tag = 296, .ranges = &.{.{ 1, 3 }}, .citation = "ResolutionUnit, TIFF 6.0 p. 38", .seen = 0 },
    .{ .tag = 327, .ranges = &.{.{ 0, 2 }}, .citation = "CleanFaxData, RFC 3949 p. 33", .seen = 0 },
    .{ .tag = 332, .ranges = &.{.{ 1, 2 }}, .citation = "InkSet, TIFF 6.0 p. 70", .seen = 0 },
    .{ .tag = 346, .ranges = &.{.{ 0, 1 }}, .citation = "Indexed, PageMaker 6.0 TIFF Technical Notes p. 11", .seen = 0 },
    .{ .tag = 351, .ranges = &.{.{ 0, 1 }}, .citation = "OPIProxy, PageMaker 6.0 TIFF Technical Notes p. 15", .seen = 0 },
    .{ .tag = 401, .ranges = &.{.{ 0, 1 }}, .citation = "ProfileType, RFC 3949 p. 19", .seen = 0 },
    .{ .tag = 402, .ranges = &.{.{ 0, 6 }}, .citation = "FaxProfile (BYTE), RFC 3949 p. 19", .seen = 0, .max = 255 },
    .{ .tag = 512, .ranges = &.{ .{ 1, 1 }, .{ 14, 14 } }, .citation = "JPEGProc, TIFF 6.0 p. 104", .seen = 0 },
    .{ .tag = 517, .ranges = &.{.{ 1, 7 }}, .citation = "JPEGLosslessPredictors (one sample), TIFF 6.0 p. 106", .seen = 0 },
    .{ .tag = 531, .ranges = &.{.{ 1, 2 }}, .citation = "YCbCrPositioning, TIFF 6.0 p. 92", .seen = 0 },
    // DNG 1.6.0.0 closed lists (validate D5), checked in a DNG 1.6.0.0 file; DNG
    // defines no private range.
    .{ .tag = 50711, .ranges = &.{.{ 1, 9 }}, .citation = "CFALayout, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 50741, .ranges = &.{.{ 0, 1 }}, .citation = "MakerNoteSafety, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 50879, .ranges = &.{.{ 0, 1 }}, .citation = "ColorimetricReference, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 50941, .ranges = &.{.{ 0, 3 }}, .citation = "ProfileEmbedPolicy, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 51107, .ranges = &.{.{ 0, 1 }}, .citation = "ProfileHueSatMapEncoding, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 51108, .ranges = &.{.{ 0, 1 }}, .citation = "ProfileLookTableEncoding, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 51110, .ranges = &.{.{ 0, 1 }}, .citation = "DefaultBlackRender, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 51177, .ranges = &.{.{ 0, 2 }}, .citation = "DepthFormat, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 51180, .ranges = &.{.{ 0, 1 }}, .citation = "DepthUnits, DNG 1.6.0.0", .seen = 0, .dng = true },
    .{ .tag = 51181, .ranges = &.{.{ 0, 2 }}, .citation = "DepthMeasureType, DNG 1.6.0.0", .seen = 0, .dng = true },
};

/// The TIFF type a row's tag is defined with, for writing a valid entry:
/// BYTE for a BYTE field, LONG for a LONG-only field, otherwise SHORT.
fn definedTyp(tag: u16) u16 {
    for (tiffz.ifd_conformance.rules) |r| {
        if (r.tag != tag) continue;
        if (r.kind == .unsigned_byte) return 1;
        if (r.kind == .long_only) return 4;
        return 3;
    }
    return 3;
}

fn expectFieldVerdict(allocator: std.mem.Allocator, tag: u16, value: u32, corrupt: bool) !void {
    const bytes = try grayWithField(allocator, tag, definedTyp(tag), &.{value});
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const result = validateRecording(allocator, bytes, &recorder);
    if (!corrupt) {
        result catch |err| {
            std.debug.print("tag {d} = {d}: unexpected {s}\n", .{ tag, value, @errorName(err) });
            return err;
        };
        try std.testing.expectEqual(@as(usize, 0), countConformance(&recorder));
        return;
    }
    std.testing.expectError(error.Malformed, result) catch |err| {
        std.debug.print("tag {d} = {d} was not rejected\n", .{ tag, value });
        return err;
    };
    var matched: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
        try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, f.verdict);
        try std.testing.expectEqual(tag, std.mem.readInt(u16, f.payload_bytes[16..18], .little));
        try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, f.payload_bytes[18..20], .little));
        matched += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), matched);
}

test "IFD-entry rules: each enumerated row validates its range ends and rejects the values just outside" {
    const allocator = std.testing.allocator;
    for (enumerated_rows) |row| {
        for (row.ranges) |range| {
            try expectRowVerdict(allocator, row.tag, range[0], false, row.drives_decoding);
            try expectRowVerdict(allocator, row.tag, range[1], false, row.drives_decoding);
            for ([_]u32{ @as(u32, range[0]) -% 1, @as(u32, range[1]) + 1 }) |v| {
                if (v > 65535) continue;
                var inside = false;
                for (row.ranges) |other| inside = inside or (v >= other[0] and v <= other[1]);
                if (!inside) try expectRowVerdict(allocator, row.tag, v, true, row.drives_decoding);
            }
        }
        // Private values are never faults, where the defined type can hold one;
        // DNG defines no private range, so there 40000 is a fault.
        if (row.max >= 40000) try expectRowVerdict(allocator, row.tag, 40000, row.dng, row.drives_decoding);
    }
}

/// A value of `tag`, stored as its defined type, checked end to end in a built file, or at rule
/// level for a field that drives decoding: the decoder rejects a value it
/// cannot use (Predictor 3 on 8-bit integer data, a private
/// PlanarConfiguration) whatever the rule says.
fn expectRowVerdict(allocator: std.mem.Allocator, tag: u16, value: u32, corrupt: bool, drives_decoding: bool) !void {
    if (!drives_decoding) return expectFieldVerdict(allocator, tag, value, corrupt);
    var raw: [2]u8 = undefined;
    std.mem.writeInt(u16, &raw, @intCast(value), .little);
    var faults = try rowFaults(allocator, tag, .{ .typ = 3, .count = 1, .raw = &raw });
    defer faults.deinit(allocator);
    if (!corrupt) return std.testing.expectEqual(@as(usize, 0), faults.items.len);
    try std.testing.expectEqual(@as(usize, 1), faults.items.len);
    try std.testing.expectEqual(tiffz.ifd_conformance.Reason.value, faults.items[0].field_invalid.reason);
}

/// Rules with a value set whose count is not one, regressed elsewhere:
/// SampleFormat, ExtraSamples and YCbCrSubSampling.
const multi_value_rows = [_]u16{ 338, 339, 530 };

test "IFD-entry rules: the independent row lists and the rule table name the same value-set tags" {
    var table_count: usize = 0;
    for (tiffz.ifd_conformance.rules) |rule| {
        if (rule.values == null) continue;
        if (std.mem.indexOfScalar(u16, &multi_value_rows, rule.tag) != null) continue;
        table_count += 1;
        var found = false;
        for (enumerated_rows) |row| found = found or row.tag == rule.tag;
        if (!found) {
            std.debug.print("rule for tag {d} has no row in enumerated_rows\n", .{rule.tag});
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(enumerated_rows.len, table_count);
    for (multi_value_rows) |tag| {
        var found = false;
        for (tiffz.ifd_conformance.rules) |rule| found = found or (rule.tag == tag and rule.values != null);
        try std.testing.expect(found);
    }
}

/// Little-endian SHORTs, LONGs, RATIONALs (1/1 each) and NUL-terminated
/// ASCII, for the row cases below.
fn le16(comptime values: []const u16) []const u8 {
    const bytes = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [values.len * 2]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u16, out[2 * i ..][0..2], v, .little);
        break :blk out;
    };
    return &bytes;
}
fn le32(comptime values: []const u32) []const u8 {
    const bytes = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [values.len * 4]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u32, out[4 * i ..][0..4], v, .little);
        break :blk out;
    };
    return &bytes;
}
fn ones(comptime n: usize) []const u8 {
    const bytes = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [n * 8]u8 = undefined;
        for (0..n) |i| {
            std.mem.writeInt(u32, out[8 * i ..][0..4], 1, .little);
            std.mem.writeInt(u32, out[8 * i + 4 ..][0..4], 1, .little);
        }
        break :blk out;
    };
    return &bytes;
}
fn ramp16(comptime n: usize) []const u16 {
    const values = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [n]u16 = undefined;
        for (0..n) |i| out[i] = @intCast(i);
        break :blk out;
    };
    return &values;
}

const RowField = struct { typ: u16, count: u32, raw: []const u8 };
fn short(comptime values: []const u16) RowField {
    return .{ .typ = 3, .count = values.len, .raw = le16(values) };
}
fn long(comptime values: []const u32) RowField {
    return .{ .typ = 4, .count = values.len, .raw = le32(values) };
}
fn rational(comptime n: u32) RowField {
    return .{ .typ = 5, .count = n, .raw = ones(n) };
}
fn ascii(comptime text: []const u8) RowField {
    return .{ .typ = 2, .count = text.len, .raw = text };
}
fn byteField(comptime values: []const u8) RowField {
    return .{ .typ = 1, .count = values.len, .raw = values };
}
fn srat(comptime n: u32) RowField {
    return .{ .typ = 10, .count = n, .raw = ones(n) };
}
fn ratios(comptime values: []const [2]u32) RowField {
    const raw = comptime blk: {
        var out: [values.len * 8]u8 = undefined;
        for (values, 0..) |q, i| {
            std.mem.writeInt(u32, out[8 * i ..][0..4], q[0], .little);
            std.mem.writeInt(u32, out[8 * i + 4 ..][0..4], q[1], .little);
        }
        break :blk out;
    };
    return .{ .typ = 5, .count = values.len, .raw = &raw };
}
fn flt(comptime values: []const f32) RowField {
    const raw = comptime blk: {
        var out: [values.len * 4]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u32, out[4 * i ..][0..4], @bitCast(v), .little);
        break :blk out;
    };
    return .{ .typ = 11, .count = values.len, .raw = &raw };
}
fn undef(comptime n: u32) RowField {
    return .{ .typ = 7, .count = n, .raw = &([_]u8{0} ** n) };
}
fn dbl(comptime values: []const f64) RowField {
    const bytes = comptime blk: {
        var out: [values.len * 8]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u64, out[8 * i ..][0..8], @bitCast(v), .little);
        break :blk out;
    };
    return .{ .typ = 12, .count = values.len, .raw = &bytes };
}

/// One clean and one corrupt instance of every rule, written independently
/// of `ifd_conformance.rules`, in the context of an 8-bit grayscale image
/// with one sample (BitsPerSample 8, SamplesPerPixel 1). `reason` is the
/// corrupt instance's expected reason: 1 type, 2 count, 3 value.
/// `end_to_end` is false where the field also drives decoding, so a built
/// file would test the decoder more than the rule. `seen` is counted as for
/// `enumerated_rows`.
const row_cases = [_]struct { tag: u16, clean: RowField, corrupt: RowField, reason: u16, end_to_end: bool = true, seen: u32 }{
    .{ .tag = 254, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 255, .clean = short(&.{1}), .corrupt = short(&.{4}), .reason = 3, .seen = 0 },
    .{ .tag = 256, .clean = long(&.{2}), .corrupt = rational(1), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 257, .clean = long(&.{1}), .corrupt = ascii("1\x00"), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 258, .clean = short(&.{8}), .corrupt = short(&.{ 8, 8 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 259, .clean = short(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 262, .clean = short(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 263, .clean = short(&.{1}), .corrupt = short(&.{0}), .reason = 3, .seen = 0 },
    .{ .tag = 264, .clean = short(&.{4}), .corrupt = short(&.{ 4, 4 }), .reason = 2, .seen = 0 },
    .{ .tag = 265, .clean = short(&.{4}), .corrupt = short(&.{ 4, 4 }), .reason = 2, .seen = 0 },
    .{ .tag = 266, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 269, .clean = ascii("doc\x00"), .corrupt = ascii("doc"), .reason = 3, .seen = 0 },
    .{ .tag = 270, .clean = ascii("a\x00b\x00\x00"), .corrupt = ascii("a\x00\x00b\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 271, .clean = ascii("Make\x00"), .corrupt = .{ .typ = 1, .count = 5, .raw = "Make\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 272, .clean = ascii("Model\x00"), .corrupt = ascii("Mod\xe9l\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 273, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 274, .clean = short(&.{1}), .corrupt = short(&.{9}), .reason = 3, .seen = 0 },
    .{ .tag = 277, .clean = short(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 278, .clean = long(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 279, .clean = long(&.{2}), .corrupt = .{ .typ = 11, .count = 1, .raw = le32(&.{0}) }, .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 280, .clean = short(&.{0}), .corrupt = short(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 281, .clean = short(&.{255}), .corrupt = short(&.{ 255, 255 }), .reason = 2, .seen = 0 },
    .{ .tag = 282, .clean = rational(1), .corrupt = long(&.{72}), .reason = 1, .seen = 0 },
    .{ .tag = 283, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 },
    .{ .tag = 284, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 285, .clean = ascii("page\x00"), .corrupt = ascii("page"), .reason = 3, .seen = 0 },
    .{ .tag = 286, .clean = rational(1), .corrupt = .{ .typ = 10, .count = 1, .raw = ones(1) }, .reason = 1, .seen = 0 },
    .{ .tag = 287, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 },
    .{ .tag = 288, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 289, .clean = long(&.{0}), .corrupt = .{ .typ = 4, .count = 0, .raw = "" }, .reason = 2, .seen = 0 },
    .{ .tag = 290, .clean = short(&.{2}), .corrupt = short(&.{6}), .reason = 3, .seen = 0 },
    .{ .tag = 291, .clean = short(ramp16(256)), .corrupt = short(ramp16(255)), .reason = 2, .seen = 0 },
    .{ .tag = 292, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 293, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 296, .clean = short(&.{2}), .corrupt = short(&.{0}), .reason = 3, .seen = 0 },
    .{ .tag = 297, .clean = short(&.{ 0, 1 }), .corrupt = short(&.{0}), .reason = 2, .seen = 0 },
    .{ .tag = 301, .clean = short(ramp16(256)), .corrupt = short(ramp16(255)), .reason = 2, .seen = 0 },
    .{ .tag = 305, .clean = ascii("tiffz\x00"), .corrupt = ascii("tiffz"), .reason = 3, .seen = 0 },
    .{ .tag = 306, .clean = ascii("2017:07:13 16:58:28\x00"), .corrupt = ascii("2017-07-13 16:58:28\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 315, .clean = ascii("artist\x00"), .corrupt = ascii("art\xc3\xa9\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 316, .clean = ascii("host\x00"), .corrupt = .{ .typ = 7, .count = 5, .raw = "host\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 317, .clean = short(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .seen = 0 },
    .{ .tag = 318, .clean = rational(2), .corrupt = rational(1), .reason = 2, .seen = 0 },
    .{ .tag = 319, .clean = rational(6), .corrupt = rational(5), .reason = 2, .seen = 0 },
    .{ .tag = 320, .clean = short(ramp16(768)), .corrupt = short(ramp16(767)), .reason = 2, .seen = 0 },
    .{ .tag = 321, .clean = short(&.{ 0, 255 }), .corrupt = short(&.{0}), .reason = 2, .seen = 0 },
    .{ .tag = 322, .clean = long(&.{16}), .corrupt = long(&.{10}), .reason = 3, .end_to_end = false, .seen = 0 },
    .{ .tag = 323, .clean = long(&.{16}), .corrupt = long(&.{10}), .reason = 3, .end_to_end = false, .seen = 0 },
    .{ .tag = 324, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 325, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 326, .clean = long(&.{3}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 327, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 328, .clean = short(&.{2}), .corrupt = short(&.{ 2, 2 }), .reason = 2, .seen = 0 },
    .{ .tag = 330, .clean = long(&.{0}), .corrupt = short(&.{0}), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 332, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 333, .clean = ascii("Cyan\x00Magenta\x00"), .corrupt = ascii("Cyan\x00\x00Magenta\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 334, .clean = short(&.{4}), .corrupt = short(&.{ 4, 4 }), .reason = 2, .seen = 0 },
    .{ .tag = 336, .clean = short(&.{ 0, 255 }), .corrupt = short(&.{ 0, 128, 255 }), .reason = 2, .seen = 0 },
    .{ .tag = 337, .clean = ascii("printer\x00"), .corrupt = ascii("printer"), .reason = 3, .seen = 0 },
    .{ .tag = 338, .clean = short(&.{0}), .corrupt = short(&.{3}), .reason = 3, .end_to_end = false, .seen = 0 }, // the gray builder has one sample; strike.tif covers it end to end
    .{ .tag = 339, .clean = short(&.{1}), .corrupt = short(&.{5}), .reason = 3, .seen = 0 },
    // An 8-bit unsigned sample: BYTE "best matches" it (TIFF 6.0 pp. 80-81).
    .{ .tag = 340, .clean = .{ .typ = 1, .count = 1, .raw = &.{0} }, .corrupt = .{ .typ = 1, .count = 2, .raw = &.{ 0, 0 } }, .reason = 2, .seen = 0 },
    .{ .tag = 341, .clean = .{ .typ = 1, .count = 1, .raw = &.{255} }, .corrupt = short(&.{255}), .reason = 1, .seen = 1 },
    .{ .tag = 342, .clean = short(&.{ 0, 255, 0, 255, 0, 255 }), .corrupt = short(&.{ 0, 255, 0, 255, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 343, .clean = .{ .typ = 1, .count = 4, .raw = "\x00\x00\x00\x00" }, .corrupt = .{ .typ = 7, .count = 4, .raw = "\x00\x00\x00\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 344, .clean = long(&.{1000}), .corrupt = .{ .typ = 11, .count = 1, .raw = le32(&.{0}) }, .reason = 1, .seen = 0 },
    .{ .tag = 345, .clean = .{ .typ = 4, .count = 1, .raw = le32(&.{1000}) }, .corrupt = long(&.{ 1000, 1000 }), .reason = 2, .seen = 0 },
    .{ .tag = 346, .clean = short(&.{1}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 },
    .{ .tag = 347, .clean = .{ .typ = 7, .count = 4, .raw = "\xff\xd8\xff\xd9" }, .corrupt = .{ .typ = 1, .count = 4, .raw = "\xff\xd8\xff\xd9" }, .reason = 1, .seen = 0 },
    .{ .tag = 351, .clean = short(&.{0}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 },
    .{ .tag = 400, .clean = long(&.{0}), .corrupt = short(&.{0}), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 401, .clean = long(&.{1}), .corrupt = long(&.{2}), .reason = 3, .seen = 0 },
    .{ .tag = 402, .clean = .{ .typ = 1, .count = 1, .raw = "\x06" }, .corrupt = byteField(&.{7}), .reason = 3, .seen = 0 },
    .{ .tag = 403, .clean = long(&.{2}), .corrupt = long(&.{ 2, 2 }), .reason = 2, .seen = 0 },
    .{ .tag = 404, .clean = .{ .typ = 1, .count = 4, .raw = "1997" }, .corrupt = .{ .typ = 1, .count = 2, .raw = "97" }, .reason = 2, .seen = 0 },
    .{ .tag = 405, .clean = .{ .typ = 1, .count = 1, .raw = "\x00" }, .corrupt = .{ .typ = 2, .count = 1, .raw = "\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 433, .clean = .{ .typ = 10, .count = 2, .raw = ones(2) }, .corrupt = rational(2), .reason = 1, .seen = 0 },
    .{ .tag = 434, .clean = short(&.{255}), .corrupt = short(&.{ 255, 255 }), .reason = 2, .seen = 0 },
    .{ .tag = 435, .clean = long(&.{0}), .corrupt = .{ .typ = 2, .count = 2, .raw = "0\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 512, .clean = short(&.{1}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 },
    .{ .tag = 513, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 514, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 515, .clean = short(&.{0}), .corrupt = short(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 517, .clean = short(&.{1}), .corrupt = short(&.{8}), .reason = 3, .seen = 0 },
    .{ .tag = 518, .clean = short(&.{0}), .corrupt = short(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 519, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 520, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 521, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 529, .clean = rational(3), .corrupt = rational(2), .reason = 2, .seen = 0 },
    .{ .tag = 530, .clean = short(&.{ 2, 2 }), .corrupt = short(&.{ 1, 2 }), .reason = 3, .seen = 0 },
    .{ .tag = 531, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 532, .clean = rational(6), .corrupt = rational(5), .reason = 2, .seen = 0 },
    .{ .tag = 559, .clean = long(&.{1}), .corrupt = .{ .typ = 4, .count = 0, .raw = "" }, .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 32781, .clean = ascii("hires.tif\x00"), .corrupt = ascii("hires.tif"), .reason = 3, .seen = 0 },
    .{ .tag = 33432, .clean = ascii("(c) 2026\x00"), .corrupt = ascii("(c) 2026"), .reason = 3, .seen = 0 },
    // GeoTIFF 1.1 (OGC 19-008r4): DOUBLE only for the model and parameter tags.
    .{ .tag = 33550, .clean = dbl(&.{ 0.5, 0.5, 0 }), .corrupt = rational(3), .reason = 1, .seen = 0 },
    .{ .tag = 33922, .clean = dbl(&.{ 0, 0, 0, -80.5, 40.5, 0 }), .corrupt = dbl(&.{ 0, 0, 0, -80.5, 40.5, 0, 1 }), .reason = 2, .seen = 0 },
    .{ .tag = 34264, .clean = dbl(&.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }), .corrupt = dbl(&.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 34732, .clean = long(&.{ 2, 1 }), .corrupt = long(&.{ 4, 1 }), .reason = 3, .seen = 0 },
    .{ .tag = 34735, .clean = short(&.{ 1, 1, 0, 0 }), .corrupt = short(&.{ 1, 1, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 34736, .clean = dbl(&.{6378137}), .corrupt = .{ .typ = 11, .count = 1, .raw = le32(&.{0x4ac2_7c52}) }, .reason = 1, .seen = 0 },
    .{ .tag = 34737, .clean = ascii("WGS 84|\x00"), .corrupt = ascii("WGS 84|"), .reason = 3, .seen = 0 },
    .{ .tag = 37724, .clean = .{ .typ = 7, .count = 2, .raw = "8B" }, .corrupt = ascii("8B\x00"), .reason = 1, .seen = 0 },
    // DNG 1.6.0.0 rows, checked in a DNG 1.6.0.0 preview IFD (see `rowFaults`).
    .{ .tag = 50706, .clean = byteField(&.{ 1, 6, 0, 0 }), .corrupt = byteField(&.{ 1, 6, 0, 0, 0 }), .reason = 2, .seen = 0 }, // DNGVersion
    .{ .tag = 50707, .clean = byteField(&.{ 1, 1, 0, 0 }), .corrupt = byteField(&.{ 1, 1, 0, 0, 0 }), .reason = 2, .seen = 0 }, // DNGBackwardVersion
    .{ .tag = 50708, .clean = ascii("Acme\x00"), .corrupt = byteField(&.{ 65, 0 }), .reason = 1, .seen = 0 }, // UniqueCameraModel
    .{ .tag = 50709, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // LocalizedCameraModel
    .{ .tag = 50710, .clean = byteField(&.{ 0, 1, 2 }), .corrupt = rational(1), .reason = 1, .seen = 0 }, // CFAPlaneColor
    .{ .tag = 50711, .clean = short(&.{1}), .corrupt = short(&.{10}), .reason = 3, .seen = 0 }, // CFALayout
    .{ .tag = 50712, .clean = short(&.{ 0, 1 }), .corrupt = rational(1), .reason = 1, .seen = 0 }, // LinearizationTable
    .{ .tag = 50713, .clean = short(&.{ 1, 1 }), .corrupt = short(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // BlackLevelRepeatDim
    .{ .tag = 50714, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 }, // BlackLevel
    .{ .tag = 50715, .clean = srat(2), .corrupt = srat(3), .reason = 2, .seen = 0 }, // BlackLevelDeltaH
    .{ .tag = 50716, .clean = srat(1), .corrupt = srat(2), .reason = 2, .seen = 0 }, // BlackLevelDeltaV
    .{ .tag = 50717, .clean = long(&.{255}), .corrupt = long(&.{ 255, 255 }), .reason = 2, .seen = 0 }, // WhiteLevel
    .{ .tag = 50718, .clean = rational(2), .corrupt = rational(3), .reason = 2, .seen = 0 }, // DefaultScale
    .{ .tag = 50719, .clean = long(&.{ 1, 1 }), .corrupt = long(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // DefaultCropOrigin
    .{ .tag = 50720, .clean = long(&.{ 1, 1 }), .corrupt = long(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // DefaultCropSize
    .{ .tag = 50721, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ColorMatrix1
    .{ .tag = 50722, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ColorMatrix2
    .{ .tag = 50723, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // CameraCalibration1
    .{ .tag = 50724, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // CameraCalibration2
    .{ .tag = 50725, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ReductionMatrix1
    .{ .tag = 50726, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ReductionMatrix2
    .{ .tag = 50727, .clean = rational(3), .corrupt = srat(3), .reason = 1, .seen = 0 }, // AnalogBalance
    .{ .tag = 50728, .clean = rational(3), .corrupt = srat(3), .reason = 1, .seen = 0 }, // AsShotNeutral
    .{ .tag = 50729, .clean = rational(2), .corrupt = rational(3), .reason = 2, .seen = 0 }, // AsShotWhiteXY
    .{ .tag = 50730, .clean = srat(1), .corrupt = srat(2), .reason = 2, .seen = 0 }, // BaselineExposure
    .{ .tag = 50731, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // BaselineNoise
    .{ .tag = 50732, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // BaselineSharpness
    .{ .tag = 50733, .clean = long(&.{1}), .corrupt = long(&.{ 1, 1 }), .reason = 2, .seen = 0 }, // BayerGreenSplit
    .{ .tag = 50734, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // LinearResponseLimit
    .{ .tag = 50735, .clean = ascii("Acme\x00"), .corrupt = byteField(&.{ 65, 0 }), .reason = 1, .seen = 0 }, // CameraSerialNumber
    .{ .tag = 50736, .clean = rational(4), .corrupt = rational(5), .reason = 2, .seen = 0 }, // LensInfo
    .{ .tag = 50737, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // ChromaBlurRadius
    .{ .tag = 50738, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // AntiAliasStrength
    .{ .tag = 50739, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // ShadowScale
    .{ .tag = 50740, .clean = byteField(&.{ 65, 0 }), .corrupt = undef(2), .reason = 1, .seen = 0 }, // DNGPrivateData
    .{ .tag = 50741, .clean = short(&.{0}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 }, // MakerNoteSafety
    .{ .tag = 50778, .clean = short(&.{21}), .corrupt = short(&.{ 21, 21 }), .reason = 2, .seen = 0 }, // CalibrationIlluminant1
    .{ .tag = 50779, .clean = short(&.{17}), .corrupt = short(&.{ 17, 17 }), .reason = 2, .seen = 0 }, // CalibrationIlluminant2
    .{ .tag = 50780, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // BestQualityScale
    .{ .tag = 50781, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // RawDataUniqueID
    .{ .tag = 50827, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // OriginalRawFileName
    .{ .tag = 50828, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // OriginalRawFileData
    .{ .tag = 50829, .clean = long(&.{ 0, 0, 1, 2 }), .corrupt = long(&.{ 0, 0, 1, 2, 2 }), .reason = 2, .seen = 0 }, // ActiveArea
    .{ .tag = 50830, .clean = long(&.{ 0, 0, 1, 2 }), .corrupt = long(&.{ 0, 0, 1, 2, 0 }), .reason = 2, .seen = 0 }, // MaskedAreas
    .{ .tag = 50831, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // AsShotICCProfile
    .{ .tag = 50832, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // AsShotPreProfileMatrix
    .{ .tag = 50833, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // CurrentICCProfile
    .{ .tag = 50834, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // CurrentPreProfileMatrix
    .{ .tag = 50879, .clean = short(&.{0}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 }, // ColorimetricReference
    .{ .tag = 50931, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // CameraCalibrationSignature
    .{ .tag = 50932, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // ProfileCalibrationSignature
    .{ .tag = 50933, .clean = long(&.{0}), .corrupt = short(&.{0}), .reason = 1, .seen = 0 }, // ExtraCameraProfiles
    .{ .tag = 50934, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // AsShotProfileName
    .{ .tag = 50935, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // NoiseReductionApplied
    .{ .tag = 50936, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // ProfileName
    .{ .tag = 50937, .clean = long(&.{ 1, 2, 1 }), .corrupt = long(&.{ 1, 2, 1, 1 }), .reason = 2, .seen = 0 }, // ProfileHueSatMapDims
    .{ .tag = 50938, .clean = flt(&.{ 0, 0, 0 }), .corrupt = dbl(&.{ 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileHueSatMapData1
    .{ .tag = 50939, .clean = flt(&.{ 0, 0, 0 }), .corrupt = dbl(&.{ 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileHueSatMapData2
    .{ .tag = 50940, .clean = flt(&.{ 0, 0, 1, 1 }), .corrupt = flt(&.{ 0, 0 }), .reason = 2, .seen = 0 }, // ProfileToneCurve
    .{ .tag = 50941, .clean = long(&.{0}), .corrupt = long(&.{4}), .reason = 3, .seen = 0 }, // ProfileEmbedPolicy
    .{ .tag = 50942, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // ProfileCopyright
    .{ .tag = 50964, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ForwardMatrix1
    .{ .tag = 50965, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ForwardMatrix2
    .{ .tag = 50966, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // PreviewApplicationName
    .{ .tag = 50967, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // PreviewApplicationVersion
    .{ .tag = 50968, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // PreviewSettingsName
    .{ .tag = 50969, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // PreviewSettingsDigest
    .{ .tag = 50970, .clean = long(&.{2}), .corrupt = long(&.{ 2, 2 }), .reason = 2, .seen = 0 }, // PreviewColorSpace
    .{ .tag = 50971, .clean = ascii("2017-01-31T19:30:23Z\x00"), .corrupt = ascii("2017:01:31 19:30:23\x00"), .reason = 3, .seen = 0 }, // PreviewDateTime
    .{ .tag = 50972, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // RawImageDigest
    .{ .tag = 50973, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // OriginalRawFileDigest
    .{ .tag = 50974, .clean = long(&.{ 1, 1 }), .corrupt = long(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // SubTileBlockSize
    .{ .tag = 50975, .clean = long(&.{1}), .corrupt = long(&.{ 1, 1 }), .reason = 2, .seen = 0 }, // RowInterleaveFactor
    .{ .tag = 50981, .clean = long(&.{ 1, 2, 1 }), .corrupt = long(&.{ 1, 2, 1, 1 }), .reason = 2, .seen = 0 }, // ProfileLookTableDims
    .{ .tag = 50982, .clean = flt(&.{ 0, 0, 0 }), .corrupt = dbl(&.{ 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileLookTableData
    .{ .tag = 51008, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // OpcodeList1
    .{ .tag = 51009, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // OpcodeList2
    .{ .tag = 51022, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // OpcodeList3
    .{ .tag = 51041, .clean = dbl(&.{ 1e-5, 0 }), .corrupt = dbl(&.{ 1e-5, 0, 1e-5 }), .reason = 2, .seen = 0 }, // NoiseProfile
    .{ .tag = 51089, .clean = long(&.{ 2, 1 }), .corrupt = long(&.{ 2, 1, 1 }), .reason = 2, .seen = 0 }, // OriginalDefaultFinalSize
    .{ .tag = 51090, .clean = long(&.{ 2, 1 }), .corrupt = long(&.{ 2, 1, 1 }), .reason = 2, .seen = 0 }, // OriginalBestQualityFinalSize
    .{ .tag = 51091, .clean = long(&.{ 1, 1 }), .corrupt = long(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // OriginalDefaultCropSize
    .{ .tag = 51107, .clean = long(&.{0}), .corrupt = long(&.{2}), .reason = 3, .seen = 0 }, // ProfileHueSatMapEncoding
    .{ .tag = 51108, .clean = long(&.{0}), .corrupt = long(&.{2}), .reason = 3, .seen = 0 }, // ProfileLookTableEncoding
    .{ .tag = 51109, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // BaselineExposureOffset
    .{ .tag = 51110, .clean = long(&.{0}), .corrupt = long(&.{2}), .reason = 3, .seen = 0 }, // DefaultBlackRender
    .{ .tag = 51111, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // NewRawImageDigest
    .{ .tag = 51112, .clean = dbl(&.{1}), .corrupt = dbl(&.{ 1, 1 }), .reason = 2, .seen = 0 }, // RawToPreviewGain
    .{ .tag = 51125, .clean = ratios(&.{ .{ 0, 1 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 1 } }), .corrupt = ratios(&.{ .{ 1, 2 }, .{ 0, 1 }, .{ 1, 2 }, .{ 1, 1 } }), .reason = 3, .seen = 0 }, // DefaultUserCrop
    .{ .tag = 51177, .clean = short(&.{0}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 }, // DepthFormat
    .{ .tag = 51178, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // DepthNear
    .{ .tag = 51179, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // DepthFar
    .{ .tag = 51180, .clean = short(&.{0}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 }, // DepthUnits
    .{ .tag = 51181, .clean = short(&.{0}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 }, // DepthMeasureType
    .{ .tag = 51182, .clean = ascii("Acme\x00"), .corrupt = ascii("\x00"), .reason = 3, .seen = 0 }, // EnhanceParams
    .{ .tag = 52525, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileGainTableMap
    .{ .tag = 52526, .clean = ascii("Acme\x00"), .corrupt = byteField(&.{ 65, 0 }), .reason = 1, .seen = 0 }, // SemanticName
    .{ .tag = 52528, .clean = ascii("Acme\x00"), .corrupt = byteField(&.{ 65, 0 }), .reason = 1, .seen = 0 }, // SemanticInstanceID
    .{ .tag = 52529, .clean = short(&.{21}), .corrupt = short(&.{ 21, 21 }), .reason = 2, .seen = 0 }, // CalibrationIlluminant3
    .{ .tag = 52530, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // CameraCalibration3
    .{ .tag = 52531, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ColorMatrix3
    .{ .tag = 52532, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ForwardMatrix3
    .{ .tag = 52533, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // IlluminantData1
    .{ .tag = 52534, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // IlluminantData2
    .{ .tag = 52535, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // IlluminantData3
    .{ .tag = 52536, .clean = long(&.{ 0, 0, 1, 2 }), .corrupt = long(&.{ 0, 0, 1, 2, 2 }), .reason = 2, .seen = 0 }, // MaskSubArea
    .{ .tag = 52537, .clean = flt(&.{ 0, 0, 0 }), .corrupt = dbl(&.{ 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileHueSatMapData3
    .{ .tag = 52538, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ReductionMatrix3
    .{ .tag = 52543, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // RGBTables
};

/// Whether `tag` is one of DNG's own (Digital Negative Specification 1.6.0.0,
/// Chapter 4): rows with an edition gate.
fn isDngTag(tag: u16) bool {
    const rule = for (tiffz.ifd_conformance.rules) |r| {
        if (r.tag == tag) break r;
    } else return false;
    return rule.since != null;
}

/// Rule-level verdict of one field in the 8-bit grayscale context.
fn rowFaults(allocator: std.mem.Allocator, tag: u16, field: RowField) !std.ArrayListUnmanaged(tiffz.ifd_conformance.Fault) {
    const Entry = tiffz.ifd.Entry;
    // One-sample 8-bit BlackIsZero. So that only the field itself is under
    // test, ExtraSamples gets SamplesPerPixel 1 + m and a
    // PhotometricInterpretation gets the SamplesPerPixel it implies (TIFF 6.0
    // p. 32); with more than one sample, BitsPerSample is left to its default.
    const spp: u16 = if (tag == 338)
        @intCast(1 + field.count)
    else if (tag == 262 and field.count == 1 and field.raw.len >= 2) switch (std.mem.readInt(u16, field.raw[0..2], .little)) {
        2, 6 => 3,
        5 => 4,
        else => 1,
    } else 1;
    // A DNG row is checked in a DNG 1.6.0.0 file, in a preview IFD
    // (NewSubFileType 1, where BlackIsZero is allowed) two pixels wide and
    // one long, so that counts derived from the image size have a value.
    const dng_row = isDngTag(tag);
    const dng_context: tiffz.ifd_conformance.Dng = .{ .version = tiffz.ifd_conformance.Dng.cited };
    const Context = struct { tag: u16, value: u16 };
    const gray = [_]Context{ .{ .tag = 258, .value = 8 }, .{ .tag = 262, .value = 1 }, .{ .tag = 277, .value = spp } };
    const dng_gray = [_]Context{ .{ .tag = 254, .value = 1 }, .{ .tag = 256, .value = 2 }, .{ .tag = 257, .value = 1 } } ++ gray;
    const context: []const Context = if (dng_row) &dng_gray else &gray;
    var entries: [7]Entry = undefined;
    var cached = [_]?[]u8{null} ** 7;
    var n: usize = 0;
    var placed = false;
    const copy = try allocator.dupe(u8, field.raw);
    errdefer allocator.free(copy);
    for (context) |c| {
        if (!placed and tag < c.tag) {
            entries[n] = fieldEntry(tag, field);
            if (field.raw.len > 4) cached[n] = copy;
            n += 1;
            placed = true;
        }
        if (c.tag == tag or (c.tag == 258 and spp != 1)) continue;
        var slot = [_]u8{0} ** 8;
        std.mem.writeInt(u16, slot[0..2], c.value, .little);
        // NewSubFileType is LONG; the other context fields are SHORT.
        const long_field = c.tag == 254;
        entries[n] = .{ .tag = c.tag, .field_type = if (long_field) .long else .short, .raw_type = if (long_field) 4 else 3, .count = 1, .raw_value_or_offset = slot };
        n += 1;
    }
    if (!placed) {
        entries[n] = fieldEntry(tag, field);
        if (field.raw.len > 4) cached[n] = copy;
        n += 1;
    }
    const dir = tiffz.ifd.Ifd{ .entries = entries[0..n], .next_offset = 0, .offset_width = .classic, .allocator = allocator, .cached_values = cached[0..n] };
    var out: std.ArrayListUnmanaged(tiffz.ifd_conformance.Fault) = .empty;
    errdefer out.deinit(allocator);
    try tiffz.ifd_conformance.check(allocator, &dir, .little, if (dng_row) dng_context else null, &out);
    allocator.free(copy);
    return out;
}

fn fieldEntry(tag: u16, field: RowField) tiffz.ifd.Entry {
    var slot = [_]u8{0} ** 8;
    if (field.raw.len <= 4) @memcpy(slot[0..field.raw.len], field.raw) else std.mem.writeInt(u32, slot[0..4], 4096, .little);
    return .{ .tag = tag, .field_type = tiffz.ifd.FieldType.fromU16(field.typ), .raw_type = field.typ, .count = field.count, .raw_value_or_offset = slot };
}

test "IFD-entry rules: every row has a clean and a corrupt case, and every case names a row" {
    for (tiffz.ifd_conformance.rules) |rule| {
        var found = false;
        for (row_cases) |case| found = found or case.tag == rule.tag;
        if (!found) {
            std.debug.print("rule for tag {d} has no row case\n", .{rule.tag});
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(tiffz.ifd_conformance.rules.len, row_cases.len);
}

test "IFD-entry rules: each row's clean case passes and its corrupt case fails for the stated reason" {
    const allocator = std.testing.allocator;
    for (row_cases) |case| {
        var clean = try rowFaults(allocator, case.tag, case.clean);
        defer clean.deinit(allocator);
        if (clean.items.len != 0) {
            std.debug.print("tag {d}: clean case has {d} faults\n", .{ case.tag, clean.items.len });
            return error.TestExpectedEqual;
        }
        var corrupt = try rowFaults(allocator, case.tag, case.corrupt);
        defer corrupt.deinit(allocator);
        if (corrupt.items.len != 1 or corrupt.items[0] != .field_invalid or
            corrupt.items[0].field_invalid.tag != case.tag or
            @intFromEnum(corrupt.items[0].field_invalid.reason) != case.reason)
        {
            std.debug.print("tag {d}: corrupt case gave {any}\n", .{ case.tag, corrupt.items });
            return error.TestExpectedEqual;
        }
    }
}

test "IFD-entry rules: rows that do not drive decoding classify the same in a built file" {
    const allocator = std.testing.allocator;
    for (row_cases) |case| {
        if (!case.end_to_end) continue;
        inline for (.{ false, true }) |corrupt| {
            const field = if (corrupt) case.corrupt else case.clean;
            const bytes = try grayWithRaw(allocator, case.tag, field.typ, field.count, field.raw);
            defer allocator.free(bytes);
            var recorder = FindingRecorder.init(allocator);
            defer recorder.deinit();
            const result = validateRecording(allocator, bytes, &recorder);
            var hits: usize = 0;
            for (recorder.findings.items) |f| {
                if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
                if (std.mem.readInt(u16, f.payload_bytes[16..18], .little) == case.tag and
                    std.mem.readInt(u16, f.payload_bytes[18..20], .little) == case.reason) hits += 1;
            }
            // The built file has no other GeoTIFF tag, so a lone ModelPixelScale
            // is also GeoTIFF Tier 2 rule 3 and a lone GeoKeyDirectory rule 1
            // (19-008r4 Requirement 1.2): exactly one finding 24 record with
            // that rule, a warning that leaves the clean file passing, and no
            // finding 21 record.
            const tier2_rule: ?u16 = switch (case.tag) {
                tiffz.tags.model_pixel_scale => 3,
                tiffz.tags.geo_key_directory => 1,
                else => null,
            };
            var geo: usize = 0;
            for (recorder.findings.items) |f| {
                if (f.source != .tiffz) continue;
                if (f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.geokey_invalid)) geo += 100;
                if (f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.geokey_deviation)) continue;
                geo += 1;
                if (tier2_rule != std.mem.readInt(u16, f.payload_bytes[18..20], .little)) geo += 100;
            }
            const geo_ok = geo == @as(usize, if (tier2_rule != null) 1 else 0);
            const ok = geo_ok and if (corrupt)
                (if (result) |_| false else |err| err == error.Malformed) and hits == 1 and countConformance(&recorder) == 1
            else
                (if (result) |_| true else |_| false) and countConformance(&recorder) == 0;
            if (!ok) {
                std.debug.print("tag {d} ({s}): result {any}, conformance findings {d}\n", .{ case.tag, if (corrupt) "corrupt" else "clean", result, countConformance(&recorder) });
                return error.TestExpectedEqual;
            }
        }
    }
}

/// Two one-strip 2x1 8-bit gray IFDs in the next chain. IFD 0 uses
/// `compression` over `strip0`; IFD 1 is uncompressed, with Orientation
/// `orientation` (9 is a directory fault) and next-IFD offset `next1`.
fn twoIfdFile(allocator: std.mem.Allocator, compression: u16, strip0: []const u8, orientation: u16, next1: u32) ![]u8 {
    const ifd0: u32 = 8;
    const ifd1: u32 = ifd0 + 2 + 9 * 12 + 4;
    const strip0_off: u32 = ifd1 + 2 + 10 * 12 + 4;
    const strip1_off: u32 = strip0_off + @as(u32, @intCast(strip0.len));
    const buf = try allocator.alloc(u8, strip1_off + 2);
    @memset(buf, 0);
    buf[0] = 'I';
    buf[1] = 'I';
    putU16(buf, 2, 42);
    putU32(buf, 4, ifd0);
    const Built = struct { tag: u16, typ: u16, val: u32 };
    const first = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 },              .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },              .{ .tag = 259, .typ = 3, .val = compression },
        .{ .tag = 262, .typ = 3, .val = 1 },              .{ .tag = 273, .typ = 4, .val = strip0_off },
        .{ .tag = 277, .typ = 3, .val = 1 },              .{ .tag = 278, .typ = 4, .val = 1 },
        .{ .tag = 279, .typ = 4, .val = @intCast(strip0.len) },
    };
    const second = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 }, .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 }, .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 262, .typ = 3, .val = 1 }, .{ .tag = 273, .typ = 4, .val = strip1_off },
        .{ .tag = 274, .typ = 3, .val = orientation }, .{ .tag = 277, .typ = 3, .val = 1 },
        .{ .tag = 278, .typ = 4, .val = 1 }, .{ .tag = 279, .typ = 4, .val = 2 },
    };
    inline for (.{ .{ ifd0, &first, ifd1 }, .{ ifd1, &second, next1 } }) |d| {
        putU16(buf, d[0], @intCast(d[1].len));
        for (d[1], 0..) |e, i| {
            const at = d[0] + 2 + i * 12;
            putU16(buf, at, e.tag);
            putU16(buf, at + 2, e.typ);
            putU32(buf, at + 4, 1);
            putU32(buf, at + 8, e.val);
        }
        putU32(buf, d[0] + 2 + d[1].len * 12, d[2]);
    }
    @memcpy(buf[strip0_off..strip1_off], strip0);
    buf[strip1_off] = 0x10;
    buf[strip1_off + 1] = 0xf0;
    return buf;
}

/// The finding-18 records on `tag` in IFD `ifd`.
fn conformanceHits(recorder: *const FindingRecorder, ifd: u32, tag: u16) usize {
    var hits: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
        if (std.mem.readInt(u32, f.payload_bytes[0..4], .little) == ifd and std.mem.readInt(u16, f.payload_bytes[16..18], .little) == tag) hits += 1;
    }
    return hits;
}

/// The `conformanceHits` records that carry MetadataFlags.after_stop.
fn afterStopHits(recorder: *const FindingRecorder, ifd: u32, tag: u16) usize {
    var hits: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid) or !f.after_stop) continue;
        if (std.mem.readInt(u32, f.payload_bytes[0..4], .little) == ifd and std.mem.readInt(u16, f.payload_bytes[16..18], .little) == tag) hits += 1;
    }
    return hits;
}

fn validateWithLimits(allocator: std.mem.Allocator, bytes: []const u8, recorder: *FindingRecorder, limits: tiffz.Limits) !void {
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.openWithLimits(allocator, src, limits);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
}

// validate, 2026-11-04 (docs/plan_context/reach-gap.md): after a decode or
// graph stop, the directory rules of every parsed IFD still run. The stopping
// error is unchanged and still the one returned; after a limit, OutOfMemory or
// Bug nothing more runs. Each test pairs the faulted file with a control whose
// IFD 1 is clean, so the stopping error is shown to be the same.
test "IFD-entry rules: a directory fault after a decode stop is still reported, and the stop is unchanged" {
    const allocator = std.testing.allocator;
    const not_zlib = [_]u8{ 0xff, 0xff, 0xff, 0xff };
    var stops: [2]anyerror = undefined;
    for ([_]u16{ 1, 9 }, 0..) |orientation, k| {
        const bytes = try twoIfdFile(allocator, 8, &not_zlib, orientation, 0);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        if (validateRecording(allocator, bytes, &recorder)) |_| return error.TestUnexpectedResult else |err| stops[k] = err;
        try std.testing.expectEqual(@as(usize, if (orientation == 9) 1 else 0), conformanceHits(&recorder, 1, 274));
        try std.testing.expectEqual(conformanceHits(&recorder, 1, 274), afterStopHits(&recorder, 1, 274));
    }
    try std.testing.expectEqual(stops[0], stops[1]);
}

test "IFD-entry rules: after a graph error, the IFDs parsed before it are checked in walk order" {
    const allocator = std.testing.allocator;
    var stops: [2]anyerror = undefined;
    for ([_]u16{ 1, 9 }, 0..) |orientation, k| {
        // IFD 1's next-IFD offset points past the end of the file.
        const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, orientation, 0x7fff_fff0);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        if (validateRecording(allocator, bytes, &recorder)) |_| return error.TestUnexpectedResult else |err| stops[k] = err;
        try std.testing.expectEqual(@as(usize, if (orientation == 9) 1 else 0), conformanceHits(&recorder, 1, 274));
        try std.testing.expectEqual(conformanceHits(&recorder, 1, 274), afterStopHits(&recorder, 1, 274));
    }
    try std.testing.expectEqual(stops[0], stops[1]);
}

test "IFD-entry rules: after a limit stop, the directory rules still run for the IFDs not reached" {
    // validate, 2026-11-05, reversing 2026-11-04: a limit is a claim about
    // tiffz and a corrupt record one about the file, so a limit never hides
    // the records. The limit is still the error returned.
    const allocator = std.testing.allocator;
    for ([_]u16{ 1, 9 }) |orientation| {
        const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, orientation, 0);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        try std.testing.expectError(error.LimitExceededStripCount, validateWithLimits(allocator, bytes, &recorder, .{ .max_strips_or_tiles = 0 }));
        try std.testing.expectEqual(@as(usize, if (orientation == 9) 1 else 0), conformanceHits(&recorder, 1, 274));
        try std.testing.expectEqual(conformanceHits(&recorder, 1, 274), afterStopHits(&recorder, 1, 274));
    }
}

test "IFD-entry rules: a directory fault the walk reaches carries no after_stop flag" {
    // The control for the three tests above: the same file with no stop.
    // IFD 1's Orientation 9 is reported by the walk itself, so its record
    // has MetadataFlags.after_stop clear, and validation still fails
    // Malformed once the walk ends.
    const allocator = std.testing.allocator;
    const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 9, 0);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &recorder));
    try std.testing.expectEqual(@as(usize, 1), conformanceHits(&recorder, 1, 274));
    try std.testing.expectEqual(@as(usize, 0), afterStopHits(&recorder, 1, 274));
    for (recorder.findings.items) |f| try std.testing.expect(!f.after_stop);
}

test "IFD-entry faults: every clean seed validates without a directory-rule finding" {
    const allocator = std.testing.allocator;
    for (ifd_fault_cases) |case| {
        const bytes = try loadFile(allocator, case.seed);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        validateRecording(allocator, bytes, &recorder) catch |err| {
            std.debug.print("seed {s}: {s}\n", .{ case.seed, @errorName(err) });
            return err;
        };
        try std.testing.expectEqual(@as(usize, 0), countConformance(&recorder));
    }
}

test "IFD-entry faults: each campaign case is corrupt at the mutated entry" {
    const allocator = std.testing.allocator;
    for (ifd_fault_cases, 1..) |case, number| {
        const bytes = try loadFile(allocator, case.seed);
        defer allocator.free(bytes);
        try std.testing.expect(bytes[case.offset] != case.new_byte);
        bytes[case.offset] = case.new_byte;

        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const result = validateRecording(allocator, bytes, &recorder);
        std.testing.expectError(error.Malformed, result) catch |err| {
            std.debug.print("case {d} ({s} @ {d}) was not rejected Malformed\n", .{ number, case.seed, case.offset });
            return err;
        };

        var matched = false;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz or f.finding_code != @intFromEnum(case.finding)) continue;
            try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, f.verdict);
            try std.testing.expect(f.offset_is_exact);
            const p = f.payload_bytes;
            const entry_offset = std.mem.readInt(u64, p[8..16], .little);
            try std.testing.expectEqual(@as(?u64, entry_offset), f.byte_offset);
            const tag = std.mem.readInt(u16, p[16..18], .little);
            const hit = switch (case.finding) {
                .ifd_entries_unsorted => blk: {
                    try std.testing.expectEqual(@as(usize, 20), f.payload_len);
                    const prev = std.mem.readInt(u16, p[18..20], .little);
                    // The corrupted entry is this one or the one before it.
                    const in_reach = case.offset + 12 >= entry_offset and case.offset < entry_offset + 12;
                    break :blk in_reach and (tag == case.tag or prev == case.tag);
                },
                .tag_field_invalid => blk: {
                    try std.testing.expectEqual(@as(usize, 38), f.payload_len);
                    const reason = std.mem.readInt(u16, p[18..20], .little);
                    break :blk tag == case.tag and reason == case.reason and
                        case.offset >= entry_offset and case.offset < entry_offset + 12;
                },
                else => unreachable,
            };
            if (hit) matched = true;
        }
        if (!matched) {
            std.debug.print("case {d} ({s} @ {d}): no matching finding; got:\n", .{ number, case.seed, case.offset });
            for (recorder.findings.items) |f| std.debug.print("  source {s} code {d} verdict {s}\n", .{ @tagName(f.source), f.finding_code, @tagName(f.verdict) });
            return error.TestExpectedEqual;
        }
    }
}

// A detected campaign case that a draw shift stopped drawing. The sniper
// checksummed floor fell from 47 to 46 only because this case was no longer
// drawn (validate, 2026-11-04); pinning it means the floor is not the only
// record that it is detected. One bit in the Deflate stream; libtiff reports
// "ZIPDecode: Decoding error at scanline 0".
test "corruption replay: predictor3_deflate_fp32.tif sniper round 378 case 11 is detected" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor3_deflate_fp32.tif");
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(u8, 0x31), bytes[638]);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try validateRecording(allocator, bytes, &recorder);
    bytes[638] = 0x21;
    var mutated = FindingRecorder.init(allocator);
    defer mutated.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &mutated));
}

// ExtraSamples end to end on a real RGBA file: strike.tif is LZW RGB with
// SamplesPerPixel 4 and one associated-alpha ExtraSamples entry (big-endian,
// entry 15 of the IFD at 110206). SamplesPerPixel must be 3 color channels
// plus the ExtraSamples count (TIFF 6.0 p. 32; validate, 2026-11-04), so a
// count of 2 is a count fault on ExtraSamples.
test "ExtraSamples: strike.tif validates clean, and a count that leaves too few color channels is corrupt" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/lzw/strike.tif");
    defer allocator.free(bytes);
    const entry: usize = 110206 + 2 + 15 * 12;
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x52, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01 }, bytes[entry..][0..8]);

    var clean = FindingRecorder.init(allocator);
    defer clean.deinit();
    try validateRecording(allocator, bytes, &clean);
    try std.testing.expectEqual(@as(usize, 0), countConformance(&clean));

    bytes[entry + 7] = 2; // count 2: inline values 1, 0
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &recorder));
    try std.testing.expectEqual(@as(usize, 1), countConformance(&recorder));
    var matched: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
        try std.testing.expectEqual(@as(?u64, entry), f.byte_offset);
        try std.testing.expectEqual(@as(u16, 338), std.mem.readInt(u16, f.payload_bytes[16..18], .little));
        try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, f.payload_bytes[18..20], .little));
        matched += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), matched);
}

// Synthetic KNOWN_DEFECT registry controls for validate (2026-11-04), built
// by tests/fixtures/known_defect/gen.pl from the TIFF 6.0 field definitions.
// The owner admitted two producer patterns in validate's registry: Kodak DCS
// MinSampleValue with one value where SamplesPerPixel is 3, and Canon CR2
// IFD0 BitsPerSample [8, 8, 8] with SamplesPerPixel absent. tiffz's findings
// do not change: each file fails Malformed with exactly these finding-18
// records (IFD index, tag, reason), and the near-matches still fail while
// breaking the registry signature. Since the presence finding (validate,
// 2026-11-05), each file is also pinned to its exact tag_presence_invalid
// records (IFD index, tag, reason): the Canon IFD0 shape has no
// PhotometricInterpretation, as the real CR2 IFD0 does not, and the Kodak
// fixtures carry X/YResolution so they stay focused on MinSampleValue.
const RecordKey = struct { ifd: u32, tag: u16, reason: u16 };
const KnownDefectFixture = struct {
    path: []const u8,
    faults: []const RecordKey,
    presence: []const RecordKey = &.{},
};
const canon_ifd0_photometric = [_]RecordKey{.{ .ifd = 0, .tag = 262, .reason = 1 }};
const known_defect_fixtures = [_]KnownDefectFixture{
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-exemplar.tif", .faults = &.{.{ .ifd = 0, .tag = 280, .reason = 2 }} },
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-near-count2.tif", .faults = &.{.{ .ifd = 0, .tag = 280, .reason = 2 }} },
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-near-spp4.tif", .faults = &.{.{ .ifd = 0, .tag = 280, .reason = 2 }} },
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-near-max-short.tif", .faults = &.{ .{ .ifd = 0, .tag = 280, .reason = 2 }, .{ .ifd = 0, .tag = 281, .reason = 2 } } },
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-exemplar.tif", .faults = &.{.{ .ifd = 0, .tag = 258, .reason = 2 }}, .presence = &canon_ifd0_photometric },
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-near-8-8-16.tif", .faults = &.{.{ .ifd = 0, .tag = 258, .reason = 2 }}, .presence = &canon_ifd0_photometric },
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-near-count2.tif", .faults = &.{.{ .ifd = 0, .tag = 258, .reason = 2 }}, .presence = &canon_ifd0_photometric },
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-near-subifd.tif", .faults = &.{.{ .ifd = 1, .tag = 258, .reason = 2 }}, .presence = &.{.{ .ifd = 1, .tag = 262, .reason = 1 }} },
    // Three YCbCr IFDs, MinSampleValue count 3 in IFD0 and count 1 in IFDs 1 and 2: the
    // signature is per IFD, so only the faulty IFDs are reported.
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-near-one-ifd-sound.tif", .faults = &.{ .{ .ifd = 1, .tag = 280, .reason = 2 }, .{ .ifd = 2, .tag = 280, .reason = 2 } } },
    // Count-rule control: the Canon IFD0 shape with SamplesPerPixel 3 written
    // has no finding 18, only the Photometric presence record (validate,
    // 2026-11-05: it stays a control for the count rule).
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-control-spp-present.tif", .faults = &.{}, .presence = &canon_ifd0_photometric },
};

test "KNOWN_DEFECT controls: each synthetic exemplar, near-match and control fails with exactly its finding-18 and presence records" {
    const allocator = std.testing.allocator;
    for (known_defect_fixtures) |fixture| {
        const bytes = try loadFile(allocator, fixture.path);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const result = validateRecording(allocator, bytes, &recorder);
        std.testing.expectError(error.Malformed, result) catch |err| {
            std.debug.print("{s}: not rejected Malformed\n", .{fixture.path});
            return err;
        };
        const field_invalid = @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid);
        const presence_invalid = @intFromEnum(tiffz.findings.InfoFinding.tag_presence_invalid);
        var got_faults: usize = 0;
        var got_presence: usize = 0;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz) continue;
            if (f.verdict == .corrupt and f.finding_code != field_invalid and f.finding_code != presence_invalid) {
                std.debug.print("{s}: unexpected corrupt finding {d}\n", .{ fixture.path, f.finding_code });
                return error.TestUnexpectedResult;
            }
            if (f.finding_code != field_invalid and f.finding_code != presence_invalid) continue;
            const p = f.payload_bytes;
            // Both payloads open with the IFD index, and carry tag and reason at 16..20.
            const key = RecordKey{
                .ifd = std.mem.readInt(u32, p[0..4], .little),
                .tag = std.mem.readInt(u16, p[16..18], .little),
                .reason = std.mem.readInt(u16, p[18..20], .little),
            };
            const wanted = if (f.finding_code == field_invalid) fixture.faults else fixture.presence;
            var expected = false;
            for (wanted) |want| expected = expected or std.meta.eql(want, key);
            if (!expected) {
                std.debug.print("{s}: unexpected finding {d} ifd {d} tag {d} reason {d}\n", .{ fixture.path, f.finding_code, key.ifd, key.tag, key.reason });
                return error.TestUnexpectedResult;
            }
            if (f.finding_code == field_invalid) got_faults += 1 else got_presence += 1;
        }
        std.testing.expectEqual(fixture.faults.len, got_faults) catch |err| {
            std.debug.print("{s}: {d} finding-18 records, want {d}\n", .{ fixture.path, got_faults, fixture.faults.len });
            return err;
        };
        std.testing.expectEqual(fixture.presence.len, got_presence) catch |err| {
            std.debug.print("{s}: {d} presence records, want {d}\n", .{ fixture.path, got_presence, fixture.presence.len });
            return err;
        };
    }
}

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

// include/tiffz.h and findings.MetadataFlags must name the same bits: each
// Zig flag `name` has `#define TIFFZ_FINDING_NAME UINT32_C(value)` and the
// header has no flag the Zig side lacks.
test "MetadataFlags: every flag is in the C header with the same value, and no other" {
    const allocator = std.testing.allocator;
    const header = try loadFile(allocator, "include/tiffz.h");
    defer allocator.free(header);
    const decls = @typeInfo(tiffz.findings.MetadataFlags).@"struct".decls;
    inline for (decls) |decl| {
        var upper: [64]u8 = undefined;
        const name = std.ascii.upperString(&upper, decl.name);
        var want_buf: [128]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "#define TIFFZ_FINDING_{s} UINT32_C({d})\n", .{ name, @field(tiffz.findings.MetadataFlags, decl.name) });
        if (std.mem.indexOf(u8, header, want) == null) {
            std.debug.print("include/tiffz.h lacks: {s}", .{want});
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(decls.len, std.mem.count(u8, header, "#define TIFFZ_FINDING_"));
}

/// `twoIfdFile`'s IFD 0, then an IFD 1 located only by JPEGInterchangeFormat
/// (Compression 6, tags 513 and 514, no strip or tile arrays), the Exif
/// thumbnail form whose presence check is deferred, with Orientation
/// `orientation` so a finding-18 fault can be planted in it. The thumbnail is
/// a real JPEG (tests/fixtures/ojpeg/ojpeg-source.jpg), since jpegz checks
/// the stream as a whole JPEG.
fn jifThumbnailFile(allocator: std.mem.Allocator, compression: u16, strip0: []const u8, orientation: u16) ![]u8 {
    const jpeg = try loadFile(allocator, "tests/fixtures/ojpeg/ojpeg-source.jpg");
    defer allocator.free(jpeg);
    const ifd0: u32 = 8;
    const ifd1: u32 = ifd0 + 2 + 9 * 12 + 4;
    const strip0_off: u32 = ifd1 + 2 + 9 * 12 + 4;
    const thumb_off: u32 = strip0_off + @as(u32, @intCast(strip0.len));
    const buf = try allocator.alloc(u8, thumb_off + jpeg.len);
    @memset(buf, 0);
    buf[0] = 'I';
    buf[1] = 'I';
    putU16(buf, 2, 42);
    putU32(buf, 4, ifd0);
    const Built = struct { tag: u16, typ: u16, val: u32 };
    const first = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 },              .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },              .{ .tag = 259, .typ = 3, .val = compression },
        .{ .tag = 262, .typ = 3, .val = 1 },              .{ .tag = 273, .typ = 4, .val = strip0_off },
        .{ .tag = 277, .typ = 3, .val = 1 },              .{ .tag = 278, .typ = 4, .val = 1 },
        .{ .tag = 279, .typ = 4, .val = @intCast(strip0.len) },
    };
    const second = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 }, .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 }, .{ .tag = 259, .typ = 3, .val = 6 },
        .{ .tag = 262, .typ = 3, .val = 1 }, .{ .tag = 274, .typ = 3, .val = orientation },
        .{ .tag = 277, .typ = 3, .val = 1 }, .{ .tag = 513, .typ = 4, .val = thumb_off },
        .{ .tag = 514, .typ = 4, .val = @intCast(jpeg.len) },
    };
    inline for (.{ .{ ifd0, &first, ifd1 }, .{ ifd1, &second, @as(u32, 0) } }) |d| {
        putU16(buf, d[0], @intCast(d[1].len));
        for (d[1], 0..) |e, i| {
            const at = d[0] + 2 + i * 12;
            putU16(buf, at, e.tag);
            putU16(buf, at + 2, e.typ);
            putU32(buf, at + 4, 1);
            putU32(buf, at + 8, e.val);
        }
        putU32(buf, d[0] + 2 + d[1].len * 12, d[2]);
    }
    @memcpy(buf[strip0_off..thumb_off], strip0);
    @memcpy(buf[thumb_off..], jpeg);
    return buf;
}

/// Validate `bytes`, recording findings, and copy out the deferred-presence
/// list; returns the validation error, if any.
fn validateDeferred(allocator: std.mem.Allocator, bytes: []const u8, recorder: *FindingRecorder, out: *std.ArrayListUnmanaged(tiffz.ifd_presence.DeferredPresence)) !?anyerror {
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    const outcome: ?anyerror = if (dec.validateAllStripsAndTiles(&ws)) |_| null else |err| err;
    try out.appendSlice(allocator, dec.presenceDeferred());
    return outcome;
}

// validate, 2026-11-07: a deferred presence check is reach, listed per file;
// records from that IFD carry MetadataFlags.presence_deferred, and the
// verdict is the same as for the same fault in a strip-located IFD.
test "presence deferral: a JPEGInterchangeFormat-only IFD is listed as reach and its records are flagged" {
    const allocator = std.testing.allocator;
    const strip = [_]u8{ 0x10, 0xf0 };
    var outcomes: [2]?anyerror = undefined;
    for ([_]u16{ 1, 9 }, 0..) |orientation, k| {
        const bytes = try jifThumbnailFile(allocator, 1, &strip, orientation);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        var list: std.ArrayListUnmanaged(tiffz.ifd_presence.DeferredPresence) = .empty;
        defer list.deinit(allocator);
        outcomes[k] = try validateDeferred(allocator, bytes, &recorder, &list);
        try std.testing.expectEqual(@as(usize, 1), list.items.len);
        try std.testing.expectEqual(@as(u32, 1), list.items[0].ifd_index);
        try std.testing.expectEqual(tiffz.ifd_presence.DeferredReason.jpeg_interchange_format_only, list.items[0].reason);
        try std.testing.expectEqual(@as(usize, if (orientation == 9) 1 else 0), conformanceHits(&recorder, 1, 274));
        for (recorder.findings.items) |f| {
            // Only the planted IFD 1 fault and any jpegz record on its
            // thumbnail stream come from the deferred IFD; it gets no finding
            // 25 (validate, 2026-11-22).
            try std.testing.expect(!(f.source == .tiffz and f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.ojpeg_best_effort)));
            const from_ifd1 = f.source == .jpegz or (f.source == .tiffz and f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid) and
                std.mem.readInt(u32, f.payload_bytes[0..4], .little) == 1);
            try std.testing.expectEqual(from_ifd1, f.presence_deferred);
            try std.testing.expect(!f.after_stop);
        }
    }
    try std.testing.expectEqual(@as(?anyerror, null), outcomes[0]);
    try std.testing.expectEqual(@as(?anyerror, error.Malformed), outcomes[1]);
}

test "presence deferral: the same fault in a strip-located IFD is unflagged, not listed, and the verdict is the same" {
    const allocator = std.testing.allocator;
    const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 9, 0);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    var list: std.ArrayListUnmanaged(tiffz.ifd_presence.DeferredPresence) = .empty;
    defer list.deinit(allocator);
    try std.testing.expectEqual(@as(?anyerror, error.Malformed), try validateDeferred(allocator, bytes, &recorder, &list));
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
    try std.testing.expectEqual(@as(usize, 1), conformanceHits(&recorder, 1, 274));
    for (recorder.findings.items) |f| try std.testing.expect(!f.presence_deferred);
}

test "presence deferral: after a decode stop, the deferred IFD is still listed and its record carries both flags" {
    const allocator = std.testing.allocator;
    const not_zlib = [_]u8{ 0xff, 0xff, 0xff, 0xff };
    const bytes = try jifThumbnailFile(allocator, 8, &not_zlib, 9);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    var list: std.ArrayListUnmanaged(tiffz.ifd_presence.DeferredPresence) = .empty;
    defer list.deinit(allocator);
    try std.testing.expect((try validateDeferred(allocator, bytes, &recorder, &list)) != null);
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqual(@as(u32, 1), list.items[0].ifd_index);
    try std.testing.expectEqual(@as(usize, 1), afterStopHits(&recorder, 1, 274));
    for (recorder.findings.items) |f| {
        if (f.after_stop) try std.testing.expect(f.presence_deferred);
    }
}

// include/tiffz.h and ifd_presence.DeferredReason must name the same values:
// `#define TIFFZ_PRESENCE_DEFERRED_NAME UINT16_C(value)` for each, no other.
test "DeferredReason: every reason is in the C header with the same value, and no other" {
    const allocator = std.testing.allocator;
    const header = try loadFile(allocator, "include/tiffz.h");
    defer allocator.free(header);
    const fields = @typeInfo(tiffz.ifd_presence.DeferredReason).@"enum".fields;
    inline for (fields) |field| {
        var upper: [64]u8 = undefined;
        const name = std.ascii.upperString(&upper, field.name);
        var want_buf: [128]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "#define TIFFZ_PRESENCE_DEFERRED_{s} UINT16_C({d})\n", .{ name, field.value });
        if (std.mem.indexOf(u8, header, want) == null) {
            std.debug.print("include/tiffz.h lacks: {s}", .{want});
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(fields.len, std.mem.count(u8, header, "#define TIFFZ_PRESENCE_DEFERRED_"));
}

/// The finding-23 records `recorder` saw, as (IFD, kind, tag, start, length,
/// file size, entry offset) from their 40-byte payloads.
const ExtentRecord = struct { ifd: u32, kind: u16, tag: u16, start: u64, length: u64, file_size: u64, entry_offset: u64, byte_offset: ?u64 };

fn extentRecords(recorder: *const FindingRecorder, out: []ExtentRecord) []ExtentRecord {
    var n: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.extent_past_eof)) continue;
        std.debug.assert(f.payload_len == tiffz.findings.extent_past_eof_payload_len);
        std.debug.assert(f.verdict == .corrupt and f.offset_is_exact);
        const p = f.payload_bytes;
        out[n] = .{
            .ifd = std.mem.readInt(u32, p[0..4], .little),
            .kind = std.mem.readInt(u16, p[4..6], .little),
            .tag = std.mem.readInt(u16, p[6..8], .little),
            .start = std.mem.readInt(u64, p[8..16], .little),
            .length = std.mem.readInt(u64, p[16..24], .little),
            .file_size = std.mem.readInt(u64, p[24..32], .little),
            .entry_offset = std.mem.readInt(u64, p[32..40], .little),
            .byte_offset = f.byte_offset,
        };
        n += 1;
    }
    return out[0..n];
}

// validate, 2026-11-06 and 2026-11-07 (docs/plan_context/extent-past-eof.md):
// a structure past the end of the file is one corrupt record, then the same
// SourceShortRead stop as before.
test "extent_past_eof: an IFD after the first whose entries run past the end is kind 1, then SourceShortRead" {
    const allocator = std.testing.allocator;
    const whole = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 1, 0);
    defer allocator.free(whole);
    const ifd1: u32 = 8 + 2 + 9 * 12 + 4;
    const cut = whole[0 .. ifd1 + 2 + 5 * 12]; // inside IFD 1's ten entries
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.SourceShortRead, validateRecording(allocator, cut, &recorder));
    var buf: [4]ExtentRecord = undefined;
    const got = extentRecords(&recorder, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(ExtentRecord{ .ifd = 1, .kind = 1, .tag = 0, .start = ifd1, .length = 2 + 10 * 12 + 4, .file_size = cut.len, .entry_offset = std.math.maxInt(u64), .byte_offset = ifd1 }, got[0]);
    // Control: the whole file has no finding 23.
    var clean = FindingRecorder.init(allocator);
    defer clean.deinit();
    try validateRecording(allocator, whole, &clean);
    try std.testing.expectEqual(@as(usize, 0), extentRecords(&clean, &buf).len);
}

test "extent_past_eof: a file that ends inside a next-IFD pointer is kind 1, no longer the end of the chain" {
    const allocator = std.testing.allocator;
    const whole = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 1, 0);
    defer allocator.free(whole);
    // Move IFD 1 to the end of the file and cut its next-IFD pointer.
    const ifd1: u32 = 8 + 2 + 9 * 12 + 4;
    const ifd1_len: usize = 2 + 10 * 12 + 4;
    const moved = try allocator.alloc(u8, whole.len + ifd1_len - 2);
    defer allocator.free(moved);
    @memcpy(moved[0..whole.len], whole);
    @memcpy(moved[whole.len..], whole[ifd1..][0 .. ifd1_len - 2]);
    putU32(moved, 8 + 2 + 9 * 12, @intCast(whole.len)); // IFD 0's next pointer
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.SourceShortRead, validateRecording(allocator, moved, &recorder));
    var buf: [4]ExtentRecord = undefined;
    const got = extentRecords(&recorder, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(@as(u16, 1), got[0].kind);
    try std.testing.expectEqual(@as(u64, whole.len), got[0].start);
    try std.testing.expectEqual(@as(u64, ifd1_len), got[0].length);
    try std.testing.expectEqual(@as(u64, moved.len), got[0].file_size);
}

test "extent_past_eof: a strip past the end of the file is kind 3, anchored on StripOffsets" {
    const allocator = std.testing.allocator;
    const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 1, 0);
    defer allocator.free(bytes);
    // IFD 0's StripByteCounts (entry 8) grows from 2 to 1000.
    const counts_entry: u32 = 8 + 2 + 8 * 12;
    try std.testing.expectEqual(@as(u16, 279), std.mem.readInt(u16, bytes[counts_entry..][0..2], .little));
    putU32(bytes, counts_entry + 8, 1000);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.SourceShortRead, validateRecording(allocator, bytes, &recorder));
    var buf: [4]ExtentRecord = undefined;
    const got = extentRecords(&recorder, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    const offsets_entry: u64 = 8 + 2 + 5 * 12;
    const strip0_off: u64 = 8 + 2 + 9 * 12 + 4 + 2 + 10 * 12 + 4;
    try std.testing.expectEqual(ExtentRecord{ .ifd = 0, .kind = 3, .tag = 273, .start = strip0_off, .length = 1000, .file_size = bytes.len, .entry_offset = offsets_entry, .byte_offset = offsets_entry }, got[0]);
}

test "extent_past_eof: IFD 0 past the end reaches a callback installed at open, then open fails" {
    const allocator = std.testing.allocator;
    const whole = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 1, 0);
    defer allocator.free(whole);
    const cut = whole[0 .. 8 + 2 + 4 * 12]; // inside IFD 0's nine entries
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    var handle = tiffz.source.BufferHandle.init(cut);
    try std.testing.expectError(error.SourceShortRead, tiffz.Decoder.openWithCallback(allocator, tiffz.Source.fromBuffer(&handle), .{}, &FindingRecorder.callback, @ptrCast(&recorder)));
    var buf: [4]ExtentRecord = undefined;
    const got = extentRecords(&recorder, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(ExtentRecord{ .ifd = 0, .kind = 1, .tag = 0, .start = 8, .length = 2 + 9 * 12 + 4, .file_size = cut.len, .entry_offset = std.math.maxInt(u64), .byte_offset = 8 }, got[0]);
    // The plain open fails the same way.
    var plain = tiffz.source.BufferHandle.init(cut);
    try std.testing.expectError(error.SourceShortRead, tiffz.Decoder.open(allocator, tiffz.Source.fromBuffer(&plain)));
}

// JPEG XL strips from tests/fixtures/jpegxl/gen.sh: libjxl's cjxl encodes
// each raster losslessly (djxl returns it exactly), so the formulas below
// are the oracle.
fn jxlGray8(x: usize, y: usize) u8 {
    return @intCast((x * 13 + y * 31) % 256);
}
fn jxlRgb8(x: usize, y: usize, c: usize) u8 {
    return @intCast(switch (c) {
        0 => (x * 20 + y) % 256,
        1 => (y * 40 + x) % 256,
        else => (x * y * 7) % 256,
    });
}
fn jxlGray12(x: usize, y: usize) u16 {
    return @intCast((x * 397 + y * 1021) % 4096);
}

test "Compression 50002 (JPEG XL): 8-bit gray and RGB strips validate and decode to their sources" {
    const allocator = std.testing.allocator;
    {
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray8-16x8.tif");
        defer allocator.free(bytes);
        var dest: [256]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 16 * 8), try validateAndDecodeStrip(allocator, bytes, &dest));
        for (0..8) |y| for (0..16) |x| try std.testing.expectEqual(jxlGray8(x, y), dest[y * 16 + x]);
    }
    {
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/rgb8-12x6.tif");
        defer allocator.free(bytes);
        var dest: [256]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 12 * 6 * 3), try validateAndDecodeStrip(allocator, bytes, &dest));
        for (0..6) |y| for (0..12) |x| for (0..3) |c| try std.testing.expectEqual(jxlRgb8(x, y, c), dest[(y * 12 + x) * 3 + c]);
    }
}

test "Compression 50002 (JPEG XL): a 12-bit strip is packed high bit first, rows on byte boundaries" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray12-10x4.tif");
    defer allocator.free(bytes);
    var dest: [64]u8 = undefined;
    // Ten 12-bit samples are 120 bits, 15 bytes per row.
    try std.testing.expectEqual(@as(usize, 15 * 4), try validateAndDecodeStrip(allocator, bytes, &dest));
    var want: [60]u8 = @splat(0);
    for (0..4) |y| {
        for (0..10) |x| {
            const bit = y * 120 + x * 12;
            const v = jxlGray12(x, y);
            for (0..12) |b| {
                if ((v >> @intCast(11 - b)) & 1 == 1) {
                    const at = bit + b;
                    want[at / 8] |= @as(u8, 0x80) >> @intCast(at % 8);
                }
            }
        }
    }
    try std.testing.expectEqualSlices(u8, &want, dest[0..60]);
}

test "Compression 52546 (DNG 1.7 JPEG XL) decodes the same strip" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray8-16x8.tif");
    defer allocator.free(bytes);
    const at = std.mem.indexOf(u8, bytes, &.{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x52, 0xc3 }) orelse return error.TestUnexpectedResult;
    std.mem.writeInt(u16, bytes[at + 8 ..][0..2], 52546, .little);
    var dest: [256]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 16 * 8), try validateAndDecodeStrip(allocator, bytes, &dest));
    for (0..8) |y| for (0..16) |x| try std.testing.expectEqual(jxlGray8(x, y), dest[y * 16 + x]);
}

test "Compression 50002 (JPEG XL): a cut stream, and a frame that disagrees with the directory, fail" {
    const allocator = std.testing.allocator;
    var dest: [256]u8 = undefined;
    {
        // StripByteCounts shortened by 20: the codestream ends early.
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/rgb8-12x6.tif");
        defer allocator.free(bytes);
        const at = std.mem.indexOf(u8, bytes, &.{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00 }) orelse return error.TestUnexpectedResult;
        const n = std.mem.readInt(u32, bytes[at + 8 ..][0..4], .little);
        std.mem.writeInt(u32, bytes[at + 8 ..][0..4], n - 20, .little);
        try std.testing.expect(std.meta.isError(validateAndDecodeStrip(allocator, bytes, &dest)));
    }
    {
        // BitsPerSample 12 becomes 16: the frame's depth no longer matches.
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray12-10x4.tif");
        defer allocator.free(bytes);
        const at = std.mem.indexOf(u8, bytes, &.{ 0x02, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0c, 0x00 }) orelse return error.TestUnexpectedResult;
        bytes[at + 8] = 16;
        try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
    }
    {
        // ImageWidth 16 becomes 15: the frame is wider than the strip.
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray8-16x8.tif");
        defer allocator.free(bytes);
        const at = std.mem.indexOf(u8, bytes, &.{ 0x00, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00 }) orelse return error.TestUnexpectedResult;
        bytes[at + 8] = 15;
        try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
    }
}

// ---- geokey_invalid (21) and geokey_deviation (24), end to end on gray16_geotiff.tif ----

/// The file offset of IFD 0's GeoKeyDirectory value array, and that entry's
/// own offset, in the little-endian classic GeoTIFF fixture.
const GeoKeys = struct { values: usize, entry: usize, count: usize };

fn geoKeyDirectory(bytes: []const u8) !GeoKeys {
    const ifd: usize = std.mem.readInt(u32, bytes[4..8], .little);
    const n: usize = std.mem.readInt(u16, bytes[ifd..][0..2], .little);
    for (0..n) |i| {
        const e = ifd + 2 + i * 12;
        if (std.mem.readInt(u16, bytes[e..][0..2], .little) != tiffz.tags.geo_key_directory) continue;
        return .{
            .values = std.mem.readInt(u32, bytes[e + 8 ..][0..4], .little),
            .entry = e,
            .count = std.mem.readInt(u32, bytes[e + 4 ..][0..4], .little),
        };
    }
    return error.TestExpectedEqual;
}

fn geoShort(bytes: []u8, keys: GeoKeys, index: usize) *[2]u8 {
    return bytes[keys.values + index * 2 ..][0..2];
}

/// The value index of the key entry with `id` (its KeyID's index).
fn geoKeyIndex(bytes: []u8, keys: GeoKeys, id: u16) !usize {
    const n = std.mem.readInt(u16, geoShort(bytes, keys, 3), .little);
    for (0..n) |k| {
        if (std.mem.readInt(u16, geoShort(bytes, keys, 4 + 4 * k), .little) == id) return 4 + 4 * k;
    }
    return error.TestExpectedEqual;
}

/// One validation's GeoTIFF records (findings 21 and 24, in order) and
/// whether the file failed Malformed.
const GeoRun = struct { records: []const FindingRecorder.Record, malformed: bool };

fn geoRun(allocator: std.mem.Allocator, bytes: []const u8, recorder: *FindingRecorder) !GeoRun {
    var malformed = false;
    validateRecording(allocator, bytes, recorder) catch |err| switch (err) {
        error.Malformed => malformed = true,
        else => return err,
    };
    var n: usize = 0;
    for (recorder.findings.items) |r| {
        if (r.source == .tiffz and (r.finding_code == @intFromEnum(tiffz.findings.InfoFinding.geokey_invalid) or
            r.finding_code == @intFromEnum(tiffz.findings.InfoFinding.geokey_deviation)))
        {
            recorder.findings.items[n] = r;
            n += 1;
        }
    }
    return .{ .records = recorder.findings.items[0..n], .malformed = malformed };
}

fn geoRule(r: FindingRecorder.Record) u16 {
    return std.mem.readInt(u16, r.payload_bytes[18..20], .little);
}

/// A rule-class record: finding 21 with verdict corrupt, or finding 24 with
/// verdict valid, carrying `rule`.
fn expectGeo(r: FindingRecorder.Record, code: tiffz.findings.InfoFinding, rule: u16) !void {
    try std.testing.expectEqual(@as(@TypeOf(r.finding_code), @intCast(@intFromEnum(code))), r.finding_code);
    const verdict: tiffz.findings.Verdict = switch (code) {
        .geokey_invalid => .corrupt,
        .geokey_deviation => .valid,
        else => unreachable,
    };
    try std.testing.expectEqual(verdict, r.verdict);
    try std.testing.expectEqual(@as(usize, tiffz.geokey_check.payload_len), r.payload_len);
    try std.testing.expectEqual(rule, geoRule(r));
}

test "geokey: the GeoTIFF fixture validates with no record" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try validateRecording(allocator, bytes, &recorder);
    try std.testing.expect(!recorder.has(.geokey_invalid));
    try std.testing.expect(!recorder.has(.geokey_deviation));
}

test "geokey: KeyDirectoryVersion 2 is finding 21 rule 10, anchored on the GeoKeyDirectory entry, and fails" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    const keys = try geoKeyDirectory(bytes);
    std.mem.writeInt(u16, geoShort(bytes, keys, 0), 2, .little);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const run = try geoRun(allocator, bytes, &recorder);
    try std.testing.expect(run.malformed);
    try std.testing.expectEqual(@as(usize, 1), run.records.len);
    const r = run.records[0];
    try expectGeo(r, .geokey_invalid, 10);
    try std.testing.expectEqual(@as(?u64, keys.entry), r.byte_offset);
    try std.testing.expectEqual(@as(u16, tiffz.tags.geo_key_directory), std.mem.readInt(u16, r.payload_bytes[16..18], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, r.payload_bytes[24..28], .little));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, r.payload_bytes[28..32], .little));
}

test "geokey: NumberOfKeys one past the entries present is finding 21 rule 13 and fails" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    const keys = try geoKeyDirectory(bytes);
    const present: u16 = @intCast((keys.count - 4) / 4);
    std.mem.writeInt(u16, geoShort(bytes, keys, 3), present + 1, .little);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const run = try geoRun(allocator, bytes, &recorder);
    try std.testing.expect(run.malformed);
    try std.testing.expectEqual(@as(usize, 1), run.records.len);
    try expectGeo(run.records[0], .geokey_invalid, 13);
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, run.records[0].payload_bytes[24..28], .little));
    try std.testing.expectEqual(@as(u32, present + 1), std.mem.readInt(u32, run.records[0].payload_bytes[28..32], .little));
}

test "geokey: two KeyIDs out of order are finding 24 rule 14 on the second key, and the file passes" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    const keys = try geoKeyDirectory(bytes);
    const a = std.mem.readInt(u16, geoShort(bytes, keys, 4), .little);
    const b = std.mem.readInt(u16, geoShort(bytes, keys, 8), .little);
    std.mem.writeInt(u16, geoShort(bytes, keys, 4), b, .little);
    std.mem.writeInt(u16, geoShort(bytes, keys, 8), a, .little);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const run = try geoRun(allocator, bytes, &recorder);
    try std.testing.expect(!run.malformed);
    try std.testing.expectEqual(@as(usize, 1), run.records.len);
    try expectGeo(run.records[0], .geokey_deviation, 14);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, run.records[0].payload_bytes[20..22], .little));
    try std.testing.expectEqual(a, std.mem.readInt(u16, run.records[0].payload_bytes[22..24], .little));
}

test "geokey: a GeoAsciiParams key one byte short of its pipe is finding 24 rule 20 on 34737, and the file passes" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    const keys = try geoKeyDirectory(bytes);
    const k = try geoKeyIndex(bytes, keys, 2049);
    const count = std.mem.readInt(u16, geoShort(bytes, keys, k + 2), .little);
    std.mem.writeInt(u16, geoShort(bytes, keys, k + 2), count - 1, .little);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const run = try geoRun(allocator, bytes, &recorder);
    try std.testing.expect(!run.malformed);
    try std.testing.expectEqual(@as(usize, 1), run.records.len);
    try expectGeo(run.records[0], .geokey_deviation, 20);
    try std.testing.expectEqual(@as(u16, tiffz.tags.geo_ascii_params), std.mem.readInt(u16, run.records[0].payload_bytes[16..18], .little));
    try std.testing.expectEqual(@as(u16, 2049), std.mem.readInt(u16, run.records[0].payload_bytes[22..24], .little));
}

test "geokey: ModelPixelScale and a GeoKeyDirectory without ModelTiepoint are finding 24 rules 1 and 3, and the file passes" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    // A private tag (32768 and up, never a fault) keeps the entries sorted.
    try replaceClassicIfd0Tag(bytes, tiffz.tags.model_tiepoint, tiffz.tags.model_tiepoint + 1);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const run = try geoRun(allocator, bytes, &recorder);
    try std.testing.expect(!run.malformed);
    try std.testing.expectEqual(@as(usize, 2), run.records.len);
    try expectGeo(run.records[0], .geokey_deviation, 1);
    try expectGeo(run.records[1], .geokey_deviation, 3);
    try std.testing.expectEqual(@as(u16, tiffz.tags.model_tiepoint), std.mem.readInt(u16, run.records[1].payload_bytes[32..34], .little));
}

// The key-value rules (30-36) are judged against the edition the directory
// declares (validate, 2026-11-22). The fixture declares GeoTIFF 1.0
// (MinorRevision 0); its keys are 1024 (2, geographic), 1025, 2048 (4326),
// 2049, 2054, 2057 and 2059.

fn geoSetMinorRevision(bytes: []u8, keys: GeoKeys, minor: u16) void {
    std.mem.writeInt(u16, geoShort(bytes, keys, 2), minor, .little);
}

fn geoSetValue(bytes: []u8, keys: GeoKeys, id: u16, value: u16) !void {
    const k = try geoKeyIndex(bytes, keys, id);
    std.mem.writeInt(u16, geoShort(bytes, keys, k + 3), value, .little);
}

test "geokey: GeodeticCRS 2000 is finding 21 rule 31 in a 1.0 directory and fails; in 1.1 it is an EPSG range and passes" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    const keys = try geoKeyDirectory(bytes);
    try geoSetValue(bytes, keys, 2048, 2000);
    {
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const run = try geoRun(allocator, bytes, &recorder);
        try std.testing.expect(run.malformed);
        try std.testing.expectEqual(@as(usize, 1), run.records.len);
        const r = run.records[0];
        try expectGeo(r, .geokey_invalid, 31);
        try std.testing.expectEqual(@as(?u64, keys.entry), r.byte_offset);
        try std.testing.expectEqual(@as(u16, 2048), std.mem.readInt(u16, r.payload_bytes[22..24], .little));
        const k = try geoKeyIndex(bytes, keys, 2048);
        try std.testing.expectEqual(@as(u32, @intCast(k + 3)), std.mem.readInt(u32, r.payload_bytes[24..28], .little));
        try std.testing.expectEqual(@as(u32, 2000), std.mem.readInt(u32, r.payload_bytes[28..32], .little));
    }
    geoSetMinorRevision(bytes, keys, 1);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const run = try geoRun(allocator, bytes, &recorder);
    try std.testing.expect(!run.malformed);
    try std.testing.expectEqual(@as(usize, 0), run.records.len);
}

test "geokey: a user-defined GeodeticCRS without a datum is finding 24 rule 35, and the file passes" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    const keys = try geoKeyDirectory(bytes);
    try geoSetValue(bytes, keys, 2048, 32767);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const run = try geoRun(allocator, bytes, &recorder);
    try std.testing.expect(!run.malformed);
    try std.testing.expectEqual(@as(usize, 1), run.records.len);
    try expectGeo(run.records[0], .geokey_deviation, 35);
    try std.testing.expectEqual(@as(u16, 2048), std.mem.readInt(u16, run.records[0].payload_bytes[22..24], .little));
    try std.testing.expectEqual(@as(u32, 2050), std.mem.readInt(u32, run.records[0].payload_bytes[28..32], .little));
}

test "geokey: no GTModelTypeGeoKey is finding 24 rule 33 in a 1.1 directory only, and the file passes" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/geotiff/gray16_geotiff.tif");
    defer allocator.free(bytes);
    const keys = try geoKeyDirectory(bytes);
    // KeyID 1023 is outside Table E.1 and keeps the keys sorted.
    const k = try geoKeyIndex(bytes, keys, 1024);
    std.mem.writeInt(u16, geoShort(bytes, keys, k), 1023, .little);
    {
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const run = try geoRun(allocator, bytes, &recorder);
        try std.testing.expect(!run.malformed);
        try std.testing.expectEqual(@as(usize, 0), run.records.len);
    }
    geoSetMinorRevision(bytes, keys, 1);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    const run = try geoRun(allocator, bytes, &recorder);
    try std.testing.expect(!run.malformed);
    try std.testing.expectEqual(@as(usize, 1), run.records.len);
    try expectGeo(run.records[0], .geokey_deviation, 33);
    try std.testing.expectEqual(tiffz.geokey_check.none_u16, std.mem.readInt(u16, run.records[0].payload_bytes[20..22], .little));
    try std.testing.expectEqual(@as(u32, 1024), std.mem.readInt(u32, run.records[0].payload_bytes[28..32], .little));
}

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
