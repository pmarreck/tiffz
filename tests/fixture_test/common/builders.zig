//! Synthetic TIFF builders: JPEG wrappers, one-field gray files, two-IFD chains and JIF thumbnails.
//! Shared by the tests/fixture_test/ files that import it.

const std = @import("std");
const tiffz = @import("tiffz");
const loadFile = @import("io.zig").loadFile;
const putU16 = @import("io.zig").putU16;
const putU32 = @import("io.zig").putU32;


/// Classic TIFF in either byte order holding `jpeg` as its one Compression=7
/// strip with `bps`-bit samples. BitsPerSample moves out of line past two
/// samples; a SHORT pair sits in the entry's first four bytes.
pub fn wrapJpegDepth(
    allocator: std.mem.Allocator,
    jpeg: []const u8,
    width: u32,
    height: u32,
    spp: u16,
    photometric: u16,
    bps: u16,
    order: std.builtin.Endian,
) ![]u8 {
    return wrapJpegFull(allocator, jpeg, width, height, spp, photometric, bps, order, null, 7);
}

/// wrapJpegDepth with an optional YCbCrSubSampling (530) entry and a chosen
/// Compression (7, or 34892 for DNG Lossy JPEG).
pub fn wrapJpegFull(
    allocator: std.mem.Allocator,
    jpeg: []const u8,
    width: u32,
    height: u32,
    spp: u16,
    photometric: u16,
    bps: u16,
    order: std.builtin.Endian,
    ycbcr_subsampling: ?[2]u16,
    compression: u16,
) ![]u8 {
    const ntags: usize = if (ycbcr_subsampling == null) 9 else 10;
    const ifd_bytes = 2 + ntags * 12 + 4;
    const bps_off: u32 = @intCast(8 + ifd_bytes);
    const bps_bytes: u32 = if (spp > 2) 2 * @as(u32, spp) else 0;
    const strip_off: u32 = bps_off + bps_bytes;
    const buf = try allocator.alloc(u8, strip_off + jpeg.len);
    @memset(buf, 0);
    const mark: u8 = if (order == .little) 'I' else 'M';
    buf[0] = mark;
    buf[1] = mark;
    std.mem.writeInt(u16, buf[2..4], 42, order);
    std.mem.writeInt(u32, buf[4..8], 8, order);
    std.mem.writeInt(u16, buf[8..10], @intCast(ntags), order);
    const Entry = struct { tag: u16, typ: u16, count: u32 = 1, val: u32 = 0, shorts: ?[2]u16 = null };
    const all = [_]Entry{
        .{ .tag = 256, .typ = 4, .val = width },
        .{ .tag = 257, .typ = 4, .val = height },
        if (spp > 2)
            .{ .tag = 258, .typ = 3, .count = spp, .val = bps_off }
        else
            .{ .tag = 258, .typ = 3, .count = spp, .shorts = .{ bps, if (spp == 2) bps else 0 } },
        .{ .tag = 259, .typ = 3, .shorts = .{ compression, 0 } },
        .{ .tag = 262, .typ = 3, .shorts = .{ photometric, 0 } },
        .{ .tag = 273, .typ = 4, .val = strip_off },
        .{ .tag = 277, .typ = 3, .shorts = .{ spp, 0 } },
        .{ .tag = 278, .typ = 4, .val = height },
        .{ .tag = 279, .typ = 4, .val = @intCast(jpeg.len) },
        .{ .tag = 530, .typ = 3, .count = 2, .shorts = ycbcr_subsampling orelse .{ 0, 0 } },
    };
    for (all[0..ntags], 0..) |entry, i| {
        const at = 10 + i * 12;
        std.mem.writeInt(u16, buf[at..][0..2], entry.tag, order);
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], entry.typ, order);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], entry.count, order);
        if (entry.shorts) |pair| {
            std.mem.writeInt(u16, buf[at + 8 ..][0..2], pair[0], order);
            std.mem.writeInt(u16, buf[at + 10 ..][0..2], pair[1], order);
        } else {
            std.mem.writeInt(u32, buf[at + 8 ..][0..4], entry.val, order);
        }
    }
    var sample: u32 = 0;
    while (sample < bps_bytes / 2) : (sample += 1) {
        std.mem.writeInt(u16, buf[bps_off + 2 * sample ..][0..2], bps, order);
    }
    @memcpy(buf[strip_off..], jpeg);
    return buf;
}
pub const lossless_flat8_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xee, 0x00, 0x0e, 0x41, 0x64, 0x6f, 0x62, 0x65, 0x00, 0x64, 0x00, 0x00, 0x00,
    0x00, 0x00, 0xff, 0xc3, 0x00, 0x11, 0x08, 0x00, 0x02, 0x00, 0x02, 0x03, 0x52, 0x11, 0x00, 0x47,
    0x11, 0x00, 0x42, 0x11, 0x00, 0xff, 0xc4, 0x00, 0x16, 0x00, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x05, 0x07, 0xff, 0xda, 0x00,
    0x0c, 0x03, 0x52, 0x00, 0x47, 0x00, 0x42, 0x00, 0x01, 0x00, 0x00, 0xc1, 0x30, 0x7c, 0x29, 0x29,
    0x4d, 0x2a, 0x54, 0x92, 0x94, 0xff, 0x00, 0xff, 0xd9,
};

