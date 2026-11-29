//! MetadataFlags, presence deferral, DeferredReason, extent_past_eof and JPEG XL (50002, 52546).
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const jifThumbnailFile = @import("common/builders.zig").jifThumbnailFile;
const twoIfdFile = @import("common/builders.zig").twoIfdFile;
const validateAndDecodeStrip = @import("common/decode.zig").validateAndDecodeStrip;
const loadFile = @import("common/io.zig").loadFile;
const putU32 = @import("common/io.zig").putU32;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const afterStopHits = @import("common/recorder.zig").afterStopHits;
const conformanceHits = @import("common/recorder.zig").conformanceHits;
const validateRecording = @import("common/recorder.zig").validateRecording;


// include/tiffz.h and findings.MetadataFlags must name the same bits: each
// Zig flag `name` has `#define TIFFZ_FINDING_NAME UINT32_C(value)` and the
// header has no flag the Zig side lacks.
test "MetadataFlags: every flag is in the C header with the same value, and no other" {
    const allocator = std.testing.allocator;
    const header = try loadFile(allocator, "include/tiffz.h");
    defer allocator.free(header);
    const decls = @typeInfo(tiffz.findings.MetadataFlags).@"struct".decls;
    inline for (decls) |decl| {
        var upper: [64]u8 = undefined;
        const name = std.ascii.upperString(&upper, decl.name);
        var want_buf: [128]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "#define TIFFZ_FINDING_{s} UINT32_C({d})\n", .{ name, @field(tiffz.findings.MetadataFlags, decl.name) });
        if (std.mem.indexOf(u8, header, want) == null) {
            std.debug.print("include/tiffz.h lacks: {s}", .{want});
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(decls.len, std.mem.count(u8, header, "#define TIFFZ_FINDING_"));
}

/// Validate `bytes`, recording findings, and copy out the deferred-presence
/// list; returns the validation error, if any.
fn validateDeferred(allocator: std.mem.Allocator, bytes: []const u8, recorder: *FindingRecorder, out: *std.ArrayListUnmanaged(tiffz.ifd_presence.DeferredPresence)) !?anyerror {
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    const outcome: ?anyerror = if (dec.validateAllStripsAndTiles(&ws)) |_| null else |err| err;
    try out.appendSlice(allocator, dec.presenceDeferred());
    return outcome;
}

// validate, 2026-11-07: a deferred presence check is reach, listed per file;
// records from that IFD carry MetadataFlags.presence_deferred, and the
// verdict is the same as for the same fault in a strip-located IFD.
test "presence deferral: a JPEGInterchangeFormat-only IFD is listed as reach and its records are flagged" {
    const allocator = std.testing.allocator;
    const strip = [_]u8{ 0x10, 0xf0 };
    var outcomes: [2]?anyerror = undefined;
    for ([_]u16{ 1, 9 }, 0..) |orientation, k| {
        const bytes = try jifThumbnailFile(allocator, 1, &strip, orientation);
        defer allocator.free(bytes);
        var recorder = FindingRecorder.init(allocator);
        defer recorder.deinit();
        var list: std.ArrayListUnmanaged(tiffz.ifd_presence.DeferredPresence) = .empty;
        defer list.deinit(allocator);
        outcomes[k] = try validateDeferred(allocator, bytes, &recorder, &list);
        try std.testing.expectEqual(@as(usize, 1), list.items.len);
        try std.testing.expectEqual(@as(u32, 1), list.items[0].ifd_index);
        try std.testing.expectEqual(tiffz.ifd_presence.DeferredReason.jpeg_interchange_format_only, list.items[0].reason);
        try std.testing.expectEqual(@as(usize, if (orientation == 9) 1 else 0), conformanceHits(&recorder, 1, 274));
        for (recorder.findings.items) |f| {
            // Only the planted IFD 1 fault and any jpegz record on its
            // thumbnail stream come from the deferred IFD; it gets no finding
            // 25 (validate, 2026-11-22).
            try std.testing.expect(!(f.source == .tiffz and f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.ojpeg_best_effort)));
            const from_ifd1 = f.source == .jpegz or (f.source == .tiffz and f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid) and
                std.mem.readInt(u32, f.payload_bytes[0..4], .little) == 1);
            try std.testing.expectEqual(from_ifd1, f.presence_deferred);
            try std.testing.expect(!f.after_stop);
        }
    }
    try std.testing.expectEqual(@as(?anyerror, null), outcomes[0]);
    try std.testing.expectEqual(@as(?anyerror, error.Malformed), outcomes[1]);
}

