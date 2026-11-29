//! IFD-entry rules across decode stops and graph errors, the fault campaign, replays, ExtraSamples and KNOWN_DEFECT controls.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const twoIfdFile = @import("common/builders.zig").twoIfdFile;
const loadFile = @import("common/io.zig").loadFile;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const afterStopHits = @import("common/recorder.zig").afterStopHits;
const conformanceHits = @import("common/recorder.zig").conformanceHits;
const countConformance = @import("common/recorder.zig").countConformance;
const validateRecording = @import("common/recorder.zig").validateRecording;


// Single-byte IFD-entry faults from the master-42 corruption campaign
// (docs/plan_context/ifd_fault_cases.md). validate ruled them all corrupt
// (2026-11-03 and 2026-11-04). Each is rebuilt from its seed. It must fail Malformed
// with the expected finding, and that finding's entry offset must contain the
// mutated byte: the offset comes from the case table, not from tiffz.
const IfdFaultCase = struct {
    seed: []const u8,
    offset: usize,
    new_byte: u8,
    finding: tiffz.findings.InfoFinding,
    /// For tag_field_invalid: the tag and reason. For ifd_entries_unsorted:
    /// the corrupted tag ID, which is either the entry's tag or the one before.
    tag: u16,
    reason: u16 = 0,
};

const ifd_fault_cases = [_]IfdFaultCase{
    .{ .seed = "tests/fixtures/zstd/rgb_zstd.tif", .offset = 134, .new_byte = 0x10, .finding = .tag_field_invalid, .tag = 301, .reason = 2 },
    .{ .seed = "tests/fixtures/lerc/gray16_lerc.tif", .offset = 134, .new_byte = 0x21, .finding = .tag_field_invalid, .tag = 339, .reason = 2 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 119, .new_byte = 0x21, .finding = .ifd_entries_unsorted, .tag = 8476 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 139, .new_byte = 0x01, .finding = .tag_field_invalid, .tag = 339, .reason = 3 },
    .{ .seed = "tests/fixtures/photometric/ycbcr.tif", .offset = 911, .new_byte = 0x11, .finding = .ifd_entries_unsorted, .tag = 4380 },
    .{ .seed = "tests/fixtures/photometric/ycbcr.tif", .offset = 871, .new_byte = 0x01, .finding = .tag_field_invalid, .tag = 274, .reason = 3 },
    .{ .seed = "tests/fixtures/photometric/cmyk.tif", .offset = 1096, .new_byte = 0x0b, .finding = .tag_field_invalid, .tag = 266, .reason = 1 },
    .{ .seed = "tests/fixtures/photometric/rgb16.tif", .offset = 1583, .new_byte = 0x21, .finding = .ifd_entries_unsorted, .tag = 8451 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 83, .new_byte = 0xfe, .finding = .ifd_entries_unsorted, .tag = 65045 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 191, .new_byte = 0x78, .finding = .ifd_entries_unsorted, .tag = 30897 },
    .{ .seed = "tests/fixtures/photometric/cmyk.tif", .offset = 1102, .new_byte = 0xfe, .finding = .tag_field_invalid, .tag = 266, .reason = 3 },
    .{ .seed = "tests/fixtures/predictor/predictor3_deflate_fp32.tif", .offset = 119, .new_byte = 0xfe, .finding = .ifd_entries_unsorted, .tag = 65052 },
    // Pinned after the value sets moved the sniper draw (validate, 2026-11-04).
    .{ .seed = "tests/fixtures/photometric/rgb16.tif", .offset = 1603, .new_byte = 0x04, .finding = .tag_field_invalid, .tag = 262, .reason = 3 },
    .{ .seed = "tests/fixtures/geotiff/gray16_geotiff.tif", .offset = 55, .new_byte = 0x40, .finding = .tag_field_invalid, .tag = 259, .reason = 3 },
};

fn validateWithLimits(allocator: std.mem.Allocator, bytes: []const u8, recorder: *FindingRecorder, limits: tiffz.Limits) !void {
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.openWithLimits(allocator, src, limits);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
}

