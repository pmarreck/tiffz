//! Directory rules over one parsed IFD: the conformance faults, required
//! tags, GeoTIFF keys, "should" deviations and Compression 7 segment
//! geometry, each emitted as a finding. They read only parsed entries, so
//! they also run over IFDs a stopping error left unreached.

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const compressions_jpeg = @import("../compressions/jpeg.zig");
const findings_mod = @import("../findings.zig");
const conformance = @import("../ifd_conformance.zig");
const ascii_type = @import("../ascii_type.zig");
const jpeg_geometry = @import("../jpeg_geometry.zig");
const presence = @import("../ifd_presence.zig");
const geokey = @import("../geokey_check.zig");
const Decoder = @import("../decoder.zig").Decoder;
const report = @import("report.zig");
const ifd_graph = @import("ifd_graph.zig");
const walk = @import("walk.zig");
const chunk_geometry = @import("chunk_geometry.zig");
const ifd_scalars = @import("ifd_scalars.zig");
const readYCbCrSubSampling = ifd_scalars.readYCbCrSubSampling;
const readScalarU32 = ifd_scalars.readScalarU32;
const readScalarU16 = ifd_scalars.readScalarU16;
const ChunkLayout = chunk_geometry.ChunkLayout;

/// Check one IFD against the directory rules in `ifd_conformance` and emit
/// a corrupt finding per fault. Notes the first fault for progress and
/// returns whether there was any. Validation fails Malformed once the
/// walk ends, so every page is still decoded for reach.
/// `dng` is what IFD 0 declares about DNG (`conformance.Dng.fromIfd0`).
pub fn checkIfdConformance(self: *Decoder, dir: *const Ifd, ifd_index: usize, dng: ?conformance.Dng) errors.Error!bool {
    var faults: std.ArrayListUnmanaged(conformance.Fault) = .empty;
    defer faults.deinit(self.allocator);
    try conformance.check(self.allocator, dir, self.endian, dng, &faults);
    const ifd_offset = ifd_graph.ifdFileOffset(self, ifd_index) orelse return error.Bug;
    for (faults.items) |fault| {
        const entry_offset = conformance.entryOffset(ifd_offset, fault.entryIndex(), dir.offset_width);
        const finding: findings_mod.InfoFinding = switch (fault) {
            .unsorted => .ifd_entries_unsorted,
            .field_invalid => .tag_field_invalid,
        };
        report.noteDiscrepancy(self, .@"error", entry_offset, switch (fault) {
            .unsorted => "ifd_entries_unsorted",
            .field_invalid => "tag_field_invalid",
        });
        var buf: [conformance.max_payload_len]u8 = undefined;
        report.emitDetailed(
            self,
            @intCast(@intFromEnum(finding)),
            null,
            .corrupt,
            entry_offset,
            null,
            true,
            conformance.encodePayload(fault, @intCast(ifd_index), entry_offset, &buf),
        );
    }
    try checkIfdAsciiType(self, dir, ifd_index, ifd_offset, dng);
    const required = checkIfdPresence(self, dir, ifd_index, ifd_offset);
    const geo = try checkIfdGeoKeys(self, dir, ifd_index, ifd_offset);
    try checkIfdShould(self, dir, ifd_index, ifd_offset, dng);
    return faults.items.len > 0 or required or geo;
}

/// InfoFinding 26, `ascii_type_deviation`, for one IFD (`ascii_type`): an
/// ASCII entry that no conformance row checks and that breaks TIFF 6.0's
/// ASCII type rule. Verdict valid, a warning; it never fails validation.
/// Same payload and anchor as finding 18.
fn checkIfdAsciiType(self: *Decoder, dir: *const Ifd, ifd_index: usize, ifd_offset: u64, dng: ?conformance.Dng) error{OutOfMemory}!void {
    var faults: std.ArrayListUnmanaged(conformance.Fault) = .empty;
    defer faults.deinit(self.allocator);
    try ascii_type.check(self.allocator, dir, self.endian, dng, &faults);
    for (faults.items) |fault| {
        const entry_offset = conformance.entryOffset(ifd_offset, fault.entryIndex(), dir.offset_width);
        report.noteDiscrepancy(self, .warning, entry_offset, "ascii_type_deviation");
        var buf: [conformance.max_payload_len]u8 = undefined;
        report.emitDetailed(
            self,
            @intCast(@intFromEnum(findings_mod.InfoFinding.ascii_type_deviation)),
            null,
            .valid,
            entry_offset,
            null,
            true,
            conformance.encodePayload(fault, @intCast(ifd_index), entry_offset, &buf),
        );
    }
}