test "presence deferral: the same fault in a strip-located IFD is unflagged, not listed, and the verdict is the same" {
    const allocator = std.testing.allocator;
    const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 9, 0);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    var list: std.ArrayListUnmanaged(tiffz.ifd_presence.DeferredPresence) = .empty;
    defer list.deinit(allocator);
    try std.testing.expectEqual(@as(?anyerror, error.Malformed), try validateDeferred(allocator, bytes, &recorder, &list));
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
    try std.testing.expectEqual(@as(usize, 1), conformanceHits(&recorder, 1, 274));
    for (recorder.findings.items) |f| try std.testing.expect(!f.presence_deferred);
}

test "presence deferral: after a decode stop, the deferred IFD is still listed and its record carries both flags" {
    const allocator = std.testing.allocator;
    const not_zlib = [_]u8{ 0xff, 0xff, 0xff, 0xff };
    const bytes = try jifThumbnailFile(allocator, 8, &not_zlib, 9);
    defer allocator.free(bytes);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    var list: std.ArrayListUnmanaged(tiffz.ifd_presence.DeferredPresence) = .empty;
    defer list.deinit(allocator);
    try std.testing.expect((try validateDeferred(allocator, bytes, &recorder, &list)) != null);
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqual(@as(u32, 1), list.items[0].ifd_index);
    try std.testing.expectEqual(@as(usize, 1), afterStopHits(&recorder, 1, 274));
    for (recorder.findings.items) |f| {
        if (f.after_stop) try std.testing.expect(f.presence_deferred);
    }
}

// include/tiffz.h and ifd_presence.DeferredReason must name the same values:
// `#define TIFFZ_PRESENCE_DEFERRED_NAME UINT16_C(value)` for each, no other.
test "DeferredReason: every reason is in the C header with the same value, and no other" {
    const allocator = std.testing.allocator;
    const header = try loadFile(allocator, "include/tiffz.h");
    defer allocator.free(header);
    const fields = @typeInfo(tiffz.ifd_presence.DeferredReason).@"enum".fields;
    inline for (fields) |field| {
        var upper: [64]u8 = undefined;
        const name = std.ascii.upperString(&upper, field.name);
        var want_buf: [128]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "#define TIFFZ_PRESENCE_DEFERRED_{s} UINT16_C({d})\n", .{ name, field.value });
        if (std.mem.indexOf(u8, header, want) == null) {
            std.debug.print("include/tiffz.h lacks: {s}", .{want});
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(fields.len, std.mem.count(u8, header, "#define TIFFZ_PRESENCE_DEFERRED_"));
}

/// The finding-23 records `recorder` saw, as (IFD, kind, tag, start, length,
/// file size, entry offset) from their 40-byte payloads.
const ExtentRecord = struct { ifd: u32, kind: u16, tag: u16, start: u64, length: u64, file_size: u64, entry_offset: u64, byte_offset: ?u64 };

fn extentRecords(recorder: *const FindingRecorder, out: []ExtentRecord) []ExtentRecord {
    var n: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.extent_past_eof)) continue;
        std.debug.assert(f.payload_len == tiffz.findings.extent_past_eof_payload_len);
        std.debug.assert(f.verdict == .corrupt and f.offset_is_exact);
        const p = f.payload_bytes;
        out[n] = .{
            .ifd = std.mem.readInt(u32, p[0..4], .little),
            .kind = std.mem.readInt(u16, p[4..6], .little),
            .tag = std.mem.readInt(u16, p[6..8], .little),
            .start = std.mem.readInt(u64, p[8..16], .little),
            .length = std.mem.readInt(u64, p[16..24], .little),
            .file_size = std.mem.readInt(u64, p[24..32], .little),
            .entry_offset = std.mem.readInt(u64, p[32..40], .little),
            .byte_offset = f.byte_offset,
        };
        n += 1;
    }
    return out[0..n];
}

// validate, 2026-11-06 and 2026-11-07 (docs/plan_context/extent-past-eof.md):
// a structure past the end of the file is one corrupt record, then the same
// SourceShortRead stop as before.
test "extent_past_eof: an IFD after the first whose entries run past the end is kind 1, then SourceShortRead" {
    const allocator = std.testing.allocator;
    const whole = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 1, 0);
    defer allocator.free(whole);
    const ifd1: u32 = 8 + 2 + 9 * 12 + 4;
    const cut = whole[0 .. ifd1 + 2 + 5 * 12]; // inside IFD 1's ten entries
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.SourceShortRead, validateRecording(allocator, cut, &recorder));
    var buf: [4]ExtentRecord = undefined;
    const got = extentRecords(&recorder, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(ExtentRecord{ .ifd = 1, .kind = 1, .tag = 0, .start = ifd1, .length = 2 + 10 * 12 + 4, .file_size = cut.len, .entry_offset = std.math.maxInt(u64), .byte_offset = ifd1 }, got[0]);
    // Control: the whole file has no finding 23.
    var clean = FindingRecorder.init(allocator);
    defer clean.deinit();
    try validateRecording(allocator, whole, &clean);
    try std.testing.expectEqual(@as(usize, 0), extentRecords(&clean, &buf).len);
}