// validate, 2026-11-04 (docs/plan_context/reach-gap.md): after a decode or
// graph stop, the directory rules of every parsed IFD still run. The stopping
// error is unchanged and still the one returned; after a limit, OutOfMemory or
// Bug nothing more runs. Each test pairs the faulted file with a control whose
// IFD 1 is clean, so the stopping error is shown to be the same.
test "IFD-entry rules: a directory fault after a decode stop is still reported, and the stop is unchanged" {
    const allocator = std.testing.allocator;
    const not_zlib = [_]u8{ 0xff, 0xff, 0xff, 0xff };
    var stops: [2]anyerror = undefined;
    for ([_]u16{ 1, 9 }, 0..) |orientation, k| {
        const bytes = try twoIfdFile(allocator, 8, &not_zlib, orientation, 0);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        if (validateRecording(allocator, bytes, &recorder)) |_| return error.TestUnexpectedResult else |err| stops[k] = err;
        try std.testing.expectEqual(@as(usize, if (orientation == 9) 1 else 0), conformanceHits(&recorder, 1, 274));
        try std.testing.expectEqual(conformanceHits(&recorder, 1, 274), afterStopHits(&recorder, 1, 274));
    }
    try std.testing.expectEqual(stops[0], stops[1]);
}

test "IFD-entry rules: after a graph error, the IFDs parsed before it are checked in walk order" {
    const allocator = std.testing.allocator;
    var stops: [2]anyerror = undefined;
    for ([_]u16{ 1, 9 }, 0..) |orientation, k| {
        // IFD 1's next-IFD offset points past the end of the file.
        const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, orientation, 0x7fff_fff0);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        if (validateRecording(allocator, bytes, &recorder)) |_| return error.TestUnexpectedResult else |err| stops[k] = err;
        try std.testing.expectEqual(@as(usize, if (orientation == 9) 1 else 0), conformanceHits(&recorder, 1, 274));
        try std.testing.expectEqual(conformanceHits(&recorder, 1, 274), afterStopHits(&recorder, 1, 274));
    }
    try std.testing.expectEqual(stops[0], stops[1]);
}

test "IFD-entry rules: after a limit stop, the directory rules still run for the IFDs not reached" {
    // validate, 2026-11-05, reversing 2026-11-04: a limit is a claim about
    // tiffz and a corrupt record one about the file, so a limit never hides
    // the records. The limit is still the error returned.
    const allocator = std.testing.allocator;
    for ([_]u16{ 1, 9 }) |orientation| {
        const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, orientation, 0);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        try std.testing.expectError(error.LimitExceededStripCount, validateWithLimits(allocator, bytes, &recorder, .{ .max_strips_or_tiles = 0 }));
        try std.testing.expectEqual(@as(usize, if (orientation == 9) 1 else 0), conformanceHits(&recorder, 1, 274));
        try std.testing.expectEqual(conformanceHits(&recorder, 1, 274), afterStopHits(&recorder, 1, 274));
    }
}

test "IFD-entry rules: a directory fault the walk reaches carries no after_stop flag" {
    // The control for the three tests above: the same file with no stop.
    // IFD 1's Orientation 9 is reported by the walk itself, so its record
    // has MetadataFlags.after_stop clear, and validation still fails
    // Malformed once the walk ends.
    const allocator = std.testing.allocator;
    const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 9, 0);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &recorder));
    try std.testing.expectEqual(@as(usize, 1), conformanceHits(&recorder, 1, 274));
    try std.testing.expectEqual(@as(usize, 0), afterStopHits(&recorder, 1, 274));
    for (recorder.findings.items) |f| try std.testing.expect(!f.after_stop);
}

test "IFD-entry faults: every clean seed validates without a directory-rule finding" {
    const allocator = std.testing.allocator;
    for (ifd_fault_cases) |case| {
        const bytes = try loadFile(allocator, case.seed);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        validateRecording(allocator, bytes, &recorder) catch |err| {
            std.debug.print("seed {s}: {s}\n", .{ case.seed, @errorName(err) });
            return err;
        };
        try std.testing.expectEqual(@as(usize, 0), countConformance(&recorder));
    }
}

