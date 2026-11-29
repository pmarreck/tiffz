//! The validation walk: every page of the IFD graph, its directory rules,
//! then each strip or tile decoded into a growing buffer and held to the
//! decoded extent its directory declares.

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const lzwz = @import("lzwz");
const Workspace = @import("../workspace.zig").Workspace;
const findings_mod = @import("../findings.zig");
const presence = @import("../ifd_presence.zig");
const Decoder = @import("../decoder.zig").Decoder;
const report = @import("report.zig");
const ifd_graph = @import("ifd_graph.zig");
const dir_rules = @import("dir_rules.zig");
const chunk_geometry = @import("chunk_geometry.zig");
const chunk_decode = @import("chunk_decode.zig");
const codecs = @import("codecs.zig");
const ojpeg = @import("ojpeg.zig");
const finding_capture = @import("finding_capture.zig");
const chunk_extent = @import("chunk_extent.zig");
const ExpectedExtent = chunk_extent.ExpectedExtent;
const compatibleLzwExtent = chunk_extent.compatibleLzwExtent;
const ifd_scalars = @import("ifd_scalars.zig");
const readScalarU16 = ifd_scalars.readScalarU16;
const ChunkKind = chunk_geometry.ChunkKind;
const ChunkLayout = chunk_geometry.ChunkLayout;

/// Validate every strip / tile of every materialized IFD by
/// pushing each chunk through `decodeStrip` / `decodeTile`.
/// Exists as a convenience for consumers (e.g. validate's TIFF
/// deep-validation shim) that want one call to exercise the
/// codec on the full file rather than open-coding the
/// IFD-walk + strip-loop themselves.
///
/// Allocates a growing scratch buffer for the decoded output —
/// starts at 1 MiB, doubles on `error.DestTooSmall` up to
/// `limits.max_decompressed_strip_bytes`. Past that cap,
/// `DestTooSmall` propagates and the caller decides whether
/// that's a coverage gap (skip + warn) or a failure.
///
/// Codec / predictor / structural errors propagate to the
/// caller as-is so validate's `routeError` can sort them into
/// FAIL vs WARN buckets per its taxonomy.
pub fn validateAllStripsAndTiles(self: *Decoder, workspace: *Workspace) errors.Error!void {
    self.walk_completed = false;
    validatePages(self, workspace) catch |err| {
        const result = if (errors.isLimit(err)) report.noteLimit(self, err, self.budget.last_offset, ifd_graph.progressIfdIndex(self)) else err;
        // A decode, graph or limit stop leaves every parsed IFD checkable:
        // the directory rules read only parsed entries. Their faults
        // follow the stopping error, which is still the one returned and
        // reported first (validate, 2026-11-04; reach-gap.md). A limit is
        // a claim about tiffz and a corrupt record one about the file, so
        // a limit never hides the records (validate, 2026-11-05).
        // OutOfMemory and Bug stop everything.
        if (err != error.OutOfMemory and err != error.Bug) dir_rules.checkUnreachedConformance(self);
        return result;
    };
}

