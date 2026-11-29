//! Decoder tests: every nested jpegz record carries jpegz's own severity in
//! its metadata flags, and no native tiffz record carries one.
//!
//! Asked for 2026-11-29 by validate: a nested WARN inside a valid file (an
//! embedded JPEG whose Adobe APP14 ColorTransform is undefined, jpegz 77)
//! arrived with verdict valid, exactly like a nested INFO, so validate could
//! not surface it. Its standalone JPEG path reports that WARN; the same JPEG
//! inside a TIFF strip or a JPEGInterchangeFormat IFD passed silently.

const std = @import("std");
const jpegz = @import("jpegz");
const parser = @import("tiffz-parser");
const Source = parser.Source;
const BufferHandle = parser.source.BufferHandle;
const Workspace = @import("../workspace.zig").Workspace;
const findings_mod = @import("../findings.zig");
const MetadataFlags = findings_mod.MetadataFlags;
const Decoder = @import("../decoder.zig").Decoder;
const test_fixtures = @import("test_fixtures.zig");

const Record = struct { source: i32, code: i32, verdict: i32, flags: u32 };

const Records = struct {
    items: [32]Record = undefined,
    len: usize = 0,
    fn callback(userdata: ?*anyopaque, source_decoder: i32, code: i32, mapped: i32, verdict: i32, offset: u64, host: u64, flags: u32, payload: ?[*]const u8, len: usize) callconv(.c) void {
        _ = .{ mapped, offset, host, payload, len };
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        if (self.len == self.items.len) @panic("more records than the test expects");
        self.items[self.len] = .{ .source = source_decoder, .code = code, .verdict = verdict, .flags = flags };
        self.len += 1;
    }

    fn slice(self: *const @This()) []const Record {
        return self.items[0..self.len];
    }
};

const side = 16;
/// An Adobe APP14 segment (Adobe TN 5116) with ColorTransform 3, outside
/// 0, 1, 2: jpegz WARN 77 whatever the component count.
const app14_undefined_transform = [_]u8{ 0xFF, 0xEE, 0x00, 0x0E, 'A', 'd', 'o', 'b', 'e', 0x00, 0x64, 0x00, 0x00, 0x00, 0x00, 0x03 };
/// A lossless (SOF3) 12-bit gray 16x16 frame, one Huffman table with one
/// 1-bit code for difference category 0, and a predictor 1 scan: every
/// sample is the default prediction, one 0 bit each. jpegz INFO 201
/// (twelve_bit_precision) and nothing else.
const frame = [_]u8{
    0xFF, 0xC3, 0x00, 0x0B, 0x0C, 0x00, side, 0x00, side, 0x01, 0x01, 0x11, 0x00, // SOF3 P=12 Y=16 X=16 Nf=1
    0xFF, 0xC4, 0x00, 0x14, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // DHT class 0 table 0: one 1-bit code
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // (counts 9 to 16)
    0x00, // category 0
    0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x01, 0x00, 0x00, // SOS Ns=1 Ss=1 (predictor 1)
};
const entropy_len = side * side / 8;
const jpeg_max = 2 + app14_undefined_transform.len + frame.len + entropy_len + 2;

/// The JPEG stream, with or without the APP14 segment, written at `out`.
fn jpeg(out: []u8, app14: bool) usize {
    var n: usize = 0;
    const put = struct {
        fn f(dst: []u8, at: *usize, bytes: []const u8) void {
            @memcpy(dst[at.*..][0..bytes.len], bytes);
            at.* += bytes.len;
        }
    }.f;
    put(out, &n, &.{ 0xFF, 0xD8 });
    if (app14) put(out, &n, &app14_undefined_transform);
    put(out, &n, &frame);
    @memset(out[n..][0..entropy_len], 0);
    n += entropy_len;
    put(out, &n, &.{ 0xFF, 0xD9 });
    return n;
}

const Container = enum {
    /// One strip, Compression 7 (JPEG-in-TIFF, TIFF Technical Note 2).
    strip,
    /// Compression 6 with JPEGInterchangeFormat and no strip arrays: the
    /// EXIF and TIFF/EP thumbnail form, checked as a whole JPEG.
    interchange_format,
};

const jpeg_at = 0x100;

/// A one-IFD little-endian classic TIFF holding the JPEG in `container`.
fn file(buf: *[jpeg_at + jpeg_max]u8, container: Container, app14: bool) []const u8 {
    @memset(buf, 0);
    @memcpy(buf[0..8], &[_]u8{ 'I', 'I', 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00 });
    const len: u32 = @intCast(jpeg(buf[jpeg_at..], app14));
    const strip = [_][3]u32{
        .{ 256, 3, side }, .{ 257, 3, side }, .{ 258, 3, 12 }, .{ 259, 3, 7 }, .{ 262, 3, 1 },
        .{ 273, 4, jpeg_at }, .{ 277, 3, 1 }, .{ 278, 3, side }, .{ 279, 4, len },
    };
    const interchange = [_][3]u32{
        .{ 256, 3, side }, .{ 257, 3, side }, .{ 258, 3, 12 }, .{ 259, 3, 6 }, .{ 262, 3, 1 },
        .{ 277, 3, 1 },    .{ 513, 4, jpeg_at }, .{ 514, 4, len },
    };
    const entries: []const [3]u32 = switch (container) {
        .strip => &strip,
        .interchange_format => &interchange,
    };
    std.mem.writeInt(u16, buf[8..10], @intCast(entries.len), .little);
    for (entries, 0..) |e, i| {
        const at = 10 + 12 * i;
        std.mem.writeInt(u16, buf[at..][0..2], @intCast(e[0]), .little);
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], @intCast(e[1]), .little);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], 1, .little);
        std.mem.writeInt(u32, buf[at + 8 ..][0..4], e[2], .little);
    }
    return buf[0 .. jpeg_at + len];
}

