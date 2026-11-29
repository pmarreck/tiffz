//! IFD-entry rules: one clean and one corrupt case per row, checked directly and in built files.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const grayWithRaw = @import("common/builders.zig").grayWithRaw;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;
const countConformance = @import("common/recorder.zig").countConformance;
const validateRecording = @import("common/recorder.zig").validateRecording;
const RowField = @import("common/rows.zig").RowField;
const rowFaults = @import("common/rows.zig").rowFaults;


/// Little-endian SHORTs, LONGs, RATIONALs (1/1 each) and NUL-terminated
/// ASCII, for the row cases below.
fn le16(comptime values: []const u16) []const u8 {
    const bytes = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [values.len * 2]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u16, out[2 * i ..][0..2], v, .little);
        break :blk out;
    };
    return &bytes;
}
fn le32(comptime values: []const u32) []const u8 {
    const bytes = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [values.len * 4]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u32, out[4 * i ..][0..4], v, .little);
        break :blk out;
    };
    return &bytes;
}
fn ones(comptime n: usize) []const u8 {
    const bytes = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [n * 8]u8 = undefined;
        for (0..n) |i| {
            std.mem.writeInt(u32, out[8 * i ..][0..4], 1, .little);
            std.mem.writeInt(u32, out[8 * i + 4 ..][0..4], 1, .little);
        }
        break :blk out;
    };
    return &bytes;
}
fn ramp16(comptime n: usize) []const u16 {
    const values = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [n]u16 = undefined;
        for (0..n) |i| out[i] = @intCast(i);
        break :blk out;
    };
    return &values;
}
fn short(comptime values: []const u16) RowField {
    return .{ .typ = 3, .count = values.len, .raw = le16(values) };
}
fn long(comptime values: []const u32) RowField {
    return .{ .typ = 4, .count = values.len, .raw = le32(values) };
}
fn rational(comptime n: u32) RowField {
    return .{ .typ = 5, .count = n, .raw = ones(n) };
}
fn ascii(comptime text: []const u8) RowField {
    return .{ .typ = 2, .count = text.len, .raw = text };
}
fn byteField(comptime values: []const u8) RowField {
    return .{ .typ = 1, .count = values.len, .raw = values };
}
fn srat(comptime n: u32) RowField {
    return .{ .typ = 10, .count = n, .raw = ones(n) };
}
fn ratios(comptime values: []const [2]u32) RowField {
    const raw = comptime blk: {
        var out: [values.len * 8]u8 = undefined;
        for (values, 0..) |q, i| {
            std.mem.writeInt(u32, out[8 * i ..][0..4], q[0], .little);
            std.mem.writeInt(u32, out[8 * i + 4 ..][0..4], q[1], .little);
        }
        break :blk out;
    };
    return .{ .typ = 5, .count = values.len, .raw = &raw };
}
fn flt(comptime values: []const f32) RowField {
    const raw = comptime blk: {
        var out: [values.len * 4]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u32, out[4 * i ..][0..4], @bitCast(v), .little);
        break :blk out;
    };
    return .{ .typ = 11, .count = values.len, .raw = &raw };
}
fn undef(comptime n: u32) RowField {
    return .{ .typ = 7, .count = n, .raw = &([_]u8{0} ** n) };
}
fn dbl(comptime values: []const f64) RowField {
    const bytes = comptime blk: {
        var out: [values.len * 8]u8 = undefined;
        for (values, 0..) |v, i| std.mem.writeInt(u64, out[8 * i ..][0..8], @bitCast(v), .little);
        break :blk out;
    };
    return .{ .typ = 12, .count = values.len, .raw = &bytes };
}