test "extent_past_eof: a file that ends inside a next-IFD pointer is kind 1, no longer the end of the chain" {
    const allocator = std.testing.allocator;
    const whole = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 1, 0);
    defer allocator.free(whole);
    // Move IFD 1 to the end of the file and cut its next-IFD pointer.
    const ifd1: u32 = 8 + 2 + 9 * 12 + 4;
    const ifd1_len: usize = 2 + 10 * 12 + 4;
    const moved = try allocator.alloc(u8, whole.len + ifd1_len - 2);
    defer allocator.free(moved);
    @memcpy(moved[0..whole.len], whole);
    @memcpy(moved[whole.len..], whole[ifd1..][0 .. ifd1_len - 2]);
    putU32(moved, 8 + 2 + 9 * 12, @intCast(whole.len)); // IFD 0's next pointer
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.SourceShortRead, validateRecording(allocator, moved, &recorder));
    var buf: [4]ExtentRecord = undefined;
    const got = extentRecords(&recorder, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(@as(u16, 1), got[0].kind);
    try std.testing.expectEqual(@as(u64, whole.len), got[0].start);
    try std.testing.expectEqual(@as(u64, ifd1_len), got[0].length);
    try std.testing.expectEqual(@as(u64, moved.len), got[0].file_size);
}

test "extent_past_eof: a strip past the end of the file is kind 3, anchored on StripOffsets" {
    const allocator = std.testing.allocator;
    const bytes = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 1, 0);
    defer allocator.free(bytes);
    // IFD 0's StripByteCounts (entry 8) grows from 2 to 1000.
    const counts_entry: u32 = 8 + 2 + 8 * 12;
    try std.testing.expectEqual(@as(u16, 279), std.mem.readInt(u16, bytes[counts_entry..][0..2], .little));
    putU32(bytes, counts_entry + 8, 1000);
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    try std.testing.expectError(error.SourceShortRead, validateRecording(allocator, bytes, &recorder));
    var buf: [4]ExtentRecord = undefined;
    const got = extentRecords(&recorder, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    const offsets_entry: u64 = 8 + 2 + 5 * 12;
    const strip0_off: u64 = 8 + 2 + 9 * 12 + 4 + 2 + 10 * 12 + 4;
    try std.testing.expectEqual(ExtentRecord{ .ifd = 0, .kind = 3, .tag = 273, .start = strip0_off, .length = 1000, .file_size = bytes.len, .entry_offset = offsets_entry, .byte_offset = offsets_entry }, got[0]);
}

test "extent_past_eof: IFD 0 past the end reaches a callback installed at open, then open fails" {
    const allocator = std.testing.allocator;
    const whole = try twoIfdFile(allocator, 1, &.{ 0x10, 0xf0 }, 1, 0);
    defer allocator.free(whole);
    const cut = whole[0 .. 8 + 2 + 4 * 12]; // inside IFD 0's nine entries
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    var handle = tiffz.source.BufferHandle.init(cut);
    try std.testing.expectError(error.SourceShortRead, tiffz.Decoder.openWithCallback(allocator, tiffz.Source.fromBuffer(&handle), .{}, &FindingRecorder.callback, @ptrCast(&recorder)));
    var buf: [4]ExtentRecord = undefined;
    const got = extentRecords(&recorder, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(ExtentRecord{ .ifd = 0, .kind = 1, .tag = 0, .start = 8, .length = 2 + 9 * 12 + 4, .file_size = cut.len, .entry_offset = std.math.maxInt(u64), .byte_offset = 8 }, got[0]);
    // The plain open fails the same way.
    var plain = tiffz.source.BufferHandle.init(cut);
    try std.testing.expectError(error.SourceShortRead, tiffz.Decoder.open(allocator, tiffz.Source.fromBuffer(&plain)));
}

// JPEG XL strips from tests/fixtures/jpegxl/gen.sh: libjxl's cjxl encodes
// each raster losslessly (djxl returns it exactly), so the formulas below
// are the oracle.
fn jxlGray8(x: usize, y: usize) u8 {
    return @intCast((x * 13 + y * 31) % 256);
}
fn jxlRgb8(x: usize, y: usize, c: usize) u8 {
    return @intCast(switch (c) {
        0 => (x * 20 + y) % 256,
        1 => (y * 40 + x) % 256,
        else => (x * y * 7) % 256,
    });
}
fn jxlGray12(x: usize, y: usize) u16 {
    return @intCast((x * 397 + y * 1021) % 4096);
}

test "Compression 50002 (JPEG XL): 8-bit gray and RGB strips validate and decode to their sources" {
    const allocator = std.testing.allocator;
    {
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray8-16x8.tif");
        defer allocator.free(bytes);
        var dest: [256]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 16 * 8), try validateAndDecodeStrip(allocator, bytes, &dest));
        for (0..8) |y| for (0..16) |x| try std.testing.expectEqual(jxlGray8(x, y), dest[y * 16 + x]);
    }
    {
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/rgb8-12x6.tif");
        defer allocator.free(bytes);
        var dest: [256]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 12 * 6 * 3), try validateAndDecodeStrip(allocator, bytes, &dest));
        for (0..6) |y| for (0..12) |x| for (0..3) |c| try std.testing.expectEqual(jxlRgb8(x, y, c), dest[(y * 12 + x) * 3 + c]);
    }
}

