//! Compression dispatch: which codes tiffz decodes, how FillOrder 2 applies
//! to each, and one decode per codec into a chunk's destination.

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const lzwz = @import("lzwz");
const Workspace = @import("../workspace.zig").Workspace;
const compressions_none = @import("../compressions/none.zig");
const compressions_packbits = @import("../compressions/packbits.zig");
const compressions_next = @import("../compressions/next.zig");
const compressions_thunderscan = @import("../compressions/thunderscan.zig");
const compressions_sgilog = @import("../compressions/sgilog.zig");
const compressions_deflate = @import("../compressions/deflate.zig");
const compressions_ccitt_t4 = @import("../compressions/ccitt_t4.zig");
const compressions_ccitt_t6 = @import("../compressions/ccitt_t6.zig");
const compressions_zstd = @import("../compressions/zstd.zig");
const compressions_lzma = @import("../compressions/lzma.zig");
const compressions_webp = @import("../compressions/webp.zig");
const compressions_lerc = @import("../compressions/lerc.zig");
const Decoder = @import("../decoder.zig").Decoder;
const report = @import("report.zig");
const walk = @import("walk.zig");
const chunk_geometry = @import("chunk_geometry.zig");
const chunk_decode = @import("chunk_decode.zig");
const codec_jpeg = @import("codec_jpeg.zig");
const ojpeg = @import("ojpeg.zig");
const ifd_scalars = @import("ifd_scalars.zig");
const readScalarU32 = ifd_scalars.readScalarU32;
const readScalarU16 = ifd_scalars.readScalarU16;
const readTwoU32 = ifd_scalars.readTwoU32;

/// Per-chunk extent for the shared codec dispatch.
pub const ChunkExtent = struct {
    offset: u64,
    byte_count: u32,
    /// Pixel width per scan-line — for strip this is ImageWidth;
    /// for tile this is TileWidth. Only used by CCITT.
    width: u32,
    /// Number of scan-lines in this chunk — for strip this is the
    /// clamped RowsPerStrip; for tile this is TileLength. Only
    /// used by CCITT.
    rows: u32,
    /// The IFD, the strip or tile, and its first row in the image (strips)
    /// or in the column of stacked tiles (tiles). Only used by old-style
    /// JPEG, whose chunks are row bands of one decode.
    ifd_index: usize = 0,
    index: u32 = 0,
    row_start: u32 = 0,
};

/// Single source of truth for which Compression codes tiffz decodes.
/// Drives BOTH the `decodeBytes` dispatch guard below AND the walk's
/// code-16 partial-coverage skip (`unsupported_compression_skipped`), so
/// the two can never classify a code differently. Old-style JPEG (6) is
/// read best-effort, as libtiff reads it (owner 2026-11-07: "do
/// Compression 6. Overriding that 'do not reopen'").
pub const supported_compressions = [_]u16{
    tags.compression_none,
    tags.compression_jpeg_old,
    tags.compression_ccitt_rle,
    tags.compression_next,
    tags.compression_thunderscan,
    tags.compression_sgilog,
    tags.compression_sgilog24,
    tags.compression_ccitt_t4,
    tags.compression_ccitt_t6,
    tags.compression_lzw,
    tags.compression_jpeg,
    tags.compression_deflate,
    tags.compression_deflate_adobe,
    tags.compression_packbits,
    tags.compression_zstd,
    tags.compression_lzma,
    tags.compression_webp,
    tags.compression_lerc,
    tags.compression_dng_lossy_jpeg,
    tags.compression_jpegxl,
    tags.compression_dng_jpegxl,
};

/// True iff `decodeBytes` has a real codec for this Compression code.
/// Doc-search terms: unsupported compression, OJPEG, coverage skip.
pub fn compressionSupported(comp: u16) bool {
    inline for (supported_compressions) |c| {
        if (comp == c) return true;
    }
    return false;
}

/// What FillOrder 2 means for a supported codec's coded bytes, as libtiff
/// 4.7.2 reads them: it bit-reverses every raw strip or tile before the
/// codec unless the codec sets TIFF_NOBITREV (tif_fax3.c, tif_jpeg.c,
/// tif_jbig.c). Uncompressed data is reversed too.
pub const FillOrderHandling = enum {
    /// The coded bytes are bit-reversed before the codec runs.
    reverse_coded_bytes,
    /// The CCITT decoders read FillOrder themselves.
    codec_reads_fill_order,
    /// Byte-oriented JPEG marker streams are never reversed. libtiff's
    /// old-style JPEG reader reads the file itself, outside the reversal.
    /// libtiff has no JPEG XL codec; a reversed marker stream cannot
    /// decode, so it is treated as JPEG.
    never_reversed,
};

