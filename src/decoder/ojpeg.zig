//! Old-style JPEG (Compression 6), read best-effort as libtiff reads it:
//! one composed stream per IFD whose strips or tiles are row bands of one
//! decode, and finding 25 for every such IFD.

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const Workspace = @import("../workspace.zig").Workspace;
const compressions_jpeg = @import("../compressions/jpeg.zig");
const compressions_ojpeg = @import("../compressions/ojpeg.zig");
const findings_mod = @import("../findings.zig");
const Decoder = @import("../decoder.zig").Decoder;
const report = @import("report.zig");
const dir_rules = @import("dir_rules.zig");
const walk = @import("walk.zig");
const chunk_geometry = @import("chunk_geometry.zig");
const chunk_decode = @import("chunk_decode.zig");
const codecs = @import("codecs.zig");
const ifd_scalars = @import("ifd_scalars.zig");
const readYCbCrSubSampling = ifd_scalars.readYCbCrSubSampling;
const readScalarU32 = ifd_scalars.readScalarU32;
const readScalarU16 = ifd_scalars.readScalarU16;
const ChunkLayout = chunk_geometry.ChunkLayout;
const ChunkExtent = codecs.ChunkExtent;

/// The composed and decoded stream of one Compression 6 IFD. Its strips
/// and tiles are row bands of this one decode, as libtiff reads them.
pub const OjpegDecode = struct {
    ifd_index: usize,
    header: compressions_ojpeg.HeaderSource = .none,
    stage: OjpegStage = .not_assembled,
    image: ?compressions_jpeg.jpegz.Image = null,
    failure: errors.Error = error.Malformed,
};

/// How far finding 25's stream got (its payload).
const OjpegStage = enum(u16) {
    /// No header libtiff would accept could be assembled.
    not_assembled = 0,
    /// A stream was assembled and did not decode.
    assembled = 1,
    /// The assembled stream decoded.
    decoded = 2,
};

/// Bytes in a finding-25 payload: u32 IFD, u32 Compression entry, u64
/// anchor offset (that entry), u16 header source, u16 stage, u32 strips or
/// tiles, u32 of them decoded.
pub const ojpeg_payload_len = 28;

pub fn dropOjpegDecode(self: *Decoder) void {
    if (self.ojpeg_decode) |d| if (d.image) |img| self.allocator.free(img.pixels);
    self.ojpeg_decode = null;
}

/// The decode of IFD `ifd_index`'s Compression 6 stream, built on first
/// use and kept for its other strips or tiles. A failure to assemble or
/// decode is recorded, not returned, except a limit or running out of
/// memory.
fn ojpegDecoded(self: *Decoder, dir: *const Ifd, ifd_index: usize) errors.Error!*const OjpegDecode {
    if (self.ojpeg_decode) |*d| if (d.ifd_index == ifd_index) return d;
    dropOjpegDecode(self);
    var d: OjpegDecode = .{ .ifd_index = ifd_index };
    ojpegDecode(self, dir, &d) catch |err| {
        if (err == error.OutOfMemory or errors.isLimit(err)) return err;
        d.failure = err;
    };
    self.ojpeg_decode = d;
    return &self.ojpeg_decode.?;
}

/// Read one region of the file, clamped to its end as libtiff clamps
/// old-style JPEG reads: an offset of 0 or at or past the end gives
/// nothing, and a count of 0 or one running past the end runs to the end.
fn ojpegRegion(self: *Decoder, bytes: *std.ArrayListUnmanaged(u8), offset: u64, count: u64, file_size: u64) errors.Error!void {
    if (offset == 0 or offset >= file_size) return;
    const len = if (count == 0 or count > file_size - offset) file_size - offset else count;
    if (bytes.items.len + len > self.limits.max_compressed_strip_bytes) return error.LimitExceededCompressedStripBytes;
    const at = bytes.items.len;
    try bytes.resize(self.allocator, at + @as(usize, @intCast(len)));
    const got = self.source.readAt(bytes.items[at..], offset) catch |err| return parser.source.preserveReadError(err);
    if (got < len) return error.SourceShortRead;
}

