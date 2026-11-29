//! Strip and tile decode: read one chunk's extent from its IFD, run the
//! codec dispatch, then reverse the Predictor.

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const header_mod = parser.header;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const Workspace = @import("../workspace.zig").Workspace;
const predictors_mod = @import("../predictors.zig");
const conformance = @import("../ifd_conformance.zig");
const Decoder = @import("../decoder.zig").Decoder;
const report = @import("report.zig");
const ifd_graph = @import("ifd_graph.zig");
const chunk_geometry = @import("chunk_geometry.zig");
const codecs = @import("codecs.zig");
const chunk_extent = @import("chunk_extent.zig");
const stripRowSpan = chunk_extent.stripRowSpan;
const ifd_scalars = @import("ifd_scalars.zig");
const readScalarU32 = ifd_scalars.readScalarU32;
const readScalarU16 = ifd_scalars.readScalarU16;
const ChunkLayout = chunk_geometry.ChunkLayout;

/// Decode one strip into dest. Dispatches on the IFD's
/// Compression tag, then reverses any predictor transform per
/// the Predictor tag (default 1 = no-op). Photometric expansion
/// is the consumer's job (raw decoded bytes are returned here).
pub fn decodeStrip(
    self: *Decoder,
    ifd_index: usize,
    strip_index: u32,
    dest: []u8,
    workspace: *Workspace,
) errors.Error!usize {
    const written = try decodeStripRaw(self, ifd_index, strip_index, dest, workspace);
    try applyPredictorStrip(self, ifd_index, strip_index, dest[0..written]);
    return written;
}

/// Decode one tile into dest. Same compression dispatch as
/// decodeStrip; the only difference is the metadata layer
/// (TileOffsets/TileByteCounts instead of StripOffsets/Counts,
/// fixed-size tiles instead of variable RowsPerStrip). Tiles on
/// the right/bottom image edge may decode to MORE bytes than
/// the in-image portion (encoder pads to a full TileWidth ×
/// TileLength); caller handles the crop during photometric
/// expansion.
pub fn decodeTile(
    self: *Decoder,
    ifd_index: usize,
    tile_index: u32,
    dest: []u8,
    workspace: *Workspace,
) errors.Error!usize {
    const written = try decodeTileRaw(self, ifd_index, tile_index, dest, workspace);
    try applyPredictorTile(self, ifd_index, tile_index, dest[0..written]);
    return written;
}

/// Return the effective photometric interpretation that the
/// caller should pass to photometric-expansion code AFTER
/// strip/tile decode. Mostly mirrors the IFD's PhotometricInterpretation
/// tag, but handles a known codec-side quirk:
///
/// JPEG-in-TIFF (Compression=7) or old-style JPEG (6) with
/// PhotometricInterpretation=YCbCr:
/// jpegz (matching libjpeg-turbo's `JCS_RGB` default) internally
/// converts YCbCr → RGB during decode, so the bytes returned from
/// `decodeStrip` / `decodeTile` are RGB-ordered. Callers must NOT
/// re-apply a YCbCr → RGB transform during photometric expansion.
/// This getter returns `photometric_rgb` for that case.
///
/// All other (compression, photometric) combinations pass the IFD
/// value through unchanged. Errors propagate from the IFD parse if
/// the requested index isn't materializable.
pub fn photometricAfterDecode(self: *Decoder, ifd_index: usize) errors.Error!u16 {
    const dir = try self.ifd(ifd_index);
    const photometric = (try readScalarU16(dir.*, tags.photometric, self.endian)) orelse return error.Malformed;
    const compression = (try readScalarU16(dir.*, tags.compression, self.endian)) orelse tags.compression_none;
    if (tags.decodesYCbCrToRgb(compression) and photometric == tags.photometric_ycbcr) {
        return tags.photometric_rgb;
    }
    return photometric;
}