fn validatePages(self: *Decoder, workspace: *Workspace) errors.Error!void {
    self.rules_checked = 0;
    defer self.presence_deferred_ifd = false;
    self.presence_deferred_list.clearRetainingCapacity();
    const max_dest_bytes: usize = self.limits.max_decompressed_strip_bytes;
    const initial: usize = @min(@as(usize, 1024 * 1024), max_dest_bytes);
    var dest_buf = self.allocator.alloc(u8, initial) catch return error.OutOfMemory;
    defer self.allocator.free(dest_buf);

    // Materialize the next-IFD chain and tag 330 children so the loop
    // sees every page. ifdCount() reflects only what's been parsed so
    // far. End of that graph is InvalidArgument. Any other error is
    // structural and must fail the walk; swallowing it reported a
    // later corrupt page as fully validated.
    var probe: usize = 1;
    while (true) : (probe += 1) {
        _ = self.ifd(probe) catch |err| switch (err) {
            error.InvalidArgument => break,
            else => {
                report.noteFileClaim(self, err, null);
                return err;
            },
        };
    }

    // A directory-rule fault fails validation only after the walk, so
    // later pages still get decoded and their findings reported.
    var nonconforming = false;
    // DNG rows and restrictions apply to every IFD of a file whose IFD 0
    // declares DNGVersion.
    const dng = dir_rules.dngContext(self);

    var ifd_index: usize = 0;
    while (ifd_index < self.ifdCount()) : (ifd_index += 1) {
        const dir = self.ifd(ifd_index) catch |err| {
            report.noteFileClaim(self, err, ifd_graph.ifdFileOffset(self, ifd_index));
            return err;
        };
        self.presence_deferred_ifd = presence.deferred(dir);
        if (self.presence_deferred_ifd) try dir_rules.noteDeferredPresence(self, ifd_index);
        const ifd_faulty = try dir_rules.checkIfdConformance(self, dir, ifd_index, dng);
        if (ifd_faulty) nonconforming = true;
        if (try dir_rules.checkJpegGeometry(self, dir, ifd_index, dng)) nonconforming = true;
        self.rules_checked = ifd_index + 1;
        // No strip/tile arrays. A JPEGInterchangeFormat thumbnail (CR2
        // IFD1) is still a known page with nothing for this walk to
        // decode. Any other main-chain IFD in that shape is not an
        // image page: validate must not report it as fully checked.
        const layout_opt = chunk_geometry.chunkLayout(self, dir) catch |err| {
            report.noteFileClaim(self, err, ifd_graph.ifdFileOffset(self, ifd_index));
            return err;
        };
        // Old-style JPEG strips and tiles are read best-effort and each
        // such IFD gets one finding 25 (validate 2026-11-07); a
        // JPEGInterchangeFormat-only IFD is checked as a whole JPEG
        // (validate 2026-11-22).
        if (((readScalarU16(dir.*, tags.compression, self.endian) catch null) orelse tags.compression_none) == tags.compression_jpeg_old) {
            if (try ojpeg.validateOjpegIfd(self, dir, ifd_index, layout_opt, ifd_faulty, &dest_buf, max_dest_bytes, workspace)) nonconforming = true;
            continue;
        }
        const layout = layout_opt orelse {
            if (dir.get(tags.jpeg_interchange_format) != null) continue;
            report.noteFileClaim(self, error.Malformed, ifd_graph.ifdFileOffset(self, ifd_index));
            return error.Malformed;
        };
        // Partial-coverage skip (Peter's 2026-08-27 ruling; finding code 16,
        // Einstein-approved): an otherwise well-formed IFD whose compression
        // tiffz deliberately never supports is not Malformed and must not
        // fail the walk — skip its chunks and name the uncovered portion.
        // Applies ONLY to never-supported codes (`compressionSupported` is
        // the same list the codec dispatch enforces); a supported codec's
        // decode failure keeps its native error and never becomes code 16.
        {
            const comp = (try readScalarU16(dir.*, tags.compression, self.endian)) orelse tags.compression_none;
            if (!codecs.compressionSupported(comp)) {
                var payload: [8]u8 = undefined;
                std.mem.writeInt(u32, payload[0..4], @intCast(ifd_index), .little);
                std.mem.writeInt(u32, payload[4..8], comp, .little);
                report.emit(self, .unsupported_compression_skipped, &payload);
                continue;
            }
        }
        if (layout.tolerated_tiled_tags and !self.tiled_via_strip_tags_fired) {
            self.tiled_via_strip_tags_fired = true;
            report.emit(self, .tiled_geometry_via_strip_tags, &.{});
            report.noteDiscrepancy(self, .warning, ifd_graph.ifdFileOffset(self, ifd_index), "tiled_geometry_via_strip_tags");
        }

        var chunk_index: u32 = 0;
        while (chunk_index < layout.count) : (chunk_index += 1) {
            self.active_chunk_offset = chunk_geometry.chunkFileOffset(self, dir, layout, chunk_index);
            const ext = chunk_geometry.expectedChunkBytes(self, dir, layout.kind, chunk_index, layout.count) catch |err| {
                report.noteFileClaim(self, err, self.active_chunk_offset);
                return err;
            };
            const written = runWithGrowingDest(
                self,
                &dest_buf,
                max_dest_bytes,
                layout.kind,
                ifd_index,
                chunk_index,
                workspace,
            ) catch |err| {
                if (err == error.SourceTooShort) {
                    const eod_before = self.lzw_missing_eod_fired;
                    if (try validateMissingLzwEod(
                        self,
                        dir,
                        ifd_index,
                        layout,
                        chunk_index,
                        ext,
                        workspace,
                    )) |compat_written| {
                        if (!eod_before and self.lzw_missing_eod_fired) {
                            report.noteDiscrepancy(self, .warning, self.active_chunk_offset, "lzw_missing_eod_tolerated");
                        }
                        acceptDecodedExtent(self, ext, compat_written) catch |extent_err| {
                            report.noteFileClaim(self, extent_err, self.active_chunk_offset);
                            return extent_err;
                        };
                        continue;
                    }
                }
                report.noteFileClaim(self, err, self.active_chunk_offset);
                return err;
            };
            acceptDecodedExtent(self, ext, written) catch |err| {
                report.noteFileClaim(self, err, self.active_chunk_offset);
                return err;
            };
        }
    }
    self.walk_completed = true;
    if (nonconforming) return error.Malformed;
}