test "IFD-entry faults: each campaign case is corrupt at the mutated entry" {
    const allocator = std.testing.allocator;
    for (ifd_fault_cases, 1..) |case, number| {
        const bytes = try loadFile(allocator, case.seed);
        defer allocator.free(bytes);
        try std.testing.expect(bytes[case.offset] != case.new_byte);
        bytes[case.offset] = case.new_byte;

        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const result = validateRecording(allocator, bytes, &recorder);
        std.testing.expectError(error.Malformed, result) catch |err| {
            std.debug.print("case {d} ({s} @ {d}) was not rejected Malformed\n", .{ number, case.seed, case.offset });
            return err;
        };

        var matched = false;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz or f.finding_code != @intFromEnum(case.finding)) continue;
            try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, f.verdict);
            try std.testing.expect(f.offset_is_exact);
            const p = f.payload_bytes;
            const entry_offset = std.mem.readInt(u64, p[8..16], .little);
            try std.testing.expectEqual(@as(?u64, entry_offset), f.byte_offset);
            const tag = std.mem.readInt(u16, p[16..18], .little);
            const hit = switch (case.finding) {
                .ifd_entries_unsorted => blk: {
                    try std.testing.expectEqual(@as(usize, 20), f.payload_len);
                    const prev = std.mem.readInt(u16, p[18..20], .little);
                    // The corrupted entry is this one or the one before it.
                    const in_reach = case.offset + 12 >= entry_offset and case.offset < entry_offset + 12;
                    break :blk in_reach and (tag == case.tag or prev == case.tag);
                },
                .tag_field_invalid => blk: {
                    try std.testing.expectEqual(@as(usize, 38), f.payload_len);
                    const reason = std.mem.readInt(u16, p[18..20], .little);
                    break :blk tag == case.tag and reason == case.reason and
                        case.offset >= entry_offset and case.offset < entry_offset + 12;
                },
                else => unreachable,
            };
            if (hit) matched = true;
        }
        if (!matched) {
            std.debug.print("case {d} ({s} @ {d}): no matching finding; got:\n", .{ number, case.seed, case.offset });
            for (recorder.findings.items) |f| std.debug.print("  source {s} code {d} verdict {s}\n", .{ @tagName(f.source), f.finding_code, @tagName(f.verdict) });
            return error.TestExpectedEqual;
        }
    }
}

// A detected campaign case that a draw shift stopped drawing. The sniper
// checksummed floor fell from 47 to 46 only because this case was no longer
// drawn (validate, 2026-11-04); pinning it means the floor is not the only
// record that it is detected. One bit in the Deflate stream; libtiff reports
// "ZIPDecode: Decoding error at scanline 0".
test "corruption replay: predictor3_deflate_fp32.tif sniper round 378 case 11 is detected" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor3_deflate_fp32.tif");
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(u8, 0x31), bytes[638]);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try validateRecording(allocator, bytes, &recorder);
    bytes[638] = 0x21;
    var mutated = FindingRecorder.init(allocator);
    defer mutated.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &mutated));
}

// ExtraSamples end to end on a real RGBA file: strike.tif is LZW RGB with
// SamplesPerPixel 4 and one associated-alpha ExtraSamples entry (big-endian,
// entry 15 of the IFD at 110206). SamplesPerPixel must be 3 color channels
// plus the ExtraSamples count (TIFF 6.0 p. 32; validate, 2026-11-04), so a
// count of 2 is a count fault on ExtraSamples.
test "ExtraSamples: strike.tif validates clean, and a count that leaves too few color channels is corrupt" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/lzw/strike.tif");
    defer allocator.free(bytes);
    const entry: usize = 110206 + 2 + 15 * 12;
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x52, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01 }, bytes[entry..][0..8]);

    var clean = FindingRecorder.init(allocator);
    defer clean.deinit();
    try validateRecording(allocator, bytes, &clean);
    try std.testing.expectEqual(@as(usize, 0), countConformance(&clean));

    bytes[entry + 7] = 2; // count 2: inline values 1, 0
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.Malformed, validateRecording(allocator, bytes, &recorder));
    try std.testing.expectEqual(@as(usize, 1), countConformance(&recorder));
    var matched: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
        try std.testing.expectEqual(@as(?u64, entry), f.byte_offset);
        try std.testing.expectEqual(@as(u16, 338), std.mem.readInt(u16, f.payload_bytes[16..18], .little));
        try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, f.payload_bytes[18..20], .little));
        matched += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), matched);
}