pub fn fillOrderHandling(comp: u16) ?FillOrderHandling {
    return switch (comp) {
        tags.compression_none,
        tags.compression_packbits,
        tags.compression_lzw,
        tags.compression_deflate,
        tags.compression_deflate_adobe,
        tags.compression_zstd,
        tags.compression_lzma,
        tags.compression_webp,
        tags.compression_lerc,
        tags.compression_sgilog,
        tags.compression_sgilog24,
        tags.compression_next,
        tags.compression_thunderscan,
        => .reverse_coded_bytes,
        tags.compression_ccitt_rle,
        tags.compression_ccitt_t4,
        tags.compression_ccitt_t6,
        => .codec_reads_fill_order,
        tags.compression_jpeg_old,
        tags.compression_jpeg,
        tags.compression_dng_lossy_jpeg,
        tags.compression_jpegxl,
        tags.compression_dng_jpegxl,
        => .never_reversed,
        else => null,
    };
}

comptime {
    for (supported_compressions) |c| {
        if (fillOrderHandling(c) == null) @compileError(std.fmt.comptimePrint("Compression {d} is supported but has no FillOrder handling", .{c}));
    }
}

/// Under FillOrder 2, reverse the bits of each coded byte for a codec that
/// libtiff reverses for. Any other FillOrder value, or an entry that does
/// not read as one SHORT, reads as 1, as libtiff reads it (the tag is
/// refused and the default stands); the entry itself is a finding 18
/// fault, reported by the directory rules rather than by the decode.
pub fn applyFillOrder(self: *Decoder, dir: *const Ifd, comp: u16, coded: []u8) errors.Error!void {
    if (fillOrderHandling(comp) != .reverse_coded_bytes) return;
    const fill = readScalarU16(dir.*, tags.fill_order, self.endian) catch null;
    if ((fill orelse 1) != 2) return;
    for (coded) |*b| b.* = @bitReverse(b.*);
}

/// Shared codec dispatch. Reads Compression from dir, then dispatches to
/// the matching codec. The ChunkExtent carries the per-chunk row/width.
pub fn decodeBytes(
    self: *Decoder,
    dir: *const Ifd,
    ext: ChunkExtent,
    dest: []u8,
    workspace: *Workspace,
) errors.Error!usize {
    const comp = (try readScalarU16(dir.*, tags.compression, self.endian)) orelse 1;

    if (ext.byte_count > self.limits.max_compressed_strip_bytes) {
        return chunk_decode.compressedChunkTooLarge(self, ext.offset, ext.byte_count);
    }

    // Predicate/dispatch agreement guard: if `supported_compressions`
    // claims support the switch below MUST have an arm, and vice versa.
    // A code missing from the list never reaches its arm (loud
    // UnsupportedCompression from a codec's own fixture test); a listed
    // code with no arm falls to the `else` (same loud error). Either
    // drift direction fails a committed test rather than silently
    // widening the walk's code-16 skip.
    if (!compressionSupported(comp)) return error.UnsupportedCompression;

    return switch (comp) {
        tags.compression_none => decodeNone(self, dir, comp, ext, dest),
        // PackBits: read compressed strip bytes into workspace scratch,
        // then expand into dest.
        tags.compression_packbits => capped(self, try compressions_packbits.decode(try scratchCoded(self, dir, comp, ext, workspace), dest)),
        // LZW is delegated to the shared, profile-configured core. This
        // wrapper owns only TIFF's legacy-warning and public error
        // vocabulary; it contains no bit or dictionary logic.
        tags.compression_lzw => capped(self, try decodeLzw(self, try scratchCoded(self, dir, comp, ext, workspace), dest)),
        tags.compression_ccitt_t6 => decodeCcittT6(self, dir, comp, ext, dest, workspace),
        tags.compression_ccitt_t4 => decodeCcittT4(self, dir, comp, ext, dest, workspace),
        tags.compression_sgilog, tags.compression_sgilog24 => decodeSgiLog(self, dir, comp, ext, dest, workspace),
        tags.compression_next, tags.compression_thunderscan => decodeNextOrThunderScan(self, dir, comp, ext, dest, workspace),
        tags.compression_ccitt_rle => decodeCcittRle(self, dir, comp, ext, dest, workspace),
        // Deflate / AdobeDeflate (compression=8 / 32946): zlib-framed
        // stream. Both codes mean the same on-disk format per TIFF
        // Technical Note 2; AdobeDeflate is just a separate registration.
        tags.compression_deflate, tags.compression_deflate_adobe => capped(self, try compressions_deflate.decode(try scratchCoded(self, dir, comp, ext, workspace), dest)),
        // ZSTD-in-TIFF (Compression=50000, GDAL/libtiff extension). Each
        // strip/tile is an independent ZSTD frame.
        tags.compression_zstd => capped(self, try compressions_zstd.decode(try scratchCoded(self, dir, comp, ext, workspace), dest)),
        // LZMA2 in the .xz container (Compression=34925, libtiff
        // tif_lzma.c). Each strip/tile is one complete .xz stream;
        // liblzma may use at most max_codec_scratch bytes.
        tags.compression_lzma => capped(self, try compressions_lzma.decode(try scratchCoded(self, dir, comp, ext, workspace), dest, self.limits.max_codec_scratch)),
        tags.compression_webp => decodeWebp(self, dir, comp, ext, dest, workspace),
        tags.compression_lerc => decodeLerc(self, dir, comp, ext, dest, workspace),
        tags.compression_jpeg, tags.compression_dng_lossy_jpeg => codec_jpeg.decodeJpeg(self, dir, comp, ext, dest, workspace),
        tags.compression_jpeg_old => ojpeg.decodeOjpegChunk(self, dir, ext, dest),
        tags.compression_jpegxl, tags.compression_dng_jpegxl => codec_jpeg.decodeJpegXl(self, dir, comp, ext, dest, workspace),
        else => error.UnsupportedCompression,
    };
}

