//! Decode harnesses: whole-fixture RGBA, strip and tile walkers, oracle comparison and strip validation.
//! Shared by the tests/fixture_test/ files that import it.

const std = @import("std");
const tiffz = @import("tiffz");
const ifdScalarU16 = @import("io.zig").ifdScalarU16;
const ifdScalarU32 = @import("io.zig").ifdScalarU32;
const loadFile = @import("io.zig").loadFile;


/// Decode all strips of IFD0, photometric-expand to RGBA, return the
/// fresh allocation. Caller frees.
pub fn decodeFixtureToRgba(allocator: std.mem.Allocator, fixture_path: []const u8) ![]u8 {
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

pub fn decodeStrippedIntoRgba(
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
pub fn decodeStrippedSeparateIntoRgba(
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

pub fn decodeTiledIntoRgba(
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

pub fn assertOracleMatch(allocator: std.mem.Allocator, fixture_path: []const u8, oracle_path: []const u8) !void {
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

/// Decode every strip of `fixture_path` and concatenate the
/// post-codec, post-predictor bytes into a freshly-allocated slice.
/// Caller frees. Used for fixtures whose photometric expansion isn't
/// supported yet (e.g. FP32) but whose post-decode bytes are still
/// meaningfully verifiable.
pub fn decodeStripsFromBytes(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {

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

pub fn decodeAllStripsBytes(allocator: std.mem.Allocator, fixture_path: []const u8) ![]u8 {
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);
    return decodeStripsFromBytes(allocator, bytes);
}

/// Validate a one-strip file, then decode its strip into `dest`.
pub fn validateAndDecodeStrip(allocator: std.mem.Allocator, bytes: []const u8, dest: []u8) !usize {
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
    return dec.decodeStrip(0, 0, dest, &ws);
}
