//! Findings and discrepancies: how the decoder reports what it sees.
//! Every record goes through `emitDetailed`, which adds the per-IFD flags
//! and holds records for a chunk decoded into a growing buffer; the first
//! file discrepancy and the first limit site are kept for progress.

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const Limits = parser.Limits;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const compressions_jpeg = @import("../compressions/jpeg.zig");
const findings_mod = @import("../findings.zig");
const presence = @import("../ifd_presence.zig");
const Decoder = @import("../decoder.zig").Decoder;
const ReportClass = @import("../decoder.zig").ReportClass;
const ifd_scalars = @import("ifd_scalars.zig");
const readScalarU16 = ifd_scalars.readScalarU16;

/// Forward a jpegz strict facade result without flattening JP2/JXL leaf
/// identity or collapsing unsupported/indeterminate into a binary result.
pub fn emitStrictValidationFindings(
    self: *Decoder,
    result: *const compressions_jpeg.jpegz.StrictValidationResult,
) void {
    for (result.findings.items) |finding| {
        const source: findings_mod.SourceDecoder = switch (finding.source) {
            .jpegz => .jpegz,
            .jp2z => .jp2z,
            .libjxlz => .libjxlz,
        };
        emitNested(
            self,
            source,
            @intCast(finding.leaf_code),
            if (finding.code) |code| @intCast(@intFromEnum(code)) else null,
            findings_mod.strictFindingVerdict(finding),
            finding.severity,
            finding.offset,
            finding.host_offset,
            finding.offset_is_exact,
            finding.detail orelse &.{},
        );
    }
}

/// Re-scan all materialized IFDs and emit findings via the
/// installed callback. No-op if no callback is set. Useful when
/// the callback is installed AFTER `open()` but the caller still
/// wants findings for the eagerly-parsed IFD 0.
pub fn scanFindings(self: *Decoder) void {
    if (self.finding_cb == null) return;
    if (self.bigtiff) emit(self, .bigtiff_format, &.{});
    for (self.ifds.items, 0..) |*dir, i| {
        scanIfdForFindings(self, dir, i);
    }
}

/// Scan a single IFD for tag-driven INFO findings and emit each
/// one observed. Called after every IFD parse (initial + on-
/// demand chain walks). Errors during scanning are swallowed —
/// findings emission is best-effort and never blocks the decode
/// path.
pub fn scanIfdForFindings(self: *Decoder, dir: *const Ifd, ifd_index: usize) void {
    if (self.finding_cb == null) return;

    // Multi-IFD: fires per IFD beyond 0. Validate dedupes if it
    // only wants the first signal.
    if (ifd_index >= 1) {
        emitU32(self, .multi_ifd_chain, @intCast(self.ifds.items.len));
    }

    // Compression-code-driven findings. Each IFD emits at most one
    // finding per code (the callback interface is presence-only).
    if (readScalarU16(dir.*, tags.compression, self.endian) catch null) |comp| {
        if (comp == tags.compression_jpeg) emit(self, .jpeg_in_tiff, &.{});
        if (comp == tags.compression_lerc) emit(self, .lerc_compression, &.{});
    }

    // Photometric=CFA or CFAPattern tag presence.
    var cfa_emitted = false;
    if (readScalarU16(dir.*, tags.photometric, self.endian) catch null) |photo| {
        if (photo == tags.photometric_color_filter_array) {
            emit(self, .cfa_pattern_present, &.{});
            cfa_emitted = true;
        }
    }
    if (!cfa_emitted and dir.get(tags.cfa_pattern) != null) {
        emit(self, .cfa_pattern_present, &.{});
    }

    // Predictor != 1.
    if (readScalarU16(dir.*, tags.predictor, self.endian) catch null) |pred| {
        if (pred != 1) emitU32(self, .predictor_applied, pred);
    }

    // PlanarConfiguration == 2.
    if (readScalarU16(dir.*, tags.planar_configuration, self.endian) catch null) |planar| {
        if (planar == tags.planar_separate) emit(self, .planar_separate, &.{});
    }

    // Tiled layout is established by canonical offsets or tile geometry.
    if (dir.get(tags.tile_offsets) != null or
        (dir.get(tags.tile_width) != null and dir.get(tags.tile_length) != null))
    {
        emit(self, .tiled_layout, &.{});
    }

    // ExtraSamples == 1 (associated/pre-multiplied alpha) on any sample.
    if (dir.get(tags.extra_samples)) |entry| {
        var i: u32 = 0;
        while (i < entry.count) : (i += 1) {
            const v = dir.arrayElementU64(tags.extra_samples, i, self.endian, self.source) catch break;
            if (v == 1) {
                emit(self, .pre_multiplied_alpha, &.{});
                break;
            }
        }
    }

    // DNG opcode lists (51008 / 51009 / 51022). Payload is the
    // opcode count read from the first u32 BE of the value bytes.
    for ([_]u16{ tags.opcode_list_1, tags.opcode_list_2, tags.opcode_list_3 }) |opc_tag| {
        if (dir.cachedValueBytes(opc_tag)) |buf| {
            if (buf.len >= 4) {
                const count = std.mem.readInt(u32, buf[0..4], .big);
                emitU32(self, .opcode_list_present, count);
            }
        }
    }

    // GeoTIFF tags — any of the well-known six is enough to flag.
    const geo_tag_ids = [_]u16{
        33550, // ModelPixelScale
        33922, // ModelTiepoint
        34264, // ModelTransformation
        34735, // GeoKeyDirectory
        34736, // GeoDoubleParams
        34737, // GeoAsciiParams
    };
    for (geo_tag_ids) |t| {
        if (dir.get(t) != null) {
            emit(self, .geotiff_tags_present, &.{});
            break;
        }
    }
}