/// GeoTIFF Tier 2 and Tier 3 for one IFD (`geokey_check`), one finding per
/// record by the rule's class: InfoFinding 21 `geokey_invalid` (corrupt)
/// or 24 `geokey_deviation` (valid, a warning). True if any record is
/// corrupt.
fn checkIfdGeoKeys(self: *Decoder, dir: *const Ifd, ifd_index: usize, ifd_offset: u64) error{OutOfMemory}!bool {
    var records: std.ArrayListUnmanaged(geokey.Record) = .empty;
    defer records.deinit(self.allocator);
    try geokey.check(self.allocator, dir, self.endian, &records);
    var corrupt = false;
    for (records.items) |record| {
        const anchor = if (record.entry_index) |i| conformance.entryOffset(ifd_offset, i, dir.offset_width) else ifd_offset;
        const code: findings_mod.InfoFinding, const verdict: findings_mod.Verdict = switch (record.rule.class()) {
            .invalid => .{ .geokey_invalid, .corrupt },
            .deviation => .{ .geokey_deviation, .valid },
        };
        switch (record.rule.class()) {
            .invalid => {
                corrupt = true;
                report.noteDiscrepancy(self, .@"error", anchor, "geokey_invalid");
            },
            .deviation => report.noteDiscrepancy(self, .warning, anchor, "geokey_deviation"),
        }
        var buf: [geokey.payload_len]u8 = undefined;
        report.emitDetailed(
            self,
            @intCast(@intFromEnum(code)),
            null,
            verdict,
            anchor,
            null,
            true,
            geokey.encodePayload(record, @intCast(ifd_index), anchor, &buf),
        );
    }
    return corrupt;
}

/// InfoFinding 22, `should_deviation`, for one IFD: a "should" a writer
/// ignored (`conformance.checkShould`). Verdict valid; it never fails
/// validation (validate maps it to INFO).
fn checkIfdShould(self: *Decoder, dir: *const Ifd, ifd_index: usize, ifd_offset: u64, dng: ?conformance.Dng) error{OutOfMemory}!void {
    var rows: std.ArrayListUnmanaged(conformance.Should) = .empty;
    defer rows.deinit(self.allocator);
    try conformance.checkShould(self.allocator, dir, ifd_index, self.endian, dng, &rows);
    for (rows.items) |row| {
        const anchor = if (row.entry_index) |i| conformance.entryOffset(ifd_offset, i, dir.offset_width) else ifd_offset;
        var buf: [conformance.should_payload_len]u8 = undefined;
        report.emitDetailed(
            self,
            @intCast(@intFromEnum(findings_mod.InfoFinding.should_deviation)),
            null,
            .valid,
            anchor,
            null,
            true,
            conformance.encodeShould(row, @intCast(ifd_index), anchor, &buf),
        );
    }
}

/// `tag_presence_invalid` for one IFD (`ifd_presence`), emitted as a
/// corrupt finding per record; true if any. The X/YResolution rows stay
/// off until the owner signs off (validate, 2026-11-05).
fn checkIfdPresence(self: *Decoder, dir: *const Ifd, ifd_index: usize, ifd_offset: u64) bool {
    const result = presence.check(dir, .{ .resolution = false });
    for (result.items()) |record| {
        const anchor = if (record.entry_index) |i| conformance.entryOffset(ifd_offset, i, dir.offset_width) else ifd_offset;
        report.noteDiscrepancy(self, .@"error", anchor, "tag_presence_invalid");
        var buf: [presence.payload_len]u8 = undefined;
        report.emitDetailed(
            self,
            @intCast(@intFromEnum(findings_mod.InfoFinding.tag_presence_invalid)),
            null,
            .corrupt,
            anchor,
            null,
            true,
            presence.encodePayload(record, @intCast(ifd_index), anchor, &buf),
        );
    }
    return result.len > 0;
}

/// What the file declares about DNG (IFD 0's DNGVersion), with the raw
/// IFD's ColorPlanes from every parsed IFD; null when it is not DNG.
pub fn dngContext(self: *const Decoder) ?conformance.Dng {
    if (self.ifds.items.len == 0) return null;
    var d = conformance.Dng.fromIfd0(&self.ifds.items[0], self.endian) orelse return null;
    d.color_planes = conformance.colorPlanes(self.ifds.items, self.endian);
    return d;
}