fn walk(bytes: []const u8, records: *Records) !void {
    const allocator = std.testing.allocator;
    var handle = BufferHandle.init(bytes);
    var dec = try Decoder.open(allocator, Source.fromBuffer(&handle));
    defer dec.deinit();
    dec.setFindingCallback(&Records.callback, @ptrCast(records));
    var ws = Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
}

const Expected = struct { code: jpegz.FindingCode, severity: findings_mod.NestedSeverity };

/// The jpegz records are exactly `expected`, in any order, each once, with
/// verdict valid and its severity; every other record is native and has
/// none.
fn expectRecords(records: *const Records, expected: []const Expected) !void {
    var seen = [_]usize{0} ** 8;
    std.debug.assert(expected.len <= seen.len);
    var nested: usize = 0;
    for (records.slice()) |r| {
        if (r.source == @intFromEnum(findings_mod.SourceDecoder.tiffz)) {
            try std.testing.expectEqual(@as(?findings_mod.NestedSeverity, null), findings_mod.NestedSeverity.fromFlags(r.flags));
            try std.testing.expectEqual(@as(u32, 0), r.flags & MetadataFlags.severity_mask);
            continue;
        }
        nested += 1;
        try std.testing.expectEqual(@as(i32, @intFromEnum(findings_mod.SourceDecoder.jpegz)), r.source);
        try std.testing.expectEqual(@as(i32, @intFromEnum(findings_mod.Verdict.valid)), r.verdict);
        const at = for (expected, 0..) |e, i| {
            if (r.code == @intFromEnum(e.code)) break i;
        } else {
            std.debug.print("unexpected jpegz record {d}\n", .{r.code});
            return error.UnexpectedNestedRecord;
        };
        seen[at] += 1;
        try std.testing.expectEqual(@as(?findings_mod.NestedSeverity, expected[at].severity), findings_mod.NestedSeverity.fromFlags(r.flags));
    }
    for (expected, 0..) |_, i| try std.testing.expectEqual(@as(usize, 1), seen[i]);
    try std.testing.expectEqual(expected.len, nested);
}

const warn_and_info = [_]Expected{
    .{ .code = .adobe_color_transform_undefined, .severity = .warn },
    .{ .code = .twelve_bit_precision, .severity = .info },
};
const info_only = [_]Expected{
    .{ .code = .twelve_bit_precision, .severity = .info },
};

test "a nested jpegz WARN in a valid JPEG-in-TIFF strip carries severity warn; its INFO carries info" {
    var buf: [jpeg_at + jpeg_max]u8 = undefined;
    var records: Records = .{};
    try walk(file(&buf, .strip, true), &records);
    try expectRecords(&records, &warn_and_info);

    var control: Records = .{};
    try walk(file(&buf, .strip, false), &control);
    try expectRecords(&control, &info_only);
}

test "a nested jpegz WARN in a JPEGInterchangeFormat stream carries severity warn; its INFO carries info" {
    var buf: [jpeg_at + jpeg_max]u8 = undefined;
    var records: Records = .{};
    try walk(file(&buf, .interchange_format, true), &records);
    try expectRecords(&records, &warn_and_info);

    var control: Records = .{};
    try walk(file(&buf, .interchange_format, false), &control);
    try expectRecords(&control, &info_only);
}

// The three severity flag constants are checked with every other
// MetadataFlags declaration by the header parity test in
// tests/fixture_test/deferral_extent_jxl.zig.
test "include/tiffz.h defines one TIFFZ_SEVERITY_ constant per NestedSeverity, with its value, and no other" {
    const header = try test_fixtures.readFixture("include/tiffz.h");
    defer std.testing.allocator.free(header);
    var want_buf: [128]u8 = undefined;
    const fields = @typeInfo(findings_mod.NestedSeverity).@"enum".fields;
    inline for (fields) |field| {
        var upper: [field.name.len]u8 = undefined;
        _ = std.ascii.upperString(&upper, field.name);
        const want = try std.fmt.bufPrint(&want_buf, "#define TIFFZ_SEVERITY_{s} ((tiffz_finding_severity_t){d})\n", .{ upper, field.value });
        if (std.mem.indexOf(u8, header, want) == null) {
            std.debug.print("include/tiffz.h lacks: {s}", .{want});
            return error.HeaderOutOfDate;
        }
    }
    try std.testing.expectEqual(fields.len, std.mem.count(u8, header, "#define TIFFZ_SEVERITY_"));
}
