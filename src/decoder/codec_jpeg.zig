//! The JPEG-family codecs inside TIFF: JPEG-in-TIFF (7), DNG Lossy JPEG
//! (34892) and JPEG XL (50002, 52546). Each validates its stream first and
//! forwards the nested findings, then decodes.

const parser = @import("tiffz-parser");
const errors = parser.errors;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const Workspace = @import("../workspace.zig").Workspace;
const compressions_jpeg = @import("../compressions/jpeg.zig");
const findings_mod = @import("../findings.zig");
const Decoder = @import("../decoder.zig").Decoder;
const report = @import("report.zig");
const chunk_geometry = @import("chunk_geometry.zig");
const codecs = @import("codecs.zig");
const ifd_scalars = @import("ifd_scalars.zig");
const readScalarU16 = ifd_scalars.readScalarU16;
const ChunkExtent = codecs.ChunkExtent;

/// JPEG-in-TIFF (Compression=7, TIFF Tech Note 2), and DNG's Lossy JPEG
/// (34892, DNG 1.4.0.0; DNG 1.6.0.0 p. 20). Supports photometric=RGB (2),
/// YCbCr (6), and the single-component BlackIsZero (1) and CFA (32803).
/// CAVEAT: the cleanroom JPEG codec (jpegz.decode) performs YCbCr→RGB
/// conversion internally for YCbCr-marked JPEG streams. The bytes written
/// to `dest` are therefore RGB pixels regardless of the TIFF photometric
/// tag. The caller MUST NOT re-apply photometric=YCbCr expansion after
/// this strip decode — treat the output as photometric=RGB. (libtiff's
/// TIFFReadRGBAImage helper takes the same approach.) Other photometrics
/// (CMYK, Lab) inside JPEG-in-TIFF are out of scope; the JPEG codec would
/// need explicit colorspace handling.
pub fn decodeJpeg(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const photo = (try readScalarU16(dir.*, tags.photometric, self.endian)) orelse return error.Malformed;
    // DNG's raw photometrics, CFA and LinearRaw, store sensor or linear
    // samples. BlackIsZero is grayscale JPEG-in-TIFF, what libtiff and GDAL
    // write for gray pages. All three take the checked stored-sample path:
    // the JPEG samples are the chunk's samples, unchanged.
    //
    // Lossy JPEG (34892) "is allowed for IFDs that use 8-bit integer data
    // and one of the following PhotometricInterpretation values: 34892
    // (LinearRaw), 52527 (PhotometricMask)" (DNG 1.6.0.0 p. 20). It is a
    // baseline JPEG read with a lossy decoder, so LinearRaw takes the
    // color-converting path RGB and YCbCr take, and a mask is a
    // one-component gray decode. Another photometric under 34892 is not
    // decoded.
    const lossy_dng = comp == tags.compression_dng_lossy_jpeg;
    if (lossy_dng and photo != tags.photometric_linear_raw and photo != tags.photometric_mask) {
        return error.UnsupportedCompression;
    }
    const raw_samples = !lossy_dng and (photo == tags.photometric_color_filter_array or
        photo == tags.photometric_linear_raw);
    const gray = photo == tags.photometric_black_is_zero or (lossy_dng and photo == tags.photometric_mask);
    const stored_samples = raw_samples or gray;
    const converted = photo == tags.photometric_rgb or photo == tags.photometric_ycbcr or
        (lossy_dng and photo == tags.photometric_linear_raw);
    if (!converted and !stored_samples) {
        return error.UnsupportedCompression;
    }

    const scratch = try codecs.scratchCoded(self, dir, comp, ext, workspace);

    // Read JPEGTables tag (347) if present — TIFF Tech Note 2 Mode 2. The
    // value is eagerly cached on the Ifd at parse time, so we borrow the
    // cached slice. Inline-fit JPEGTables (≤8 bytes) isn't a real shape —
    // any useful tables-stream is hundreds of bytes — so we reject it as
    // malformed.
    const tables_slice: ?[]const u8 = if (dir.get(tags.jpeg_tables)) |tables_entry| t: {
        const tables_len = ifd_mod.Ifd.entryValueBytes(tables_entry.*);
        if (tables_len > self.limits.max_tag_value_bytes) return error.LimitExceededTagValueBytes;
        break :t (dir.cachedValueBytes(tags.jpeg_tables) orelse return error.Malformed);
    } else null;

    var prepared = try compressions_jpeg.prepareStream(self.allocator, scratch, tables_slice);
    defer prepared.deinit(self.allocator);

    var validation = compressions_jpeg.jpegz.validate(self.allocator, prepared.bytes) catch return error.OutOfMemory;
    defer validation.deinit(self.allocator);
    var corrupt = false;
    for (validation.findings.items) |finding| {
        const verdict = findings_mod.classicFindingVerdict(finding.code, finding.severity);
        if (verdict == .corrupt) corrupt = true;
        const host_offset = if (finding.offset) |leaf_offset|
            prepared.hostOffset(leaf_offset, ext.offset)
        else
            null;
        report.emitNested(
            self,
            .jpegz,
            @intCast(@intFromEnum(finding.code)),
            null,
            verdict,
            finding.severity,
            finding.offset,
            host_offset,
            host_offset != null,
            finding.detail orelse &.{},
        );
    }
    if (corrupt or !validation.isValid()) return error.JpegInTiffPayload;

    if (stored_samples) {
        // Only a checked decode is stored samples. An unchecked variant
        // keeps jpegz's reach finding and does not become RGB.
        if (validation.codec_check != .decoded) return error.UnsupportedCompression;
        const img = compressions_jpeg.jpegz.decode(self.allocator, prepared.bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // jpegz validated the stream but has no decoder for its
            // variant: a limit of the checker, not a defect.
            error.NotImplemented => return error.UnsupportedCompression,
            else => return error.JpegInTiffPayload,
        };
        defer self.allocator.free(img.pixels);
        // A gray page is one component. A raw IFD's lossless stream may
        // have another width, length or component count, "Only the total
        // sample counts need to match" (DNG 1.6.0.0 p. 20), which
        // storeSamples enforces row by row. Several components must be
        // lossless Huffman (the same page): a lossy decode of several
        // components may be color-converted, so it is not stored samples.
        if (gray and (img.layout != .grayscale or img.channels != 1)) return error.UnsupportedCompression;
        if (img.channels != 1 and validation.variant != .lossless_huffman) return error.UnsupportedCompression;
        const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
        const planar = (try readScalarU16(dir.*, tags.planar_configuration, self.endian)) orelse tags.planar_chunky;
        const bps = try chunk_geometry.uniformBitsPerSample(self, dir, samples);
        const row_samples: usize = if (planar == tags.planar_separate)
            ext.width
        else
            @as(usize, ext.width) * samples;
        return codecs.capped(self, try compressions_jpeg.storeSamples(img, bps, row_samples, self.endian, compressions_jpeg.overRangeFor(validation.findings.items), dest));
    }

    // jpegz returns RGB (YCbCr converted), so a chunk row holds three
    // samples per pixel. The depth is read only for a decode wider than 8
    // bits, which jpegz returns as host-order u16.
    const wide: compressions_jpeg.WideLayout = .{
        .bps = chunk_geometry.uniformBitsPerSample(self, dir, (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1),
        .row_samples = @as(usize, ext.width) * 3,
        .endian = self.endian,
        .over_range = compressions_jpeg.overRangeFor(validation.findings.items),
    };
    return codecs.capped(self, try compressions_jpeg.decodePrepared(self.allocator, prepared.bytes, wide, dest));
}

/// JPEG XL (50002, GDAL and libtiff; 52546, DNG 1.7): each strip or tile is
/// one JPEG XL stream holding the chunk's samples. libjxlz validates it,
/// its findings are forwarded, then the first frame is decoded and stored
/// as an uncompressed chunk holds it. The frame must have the chunk's
/// width, length, sample count and depth. Float samples, extra channels
/// the decoder cannot return, and a build without JPEG XL are reach.
pub fn decodeJpegXl(self: *Decoder, dir: *const Ifd, comp: u16, ext: ChunkExtent, dest: []u8, workspace: *Workspace) errors.Error!usize {
    const scratch = try codecs.scratchCoded(self, dir, comp, ext, workspace);

    var validation = compressions_jpeg.jpegz.jpegxl.validate(self.allocator, scratch, compressions_jpeg.jpegz.jpegxl.default_options) catch return error.OutOfMemory;
    defer validation.deinit(self.allocator);
    var corrupt = false;
    for (validation.findings.items) |finding| {
        const verdict = findings_mod.strictFindingVerdict(finding);
        if (verdict == .corrupt) corrupt = true;
        const source: findings_mod.SourceDecoder = switch (finding.source) {
            .jpegz => .jpegz,
            .jp2z => .jp2z,
            .libjxlz => .libjxlz,
        };
        const host_offset = if (finding.offset) |leaf| ext.offset +| leaf else null;
        report.emitNested(
            self,
            source,
            @intCast(finding.leaf_code),
            if (finding.code) |code| @intCast(@intFromEnum(code)) else null,
            verdict,
            finding.severity,
            finding.offset,
            host_offset,
            finding.offset_is_exact and host_offset != null,
            finding.detail orelse &.{},
        );
    }
    if (corrupt) return error.JpegInTiffPayload;

    var decoded = compressions_jpeg.jpegz.jpegxl.decode(self.allocator, scratch) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotImplemented, error.UnsupportedPrecision => return error.UnsupportedCompression,
        error.TruncatedStream, error.BackendError => return error.JpegInTiffPayload,
    };
    defer decoded.deinit(self.allocator);
    if (decoded.extra_channels_dropped != 0) return error.UnsupportedCompression;
    const img = decoded.image;
    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    const planar = (try readScalarU16(dir.*, tags.planar_configuration, self.endian)) orelse tags.planar_chunky;
    const chunk_samples: u16 = if (planar == tags.planar_separate) 1 else samples;
    const bps = try chunk_geometry.uniformBitsPerSample(self, dir, samples);
    if (img.width != ext.width or img.height != ext.rows or img.channels != chunk_samples or img.bits_per_sample != bps) {
        return error.Malformed;
    }
    return codecs.capped(self, try compressions_jpeg.storeSamples(img, bps, @as(usize, ext.width) * chunk_samples, self.endian, .refuse, dest));
}