/// One table tag's values: the bytes at each of its (up to 3) offsets,
/// 64 for JPEGQTables, or 16 counts and their values for the Huffman
/// tables. `store` holds the bytes.
fn ojpegTables(self: *Decoder, dir: *const Ifd, tag: u16, huffman: bool, store: *[3][]u8) errors.Error![3]?compressions_ojpeg.Table {
    var out: [3]?compressions_ojpeg.Table = .{ null, null, null };
    const entry = dir.get(tag) orelse return out;
    const n: usize = @intCast(@min(entry.count, 3));
    for (0..n) |k| {
        const offset = try dir.arrayElementU64(tag, @intCast(k), self.endian, self.source);
        if (offset == 0) continue;
        var head: [16]u8 = undefined;
        if (huffman) {
            const got = self.source.readAt(&head, offset) catch |err| return parser.source.preserveReadError(err);
            if (got < 16) return error.SourceShortRead;
        }
        var len: usize = 64;
        if (huffman) {
            len = 16;
            for (head) |c| len += c;
        }
        store[k] = try self.allocator.alloc(u8, len);
        const got = self.source.readAt(store[k], offset) catch |err| return parser.source.preserveReadError(err);
        if (got < len) return error.SourceShortRead;
        out[k] = .{ .offset = offset, .bytes = store[k] };
    }
    return out;
}

fn ojpegDecode(self: *Decoder, dir: *const Ifd, d: *OjpegDecode) errors.Error!void {
    const file_size = self.source.sizeOf() catch return error.SourceShortRead;
    const layout = chunk_geometry.chunkLayout(self, dir) catch null;

    // The header source depends only on the input and the table tags, so
    // it is recorded before any directory field can stop the reading.
    // The input: the JPEGInterchangeFormat bytes, then each strip or tile.
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(self.allocator);
    var ends: std.ArrayListUnmanaged(usize) = .empty;
    defer ends.deinit(self.allocator);
    if (readScalarU32(dir.*, tags.jpeg_interchange_format, self.endian) catch null) |jif| {
        const jif_len = (readScalarU32(dir.*, tags.jpeg_interchange_format_length, self.endian) catch null) orelse 0;
        try ojpegRegion(self, &bytes, jif, jif_len, file_size);
    }
    const jif_len = bytes.items.len;
    if (layout) |l| {
        var k: u32 = 0;
        while (k < l.count) : (k += 1) {
            const offset = try dir.arrayElementU64(l.offsets_tag, k, self.endian, self.source);
            const count = try dir.arrayElementU64(l.counts_tag, k, self.endian, self.source);
            try ojpegRegion(self, &bytes, offset, count, file_size);
            try ends.append(self.allocator, bytes.items.len);
        }
    }

    var store: [3][3][]u8 = .{ .{ &.{}, &.{}, &.{} }, .{ &.{}, &.{}, &.{} }, .{ &.{}, &.{}, &.{} } };
    defer for (store) |set| for (set) |s| if (s.len > 0) self.allocator.free(s);
    const tables: compressions_ojpeg.Tables = .{
        .q = try ojpegTables(self, dir, tags.jpeg_q_tables, false, &store[0]),
        .dc = try ojpegTables(self, dir, tags.jpeg_dc_tables, true, &store[1]),
        .ac = try ojpegTables(self, dir, tags.jpeg_ac_tables, true, &store[2]),
    };
    const input: compressions_ojpeg.Input = .{ .bytes = bytes.items, .jif_len = jif_len, .chunk_ends = ends.items };
    d.header = compressions_ojpeg.headerSource(input, tables);

    const samples = (try readScalarU16(dir.*, tags.samples_per_pixel, self.endian)) orelse 1;
    const planar = (try readScalarU16(dir.*, tags.planar_configuration, self.endian)) orelse tags.planar_chunky;
    // libtiff composes separate planes from one SOS per plane; tiffz
    // reads only the chunky layout.
    if (samples == 3 and planar != tags.planar_chunky) return error.UnsupportedCompression;
    const width = (try readScalarU32(dir.*, tags.image_width, self.endian)) orelse return error.Malformed;
    const length = (try readScalarU32(dir.*, tags.image_length, self.endian)) orelse return error.Malformed;
    const photometric = (try readScalarU16(dir.*, tags.photometric, self.endian)) orelse 0;
    const sub = readYCbCrSubSampling(dir.*, self.endian) catch [2]u16{ 2, 2 };

    var frame: compressions_ojpeg.Frame = .{
        .samples = std.math.cast(u8, samples) orelse return error.Malformed,
        .ycbcr = photometric == tags.photometric_ycbcr or photometric == 10,
        .sub_h = std.math.cast(u8, sub[0]) orelse return error.Malformed,
        .sub_v = std.math.cast(u8, sub[1]) orelse return error.Malformed,
        .image_width = width,
        .image_length = length,
        .strile_width = width,
        .strile_length = length,
        .strile_length_total = length,
        .restart_interval = (readScalarU16(dir.*, tags.jpeg_restart_interval, self.endian) catch null) orelse 0,
    };
    if (layout) |l| switch (l.kind) {
        .strip => {
            const rps = (try readScalarU32(dir.*, tags.rows_per_strip, self.endian)) orelse length;
            frame.strile_length = @min(rps, length);
        },
        .tile => {
            frame.strile_width = (try readScalarU32(dir.*, tags.tile_width, self.endian)) orelse return error.Malformed;
            const tl = (try readScalarU32(dir.*, tags.tile_length, self.endian)) orelse return error.Malformed;
            if (tl == 0) return error.Malformed;
            frame.strile_length = tl;
            frame.strile_length_total = std.math.mul(u32, (length + tl - 1) / tl, tl) catch return error.Malformed;
        },
    };

    var composed = try compressions_ojpeg.compose(self.allocator, input, tables, frame);
    defer composed.deinit(self.allocator);
    d.stage = .assembled;
    try chunk_geometry.enforceRasterLimits(self, composed.width, composed.height, samples);
    const img = compressions_jpeg.jpegz.decode(self.allocator, composed.stream) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotImplemented => return error.UnsupportedCompression,
        else => return error.JpegInTiffPayload,
    };
    if (img.bits_per_sample != 8 or img.channels != samples) {
        self.allocator.free(img.pixels);
        return error.Malformed;
    }
    d.image = img;
    d.stage = .decoded;
}