/// After a stopping error, check the directory rules of every parsed IFD
/// the walk did not reach, in walk order. Best effort: running out of
/// memory here ends the pass and keeps the original error. Its records
/// carry `MetadataFlags.after_stop` (owner, option B; validate
/// numbered the bit 2026-11-06), so a matcher can scope a signature to
/// the walk that was reached.
pub fn checkUnreachedConformance(self: *Decoder) void {
    if (self.ifds.items.len == 0) return;
    self.after_stop_pass = true;
    defer self.after_stop_pass = false;
    defer self.presence_deferred_ifd = false;
    const dng = dngContext(self);
    var i = self.rules_checked;
    while (i < self.ifds.items.len) : (i += 1) {
        self.presence_deferred_ifd = presence.deferred(&self.ifds.items[i]);
        if (self.presence_deferred_ifd) noteDeferredPresence(self, i) catch return;
        _ = checkIfdConformance(self, &self.ifds.items[i], i, dng) catch return;
        _ = checkJpegGeometry(self, &self.ifds.items[i], i, dng) catch return;
    }
    self.rules_checked = self.ifds.items.len;
}

/// IFDs whose presence check did not run (finding 20), in walk order,
/// from the last `validateAllStripsAndTiles`, including IFDs the post-stop
/// pass checked. Reach, not a record (validate, 2026-11-07).
pub fn presenceDeferred(self: *const Decoder) []const presence.DeferredPresence {
    return self.presence_deferred_list.items;
}

/// Record IFD `ifd_index` as deferred once: the post-stop pass can revisit
/// the IFD the walk stopped in.
pub fn noteDeferredPresence(self: *Decoder, ifd_index: usize) error{OutOfMemory}!void {
    const items = self.presence_deferred_list.items;
    if (items.len > 0 and items[items.len - 1].ifd_index == ifd_index) return;
    try self.presence_deferred_list.append(self.allocator, .{ .ifd_index = @intCast(ifd_index), .reason = .jpeg_interchange_format_only });
}

/// Finding 19 over one IFD (owner-approved 2026-11-04; reach per
/// validate, 2026-11-05): a structural check of each Compression 7
/// segment's marker stream up to its frame header, with no entropy
/// decoding, so it applies whether or not the segment decodes and, like
/// the directory rules, to IFDs a stopping error left unreached. A
/// segment whose markers do not parse (jpegz `frameHeader` fails), or
/// that cannot be read, contributes nothing and is not examined. Reads
/// grow from 4 KiB, never past the segment's byte count or
/// `max_compressed_strip_bytes`. True if any record was emitted.
pub fn checkJpegGeometry(self: *Decoder, dir: *const Ifd, ifd_index: usize, dng: ?conformance.Dng) errors.Error!bool {
    const compression = (readScalarU16(dir.*, tags.compression, self.endian) catch return false) orelse tags.compression_none;
    if (compression != tags.compression_jpeg) return false;
    const layout = (chunk_geometry.chunkLayout(self, dir) catch return false) orelse return false;
    var fields = jpegGeometryFields(self, dir, ifd_index, layout) catch |err| {
        if (err == error.OutOfMemory) return err;
        return false;
    };
    fields.dng_baseline = conformance.dngBaselineJpeg(dir, self.endian, dng);
    var acc = jpeg_geometry.Accumulator{ .fields = fields };
    var buf: []u8 = &.{};
    defer self.allocator.free(buf);
    var segment: u32 = 0;
    while (segment < layout.count) : (segment += 1) {
        const offset = dir.arrayElementU64(layout.offsets_tag, segment, self.endian, self.source) catch continue;
        const count = dir.arrayElementU64(layout.counts_tag, segment, self.endian, self.source) catch continue;
        const cap: u64 = @min(count, self.limits.max_compressed_strip_bytes);
        var want: u64 = @min(cap, 4096);
        while (want > 0) {
            if (buf.len < want) {
                const grown = self.allocator.realloc(buf, @intCast(want)) catch return error.OutOfMemory;
                buf = grown;
            }
            // A read failure leaves the segment unexamined; the decode
            // reports it. Running out of the byte budget is a limit, as
            // anywhere else.
            const got = self.source.readAt(buf[0..@intCast(want)], offset) catch |raw| {
                const err = parser.source.preserveReadError(raw);
                if (errors.isLimit(err)) return report.noteLimit(self, err, self.budget.last_offset, ifd_index);
                break;
            };
            if (compressions_jpeg.jpegz.frameHeader(buf[0..got])) |frame| {
                acc.add(segment, offset + frame.sof_offset, &frame);
                break;
            } else |err| {
                // Only a header cut off by the read itself earns a longer read.
                if (err != error.Truncated or got < want or want >= cap) break;
                want = @min(cap, want * 2);
            }
        }
    }
    return emitJpegGeometry(self, &acc, ifd_index);
}