/// The chunk's coded bytes, read into `buf` (exactly `ext.byte_count`
/// long) with FillOrder 2 undone for a codec libtiff reverses for.
fn readCoded(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, buf: []u8) errors.Error![]u8 {
    const got = self.source.readAt(buf, ext.offset) catch |err| return parser.source.preserveReadError(err);
    if (got < ext.byte_count) return error.SourceShortRead;
    try applyFillOrder(self, dir, comp, buf[0..ext.byte_count]);
    return buf[0..ext.byte_count];
}

/// `readCoded` into the workspace's scratch buffer.
pub fn scratchCoded(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, workspace: *Workspace) errors.Error![]u8 {
    const buf = workspace.ensureScratch(ext.byte_count) catch return error.OutOfMemory;
    return readCoded(self, dir, comp, ext, buf);
}

/// A codec's decoded length, refused past `max_decompressed_strip_bytes`.
pub fn capped(self: *const Decoder, written: usize) errors.Error!usize {
    if (written > self.limits.max_decompressed_strip_bytes) {
        return error.LimitExceededDecompressedStripBytes;
    }
    return written;
}

fn decodeNone(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8) errors.Error!usize {
    if (ext.byte_count > self.limits.max_decompressed_strip_bytes) {
        return error.LimitExceededDecompressedStripBytes;
    }
    const written = try compressions_none.decode(self.source, ext.offset, ext.byte_count, dest);
    try applyFillOrder(self, dir, comp, dest[0..written]);
    return written;
}

/// FillOrder for a CCITT decoder, which reads it itself (default 1,
/// MSB-first). Any value but 1 or 2 is Malformed.
fn ccittFillOrder(comptime FillOrder: type, self: *Decoder, dir: *const Ifd) errors.Error!FillOrder {
    const fill_raw = (try readScalarU16(dir.*, tags.fill_order, self.endian)) orelse 1;
    return switch (fill_raw) {
        1 => .msb_first,
        2 => .lsb_first,
        else => error.Malformed,
    };
}