// Synthetic KNOWN_DEFECT registry controls for validate (2026-11-04), built
// by tests/fixtures/known_defect/gen.pl from the TIFF 6.0 field definitions.
// The owner admitted two producer patterns in validate's registry: Kodak DCS
// MinSampleValue with one value where SamplesPerPixel is 3, and Canon CR2
// IFD0 BitsPerSample [8, 8, 8] with SamplesPerPixel absent. tiffz's findings
// do not change: each file fails Malformed with exactly these finding-18
// records (IFD index, tag, reason), and the near-matches still fail while
// breaking the registry signature. Since the presence finding (validate,
// 2026-11-05), each file is also pinned to its exact tag_presence_invalid
// records (IFD index, tag, reason): the Canon IFD0 shape has no
// PhotometricInterpretation, as the real CR2 IFD0 does not, and the Kodak
// fixtures carry X/YResolution so they stay focused on MinSampleValue.
const RecordKey = struct { ifd: u32, tag: u16, reason: u16 };
const KnownDefectFixture = struct {
    path: []const u8,
    faults: []const RecordKey,
    presence: []const RecordKey = &.{},
};
const canon_ifd0_photometric = [_]RecordKey{.{ .ifd = 0, .tag = 262, .reason = 1 }};
const known_defect_fixtures = [_]KnownDefectFixture{
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-exemplar.tif", .faults = &.{.{ .ifd = 0, .tag = 280, .reason = 2 }} },
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-near-count2.tif", .faults = &.{.{ .ifd = 0, .tag = 280, .reason = 2 }} },
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-near-spp4.tif", .faults = &.{.{ .ifd = 0, .tag = 280, .reason = 2 }} },
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-near-max-short.tif", .faults = &.{ .{ .ifd = 0, .tag = 280, .reason = 2 }, .{ .ifd = 0, .tag = 281, .reason = 2 } } },
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-exemplar.tif", .faults = &.{.{ .ifd = 0, .tag = 258, .reason = 2 }}, .presence = &canon_ifd0_photometric },
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-near-8-8-16.tif", .faults = &.{.{ .ifd = 0, .tag = 258, .reason = 2 }}, .presence = &canon_ifd0_photometric },
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-near-count2.tif", .faults = &.{.{ .ifd = 0, .tag = 258, .reason = 2 }}, .presence = &canon_ifd0_photometric },
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-near-subifd.tif", .faults = &.{.{ .ifd = 1, .tag = 258, .reason = 2 }}, .presence = &.{.{ .ifd = 1, .tag = 262, .reason = 1 }} },
    // Three YCbCr IFDs, MinSampleValue count 3 in IFD0 and count 1 in IFDs 1 and 2: the
    // signature is per IFD, so only the faulty IFDs are reported.
    .{ .path = "tests/fixtures/known_defect/kodak-minsamplevalue-near-one-ifd-sound.tif", .faults = &.{ .{ .ifd = 1, .tag = 280, .reason = 2 }, .{ .ifd = 2, .tag = 280, .reason = 2 } } },
    // Count-rule control: the Canon IFD0 shape with SamplesPerPixel 3 written
    // has no finding 18, only the Photometric presence record (validate,
    // 2026-11-05: it stays a control for the count rule).
    .{ .path = "tests/fixtures/known_defect/canon-cr2-ifd0-bps-control-spp-present.tif", .faults = &.{}, .presence = &canon_ifd0_photometric },
};

test "KNOWN_DEFECT controls: each synthetic exemplar, near-match and control fails with exactly its finding-18 and presence records" {
    const allocator = std.testing.allocator;
    for (known_defect_fixtures) |fixture| {
        const bytes = try loadFile(allocator, fixture.path);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        const result = validateRecording(allocator, bytes, &recorder);
        std.testing.expectError(error.Malformed, result) catch |err| {
            std.debug.print("{s}: not rejected Malformed\n", .{fixture.path});
            return err;
        };
        const field_invalid = @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid);
        const presence_invalid = @intFromEnum(tiffz.findings.InfoFinding.tag_presence_invalid);
        var got_faults: usize = 0;
        var got_presence: usize = 0;
        for (recorder.findings.items) |f| {
            if (f.source != .tiffz) continue;
            if (f.verdict == .corrupt and f.finding_code != field_invalid and f.finding_code != presence_invalid) {
                std.debug.print("{s}: unexpected corrupt finding {d}\n", .{ fixture.path, f.finding_code });
                return error.TestUnexpectedResult;
            }
            if (f.finding_code != field_invalid and f.finding_code != presence_invalid) continue;
            const p = f.payload_bytes;
            // Both payloads open with the IFD index, and carry tag and reason at 16..20.
            const key = RecordKey{
                .ifd = std.mem.readInt(u32, p[0..4], .little),
                .tag = std.mem.readInt(u16, p[16..18], .little),
                .reason = std.mem.readInt(u16, p[18..20], .little),
            };
            const wanted = if (f.finding_code == field_invalid) fixture.faults else fixture.presence;
            var expected = false;
            for (wanted) |want| expected = expected or std.meta.eql(want, key);
            if (!expected) {
                std.debug.print("{s}: unexpected finding {d} ifd {d} tag {d} reason {d}\n", .{ fixture.path, f.finding_code, key.ifd, key.tag, key.reason });
                return error.TestUnexpectedResult;
            }
            if (f.finding_code == field_invalid) got_faults += 1 else got_presence += 1;
        }
        std.testing.expectEqual(fixture.faults.len, got_faults) catch |err| {
            std.debug.print("{s}: {d} finding-18 records, want {d}\n", .{ fixture.path, got_faults, fixture.faults.len });
            return err;
        };
        std.testing.expectEqual(fixture.presence.len, got_presence) catch |err| {
            std.debug.print("{s}: {d} presence records, want {d}\n", .{ fixture.path, got_presence, fixture.presence.len });
            return err;
        };
    }
}