/// One clean and one corrupt instance of every rule, written independently
/// of `ifd_conformance.rules`, in the context of an 8-bit grayscale image
/// with one sample (BitsPerSample 8, SamplesPerPixel 1). `reason` is the
/// corrupt instance's expected reason: 1 type, 2 count, 3 value.
/// `end_to_end` is false where the field also drives decoding, so a built
/// file would test the decoder more than the rule. `seen` is counted as for
/// `enumerated_rows`.
const row_cases = [_]struct { tag: u16, clean: RowField, corrupt: RowField, reason: u16, end_to_end: bool = true, seen: u32 }{
    .{ .tag = 254, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 255, .clean = short(&.{1}), .corrupt = short(&.{4}), .reason = 3, .seen = 0 },
    .{ .tag = 256, .clean = long(&.{2}), .corrupt = rational(1), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 257, .clean = long(&.{1}), .corrupt = ascii("1\x00"), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 258, .clean = short(&.{8}), .corrupt = short(&.{ 8, 8 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 259, .clean = short(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 262, .clean = short(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 263, .clean = short(&.{1}), .corrupt = short(&.{0}), .reason = 3, .seen = 0 },
    .{ .tag = 264, .clean = short(&.{4}), .corrupt = short(&.{ 4, 4 }), .reason = 2, .seen = 0 },
    .{ .tag = 265, .clean = short(&.{4}), .corrupt = short(&.{ 4, 4 }), .reason = 2, .seen = 0 },
    .{ .tag = 266, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 269, .clean = ascii("doc\x00"), .corrupt = ascii("doc"), .reason = 3, .seen = 0 },
    .{ .tag = 270, .clean = ascii("a\x00b\x00\x00"), .corrupt = ascii("a\x00\x00b\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 271, .clean = ascii("Make\x00"), .corrupt = .{ .typ = 1, .count = 5, .raw = "Make\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 272, .clean = ascii("Model\x00"), .corrupt = ascii("Mod\xe9l\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 273, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 274, .clean = short(&.{1}), .corrupt = short(&.{9}), .reason = 3, .seen = 0 },
    .{ .tag = 277, .clean = short(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 278, .clean = long(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 279, .clean = long(&.{2}), .corrupt = .{ .typ = 11, .count = 1, .raw = le32(&.{0}) }, .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 280, .clean = short(&.{0}), .corrupt = short(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 281, .clean = short(&.{255}), .corrupt = short(&.{ 255, 255 }), .reason = 2, .seen = 0 },
    .{ .tag = 282, .clean = rational(1), .corrupt = long(&.{72}), .reason = 1, .seen = 0 },
    .{ .tag = 283, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 },
    .{ .tag = 284, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 285, .clean = ascii("page\x00"), .corrupt = ascii("page"), .reason = 3, .seen = 0 },
    .{ .tag = 286, .clean = rational(1), .corrupt = .{ .typ = 10, .count = 1, .raw = ones(1) }, .reason = 1, .seen = 0 },
    .{ .tag = 287, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 },
    .{ .tag = 288, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 289, .clean = long(&.{0}), .corrupt = .{ .typ = 4, .count = 0, .raw = "" }, .reason = 2, .seen = 0 },
    .{ .tag = 290, .clean = short(&.{2}), .corrupt = short(&.{6}), .reason = 3, .seen = 0 },
    .{ .tag = 291, .clean = short(ramp16(256)), .corrupt = short(ramp16(255)), .reason = 2, .seen = 0 },
    .{ .tag = 292, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 293, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 296, .clean = short(&.{2}), .corrupt = short(&.{0}), .reason = 3, .seen = 0 },
    .{ .tag = 297, .clean = short(&.{ 0, 1 }), .corrupt = short(&.{0}), .reason = 2, .seen = 0 },
    .{ .tag = 301, .clean = short(ramp16(256)), .corrupt = short(ramp16(255)), .reason = 2, .seen = 0 },
    .{ .tag = 305, .clean = ascii("tiffz\x00"), .corrupt = ascii("tiffz"), .reason = 3, .seen = 0 },
    .{ .tag = 306, .clean = ascii("2017:07:13 16:58:28\x00"), .corrupt = ascii("2017-07-13 16:58:28\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 315, .clean = ascii("artist\x00"), .corrupt = ascii("art\xc3\xa9\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 316, .clean = ascii("host\x00"), .corrupt = .{ .typ = 7, .count = 5, .raw = "host\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 317, .clean = short(&.{1}), .corrupt = short(&.{ 1, 1 }), .reason = 2, .seen = 0 },
    .{ .tag = 318, .clean = rational(2), .corrupt = rational(1), .reason = 2, .seen = 0 },
    .{ .tag = 319, .clean = rational(6), .corrupt = rational(5), .reason = 2, .seen = 0 },
    .{ .tag = 320, .clean = short(ramp16(768)), .corrupt = short(ramp16(767)), .reason = 2, .seen = 0 },
    .{ .tag = 321, .clean = short(&.{ 0, 255 }), .corrupt = short(&.{0}), .reason = 2, .seen = 0 },
    .{ .tag = 322, .clean = long(&.{16}), .corrupt = long(&.{10}), .reason = 3, .end_to_end = false, .seen = 0 },
    .{ .tag = 323, .clean = long(&.{16}), .corrupt = long(&.{10}), .reason = 3, .end_to_end = false, .seen = 0 },
    .{ .tag = 324, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 325, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 326, .clean = long(&.{3}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 327, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 328, .clean = short(&.{2}), .corrupt = short(&.{ 2, 2 }), .reason = 2, .seen = 0 },
    .{ .tag = 330, .clean = long(&.{0}), .corrupt = short(&.{0}), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 332, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 333, .clean = ascii("Cyan\x00Magenta\x00"), .corrupt = ascii("Cyan\x00\x00Magenta\x00"), .reason = 3, .seen = 0 },
    .{ .tag = 334, .clean = short(&.{4}), .corrupt = short(&.{ 4, 4 }), .reason = 2, .seen = 0 },
    .{ .tag = 336, .clean = short(&.{ 0, 255 }), .corrupt = short(&.{ 0, 128, 255 }), .reason = 2, .seen = 0 },
    .{ .tag = 337, .clean = ascii("printer\x00"), .corrupt = ascii("printer"), .reason = 3, .seen = 0 },
    .{ .tag = 338, .clean = short(&.{0}), .corrupt = short(&.{3}), .reason = 3, .end_to_end = false, .seen = 0 }, // the gray builder has one sample; strike.tif covers it end to end
    .{ .tag = 339, .clean = short(&.{1}), .corrupt = short(&.{5}), .reason = 3, .seen = 0 },
    // An 8-bit unsigned sample: BYTE "best matches" it (TIFF 6.0 pp. 80-81).
    .{ .tag = 340, .clean = .{ .typ = 1, .count = 1, .raw = &.{0} }, .corrupt = .{ .typ = 1, .count = 2, .raw = &.{ 0, 0 } }, .reason = 2, .seen = 0 },
    .{ .tag = 341, .clean = .{ .typ = 1, .count = 1, .raw = &.{255} }, .corrupt = short(&.{255}), .reason = 1, .seen = 1 },
    .{ .tag = 342, .clean = short(&.{ 0, 255, 0, 255, 0, 255 }), .corrupt = short(&.{ 0, 255, 0, 255, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 343, .clean = .{ .typ = 1, .count = 4, .raw = "\x00\x00\x00\x00" }, .corrupt = .{ .typ = 7, .count = 4, .raw = "\x00\x00\x00\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 344, .clean = long(&.{1000}), .corrupt = .{ .typ = 11, .count = 1, .raw = le32(&.{0}) }, .reason = 1, .seen = 0 },
    .{ .tag = 345, .clean = .{ .typ = 4, .count = 1, .raw = le32(&.{1000}) }, .corrupt = long(&.{ 1000, 1000 }), .reason = 2, .seen = 0 },
    .{ .tag = 346, .clean = short(&.{1}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 },
    .{ .tag = 347, .clean = .{ .typ = 7, .count = 4, .raw = "\xff\xd8\xff\xd9" }, .corrupt = .{ .typ = 1, .count = 4, .raw = "\xff\xd8\xff\xd9" }, .reason = 1, .seen = 0 },
    .{ .tag = 351, .clean = short(&.{0}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 },
    .{ .tag = 400, .clean = long(&.{0}), .corrupt = short(&.{0}), .reason = 1, .end_to_end = false, .seen = 0 },
    .{ .tag = 401, .clean = long(&.{1}), .corrupt = long(&.{2}), .reason = 3, .seen = 0 },
    .{ .tag = 402, .clean = .{ .typ = 1, .count = 1, .raw = "\x06" }, .corrupt = byteField(&.{7}), .reason = 3, .seen = 0 },
    .{ .tag = 403, .clean = long(&.{2}), .corrupt = long(&.{ 2, 2 }), .reason = 2, .seen = 0 },
    .{ .tag = 404, .clean = .{ .typ = 1, .count = 4, .raw = "1997" }, .corrupt = .{ .typ = 1, .count = 2, .raw = "97" }, .reason = 2, .seen = 0 },
    .{ .tag = 405, .clean = .{ .typ = 1, .count = 1, .raw = "\x00" }, .corrupt = .{ .typ = 2, .count = 1, .raw = "\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 433, .clean = .{ .typ = 10, .count = 2, .raw = ones(2) }, .corrupt = rational(2), .reason = 1, .seen = 0 },
    .{ .tag = 434, .clean = short(&.{255}), .corrupt = short(&.{ 255, 255 }), .reason = 2, .seen = 0 },
    .{ .tag = 435, .clean = long(&.{0}), .corrupt = .{ .typ = 2, .count = 2, .raw = "0\x00" }, .reason = 1, .seen = 0 },
    .{ .tag = 512, .clean = short(&.{1}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 },
    .{ .tag = 513, .clean = long(&.{0}), .corrupt = rational(1), .reason = 1, .seen = 0 },
    .{ .tag = 514, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 515, .clean = short(&.{0}), .corrupt = short(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 517, .clean = short(&.{1}), .corrupt = short(&.{8}), .reason = 3, .seen = 0 },
    .{ .tag = 518, .clean = short(&.{0}), .corrupt = short(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 519, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 520, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 521, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 529, .clean = rational(3), .corrupt = rational(2), .reason = 2, .seen = 0 },
    .{ .tag = 530, .clean = short(&.{ 2, 2 }), .corrupt = short(&.{ 1, 2 }), .reason = 3, .seen = 0 },
    .{ .tag = 531, .clean = short(&.{1}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 },
    .{ .tag = 532, .clean = rational(6), .corrupt = rational(5), .reason = 2, .seen = 0 },
    .{ .tag = 559, .clean = long(&.{1}), .corrupt = .{ .typ = 4, .count = 0, .raw = "" }, .reason = 2, .end_to_end = false, .seen = 0 },
    .{ .tag = 32781, .clean = ascii("hires.tif\x00"), .corrupt = ascii("hires.tif"), .reason = 3, .seen = 0 },
    .{ .tag = 33432, .clean = ascii("(c) 2026\x00"), .corrupt = ascii("(c) 2026"), .reason = 3, .seen = 0 },
    // GeoTIFF 1.1 (OGC 19-008r4): DOUBLE only for the model and parameter tags.
    .{ .tag = 33550, .clean = dbl(&.{ 0.5, 0.5, 0 }), .corrupt = rational(3), .reason = 1, .seen = 0 },
    .{ .tag = 33922, .clean = dbl(&.{ 0, 0, 0, -80.5, 40.5, 0 }), .corrupt = dbl(&.{ 0, 0, 0, -80.5, 40.5, 0, 1 }), .reason = 2, .seen = 0 },
    .{ .tag = 34264, .clean = dbl(&.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }), .corrupt = dbl(&.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 34732, .clean = long(&.{ 2, 1 }), .corrupt = long(&.{ 4, 1 }), .reason = 3, .seen = 0 },
    .{ .tag = 34735, .clean = short(&.{ 1, 1, 0, 0 }), .corrupt = short(&.{ 1, 1, 0 }), .reason = 2, .seen = 0 },
    .{ .tag = 34736, .clean = dbl(&.{6378137}), .corrupt = .{ .typ = 11, .count = 1, .raw = le32(&.{0x4ac2_7c52}) }, .reason = 1, .seen = 0 },
    .{ .tag = 34737, .clean = ascii("WGS 84|\x00"), .corrupt = ascii("WGS 84|"), .reason = 3, .seen = 0 },
    .{ .tag = 37724, .clean = .{ .typ = 7, .count = 2, .raw = "8B" }, .corrupt = ascii("8B\x00"), .reason = 1, .seen = 0 },
    // DNG 1.6.0.0 rows, checked in a DNG 1.6.0.0 preview IFD (see `rowFaults`).
    .{ .tag = 50706, .clean = byteField(&.{ 1, 6, 0, 0 }), .corrupt = byteField(&.{ 1, 6, 0, 0, 0 }), .reason = 2, .seen = 0 }, // DNGVersion
    .{ .tag = 50707, .clean = byteField(&.{ 1, 1, 0, 0 }), .corrupt = byteField(&.{ 1, 1, 0, 0, 0 }), .reason = 2, .seen = 0 }, // DNGBackwardVersion
    .{ .tag = 50708, .clean = ascii("Acme\x00"), .corrupt = byteField(&.{ 65, 0 }), .reason = 1, .seen = 0 }, // UniqueCameraModel
    .{ .tag = 50709, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // LocalizedCameraModel
    .{ .tag = 50710, .clean = byteField(&.{ 0, 1, 2 }), .corrupt = rational(1), .reason = 1, .seen = 0 }, // CFAPlaneColor
    .{ .tag = 50711, .clean = short(&.{1}), .corrupt = short(&.{10}), .reason = 3, .seen = 0 }, // CFALayout
    .{ .tag = 50712, .clean = short(&.{ 0, 1 }), .corrupt = rational(1), .reason = 1, .seen = 0 }, // LinearizationTable
    .{ .tag = 50713, .clean = short(&.{ 1, 1 }), .corrupt = short(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // BlackLevelRepeatDim
    .{ .tag = 50714, .clean = long(&.{0}), .corrupt = long(&.{ 0, 0 }), .reason = 2, .seen = 0 }, // BlackLevel
    .{ .tag = 50715, .clean = srat(2), .corrupt = srat(3), .reason = 2, .seen = 0 }, // BlackLevelDeltaH
    .{ .tag = 50716, .clean = srat(1), .corrupt = srat(2), .reason = 2, .seen = 0 }, // BlackLevelDeltaV
    .{ .tag = 50717, .clean = long(&.{255}), .corrupt = long(&.{ 255, 255 }), .reason = 2, .seen = 0 }, // WhiteLevel
    .{ .tag = 50718, .clean = rational(2), .corrupt = rational(3), .reason = 2, .seen = 0 }, // DefaultScale
    .{ .tag = 50719, .clean = long(&.{ 1, 1 }), .corrupt = long(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // DefaultCropOrigin
    .{ .tag = 50720, .clean = long(&.{ 1, 1 }), .corrupt = long(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // DefaultCropSize
    .{ .tag = 50721, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ColorMatrix1
    .{ .tag = 50722, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ColorMatrix2
    .{ .tag = 50723, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // CameraCalibration1
    .{ .tag = 50724, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // CameraCalibration2
    .{ .tag = 50725, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ReductionMatrix1
    .{ .tag = 50726, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ReductionMatrix2
    .{ .tag = 50727, .clean = rational(3), .corrupt = srat(3), .reason = 1, .seen = 0 }, // AnalogBalance
    .{ .tag = 50728, .clean = rational(3), .corrupt = srat(3), .reason = 1, .seen = 0 }, // AsShotNeutral
    .{ .tag = 50729, .clean = rational(2), .corrupt = rational(3), .reason = 2, .seen = 0 }, // AsShotWhiteXY
    .{ .tag = 50730, .clean = srat(1), .corrupt = srat(2), .reason = 2, .seen = 0 }, // BaselineExposure
    .{ .tag = 50731, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // BaselineNoise
    .{ .tag = 50732, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // BaselineSharpness
    .{ .tag = 50733, .clean = long(&.{1}), .corrupt = long(&.{ 1, 1 }), .reason = 2, .seen = 0 }, // BayerGreenSplit
    .{ .tag = 50734, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // LinearResponseLimit
    .{ .tag = 50735, .clean = ascii("Acme\x00"), .corrupt = byteField(&.{ 65, 0 }), .reason = 1, .seen = 0 }, // CameraSerialNumber
    .{ .tag = 50736, .clean = rational(4), .corrupt = rational(5), .reason = 2, .seen = 0 }, // LensInfo
    .{ .tag = 50737, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // ChromaBlurRadius
    .{ .tag = 50738, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // AntiAliasStrength
    .{ .tag = 50739, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // ShadowScale
    .{ .tag = 50740, .clean = byteField(&.{ 65, 0 }), .corrupt = undef(2), .reason = 1, .seen = 0 }, // DNGPrivateData
    .{ .tag = 50741, .clean = short(&.{0}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 }, // MakerNoteSafety
    .{ .tag = 50778, .clean = short(&.{21}), .corrupt = short(&.{ 21, 21 }), .reason = 2, .seen = 0 }, // CalibrationIlluminant1
    .{ .tag = 50779, .clean = short(&.{17}), .corrupt = short(&.{ 17, 17 }), .reason = 2, .seen = 0 }, // CalibrationIlluminant2
    .{ .tag = 50780, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // BestQualityScale
    .{ .tag = 50781, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // RawDataUniqueID
    .{ .tag = 50827, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // OriginalRawFileName
    .{ .tag = 50828, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // OriginalRawFileData
    .{ .tag = 50829, .clean = long(&.{ 0, 0, 1, 2 }), .corrupt = long(&.{ 0, 0, 1, 2, 2 }), .reason = 2, .seen = 0 }, // ActiveArea
    .{ .tag = 50830, .clean = long(&.{ 0, 0, 1, 2 }), .corrupt = long(&.{ 0, 0, 1, 2, 0 }), .reason = 2, .seen = 0 }, // MaskedAreas
    .{ .tag = 50831, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // AsShotICCProfile
    .{ .tag = 50832, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // AsShotPreProfileMatrix
    .{ .tag = 50833, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // CurrentICCProfile
    .{ .tag = 50834, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // CurrentPreProfileMatrix
    .{ .tag = 50879, .clean = short(&.{0}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 }, // ColorimetricReference
    .{ .tag = 50931, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // CameraCalibrationSignature
    .{ .tag = 50932, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // ProfileCalibrationSignature
    .{ .tag = 50933, .clean = long(&.{0}), .corrupt = short(&.{0}), .reason = 1, .seen = 0 }, // ExtraCameraProfiles
    .{ .tag = 50934, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // AsShotProfileName
    .{ .tag = 50935, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // NoiseReductionApplied
    .{ .tag = 50936, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // ProfileName
    .{ .tag = 50937, .clean = long(&.{ 1, 2, 1 }), .corrupt = long(&.{ 1, 2, 1, 1 }), .reason = 2, .seen = 0 }, // ProfileHueSatMapDims
    .{ .tag = 50938, .clean = flt(&.{ 0, 0, 0 }), .corrupt = dbl(&.{ 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileHueSatMapData1
    .{ .tag = 50939, .clean = flt(&.{ 0, 0, 0 }), .corrupt = dbl(&.{ 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileHueSatMapData2
    .{ .tag = 50940, .clean = flt(&.{ 0, 0, 1, 1 }), .corrupt = flt(&.{ 0, 0 }), .reason = 2, .seen = 0 }, // ProfileToneCurve
    .{ .tag = 50941, .clean = long(&.{0}), .corrupt = long(&.{4}), .reason = 3, .seen = 0 }, // ProfileEmbedPolicy
    .{ .tag = 50942, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // ProfileCopyright
    .{ .tag = 50964, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ForwardMatrix1
    .{ .tag = 50965, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ForwardMatrix2
    .{ .tag = 50966, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // PreviewApplicationName
    .{ .tag = 50967, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // PreviewApplicationVersion
    .{ .tag = 50968, .clean = byteField(&.{ 67, 97, 102, 0xc3, 0xa9, 0 }), .corrupt = byteField(&.{ 67, 97, 102, 0xc3, 0xa9 }), .reason = 3, .seen = 0 }, // PreviewSettingsName
    .{ .tag = 50969, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // PreviewSettingsDigest
    .{ .tag = 50970, .clean = long(&.{2}), .corrupt = long(&.{ 2, 2 }), .reason = 2, .seen = 0 }, // PreviewColorSpace
    .{ .tag = 50971, .clean = ascii("2017-01-31T19:30:23Z\x00"), .corrupt = ascii("2017:01:31 19:30:23\x00"), .reason = 3, .seen = 0 }, // PreviewDateTime
    .{ .tag = 50972, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // RawImageDigest
    .{ .tag = 50973, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // OriginalRawFileDigest
    .{ .tag = 50974, .clean = long(&.{ 1, 1 }), .corrupt = long(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // SubTileBlockSize
    .{ .tag = 50975, .clean = long(&.{1}), .corrupt = long(&.{ 1, 1 }), .reason = 2, .seen = 0 }, // RowInterleaveFactor
    .{ .tag = 50981, .clean = long(&.{ 1, 2, 1 }), .corrupt = long(&.{ 1, 2, 1, 1 }), .reason = 2, .seen = 0 }, // ProfileLookTableDims
    .{ .tag = 50982, .clean = flt(&.{ 0, 0, 0 }), .corrupt = dbl(&.{ 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileLookTableData
    .{ .tag = 51008, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // OpcodeList1
    .{ .tag = 51009, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // OpcodeList2
    .{ .tag = 51022, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // OpcodeList3
    .{ .tag = 51041, .clean = dbl(&.{ 1e-5, 0 }), .corrupt = dbl(&.{ 1e-5, 0, 1e-5 }), .reason = 2, .seen = 0 }, // NoiseProfile
    .{ .tag = 51089, .clean = long(&.{ 2, 1 }), .corrupt = long(&.{ 2, 1, 1 }), .reason = 2, .seen = 0 }, // OriginalDefaultFinalSize
    .{ .tag = 51090, .clean = long(&.{ 2, 1 }), .corrupt = long(&.{ 2, 1, 1 }), .reason = 2, .seen = 0 }, // OriginalBestQualityFinalSize
    .{ .tag = 51091, .clean = long(&.{ 1, 1 }), .corrupt = long(&.{ 1, 1, 1 }), .reason = 2, .seen = 0 }, // OriginalDefaultCropSize
    .{ .tag = 51107, .clean = long(&.{0}), .corrupt = long(&.{2}), .reason = 3, .seen = 0 }, // ProfileHueSatMapEncoding
    .{ .tag = 51108, .clean = long(&.{0}), .corrupt = long(&.{2}), .reason = 3, .seen = 0 }, // ProfileLookTableEncoding
    .{ .tag = 51109, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // BaselineExposureOffset
    .{ .tag = 51110, .clean = long(&.{0}), .corrupt = long(&.{2}), .reason = 3, .seen = 0 }, // DefaultBlackRender
    .{ .tag = 51111, .clean = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .corrupt = byteField(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), .reason = 2, .seen = 0 }, // NewRawImageDigest
    .{ .tag = 51112, .clean = dbl(&.{1}), .corrupt = dbl(&.{ 1, 1 }), .reason = 2, .seen = 0 }, // RawToPreviewGain
    .{ .tag = 51125, .clean = ratios(&.{ .{ 0, 1 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 1 } }), .corrupt = ratios(&.{ .{ 1, 2 }, .{ 0, 1 }, .{ 1, 2 }, .{ 1, 1 } }), .reason = 3, .seen = 0 }, // DefaultUserCrop
    .{ .tag = 51177, .clean = short(&.{0}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 }, // DepthFormat
    .{ .tag = 51178, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // DepthNear
    .{ .tag = 51179, .clean = rational(1), .corrupt = rational(2), .reason = 2, .seen = 0 }, // DepthFar
    .{ .tag = 51180, .clean = short(&.{0}), .corrupt = short(&.{2}), .reason = 3, .seen = 0 }, // DepthUnits
    .{ .tag = 51181, .clean = short(&.{0}), .corrupt = short(&.{3}), .reason = 3, .seen = 0 }, // DepthMeasureType
    .{ .tag = 51182, .clean = ascii("Acme\x00"), .corrupt = ascii("\x00"), .reason = 3, .seen = 0 }, // EnhanceParams
    .{ .tag = 52525, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileGainTableMap
    .{ .tag = 52526, .clean = ascii("Acme\x00"), .corrupt = byteField(&.{ 65, 0 }), .reason = 1, .seen = 0 }, // SemanticName
    .{ .tag = 52528, .clean = ascii("Acme\x00"), .corrupt = byteField(&.{ 65, 0 }), .reason = 1, .seen = 0 }, // SemanticInstanceID
    .{ .tag = 52529, .clean = short(&.{21}), .corrupt = short(&.{ 21, 21 }), .reason = 2, .seen = 0 }, // CalibrationIlluminant3
    .{ .tag = 52530, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // CameraCalibration3
    .{ .tag = 52531, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ColorMatrix3
    .{ .tag = 52532, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ForwardMatrix3
    .{ .tag = 52533, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // IlluminantData1
    .{ .tag = 52534, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // IlluminantData2
    .{ .tag = 52535, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // IlluminantData3
    .{ .tag = 52536, .clean = long(&.{ 0, 0, 1, 2 }), .corrupt = long(&.{ 0, 0, 1, 2, 2 }), .reason = 2, .seen = 0 }, // MaskSubArea
    .{ .tag = 52537, .clean = flt(&.{ 0, 0, 0 }), .corrupt = dbl(&.{ 0, 0, 0 }), .reason = 1, .seen = 0 }, // ProfileHueSatMapData3
    .{ .tag = 52538, .clean = srat(3), .corrupt = rational(3), .reason = 1, .seen = 0 }, // ReductionMatrix3
    .{ .tag = 52543, .clean = undef(4), .corrupt = byteField(&.{ 0, 0, 0, 0 }), .reason = 1, .seen = 0 }, // RGBTables
};

test "IFD-entry rules: every row has a clean and a corrupt case, and every case names a row" {
    for (tiffz.ifd_conformance.rules) |rule| {
        var found = false;
        for (row_cases) |case| found = found or case.tag == rule.tag;
        if (!found) {
            std.debug.print("rule for tag {d} has no row case\n", .{rule.tag});
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(tiffz.ifd_conformance.rules.len, row_cases.len);
}

test "IFD-entry rules: each row's clean case passes and its corrupt case fails for the stated reason" {
    const allocator = std.testing.allocator;
    for (row_cases) |case| {
        var clean = try rowFaults(allocator, case.tag, case.clean);
        defer clean.deinit(allocator);
        if (clean.items.len != 0) {
            std.debug.print("tag {d}: clean case has {d} faults\n", .{ case.tag, clean.items.len });
            return error.TestExpectedEqual;
        }
        var corrupt = try rowFaults(allocator, case.tag, case.corrupt);
        defer corrupt.deinit(allocator);
        if (corrupt.items.len != 1 or corrupt.items[0] != .field_invalid or
            corrupt.items[0].field_invalid.tag != case.tag or
            @intFromEnum(corrupt.items[0].field_invalid.reason) != case.reason)
        {
            std.debug.print("tag {d}: corrupt case gave {any}\n", .{ case.tag, corrupt.items });
            return error.TestExpectedEqual;
        }
    }
}

test "IFD-entry rules: rows that do not drive decoding classify the same in a built file" {
    const allocator = std.testing.allocator;
    for (row_cases) |case| {
        if (!case.end_to_end) continue;
        inline for (.{ false, true }) |corrupt| {
            const field = if (corrupt) case.corrupt else case.clean;
            const bytes = try grayWithRaw(allocator, case.tag, field.typ, field.count, field.raw);
            defer allocator.free(bytes);
            var recorder = FindingRecorder.init(allocator);
            defer recorder.deinit();
            const result = validateRecording(allocator, bytes, &recorder);
            var hits: usize = 0;
            for (recorder.findings.items) |f| {
                if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
                if (std.mem.readInt(u16, f.payload_bytes[16..18], .little) == case.tag and
                    std.mem.readInt(u16, f.payload_bytes[18..20], .little) == case.reason) hits += 1;
            }
            // The built file has no other GeoTIFF tag, so a lone ModelPixelScale
            // is also GeoTIFF Tier 2 rule 3 and a lone GeoKeyDirectory rule 1
            // (19-008r4 Requirement 1.2): exactly one finding 24 record with
            // that rule, a warning that leaves the clean file passing, and no
            // finding 21 record.
            const tier2_rule: ?u16 = switch (case.tag) {
                tiffz.tags.model_pixel_scale => 3,
                tiffz.tags.geo_key_directory => 1,
                else => null,
            };
            var geo: usize = 0;
            for (recorder.findings.items) |f| {
                if (f.source != .tiffz) continue;
                if (f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.geokey_invalid)) geo += 100;
                if (f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.geokey_deviation)) continue;
                geo += 1;
                if (tier2_rule != std.mem.readInt(u16, f.payload_bytes[18..20], .little)) geo += 100;
            }
            const geo_ok = geo == @as(usize, if (tier2_rule != null) 1 else 0);
            const ok = geo_ok and if (corrupt)
                (if (result) |_| false else |err| err == error.Malformed) and hits == 1 and countConformance(&recorder) == 1
            else
                (if (result) |_| true else |_| false) and countConformance(&recorder) == 0;
            if (!ok) {
                std.debug.print("tag {d} ({s}): result {any}, conformance findings {d}\n", .{ case.tag, if (corrupt) "corrupt" else "clean", result, countConformance(&recorder) });
                return error.TestExpectedEqual;
            }
        }
    }
}