/// The fields finding 19 checks one Compression 7 IFD's segments against,
/// with the absolute offset of each entry a record cites. A field whose
/// own encoding is malformed (finding 18's business) disables the rules
/// that need it rather than standing in with a guess.
fn jpegGeometryFields(self: *Decoder, dir: *const Ifd, ifd_index: usize, layout: ChunkLayout) errors.Error!jpeg_geometry.Fields {
    const length = readScalarU32(dir.*, tags.image_length, self.endian) catch null;
    const rows = readScalarU32(dir.*, tags.rows_per_strip, self.endian) catch null;
    const photometric = readScalarU16(dir.*, tags.photometric, self.endian) catch null;
    const planar = (readScalarU16(dir.*, tags.planar_configuration, self.endian) catch null) orelse 1;
    const subsampling: ?[2]u16 = readYCbCrSubSampling(dir.*, self.endian) catch null;
    const photometric_entry = tagEntryOffset(self, dir, ifd_index, tags.photometric);
    return .{
        .tiled = layout.kind == .tile,
        // An absent or unreadable RowsPerStrip or ImageLength leaves one
        // strip per plane as far as rule 1 can tell.
        .multi_strip = if (rows) |r| if (length) |l| r < l else false else false,
        .rows_per_strip = rows orelse 0,
        .tile_width = (readScalarU32(dir.*, tags.tile_width, self.endian) catch null) orelse 0,
        .tile_length = (readScalarU32(dir.*, tags.tile_length, self.endian) catch null) orelse 0,
        .planar = planar,
        .photometric = photometric,
        .subsampling = subsampling orelse .{ 2, 2 },
        .sampling_known = subsampling != null,
        .rows_entry = tagEntryOffset(self, dir, ifd_index, tags.rows_per_strip),
        .tile_width_entry = tagEntryOffset(self, dir, ifd_index, tags.tile_width),
        .tile_length_entry = tagEntryOffset(self, dir, ifd_index, tags.tile_length),
        .sampling_entry = if (photometric == tags.photometric_ycbcr and dir.get(tags.ycbcr_subsampling) != null)
            tagEntryOffset(self, dir, ifd_index, tags.ycbcr_subsampling)
        else
            photometric_entry,
        .planar_entry = tagEntryOffset(self, dir, ifd_index, tags.planar_configuration),
        .compression_entry = tagEntryOffset(self, dir, ifd_index, tags.compression),
    };
}

/// Absolute offset of `tag`'s entry in IFD `ifd_index`, or 0 when absent.
pub fn tagEntryOffset(self: *Decoder, dir: *const Ifd, ifd_index: usize, tag: u16) u64 {
    const base = ifd_graph.ifdFileOffset(self, ifd_index) orelse return 0;
    for (dir.entries, 0..) |entry, i| {
        if (entry.tag == tag) return conformance.entryOffset(base, @intCast(i), dir.offset_width);
    }
    return 0;
}

/// Emit one corrupt finding 19 per rule `acc` saw violated; true if any.
fn emitJpegGeometry(self: *Decoder, acc: *const jpeg_geometry.Accumulator, ifd_index: usize) bool {
    var any = false;
    inline for (@typeInfo(jpeg_geometry.Rule).@"enum".fields) |field| {
        if (acc.record(@enumFromInt(field.value))) |r| {
            any = true;
            report.noteDiscrepancy(self, .@"error", r.sof_offset, "jpeg_segment_geometry_invalid");
            var buf: [jpeg_geometry.payload_len]u8 = undefined;
            report.emitDetailed(
                self,
                @intCast(@intFromEnum(findings_mod.InfoFinding.jpeg_segment_geometry_invalid)),
                null,
                .corrupt,
                r.sof_offset,
                null,
                true,
                jpeg_geometry.encodePayload(r, @intCast(ifd_index), &buf),
            );
        }
    }
    return any;
}