/// Internal: the codec dispatch without predictor application.
fn decodeStripRaw(
    self: *Decoder,
    ifd_index: usize,
    strip_index: u32,
    dest: []u8,
    workspace: *Workspace,
) errors.Error!usize {
    const dir = try self.ifd(ifd_index);
    const layout = (try chunk_geometry.chunkLayout(self, dir)) orelse return error.Malformed;
    if (layout.kind != .strip) return error.UnsupportedTagType;
    if (strip_index >= layout.count) return error.InvalidArgument;

    const offset = try dir.arrayElementU64(layout.offsets_tag, strip_index, self.endian, self.source);
    const byte_count_u64 = try dir.arrayElementU64(layout.counts_tag, strip_index, self.endian, self.source);
    if (ifd_mod.endsPastFile(self.source, offset, byte_count_u64)) return chunkPastEnd(self, dir, ifd_index, layout, offset, byte_count_u64);
    if (byte_count_u64 > self.limits.max_compressed_strip_bytes) {
        return compressedChunkTooLarge(self, offset, byte_count_u64);
    }
    const byte_count: u32 = @intCast(byte_count_u64);

    // CCITT needs to know the per-chunk row+width. For strips
    // these come from ImageWidth + clamped RowsPerStrip × strip_index.
    const width = (try readScalarU32(dir.*, tags.image_width, self.endian)) orelse return error.Malformed;
    const length = (try readScalarU32(dir.*, tags.image_length, self.endian)) orelse return error.Malformed;
    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    if (samples == 0) return error.Malformed;
    try chunk_geometry.enforceRasterLimits(self, width, length, samples);
    const rps_raw = (try readScalarU32(dir.*, tags.rows_per_strip, self.endian)) orelse length;
    const rps: u32 = if (rps_raw > length) length else rps_raw;
    // Resolve the planar-separate plane band before the row math (see
    // stripRowSpan) — a naive length - strip_index*rps underflows on the
    // 2nd+ plane when StripOffsets spans all sample planes.
    const this_rows: u32 = stripRowSpan(length, rps, strip_index);

    return codecs.decodeBytes(self, dir, .{
        .offset = offset,
        .byte_count = byte_count,
        .width = width,
        .rows = this_rows,
        .ifd_index = ifd_index,
        .index = strip_index,
        .row_start = std.math.mul(u32, strip_index, rps) catch std.math.maxInt(u32),
    }, dest, workspace);
}

/// Internal: codec dispatch for tile layout.
fn decodeTileRaw(
    self: *Decoder,
    ifd_index: usize,
    tile_index: u32,
    dest: []u8,
    workspace: *Workspace,
) errors.Error!usize {
    const dir = try self.ifd(ifd_index);
    const layout = (try chunk_geometry.chunkLayout(self, dir)) orelse return error.Malformed;
    if (layout.kind != .tile) return error.UnsupportedTagType;
    if (tile_index >= layout.count) return error.InvalidArgument;

    const offset = try dir.arrayElementU64(layout.offsets_tag, tile_index, self.endian, self.source);
    const byte_count_u64 = try dir.arrayElementU64(layout.counts_tag, tile_index, self.endian, self.source);
    if (ifd_mod.endsPastFile(self.source, offset, byte_count_u64)) return chunkPastEnd(self, dir, ifd_index, layout, offset, byte_count_u64);
    if (byte_count_u64 > self.limits.max_compressed_strip_bytes) {
        return compressedChunkTooLarge(self, offset, byte_count_u64);
    }
    const byte_count: u32 = @intCast(byte_count_u64);

    const image_width = (try readScalarU32(dir.*, tags.image_width, self.endian)) orelse return error.Malformed;
    const image_length = (try readScalarU32(dir.*, tags.image_length, self.endian)) orelse return error.Malformed;
    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    if (samples == 0) return error.Malformed;
    try chunk_geometry.enforceRasterLimits(self, image_width, image_length, samples);
    const tile_w = (try readScalarU32(dir.*, tags.tile_width, self.endian)) orelse return error.Malformed;
    const tile_h = (try readScalarU32(dir.*, tags.tile_length, self.endian)) orelse return error.Malformed;
    if (tile_w == 0 or tile_h == 0) return error.Malformed;
    if (tile_w > self.limits.max_dim or tile_h > self.limits.max_dim) return error.LimitExceededDimension;

    return codecs.decodeBytes(self, dir, .{
        .offset = offset,
        .byte_count = byte_count,
        .width = tile_w,
        .rows = tile_h,
        .ifd_index = ifd_index,
        .index = tile_index,
        .row_start = std.math.mul(u32, tile_index, tile_h) catch std.math.maxInt(u32),
    }, dest, workspace);
}