/// As `grayWithField`, with the field given as its type, count and raw
/// little-endian value bytes (inline when at most 4 bytes).
pub fn grayWithRaw(allocator: std.mem.Allocator, tag: u16, typ: u16, count: u32, raw: []const u8) ![]u8 {
    // A DNG row's field goes in a DNG 1.6.0.0 preview IFD: NewSubFileType 1
    // and DNGVersion 1, 6, 0, 0, unless the field is DNGVersion itself.
    const dng = isDngTag(tag);
    const extra: usize = if (!dng) 0 else if (tag == 50706) 1 else 2;
    const ntags: usize = 10 + extra;
    const field_off: u32 = @intCast(8 + 2 + ntags * 12 + 4);
    const out_of_line = raw.len > 4;
    const strip_off: u32 = field_off + (if (out_of_line) @as(u32, @intCast(raw.len)) else 0);
    const buf = try allocator.alloc(u8, strip_off + 2);
    @memset(buf, 0);
    buf[0] = 'I';
    buf[1] = 'I';
    putU16(buf, 2, 42);
    putU32(buf, 4, 8);
    putU16(buf, 8, @intCast(ntags));
    var slot = [_]u8{0} ** 4;
    if (out_of_line) @memcpy(buf[field_off..strip_off], raw) else @memcpy(slot[0..raw.len], raw);
    const Built = struct { tag: u16, typ: u16, count: u32 = 1, val: u32 };
    var all = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 },
        .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },
        .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 262, .typ = 3, .val = 1 },
        .{ .tag = 273, .typ = 4, .val = strip_off },
        .{ .tag = 277, .typ = 3, .val = 1 },
        .{ .tag = 278, .typ = 4, .val = 1 },
        .{ .tag = 279, .typ = 4, .val = 2 },
        .{ .tag = tag, .typ = typ, .count = count, .val = if (out_of_line) field_off else std.mem.readInt(u32, &slot, .little) },
        .{ .tag = 254, .typ = 4, .val = 1 },
        .{ .tag = 50706, .typ = 1, .count = 4, .val = 0x0000_0601 },
    };
    const entries = all[0..ntags];
    std.mem.sort(Built, entries, {}, struct {
        fn lt(_: void, a: Built, b: Built) bool {
            return a.tag < b.tag;
        }
    }.lt);
    for (entries[1..], 0..) |entry, i| std.debug.assert(entry.tag != entries[i].tag);
    for (entries, 0..) |entry, i| {
        const at = 10 + i * 12;
        putU16(buf, at, entry.tag);
        putU16(buf, at + 2, entry.typ);
        putU32(buf, at + 4, entry.count);
        putU32(buf, at + 8, entry.val);
    }
    buf[strip_off] = 0x10;
    buf[strip_off + 1] = 0xf0;
    return buf;
}

/// Whether `tag` is one of DNG's own (Digital Negative Specification 1.6.0.0,
/// Chapter 4): rows with an edition gate.
pub fn isDngTag(tag: u16) bool {
    const rule = for (tiffz.ifd_conformance.rules) |r| {
        if (r.tag == tag) break r;
    } else return false;
    return rule.since != null;
}

