//! Chunk geometry: which arrays hold an IFD's strips or tiles, the plane a
//! chunk belongs to, the decoded extent each must have, and the raster
//! limits that stop a declared size before a multiply can wrap.

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const Decoder = @import("../decoder.zig").Decoder;
const chunk_extent = @import("chunk_extent.zig");
const ExpectedExtent = chunk_extent.ExpectedExtent;
const ceilDivU32 = chunk_extent.ceilDivU32;
const boundedFinalStripExtent = chunk_extent.boundedFinalStripExtent;
const subsampledYCbCrExtent = chunk_extent.subsampledYCbCrExtent;
const checkedMul = chunk_extent.checkedMul;
const stripRowSpan = chunk_extent.stripRowSpan;
const ifd_scalars = @import("ifd_scalars.zig");
const readYCbCrSubSampling = ifd_scalars.readYCbCrSubSampling;
const readScalarU32 = ifd_scalars.readScalarU32;
const readScalarU16 = ifd_scalars.readScalarU16;

pub const ChunkKind = enum { strip, tile };

pub const ChunkLayout = struct {
    kind: ChunkKind,
    offsets_tag: u16,
    counts_tag: u16,
    count: u32,
    tolerated_tiled_tags: bool,
};

const ChunkShape = struct {
    width: u32,
    rows: u32,
    full_rows: u32,
    chunks_per_plane: usize,
};

/// Resolve one unambiguous chunk layout. Canonical tile arrays always win;
/// the compatibility route requires complete tile geometry, no canonical
/// tile arrays, and both complete strip arrays.
pub fn chunkLayout(self: *Decoder, dir: *const Ifd) errors.Error!?ChunkLayout {
    const tile_offsets = dir.get(tags.tile_offsets);
    const tile_counts = dir.get(tags.tile_byte_counts);
    if (tile_offsets != null or tile_counts != null) {
        const offsets = tile_offsets orelse return error.Malformed;
        const counts = tile_counts orelse return error.Malformed;
        if (offsets.count != counts.count) return error.Malformed;
        if (offsets.count > self.limits.max_strips_or_tiles) return error.LimitExceededStripCount;
        return .{
            .kind = .tile,
            .offsets_tag = tags.tile_offsets,
            .counts_tag = tags.tile_byte_counts,
            .count = @intCast(offsets.count),
            .tolerated_tiled_tags = false,
        };
    }

    const tile_width = dir.get(tags.tile_width);
    const tile_length = dir.get(tags.tile_length);
    const strip_offsets = dir.get(tags.strip_offsets);
    const strip_counts = dir.get(tags.strip_byte_counts);
    if (tile_width != null or tile_length != null) {
        if (tile_width == null or tile_length == null) return error.Malformed;
        const offsets = strip_offsets orelse return error.Malformed;
        const counts = strip_counts orelse return error.Malformed;
        if (offsets.count != counts.count) return error.Malformed;
        if (offsets.count > self.limits.max_strips_or_tiles) return error.LimitExceededStripCount;
        return .{
            .kind = .tile,
            .offsets_tag = tags.strip_offsets,
            .counts_tag = tags.strip_byte_counts,
            .count = @intCast(offsets.count),
            .tolerated_tiled_tags = true,
        };
    }

    if (strip_offsets != null or strip_counts != null) {
        const offsets = strip_offsets orelse return error.Malformed;
        const counts = strip_counts orelse return error.Malformed;
        if (offsets.count != counts.count) return error.Malformed;
        if (offsets.count > self.limits.max_strips_or_tiles) return error.LimitExceededStripCount;
        return .{
            .kind = .strip,
            .offsets_tag = tags.strip_offsets,
            .counts_tag = tags.strip_byte_counts,
            .count = @intCast(offsets.count),
            .tolerated_tiled_tags = false,
        };
    }
    return null;
}

pub fn chunkFileOffset(self: *Decoder, dir: *const Ifd, layout: ChunkLayout, chunk_index: u32) ?u64 {
    return dir.arrayElementU64(layout.offsets_tag, chunk_index, self.endian, self.source) catch null;
}