pub fn emit(self: *Decoder, finding: findings_mod.InfoFinding, payload: []const u8) void {
    emitDetailed(
        self,
        @intCast(@intFromEnum(finding)),
        null,
        .valid,
        null,
        null,
        false,
        payload,
    );
}

fn emitU32(self: *Decoder, finding: findings_mod.InfoFinding, value: u32) void {
    if (self.finding_cb == null) return;
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .little);
    emit(self, finding, &buf);
}

/// Emit one native tiffz finding with its verdict and offset provenance.
/// A nested decoder's finding goes through `emitNested`, which also carries
/// that decoder's severity.
pub fn emitDetailed(
    self: *Decoder,
    finding_code: i32,
    mapped_finding_code: ?i32,
    verdict: findings_mod.Verdict,
    byte_offset: ?u64,
    host_byte_offset: ?u64,
    offset_is_exact: bool,
    payload: []const u8,
) void {
    deliver(self, .tiffz, finding_code, mapped_finding_code, verdict, byte_offset, host_byte_offset, offset_is_exact, 0, payload);
}

/// Emit one nested decoder's finding without flattening its raw code, mapped
/// code, verdict or offset provenance, and with its own severity in the
/// metadata flags: the verdict alone cannot tell a nested WARN on a valid
/// file from a nested INFO (validate, 2026-11-29).
pub fn emitNested(
    self: *Decoder,
    source_decoder: findings_mod.SourceDecoder,
    finding_code: i32,
    mapped_finding_code: ?i32,
    verdict: findings_mod.Verdict,
    severity: compressions_jpeg.jpegz.Severity,
    byte_offset: ?u64,
    host_byte_offset: ?u64,
    offset_is_exact: bool,
    payload: []const u8,
) void {
    std.debug.assert(source_decoder != .tiffz);
    const severity_flags = findings_mod.NestedSeverity.fromJpegz(severity).flags();
    deliver(self, source_decoder, finding_code, mapped_finding_code, verdict, byte_offset, host_byte_offset, offset_is_exact, severity_flags, payload);
}

fn deliver(
    self: *Decoder,
    source_decoder: findings_mod.SourceDecoder,
    finding_code: i32,
    mapped_finding_code: ?i32,
    verdict: findings_mod.Verdict,
    byte_offset: ?u64,
    host_byte_offset: ?u64,
    offset_is_exact: bool,
    extra_flags: u32,
    payload: []const u8,
) void {
    const cb = self.finding_cb orelse return;
    var flags: u32 = extra_flags;
    if (mapped_finding_code != null) flags |= findings_mod.MetadataFlags.mapped_code_present;
    if (byte_offset != null) flags |= findings_mod.MetadataFlags.byte_offset_present;
    if (host_byte_offset != null) flags |= findings_mod.MetadataFlags.host_offset_present;
    if (offset_is_exact) flags |= findings_mod.MetadataFlags.offset_is_exact;
    if (self.after_stop_pass) flags |= findings_mod.MetadataFlags.after_stop;
    if (self.presence_deferred_ifd) flags |= findings_mod.MetadataFlags.presence_deferred;
    if (self.capture) |capture| held: {
        // Held for runWithGrowingDest; if it cannot be held, deliver it
        // now rather than lose it.
        capture.record(.{
            .source = @intFromEnum(source_decoder),
            .code = finding_code,
            .mapped = mapped_finding_code orelse 0,
            .verdict = @intFromEnum(verdict),
            .offset = byte_offset orelse 0,
            .host = host_byte_offset orelse 0,
            .flags = flags,
            .payload = payload,
        }) catch break :held;
        return;
    }
    cb(
        self.finding_userdata,
        @intFromEnum(source_decoder),
        finding_code,
        mapped_finding_code orelse 0,
        @intFromEnum(verdict),
        byte_offset orelse 0,
        host_byte_offset orelse 0,
        flags,
        if (payload.len > 0) payload.ptr else null,
        payload.len,
    );
}