/// Whether the last `validateAllStripsAndTiles` finished its walk: every
/// IFD it meant to visit had its directory rules checked and each strip or
/// tile handled (decoded, skipped as partial coverage, or for Compression 6
/// in an IFD with a directory fault, read best-effort), and it returned
/// from its last line. The walk then returns either success or Malformed
/// for faults recorded along the way: directory-rule records, or a corrupt
/// JPEGInterchangeFormat stream, each with its own records. False before
/// any walk and after a walk any error stopped early, which then returns
/// that error (validate, 2026-11-28, to gate KNOWN_DEFECT matches that no
/// repair-to-pass can prove).
pub fn walkCompleted(self: *const Decoder) bool {
    return self.walk_completed;
}

/// Enforce the declared decoded extent and emit the bounded-padding warning
/// only when a short final strip stays within one full RowsPerStrip chunk.
fn acceptDecodedExtent(self: *Decoder, ext: ExpectedExtent, written: usize) errors.Error!void {
    if (written < ext.min or written > ext.max) return error.Malformed;
    if (ext.warn_if_above_min and written > ext.min and !self.final_strip_padding_fired) {
        self.final_strip_padding_fired = true;
        // Payload: excess bytes (written − logical) as LE u32, so callers can render
        // "final strip padded by N bytes". `written > ext.min` is guaranteed above;
        // saturate the (bounded) difference into u32 defensively.
        const excess: u32 = std.math.cast(u32, written - ext.min) orelse std.math.maxInt(u32);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, excess, .little);
        report.emitDetailed(
            self,
            .tiffz,
            @intFromEnum(findings_mod.InfoFinding.final_strip_padding_tolerated),
            null,
            .valid,
            self.active_chunk_offset,
            null,
            self.active_chunk_offset != null,
            &buf,
        );
        report.noteDiscrepancy(self, .warning, self.active_chunk_offset, "final_strip_padding_tolerated");
    }
}