/// Finding 23 for chunk `index` of a chunk the walk leaves undecoded: when
/// its declared offset plus byte count runs past the end of the file, emit
/// the record and return SourceShortRead, as decoding it would.
pub fn checkChunkExtent(self: *Decoder, dir: *const Ifd, ifd_index: usize, layout: ChunkLayout, index: u32) errors.Error!void {
    const offset = try dir.arrayElementU64(layout.offsets_tag, index, self.endian, self.source);
    const byte_count = try dir.arrayElementU64(layout.counts_tag, index, self.endian, self.source);
    if (ifd_mod.endsPastFile(self.source, offset, byte_count)) return chunkPastEnd(self, dir, ifd_index, layout, offset, byte_count);
}

/// Finding 23, kind 3: strip or tile `offset` + `byte_count` runs past the
/// end of the file. Emits the record, anchored on the offset array's entry
/// (validate, 2026-11-07), and returns SourceShortRead.
fn chunkPastEnd(self: *Decoder, dir: *const Ifd, ifd_index: usize, layout: ChunkLayout, offset: u64, byte_count: u64) errors.Error {
    const entry = dir.get(layout.offsets_tag) orelse return error.SourceShortRead;
    const entry_index: u32 = @intCast((@intFromPtr(entry) - @intFromPtr(dir.entries.ptr)) / @sizeOf(ifd_mod.Entry));
    const ifd_offset = ifd_graph.ifdFileOffset(self, ifd_index) orelse return error.SourceShortRead;
    report.emitExtentPastEof(self, @intCast(ifd_index), .{
        .kind = .chunk,
        .tag = layout.offsets_tag,
        .start = offset,
        .length = byte_count,
        .file_size = self.source.sizeOf() catch 0,
        .entry_offset = conformance.entryOffset(ifd_offset, entry_index, dir.offset_width),
    });
    return error.SourceShortRead;
}

/// A chunk over the compressed-bytes cap is a limit only when the file
/// holds it; one that runs past the end of the file is SourceShortRead
/// (validate, 2026-11-05: a declared extent past the file is not a limit).
pub fn compressedChunkTooLarge(self: *const Decoder, offset: u64, byte_count: u64) errors.Error {
    if (ifd_mod.endsPastFile(self.source, offset, byte_count)) return error.SourceShortRead;
    return error.LimitExceededCompressedStripBytes;
}

/// Common shared per-IFD metadata that both strip and tile
/// predictors need. Read once per call.
const PredictorMeta = struct {
    predictor: predictors_mod.Predictor,
    samples: u16,
    bps: u16,
    planar: predictors_mod.PlanarConfig,
};