/// Finding 23 for a structure that runs past the end of the file, through
/// `cb` (a no-op when null): verdict corrupt, the 40-byte payload of
/// docs/plan_context/extent-past-eof.md, anchored on the declaring entry or
/// else the declared start, exact. Static so open can emit it for IFD 0.
fn encodeExtent(ifd_index: u32, e: ifd_mod.ExtentPastEof, payload: *[findings_mod.extent_past_eof_payload_len]u8) void {
    std.mem.writeInt(u32, payload[0..4], ifd_index, .little);
    std.mem.writeInt(u16, payload[4..6], @intFromEnum(e.kind), .little);
    std.mem.writeInt(u16, payload[6..8], e.tag, .little);
    std.mem.writeInt(u64, payload[8..16], e.start, .little);
    std.mem.writeInt(u64, payload[16..24], e.length, .little);
    std.mem.writeInt(u64, payload[24..32], e.file_size, .little);
    std.mem.writeInt(u64, payload[32..40], e.entry_offset orelse std.math.maxInt(u64), .little);
}

/// Finding 23 from a live decoder: the same record, with the per-IFD
/// flags `emitDetailed` adds.
pub fn emitExtentPastEof(self: *Decoder, ifd_index: u32, e: ifd_mod.ExtentPastEof) void {
    var payload: [findings_mod.extent_past_eof_payload_len]u8 = undefined;
    encodeExtent(ifd_index, e, &payload);
    const anchor = e.entry_offset orelse e.start;
    noteDiscrepancy(self, .@"error", anchor, "extent_past_eof");
    emitDetailed(
        self,
        @intCast(@intFromEnum(findings_mod.InfoFinding.extent_past_eof)),
        null,
        .corrupt,
        anchor,
        null,
        true,
        &payload,
    );
}

pub fn emitExtentTo(cb: findings_mod.Callback, userdata: ?*anyopaque, ifd_index: u32, e: ifd_mod.ExtentPastEof) void {
    const callback = cb orelse return;
    var payload: [findings_mod.extent_past_eof_payload_len]u8 = undefined;
    encodeExtent(ifd_index, e, &payload);
    const flags = findings_mod.MetadataFlags.byte_offset_present | findings_mod.MetadataFlags.offset_is_exact;
    callback(
        userdata,
        @intFromEnum(findings_mod.SourceDecoder.tiffz),
        @intCast(@intFromEnum(findings_mod.InfoFinding.extent_past_eof)),
        0,
        @intFromEnum(findings_mod.Verdict.corrupt),
        e.entry_offset orelse e.start,
        0,
        flags,
        &payload,
        payload.len,
    );
}

/// Record a validation discrepancy. The first error wins. An error
/// replaces a warning. A warning does not replace an error. Limits
/// are reach and are not recorded here.
pub fn noteDiscrepancy(self: *Decoder, class: ReportClass, offset: ?u64, type_name: [:0]const u8) void {
    if (self.discrepancy) |existing| {
        if (existing.class == .@"error") return;
        if (class != .@"error") return;
    }
    self.discrepancy = .{
        .class = class,
        .offset = offset,
        .type_name = type_name,
    };
}

pub fn noteFileClaim(self: *Decoder, err: errors.Error, offset: ?u64) void {
    if (errors.isLimit(err)) return;
    noteDiscrepancy(self, .@"error", offset, @errorName(err));
}

/// Record the first limit site. A later backfill must not overwrite it.
pub fn noteLimit(self: *Decoder, err: errors.Error, offset: u64, ifd_index: u64) errors.Error {
    if (self.limit_progress == null) {
        self.limit_progress = .{
            .offset = offset,
            .ifd_index = ifd_index,
            .bytes = self.budget.bytes,
        };
    }
    return err;
}