/// Reclassify strict LZW `SourceTooShort` only when the shared core proves
/// a clean EOF at one exact container-approved extent.
fn validateMissingLzwEod(
    self: *Decoder,
    dir: *const Ifd,
    ifd_index: usize,
    layout: ChunkLayout,
    chunk_index: u32,
    ext: ExpectedExtent,
    workspace: *Workspace,
) errors.Error!?usize {
    const compression = (try readScalarU16(dir.*, tags.compression, self.endian)) orelse tags.compression_none;
    if (compression != tags.compression_lzw) return null;

    const offset = try dir.arrayElementU64(layout.offsets_tag, chunk_index, self.endian, self.source);
    const byte_count_u64 = try dir.arrayElementU64(layout.counts_tag, chunk_index, self.endian, self.source);
    if (byte_count_u64 > self.limits.max_compressed_strip_bytes or byte_count_u64 > std.math.maxInt(usize)) {
        return chunk_decode.compressedChunkTooLarge(self, offset, byte_count_u64);
    }
    const byte_count: usize = @intCast(byte_count_u64);
    const compressed = workspace.ensureScratch(byte_count) catch return error.OutOfMemory;
    const got = self.source.readAt(compressed, offset) catch |err| return parser.source.preserveReadError(err);
    if (got < byte_count) return error.SourceShortRead;
    try codecs.applyFillOrder(self, dir, compression, compressed[0..byte_count]);

    const src = compressed[0..byte_count];
    const accepted = compatibleLzwExtent(lzwz.Profile.tiff6(), src, ext) catch |first_err| switch (first_err) {
        // Preserve the decoder's existing legacy fallback boundary: only
        // a malformed TIFF-6 code stream is retried as old-style LZW.
        error.MalformedCode => compatibleLzwExtent(lzwz.Profile.tiffLegacy(), src, ext) catch |legacy_err| switch (legacy_err) {
            error.IncompleteSource => return error.SourceTooShort,
            error.MalformedCode, error.DecodedLengthMismatch, error.DestTooSmall => return error.Malformed,
        },
        error.IncompleteSource => return error.SourceTooShort,
        error.DecodedLengthMismatch, error.DestTooSmall => return error.Malformed,
    };
    const expected = accepted orelse return null;
    _ = try chunk_decode.readPredictorMeta(self, ifd_index, try chunk_geometry.chunkPlane(self, dir, layout.kind, chunk_index));
    if (!self.lzw_missing_eod_fired) {
        self.lzw_missing_eod_fired = true;
        report.emitDetailed(
            self,
            .tiffz,
            @intFromEnum(findings_mod.InfoFinding.lzw_missing_eod_tolerated),
            null,
            .valid,
            self.active_chunk_offset,
            null,
            self.active_chunk_offset != null,
            &.{},
        );
    }
    return expected;
}

/// Decode one strip or tile, growing `dest_buf.*` on
/// `DestTooSmall` up to `max_dest_bytes`. Used by
/// `validateAllStripsAndTiles` so callers don't have to size
/// the scratch ahead of time.
pub fn runWithGrowingDest(
    self: *Decoder,
    dest_buf: *[]u8,
    max_dest_bytes: usize,
    kind: ChunkKind,
    ifd_index: usize,
    chunk_index: u32,
    workspace: *Workspace,
) errors.Error!usize {
    // Each attempt reruns the chunk's decode and emits its findings again;
    // hold them and deliver each once the chunk is done (finding_capture).
    const cb = self.finding_cb orelse return growUntilDecoded(self, dest_buf, max_dest_bytes, kind, ifd_index, chunk_index, workspace);
    if (self.capture != null) return error.Bug;
    var capture = finding_capture.Capture.init(self.allocator);
    defer capture.deinit();
    self.capture = &capture;
    const result = growUntilDecoded(self, dest_buf, max_dest_bytes, kind, ifd_index, chunk_index, workspace);
    self.capture = null;
    capture.deliver(cb, self.finding_userdata);
    return result;
}

fn growUntilDecoded(
    self: *Decoder,
    dest_buf: *[]u8,
    max_dest_bytes: usize,
    kind: ChunkKind,
    ifd_index: usize,
    chunk_index: u32,
    workspace: *Workspace,
) errors.Error!usize {
    while (true) {
        const result = switch (kind) {
            .strip => self.decodeStrip(ifd_index, chunk_index, dest_buf.*, workspace),
            .tile => self.decodeTile(ifd_index, chunk_index, dest_buf.*, workspace),
        };
        // An attempt that cannot be closed stays held and is delivered
        // as it is, so a failed allocation loses nothing.
        if (self.capture) |capture| capture.endAttempt() catch {};
        if (result) |written| return written else |err| switch (err) {
            error.DestTooSmall => {
                if (dest_buf.len >= max_dest_bytes) return err;
                const new_size = @min(dest_buf.len * 2, max_dest_bytes);
                dest_buf.* = self.allocator.realloc(dest_buf.*, new_size) catch return error.OutOfMemory;
            },
            else => return err,
        }
    }
}