/// The plane a chunk belongs to. Planar-separate chunks are stored plane
/// by plane, each plane a full set of strips or tiles (TIFF 6.0 pp. 38
/// and 68); chunky data is one plane. The geometry is the same that
/// stripRowSpan and the decoded-extent check use.
pub fn chunkPlane(self: *Decoder, dir: *const Ifd, kind: ChunkKind, chunk_index: u32) errors.Error!u16 {
    const planar_raw = (try readScalarU16(dir.*, tags.planar_configuration, self.endian)) orelse 1;
    if (planar_raw != tags.planar_separate) return 0;
    const image_width = (try readScalarU32(dir.*, tags.image_width, self.endian)) orelse return error.Malformed;
    const image_length = (try readScalarU32(dir.*, tags.image_length, self.endian)) orelse return error.Malformed;
    const per_plane: u32 = switch (kind) {
        .strip => blk: {
            const rps_raw = (try readScalarU32(dir.*, tags.rows_per_strip, self.endian)) orelse image_length;
            break :blk try ceilDivU32(image_length, @min(rps_raw, image_length));
        },
        .tile => blk: {
            const tile_w = (try readScalarU32(dir.*, tags.tile_width, self.endian)) orelse return error.Malformed;
            const tile_h = (try readScalarU32(dir.*, tags.tile_length, self.endian)) orelse return error.Malformed;
            const across = try ceilDivU32(image_width, tile_w);
            const down = try ceilDivU32(image_length, tile_h);
            break :blk std.math.mul(u32, across, down) catch return error.Malformed;
        },
    };
    if (per_plane == 0) return error.Malformed;
    return std.math.cast(u16, chunk_index / per_plane) orelse error.Malformed;
}

/// Derive the exact byte extent of one decoded strip/tile from its IFD
/// layout. This makes a successful codec terminator insufficient: every
/// chunk must also account for all pixels the directory declares.
pub fn expectedChunkBytes(
    self: *Decoder,
    dir: *const Ifd,
    kind: ChunkKind,
    chunk_index: u32,
    chunk_count: u64,
) errors.Error!ExpectedExtent {
    const image_width = (try readScalarU32(dir.*, tags.image_width, self.endian)) orelse return error.Malformed;
    const image_length = (try readScalarU32(dir.*, tags.image_length, self.endian)) orelse return error.Malformed;
    if (image_width == 0 or image_length == 0) return error.Malformed;

    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    if (samples == 0) return error.Malformed;
    try enforceRasterLimits(self, image_width, image_length, samples);
    const planar_raw = (try readScalarU16(dir.*, tags.planar_configuration, self.endian)) orelse tags.planar_chunky;
    const planar = switch (planar_raw) {
        tags.planar_chunky, tags.planar_separate => planar_raw,
        else => return error.Malformed,
    };

    const shape: ChunkShape = switch (kind) {
        .strip => blk: {
            const rps_raw = (try readScalarU32(dir.*, tags.rows_per_strip, self.endian)) orelse image_length;
            if (rps_raw == 0) return error.Malformed;
            const rows_per_strip: u32 = @min(rps_raw, image_length);
            const strips_per_plane = try ceilDivU32(image_length, rows_per_strip);
            const strip_in_plane = chunk_index % strips_per_plane;
            const first_row = strip_in_plane * rows_per_strip;
            break :blk .{
                .width = image_width,
                .rows = @min(rows_per_strip, image_length - first_row),
                .full_rows = rows_per_strip,
                .chunks_per_plane = strips_per_plane,
            };
        },
        .tile => blk: {
            const tile_width = (try readScalarU32(dir.*, tags.tile_width, self.endian)) orelse return error.Malformed;
            const tile_length = (try readScalarU32(dir.*, tags.tile_length, self.endian)) orelse return error.Malformed;
            if (tile_width == 0 or tile_length == 0) return error.Malformed;
            if (tile_width > self.limits.max_dim or tile_length > self.limits.max_dim) return error.LimitExceededDimension;
            const tiles_across = try ceilDivU32(image_width, tile_width);
            const tiles_down = try ceilDivU32(image_length, tile_length);
            break :blk .{
                .width = tile_width,
                .rows = tile_length,
                .full_rows = tile_length,
                .chunks_per_plane = try checkedMul(@as(usize, tiles_across), @as(usize, tiles_down)),
            };
        },
    };

    const planes: usize = if (planar == tags.planar_separate) samples else 1;
    const expected_chunk_count = try checkedMul(shape.chunks_per_plane, planes);
    if (chunk_count != @as(u64, expected_chunk_count) or @as(usize, chunk_index) >= expected_chunk_count) {
        return error.Malformed;
    }
    const plane_index: u16 = if (planar == tags.planar_separate)
        @intCast(@as(usize, chunk_index) / shape.chunks_per_plane)
    else
        0;
    const bits_per_pixel = try bitsPerPixel(self, dir, samples, planar, plane_index);

    // TIFF 6.0 §21: chunky YCbCr with chroma subsampling stores H×V-pixel
    // data units of (H·V luma + 1 Cb + 1 Cr) samples, not one full sample
    // set per pixel, so the flat per-row model below over-counts by the
    // subsample ratio. JPEG-in-TIFF (7) and old-style JPEG (6) are excluded:
    // jpegz returns upsampled RGB, which the flat model already sizes correctly.
    if (planar == tags.planar_chunky and samples == 3 and bits_per_pixel == 24) {
        const photometric = (try readScalarU16(dir.*, tags.photometric, self.endian)) orelse 0;
        const compression = (try readScalarU16(dir.*, tags.compression, self.endian)) orelse tags.compression_none;
        if (photometric == tags.photometric_ycbcr and !tags.decodesYCbCrToRgb(compression)) {
            const sub = try readYCbCrSubSampling(dir.*, self.endian);
            if (sub[0] > 1 or sub[1] > 1) {
                return subsampledYCbCrExtent(
                    @as(usize, shape.width),
                    @as(usize, shape.rows),
                    @as(usize, shape.full_rows),
                    @as(usize, sub[0]),
                    @as(usize, sub[1]),
                    1,
                    self.limits.max_decompressed_strip_bytes,
                );
            }
        }
    }

    const bits_per_row = try checkedMul(@as(usize, shape.width), bits_per_pixel);
    const bytes_per_row = bits_per_row / 8 + @intFromBool(bits_per_row % 8 != 0);
    return boundedFinalStripExtent(
        bytes_per_row,
        @as(usize, shape.rows),
        if (kind == .strip) @as(usize, shape.full_rows) else @as(usize, shape.rows),
        self.limits.max_decompressed_strip_bytes,
    );
}