/// One strip or tile of a Compression 6 IFD: its rows of the decode.
/// libtiff stacks strips or tiles as one frame `strile_width` wide, each
/// below the last, so chunk k starts at row k times the strip or tile
/// length.
pub fn decodeOjpegChunk(self: *Decoder, dir: *const Ifd, ext: ChunkExtent, dest: []u8) errors.Error!usize {
    const d = try ojpegDecoded(self, dir, ext.ifd_index);
    const img = d.image orelse return d.failure;
    if (img.width != ext.width) return error.Malformed;
    const row_bytes = @as(usize, img.width) * img.channels;
    const first = @as(usize, ext.row_start);
    if (first + ext.rows > img.height) return error.Malformed;
    const n = row_bytes * ext.rows;
    if (dest.len < n) return error.DestTooSmall;
    @memcpy(dest[0..n], img.pixels[first * row_bytes ..][0..n]);
    return n;
}

/// Finding 25 (validate 2026-11-07): one WARN record per Compression 6
/// IFD whatever its decode gives. Its strips or tiles decode best-effort,
/// and a failed decode is counted, never fatal, as is a geometry the
/// directory cannot give when the IFD already has a directory-rule fault
/// (which fails validation after the walk). A strip
/// or tile past the end of the file, a limit, or running out of memory
/// stays the fault it is for any codec.
pub fn validateOjpegIfd(
    self: *Decoder,
    dir: *const Ifd,
    ifd_index: usize,
    layout_opt: ?ChunkLayout,
    /// The IFD already has a directory-rule fault, which fails validation
    /// after the walk.
    ifd_faulty: bool,
    dest_buf: *[]u8,
    max_dest_bytes: usize,
    workspace: *Workspace,
) errors.Error!bool {
    // The EXIF and TIFF/EP thumbnail form: no strip or tile arrays, only a
    // JPEGInterchangeFormat stream.
    if (layout_opt == null and dir.get(tags.jpeg_interchange_format) != null) return validateJifStream(self, dir);
    var chunks: u32 = 0;
    var decoded: u32 = 0;
    if (layout_opt) |layout| {
        chunks = layout.count;
        var k: u32 = 0;
        while (k < layout.count) : (k += 1) {
            self.active_chunk_offset = chunk_geometry.chunkFileOffset(self, dir, layout, k);
            // A geometry the directory cannot give leaves the chunk
            // undecoded when the IFD already has a directory-rule fault,
            // which fails validation after the walk. Otherwise it stays
            // the fault it is for any codec.
            const ext = chunk_geometry.expectedChunkBytes(self, dir, layout.kind, k, layout.count) catch |err| {
                if (!ifd_faulty or err == error.OutOfMemory or errors.isLimit(err)) {
                    report.noteFileClaim(self, err, self.active_chunk_offset);
                    return err;
                }
                // The declared extent needs no geometry, so a chunk past
                // the end of the file is still finding 23 (seen
                // 2026-11-28: a truncated Canon CR2 kept the intact
                // file's records).
                chunk_decode.checkChunkExtent(self, dir, ifd_index, layout, k) catch |extent_err| {
                    report.noteFileClaim(self, extent_err, self.active_chunk_offset);
                    return extent_err;
                };
                continue;
            };
            const written = walk.runWithGrowingDest(self, dest_buf, max_dest_bytes, layout.kind, ifd_index, k, workspace) catch |err| {
                if (err == error.OutOfMemory or err == error.SourceShortRead or errors.isLimit(err)) {
                    report.noteFileClaim(self, err, self.active_chunk_offset);
                    return err;
                }
                continue;
            };
            if (written >= ext.min and written <= ext.max) decoded += 1;
        }
    }
    const d = try ojpegDecoded(self, dir, ifd_index);
    const anchor = dir_rules.tagEntryOffset(self, dir, ifd_index, tags.compression);
    var entry_index: u32 = 0xFFFF_FFFF;
    for (dir.entries, 0..) |entry, i| {
        if (entry.tag == tags.compression) entry_index = @intCast(i);
    }
    var p: [ojpeg_payload_len]u8 = undefined;
    std.mem.writeInt(u32, p[0..4], @intCast(ifd_index), .little);
    std.mem.writeInt(u32, p[4..8], entry_index, .little);
    std.mem.writeInt(u64, p[8..16], anchor, .little);
    std.mem.writeInt(u16, p[16..18], @intFromEnum(d.header), .little);
    std.mem.writeInt(u16, p[18..20], @intFromEnum(d.stage), .little);
    std.mem.writeInt(u32, p[20..24], chunks, .little);
    std.mem.writeInt(u32, p[24..28], decoded, .little);
    report.emitDetailed(self, @intFromEnum(findings_mod.InfoFinding.ojpeg_best_effort), null, .valid, anchor, null, true, &p);
    report.noteDiscrepancy(self, .warning, anchor, "ojpeg_best_effort");
    dropOjpegDecode(self);
    return false;
}