test "Compression 50002 (JPEG XL): a 12-bit strip is packed high bit first, rows on byte boundaries" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray12-10x4.tif");
    defer allocator.free(bytes);
    var dest: [64]u8 = undefined;
    // Ten 12-bit samples are 120 bits, 15 bytes per row.
    try std.testing.expectEqual(@as(usize, 15 * 4), try validateAndDecodeStrip(allocator, bytes, &dest));
    var want: [60]u8 = @splat(0);
    for (0..4) |y| {
        for (0..10) |x| {
            const bit = y * 120 + x * 12;
            const v = jxlGray12(x, y);
            for (0..12) |b| {
                if ((v >> @intCast(11 - b)) & 1 == 1) {
                    const at = bit + b;
                    want[at / 8] |= @as(u8, 0x80) >> @intCast(at % 8);
                }
            }
        }
    }
    try std.testing.expectEqualSlices(u8, &want, dest[0..60]);
}

test "Compression 52546 (DNG 1.7 JPEG XL) decodes the same strip" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray8-16x8.tif");
    defer allocator.free(bytes);
    const at = std.mem.indexOf(u8, bytes, &.{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x52, 0xc3 }) orelse return error.TestUnexpectedResult;
    std.mem.writeInt(u16, bytes[at + 8 ..][0..2], 52546, .little);
    var dest: [256]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 16 * 8), try validateAndDecodeStrip(allocator, bytes, &dest));
    for (0..8) |y| for (0..16) |x| try std.testing.expectEqual(jxlGray8(x, y), dest[y * 16 + x]);
}

test "Compression 50002 (JPEG XL): a cut stream, and a frame that disagrees with the directory, fail" {
    const allocator = std.testing.allocator;
    var dest: [256]u8 = undefined;
    {
        // StripByteCounts shortened by 20: the codestream ends early.
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/rgb8-12x6.tif");
        defer allocator.free(bytes);
        const at = std.mem.indexOf(u8, bytes, &.{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00 }) orelse return error.TestUnexpectedResult;
        const n = std.mem.readInt(u32, bytes[at + 8 ..][0..4], .little);
        std.mem.writeInt(u32, bytes[at + 8 ..][0..4], n - 20, .little);
        try std.testing.expect(std.meta.isError(validateAndDecodeStrip(allocator, bytes, &dest)));
    }
    {
        // BitsPerSample 12 becomes 16: the frame's depth no longer matches.
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray12-10x4.tif");
        defer allocator.free(bytes);
        const at = std.mem.indexOf(u8, bytes, &.{ 0x02, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0c, 0x00 }) orelse return error.TestUnexpectedResult;
        bytes[at + 8] = 16;
        try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
    }
    {
        // ImageWidth 16 becomes 15: the frame is wider than the strip.
        const bytes = try loadFile(allocator, "tests/fixtures/jpegxl/gray8-16x8.tif");
        defer allocator.free(bytes);
        const at = std.mem.indexOf(u8, bytes, &.{ 0x00, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00 }) orelse return error.TestUnexpectedResult;
        bytes[at + 8] = 15;
        try std.testing.expectError(error.Malformed, validateAndDecodeStrip(allocator, bytes, &dest));
    }
}