/// Two one-strip 2x1 8-bit gray IFDs in the next chain. IFD 0 uses
/// `compression` over `strip0`; IFD 1 is uncompressed, with Orientation
/// `orientation` (9 is a directory fault) and next-IFD offset `next1`.
pub fn twoIfdFile(allocator: std.mem.Allocator, compression: u16, strip0: []const u8, orientation: u16, next1: u32) ![]u8 {
    const ifd0: u32 = 8;
    const ifd1: u32 = ifd0 + 2 + 9 * 12 + 4;
    const strip0_off: u32 = ifd1 + 2 + 10 * 12 + 4;
    const strip1_off: u32 = strip0_off + @as(u32, @intCast(strip0.len));
    const buf = try allocator.alloc(u8, strip1_off + 2);
    @memset(buf, 0);
    buf[0] = 'I';
    buf[1] = 'I';
    putU16(buf, 2, 42);
    putU32(buf, 4, ifd0);
    const Built = struct { tag: u16, typ: u16, val: u32 };
    const first = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 },              .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },              .{ .tag = 259, .typ = 3, .val = compression },
        .{ .tag = 262, .typ = 3, .val = 1 },              .{ .tag = 273, .typ = 4, .val = strip0_off },
        .{ .tag = 277, .typ = 3, .val = 1 },              .{ .tag = 278, .typ = 4, .val = 1 },
        .{ .tag = 279, .typ = 4, .val = @intCast(strip0.len) },
    };
    const second = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 }, .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 }, .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 262, .typ = 3, .val = 1 }, .{ .tag = 273, .typ = 4, .val = strip1_off },
        .{ .tag = 274, .typ = 3, .val = orientation }, .{ .tag = 277, .typ = 3, .val = 1 },
        .{ .tag = 278, .typ = 4, .val = 1 }, .{ .tag = 279, .typ = 4, .val = 2 },
    };
    inline for (.{ .{ ifd0, &first, ifd1 }, .{ ifd1, &second, next1 } }) |d| {
        putU16(buf, d[0], @intCast(d[1].len));
        for (d[1], 0..) |e, i| {
            const at = d[0] + 2 + i * 12;
            putU16(buf, at, e.tag);
            putU16(buf, at + 2, e.typ);
            putU32(buf, at + 4, 1);
            putU32(buf, at + 8, e.val);
        }
        putU32(buf, d[0] + 2 + d[1].len * 12, d[2]);
    }
    @memcpy(buf[strip0_off..strip1_off], strip0);
    buf[strip1_off] = 0x10;
    buf[strip1_off + 1] = 0xf0;
    return buf;
}

/// `twoIfdFile`'s IFD 0, then an IFD 1 located only by JPEGInterchangeFormat
/// (Compression 6, tags 513 and 514, no strip or tile arrays), the Exif
/// thumbnail form whose presence check is deferred, with Orientation
/// `orientation` so a finding-18 fault can be planted in it. The thumbnail is
/// a real JPEG (tests/fixtures/ojpeg/ojpeg-source.jpg), since jpegz checks
/// the stream as a whole JPEG.
pub fn jifThumbnailFile(allocator: std.mem.Allocator, compression: u16, strip0: []const u8, orientation: u16) ![]u8 {
    const jpeg = try loadFile(allocator, "tests/fixtures/ojpeg/ojpeg-source.jpg");
    defer allocator.free(jpeg);
    const ifd0: u32 = 8;
    const ifd1: u32 = ifd0 + 2 + 9 * 12 + 4;
    const strip0_off: u32 = ifd1 + 2 + 9 * 12 + 4;
    const thumb_off: u32 = strip0_off + @as(u32, @intCast(strip0.len));
    const buf = try allocator.alloc(u8, thumb_off + jpeg.len);
    @memset(buf, 0);
    buf[0] = 'I';
    buf[1] = 'I';
    putU16(buf, 2, 42);
    putU32(buf, 4, ifd0);
    const Built = struct { tag: u16, typ: u16, val: u32 };
    const first = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 },              .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },              .{ .tag = 259, .typ = 3, .val = compression },
        .{ .tag = 262, .typ = 3, .val = 1 },              .{ .tag = 273, .typ = 4, .val = strip0_off },
        .{ .tag = 277, .typ = 3, .val = 1 },              .{ .tag = 278, .typ = 4, .val = 1 },
        .{ .tag = 279, .typ = 4, .val = @intCast(strip0.len) },
    };
    const second = [_]Built{
        .{ .tag = 256, .typ = 4, .val = 2 }, .{ .tag = 257, .typ = 4, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 }, .{ .tag = 259, .typ = 3, .val = 6 },
        .{ .tag = 262, .typ = 3, .val = 1 }, .{ .tag = 274, .typ = 3, .val = orientation },
        .{ .tag = 277, .typ = 3, .val = 1 }, .{ .tag = 513, .typ = 4, .val = thumb_off },
        .{ .tag = 514, .typ = 4, .val = @intCast(jpeg.len) },
    };
    inline for (.{ .{ ifd0, &first, ifd1 }, .{ ifd1, &second, @as(u32, 0) } }) |d| {
        putU16(buf, d[0], @intCast(d[1].len));
        for (d[1], 0..) |e, i| {
            const at = d[0] + 2 + i * 12;
            putU16(buf, at, e.tag);
            putU16(buf, at + 2, e.typ);
            putU32(buf, at + 4, 1);
            putU32(buf, at + 8, e.val);
        }
        putU32(buf, d[0] + 2 + d[1].len * 12, d[2]);
    }
    @memcpy(buf[strip0_off..thumb_off], strip0);
    @memcpy(buf[thumb_off..], jpeg);
    return buf;
}