/// CCITT G4 / T.6 2D modified-modified-Huffman. T6Options bit 1 =
/// uncompressed mode (deferred). FillOrder same as T.4.
fn decodeCcittT6(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const t6_opts: u32 = (try readScalarU32(dir.*, tags.t6_options, self.endian)) orelse 0;
    if ((t6_opts & 0x2) != 0) return error.UnsupportedCompression;
    const fill = try ccittFillOrder(compressions_ccitt_t6.FillOrder, self, dir);
    const scratch = try scratchCoded(self, dir, comp, ext, workspace);

    var rows_done: u32 = 0;
    const written = compressions_ccitt_t6.decode(
        self.allocator,
        scratch,
        dest,
        ext.width,
        ext.rows,
        fill,
        &rows_done,
    ) catch |e| {
        if (e == error.EndOfFacsimileBlock) self.facsimile_rows = rows_done;
        return e;
    };
    return capped(self, written);
}

/// CCITT G3 (T.4) 1D modified Huffman. Read T4Options (default 0 = 1D
/// non-byte-aligned) and FillOrder (default 1 = MSB-first). 2D and
/// uncompressed-mode bits rejected.
fn decodeCcittT4(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const t4_opts: u32 = (try readScalarU32(dir.*, tags.t4_options, self.endian)) orelse 0;
    if ((t4_opts & 0x1) != 0) return error.UnsupportedCompression;
    if ((t4_opts & 0x2) != 0) return error.UnsupportedCompression;
    const eol_byte_align: bool = (t4_opts & 0x4) != 0;
    const fill = try ccittFillOrder(compressions_ccitt_t4.FillOrder, self, dir);
    const scratch = try scratchCoded(self, dir, comp, ext, workspace);
    return capped(self, try compressions_ccitt_t4.decode(
        scratch,
        dest,
        ext.width,
        ext.rows,
        fill,
        eol_byte_align,
    ));
}

/// CCITT modified Huffman (Compression 2, TIFF 6.0 section 10): T.4
/// one-dimensional codes, no EOL, rows byte-aligned. It has no options
/// tag; FillOrder applies as for Compression 3.
fn decodeCcittRle(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const fill = try ccittFillOrder(compressions_ccitt_t4.FillOrder, self, dir);
    const scratch = try scratchCoded(self, dir, comp, ext, workspace);
    return capped(self, try compressions_ccitt_t4.decodeModifiedHuffman(scratch, dest, ext.width, ext.rows, fill));
}

/// SGILog (34676) and SGILog24 (34677) decoded to the 16-bit signed
/// samples the directory declares: LogL with one sample (34676 only) or
/// LogLuv with three, chunky. Other layouts (a float or 8-bit RGB
/// reading, or planes) are not decoded.
fn decodeSgiLog(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const photo = (try readScalarU16(dir.*, tags.photometric, self.endian)) orelse return error.Malformed;
    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    const planar = (try readScalarU16(dir.*, tags.planar_configuration, self.endian)) orelse tags.planar_chunky;
    const kind: compressions_sgilog.Kind = if (comp == tags.compression_sgilog and photo == tags.photometric_log_l and samples == 1)
        .log_l
    else if (photo == tags.photometric_log_luv and samples == 3)
        if (comp == tags.compression_sgilog24) .log_luv24 else .log_luv
    else
        return error.UnsupportedCompression;
    if (planar != tags.planar_chunky) return error.UnsupportedCompression;
    if ((try chunk_geometry.uniformBitsPerSample(self, dir, samples)) != 16) return error.UnsupportedBitDepth;
    const format_entry = dir.get(tags.sample_format) orelse return error.UnsupportedBitDepth;
    var index: u16 = 0;
    while (index < format_entry.count) : (index += 1) {
        const format = try dir.arrayElementU64(tags.sample_format, index, self.endian, self.source);
        if (format != 2) return error.UnsupportedBitDepth;
    }
    const scratch = try scratchCoded(self, dir, comp, ext, workspace);
    return capped(self, try compressions_sgilog.decode(scratch, dest, ext.width, ext.rows, kind, self.endian));
}

/// NeXT (32766) and ThunderScan (32809): one-sample gray at a single
/// depth each, 2 and 4 bits. Neither has a published specification; see
/// the codec modules.
fn decodeNextOrThunderScan(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const depth: u16 = if (comp == tags.compression_next) 2 else 4;
    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    if (samples != 1 or (try chunk_geometry.uniformBitsPerSample(self, dir, samples)) != depth) {
        return error.UnsupportedBitDepth;
    }
    const scratch = try scratchCoded(self, dir, comp, ext, workspace);
    return capped(self, try (if (comp == tags.compression_next)
        compressions_next.decode(scratch, dest, ext.width, ext.rows)
    else
        compressions_thunderscan.decode(scratch, dest, ext.width, ext.rows)));
}