/// Read per-sample bit depths without allocating. TIFF permits either a
/// uniform scalar or one SHORT per sample; planar-separate chunks use the
/// depth of their own plane while chunky chunks sum all sample depths.
fn bitsPerPixel(
    self: *Decoder,
    dir: *const Ifd,
    samples: u16,
    planar: u16,
    plane_index: u16,
) errors.Error!usize {
    const bps_entry = dir.get(tags.bits_per_sample) orelse {
        return if (planar == tags.planar_separate) 1 else @as(usize, samples);
    };
    if (bps_entry.field_type != .short) return error.UnsupportedTagType;
    if (bps_entry.count != 1 and bps_entry.count != samples) return error.Malformed;

    const valueAt = struct {
        fn read(decoder: *Decoder, directory: *const Ifd, index: u16) errors.Error!usize {
            const value = try directory.arrayElementU64(tags.bits_per_sample, index, decoder.endian, decoder.source);
            if (value == 0 or value > std.math.maxInt(usize)) return error.Malformed;
            return @intCast(value);
        }
    }.read;

    if (planar == tags.planar_separate) {
        const bps_index: u16 = if (bps_entry.count == 1) 0 else plane_index;
        return valueAt(self, dir, bps_index);
    }

    var total: usize = 0;
    var sample_index: u16 = 0;
    while (sample_index < samples) : (sample_index += 1) {
        const bps_index: u16 = if (bps_entry.count == 1) 0 else sample_index;
        const value = try valueAt(self, dir, bps_index);
        if (value > std.math.maxInt(usize) - total) return error.Malformed;
        total += value;
    }
    return total;
}

/// The one BitsPerSample every sample shares, for a codec whose output has
/// a single depth (a JPEG frame has one precision). Absent means 1 (TIFF
/// 6.0 p. 29). Mixed depths are UnsupportedBitDepth, and a depth above 16
/// cannot hold a JPEG sample, so it is UnsupportedBitDepth too.
pub fn uniformBitsPerSample(self: *Decoder, dir: *const Ifd, samples: u16) errors.Error!u16 {
    const entry = dir.get(tags.bits_per_sample) orelse return 1;
    if (entry.field_type != .short) return error.UnsupportedTagType;
    if (entry.count != 1 and entry.count != samples) return error.Malformed;
    const first = try dir.arrayElementU64(tags.bits_per_sample, 0, self.endian, self.source);
    var index: u16 = 1;
    while (index < entry.count) : (index += 1) {
        if (try dir.arrayElementU64(tags.bits_per_sample, index, self.endian, self.source) != first) {
            return error.UnsupportedBitDepth;
        }
    }
    if (first == 0) return error.Malformed;
    if (first > 16) return error.UnsupportedBitDepth;
    return @intCast(first);
}

/// Stop a declared width, height, or sample count before a later
/// multiply can wrap. `max_dim` and `max_total_samples` are inclusive caps.
pub fn enforceRasterLimits(self: *Decoder, width: u32, length: u32, samples: u16) errors.Error!void {
    if (width == 0 or length == 0 or samples == 0) return error.Malformed;
    if (width > self.limits.max_dim or length > self.limits.max_dim) return error.LimitExceededDimension;
    const width_u: u64 = width;
    const length_u: u64 = length;
    if (length_u > std.math.maxInt(u64) / width_u) return error.LimitExceededTotalSamples;
    const area = width_u * length_u;
    const samples_u: u64 = samples;
    if (samples_u > std.math.maxInt(u64) / area) return error.LimitExceededTotalSamples;
    if (area * samples_u > self.limits.max_total_samples) return error.LimitExceededTotalSamples;
}
