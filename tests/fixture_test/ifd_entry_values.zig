//! IFD-entry rules: field types, the enumerated value rows and their rule table,
//! and the ASCII type rule on tags without a row (finding 26).
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const loadFile = @import("common/io.zig").loadFile;
const grayWithRaw = @import("common/builders.zig").grayWithRaw;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const countConformance = @import("common/recorder.zig").countConformance;
const validateRecording = @import("common/recorder.zig").validateRecording;
const rowFaults = @import("common/rows.zig").rowFaults;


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

/// gray16_lerc.tif's IFD 0 entry 11 (at byte 142) is GDAL_METADATA (42112,
/// private, no conformance row): ASCII, 114 bytes at 178, so byte 291 is its
/// NUL. Exploration replay: master 2026112923, bolter round 272, overwrote
/// that NUL with 0xFF, and tiffz accepted the file silently.
const lerc_fixture = "tests/fixtures/lerc/gray16_lerc.tif";
const gdal_entry_at = 142;
const gdal_nul_at = 291;

/// Validate `bytes`, which must pass, and return the finding 26 records.
fn asciiDeviations(allocator: std.mem.Allocator, bytes: []const u8, recorder: *FindingRecorder) !usize {
    try validateRecording(allocator, bytes, recorder);
    try std.testing.expectEqual(@as(usize, 0), countConformance(recorder));
    return recorder.count(.ascii_type_deviation);
}

test "finding 26: GDAL_METADATA with its NUL overwritten is a warning on the entry, and the file still validates" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, lerc_fixture);
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(u8, 0), bytes[gdal_nul_at]);
    {
        // Control: the intact file has no finding 26.
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        try std.testing.expectEqual(@as(usize, 0), try asciiDeviations(allocator, bytes, &recorder));
    }
    bytes[gdal_nul_at] = 0xFF;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectEqual(@as(usize, 1), try asciiDeviations(allocator, bytes, &recorder));
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.ascii_type_deviation)) continue;
        const p = f.payload_bytes;
        try std.testing.expectEqual(tiffz.findings.Verdict.valid, f.verdict);
        try std.testing.expectEqual(@as(usize, 38), f.payload_len);
        try std.testing.expectEqual(@as(?u64, gdal_entry_at), f.byte_offset);
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[0..4], .little)); // IFD 0
        try std.testing.expectEqual(@as(u32, 11), std.mem.readInt(u32, p[4..8], .little)); // entry 11
        try std.testing.expectEqual(@as(u64, gdal_entry_at), std.mem.readInt(u64, p[8..16], .little));
        try std.testing.expectEqual(@as(u16, 42112), std.mem.readInt(u16, p[16..18], .little));
        try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, p[18..20], .little)); // reason value
        try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, p[20..22], .little)); // ASCII
        try std.testing.expectEqual(@as(u64, 114), std.mem.readInt(u64, p[22..30], .little));
        try std.testing.expectEqual(@as(u64, 178), std.mem.readInt(u64, p[30..38], .little));
    }
}

test "finding 26 control: the same overwritten NUL under Copyright, a tag with a row, is finding 18 and fails" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, lerc_fixture);
    defer allocator.free(bytes);
    // Retag entry 11 as Copyright (33432), which keeps the entries sorted
    // (339 < 33432 < 50674).
    try std.testing.expectEqual(@as(u16, 42112), std.mem.readInt(u16, bytes[gdal_entry_at..][0..2], .little));
    std.mem.writeInt(u16, bytes[gdal_entry_at..][0..2], 33432, .little);
    {
        // With its NUL intact the value is good 7-bit ASCII: no record.
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        try std.testing.expectEqual(@as(usize, 0), try asciiDeviations(allocator, bytes, &recorder));
    }
    bytes[gdal_nul_at] = 0xFF;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &recorder));
    try std.testing.expectEqual(@as(usize, 0), recorder.count(.ascii_type_deviation));
    try std.testing.expectEqual(@as(usize, 1), recorder.count(.tag_field_invalid));
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
        try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, f.verdict);
        try std.testing.expectEqual(@as(u16, 33432), std.mem.readInt(u16, f.payload_bytes[16..18], .little));
        try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, f.payload_bytes[18..20], .little));
    }
}