/// WebP (Compression=50001, libtiff tif_webp.c): one WebP file per strip
/// or tile, sized to it, over an 8-bit unsigned chunky raster of 3 or 4
/// samples. libtiff refuses any other raster, so tiffz has no specified
/// decode for it.
fn decodeWebp(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    const planar = (try readScalarU16(dir.*, tags.planar_configuration, self.endian)) orelse tags.planar_chunky;
    if (planar != tags.planar_chunky) return error.Malformed;
    const bps = try chunk_geometry.uniformBitsPerSample(self, dir, samples);
    if (bps != 8) return error.Malformed;
    if (dir.get(tags.sample_format) != null) {
        const format = try dir.arrayElementU64(tags.sample_format, 0, self.endian, self.source);
        if (format != 1) return error.Malformed;
    }
    const scratch = try scratchCoded(self, dir, comp, ext, workspace);
    return capped(self, try compressions_webp.decode(scratch, dest, ext.width, ext.rows, samples));
}

/// LERC-in-TIFF (Compression=34887, Esri / GDAL / libtiff extension).
/// LercParameters (tag 50674) is REQUIRED and strictly validated: two u32
/// values [codec_version, add_compression]. add_compression ∈ {0=none,
/// 1=Deflate, 2=Zstd} — if 1 or 2, the strip is post-filtered by that
/// codec into the inner LERC blob. Any missing / malformed / out-of-range
/// value → Malformed. No forgiving fallback.
fn decodeLerc(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const params_raw = readTwoU32(dir.*, tags.lerc_parameters, self.endian, self.source) catch return error.Malformed;
    const lerc_params = compressions_lerc.parseParameters(params_raw) catch return error.Malformed;

    // For AddCompression != none we need a scratch buffer sized for the
    // inner LERC blob (post-Deflate/Zstd). LERC's own header overhead can
    // make its blob LARGER than the uncompressed strip for tiny strips
    // (e.g. 16x16 grayscale: raw 256 B, LERC blob ~300 B). Size
    // generously: `max(dest.len, byte_count * 8) + 4 KiB` covers the
    // small-strip header case and any realistic inflated LERC blob.
    const scratch_len = if (lerc_params.add_compression == .none)
        0
    else blk_scratch: {
        const bc_upper = ext.byte_count *| 8;
        const base = if (dest.len > bc_upper) dest.len else bc_upper;
        break :blk_scratch base +| 4096;
    };
    const scratch_slice = if (scratch_len == 0)
        dest[0..0]
    else
        workspace.ensureScratch(scratch_len) catch return error.OutOfMemory;

    const src_buf = workspace.ensureScratch2(ext.byte_count) catch return error.OutOfMemory;
    const src = try readCoded(self, dir, comp, ext, src_buf);
    return capped(self, try compressions_lerc.decode(
        src,
        dest,
        scratch_slice,
        lerc_params,
    ));
}

/// Adapt the shared strict LZW core to TIFF's public error vocabulary.
/// Only a malformed TIFF-6 stream attempts the established old-style
/// compatibility profile; incomplete new-style data remains truncation.
fn decodeLzw(self: *Decoder, src: []const u8, dest: []u8) errors.Error!usize {
    const primary = lzwz.decode(lzwz.Profile.tiff6(), src, dest) catch |first_err| {
        switch (first_err) {
            error.MalformedCode => {},
            else => return mapLzwError(first_err),
        }

        const legacy = lzwz.decode(lzwz.Profile.tiffLegacy(), src, dest) catch |legacy_err| {
            return mapLzwError(legacy_err);
        };
        if (!self.lzw_old_style_fired) {
            self.lzw_old_style_fired = true;
            report.emit(self, .old_style_lzw_codes, &.{});
        }
        return legacy.decoded_len;
    };
    return primary.decoded_len;
}

fn mapLzwError(err: lzwz.DecodeError) errors.Error {
    return switch (err) {
        error.MalformedCode => error.Malformed,
        error.IncompleteSource => error.SourceTooShort,
        error.DestTooSmall => error.DestTooSmall,
        // decode() never returns this count-only API error, but retain a
        // conservative malformed-data mapping if lzwz extends its
        // shared error set through this adapter in the future.
        error.DecodedLengthMismatch => error.Malformed,
    };
}