pub fn readPredictorMeta(self: *Decoder, ifd_index: usize, plane_index: u16) errors.Error!?PredictorMeta {
    const dir = try self.ifd(ifd_index);
    const pred_raw = (try readScalarU16(dir.*, tags.predictor, self.endian)) orelse 1;
    if (pred_raw == 1) return null; // no-op fast path

    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    const planar_raw = (try readScalarU16(dir.*, tags.planar_configuration, self.endian)) orelse 1;
    const planar: predictors_mod.PlanarConfig = @enumFromInt(planar_raw);

    // Chunky rows interleave every sample, and both predictors take one
    // width for them: TIFF 6.0 p. 65 ("We require that BitsPerSample be
    // the same for all 3 components") and TN3's single bytesPerSample.
    // Mixed widths there are refused before decoding rather than decoded
    // at the first width (validate, 2026-11-05); ifd_conformance names
    // the fault on Predictor. A planar-separate chunk holds one plane,
    // which "works the same as it does for grayscale data" (p. 65), so
    // it is differenced at its own plane's width.
    var bps: u16 = 8;
    if (dir.get(tags.bits_per_sample)) |bps_entry| {
        var buf: [16]u8 = undefined;
        const stride: usize = bps_entry.field_type.elementBytes();
        const need: usize = stride * @as(usize, bps_entry.count);
        if (need > buf.len) return error.Malformed;
        try dir.readEntryValueCached(tags.bits_per_sample, self.endian, self.source, buf[0..need]);
        bps = header_mod.readU16(buf[0..2], self.endian);
        if (stride == 2) {
            var uniform = true;
            var i: usize = 1;
            while (i < bps_entry.count) : (i += 1) {
                if (header_mod.readU16(buf[i * 2 ..][0..2], self.endian) != bps) uniform = false;
            }
            if (!uniform) {
                if (planar_raw != tags.planar_separate) return error.UnsupportedBitDepth;
                if (plane_index >= bps_entry.count) return error.Malformed;
                bps = header_mod.readU16(buf[@as(usize, plane_index) * 2 ..][0..2], self.endian);
            }
        }
    }

    return .{
        .predictor = predictors_mod.Predictor.fromU16(pred_raw),
        .samples = samples,
        .bps = bps,
        .planar = planar,
    };
}

/// Run the inverse Predictor transform over a just-decoded strip.
fn applyPredictorStrip(self: *Decoder, ifd_index: usize, strip_index: u32, bytes: []u8) errors.Error!void {
    const dir = try self.ifd(ifd_index);
    const meta = (try readPredictorMeta(self, ifd_index, try chunk_geometry.chunkPlane(self, dir, .strip, strip_index))) orelse return;
    const width = (try readScalarU32(dir.*, tags.image_width, self.endian)) orelse return error.Malformed;
    const length = (try readScalarU32(dir.*, tags.image_length, self.endian)) orelse return error.Malformed;
    const rps_raw = (try readScalarU32(dir.*, tags.rows_per_strip, self.endian)) orelse length;
    const rps: u32 = if (rps_raw > length) length else rps_raw;
    // Same planar-separate band reduction as decodeStripRaw (see stripRowSpan).
    const this_rows: u32 = stripRowSpan(length, rps, strip_index);
    try predictors_mod.applyInverse(bytes, meta.predictor, width, this_rows, meta.samples, meta.bps, meta.planar, self.endian, self.allocator);
}

/// Run the inverse Predictor transform over a just-decoded tile.
/// Tile rows = TileLength regardless of image edge — the encoder
/// pads tile data past the image edge to the full tile dimensions,
/// so the predictor reverses across the FULL tile.
fn applyPredictorTile(self: *Decoder, ifd_index: usize, tile_index: u32, bytes: []u8) errors.Error!void {
    const dir = try self.ifd(ifd_index);
    const meta = (try readPredictorMeta(self, ifd_index, try chunk_geometry.chunkPlane(self, dir, .tile, tile_index))) orelse return;
    const tile_w = (try readScalarU32(dir.*, tags.tile_width, self.endian)) orelse return error.Malformed;
    const tile_h = (try readScalarU32(dir.*, tags.tile_length, self.endian)) orelse return error.Malformed;
    try predictors_mod.applyInverse(bytes, meta.predictor, tile_w, tile_h, meta.samples, meta.bps, meta.planar, self.endian, self.allocator);
}