/// A Compression 6 IFD with no strip or tile arrays is the EXIF and
/// TIFF/EP thumbnail form (EXIF specifies Compression 6 for a JPEG
/// thumbnail). Its JPEGInterchangeFormat stream is checked as a whole
/// JPEG by jpegz, with jpegz's findings and verdicts, and gets no
/// finding 25: it follows its own specification (validate, 2026-11-22,
/// provisional pending BDFN). A stream jpegz cannot decode is jpegz's
/// reach finding. The stream is read as libtiff reads it: a count of 0,
/// or one past the end, runs to the end. Returns whether a finding was
/// corrupt.
fn validateJifStream(self: *Decoder, dir: *const Ifd) errors.Error!bool {
    const file_size = self.source.sizeOf() catch return error.SourceShortRead;
    const offset = (readScalarU32(dir.*, tags.jpeg_interchange_format, self.endian) catch null) orelse 0;
    const count = (readScalarU32(dir.*, tags.jpeg_interchange_format_length, self.endian) catch null) orelse 0;
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(self.allocator);
    self.active_chunk_offset = offset;
    ojpegRegion(self, &bytes, offset, count, file_size) catch |err| {
        report.noteFileClaim(self, err, offset);
        return err;
    };
    var validation = try compressions_jpeg.jpegz.validate(self.allocator, bytes.items);
    defer validation.deinit(self.allocator);
    var corrupt = false;
    for (validation.findings.items) |finding| {
        const verdict = findings_mod.classicFindingVerdict(finding.code, finding.severity);
        if (verdict == .corrupt) corrupt = true;
        const host_offset: ?u64 = if (finding.offset) |leaf| offset + leaf else null;
        report.emitNested(self, .jpegz, @intCast(@intFromEnum(finding.code)), null, verdict, finding.severity, finding.offset, host_offset, host_offset != null, finding.detail orelse &.{});
    }
    return corrupt or !validation.isValid();
}
