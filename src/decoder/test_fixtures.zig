//! Minimal classic TIFF builders and finding recorders shared by the decoder
//! tests. Split from decoder.zig (no behavior change).

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const Limits = parser.Limits;
const Source = parser.Source;
const BufferHandle = parser.source.BufferHandle;
const ifd_mod = parser.ifd;
const tags = parser.tags;
const Workspace = @import("../workspace.zig").Workspace;
const findings_mod = @import("../findings.zig");
const presence = @import("../ifd_presence.zig");
const decoder = @import("../decoder.zig");
const Decoder = decoder.Decoder;
const ReportClass = decoder.ReportClass;

/// Build a minimal LE classic TIFF with one IFD containing the
/// listed entries plus an inline strip. Returns the full byte stream.
/// Layout: header (8) + IFD0 (2 + 12*N + 4) + strip bytes.
pub fn synthesize(comptime entries_count: comptime_int, ifd_entries: [entries_count][12]u8, strip: []const u8, comptime strip_offset: u32) [256]u8 {
    var out: [256]u8 = .{0} ** 256;
    out[0] = 'I';
    out[1] = 'I';
    out[2] = 0x2A;
    out[3] = 0x00;
    out[4] = 0x08;
    out[5] = 0x00;
    out[6] = 0x00;
    out[7] = 0x00;
    out[8] = @intCast(entries_count & 0xFF);
    out[9] = @intCast((entries_count >> 8) & 0xFF);
    inline for (ifd_entries, 0..) |e, i| {
        @memcpy(out[10 + i * 12 ..][0..12], &e);
    }
    @memcpy(out[strip_offset..][0..strip.len], strip);
    return out;
}

/// One uncompressed gray strip. Dimensions above 65535 are stored as LONG
/// so the declared raster, not the on-disk payload, is what the limit sees.
pub fn writeGrayStrip(buf: []u8, width: u32, length: u32, payload_len: usize) usize {
    const ntags: usize = 7;
    const strip_at: u32 = @intCast(8 + 2 + ntags * 12 + 4);
    @memset(buf, 0);
    buf[0] = 'I';
    buf[1] = 'I';
    std.mem.writeInt(u16, buf[2..4], 42, .little);
    std.mem.writeInt(u32, buf[4..8], 8, .little);
    std.mem.writeInt(u16, buf[8..10], @intCast(ntags), .little);
    const dimType = struct {
        fn of(v: u32) u16 {
            return if (v > 65535) 4 else 3;
        }
    }.of;
    const entries = [_]struct { tag: u16, typ: u16, val: u32 }{
        .{ .tag = 256, .typ = dimType(width), .val = width },
        .{ .tag = 257, .typ = dimType(length), .val = length },
        .{ .tag = 258, .typ = 3, .val = 8 },
        .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 262, .typ = 3, .val = 1 },
        .{ .tag = 273, .typ = 4, .val = strip_at },
        .{ .tag = 279, .typ = 4, .val = @intCast(payload_len) },
    };
    for (entries, 0..) |entry, i| {
        const at = 10 + i * 12;
        std.mem.writeInt(u16, buf[at..][0..2], entry.tag, .little);
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], entry.typ, .little);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], 1, .little);
        std.mem.writeInt(u32, buf[at + 8 ..][0..4], entry.val, .little);
    }
    @memset(buf[strip_at..][0..payload_len], 0x5A);
    return strip_at + payload_len;
}

/// One uncompressed 8-bit gray tile. Image size and tile size are independent
/// so the tile-dimension cap can reject a padded tile while the page stays inside it.
pub fn writeGrayTile(buf: []u8, image_w: u32, image_h: u32, tile_w: u32, tile_h: u32, payload_len: usize) usize {
    const ntags: usize = 9;
    const tile_at: u32 = @intCast(8 + 2 + ntags * 12 + 4);
    @memset(buf, 0);
    buf[0] = 'I';
    buf[1] = 'I';
    std.mem.writeInt(u16, buf[2..4], 42, .little);
    std.mem.writeInt(u32, buf[4..8], 8, .little);
    std.mem.writeInt(u16, buf[8..10], @intCast(ntags), .little);
    const entries = [_]struct { tag: u16, typ: u16, val: u32 }{
        .{ .tag = 256, .typ = 3, .val = image_w },
        .{ .tag = 257, .typ = 3, .val = image_h },
        .{ .tag = 258, .typ = 3, .val = 8 },
        .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 262, .typ = 3, .val = 1 },
        .{ .tag = 322, .typ = 3, .val = tile_w },
        .{ .tag = 323, .typ = 3, .val = tile_h },
        .{ .tag = 324, .typ = 4, .val = tile_at },
        .{ .tag = 325, .typ = 4, .val = @intCast(payload_len) },
    };
    for (entries, 0..) |entry, i| {
        const at = 10 + i * 12;
        std.mem.writeInt(u16, buf[at..][0..2], entry.tag, .little);
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], entry.typ, .little);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], 1, .little);
        std.mem.writeInt(u32, buf[at + 8 ..][0..4], entry.val, .little);
    }
    @memset(buf[tile_at..][0..payload_len], 0x5A);
    return tile_at + payload_len;
}

/// Classic TIFF whose next-IFD link is zero and whose tag 330 (LONG) names a
/// nested 1×1 gray page. `child_stored` is that child's strip length: one byte
/// matches the declared pixel, zero is short of it. The child is not on the chain.
pub fn writeGrayParentAndChild(buf: []u8, child_stored: u32) usize {
    const parent_bytes: u32 = 2 + 8 * 12 + 4;
    const child_bytes: u32 = 2 + 7 * 12 + 4;
    const parent_ifd: u32 = 8;
    const parent_strip: u32 = parent_ifd + parent_bytes;
    const child_ifd: u32 = parent_strip + 1;
    const child_strip: u32 = child_ifd + child_bytes;
    const total: usize = @as(usize, child_strip) + @as(usize, child_stored);
    @memset(buf[0..total], 0);
    buf[0] = 'I';
    buf[1] = 'I';
    std.mem.writeInt(u16, buf[2..4], 42, .little);
    std.mem.writeInt(u32, buf[4..8], parent_ifd, .little);

    const Entry = struct { tag: u16, typ: u16, val: u32 };
    const parent_entries = [_]Entry{
        .{ .tag = 256, .typ = 3, .val = 1 },
        .{ .tag = 257, .typ = 3, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },
        .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 262, .typ = 3, .val = 1 },
        .{ .tag = 273, .typ = 4, .val = parent_strip },
        .{ .tag = 279, .typ = 4, .val = 1 },
        .{ .tag = 330, .typ = 4, .val = child_ifd },
    };
    std.mem.writeInt(u16, buf[parent_ifd..][0..2], @intCast(parent_entries.len), .little);
    for (parent_entries, 0..) |entry, i| {
        const at: usize = @as(usize, parent_ifd) + 2 + i * 12;
        std.mem.writeInt(u16, buf[at..][0..2], entry.tag, .little);
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], entry.typ, .little);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], 1, .little);
        std.mem.writeInt(u32, buf[at + 8 ..][0..4], entry.val, .little);
    }
    buf[parent_strip] = 0x5A;

    const child_entries = [_]Entry{
        .{ .tag = 256, .typ = 3, .val = 1 },
        .{ .tag = 257, .typ = 3, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },
        .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 262, .typ = 3, .val = 1 },
        .{ .tag = 273, .typ = 4, .val = child_strip },
        .{ .tag = 279, .typ = 4, .val = child_stored },
    };
    std.mem.writeInt(u16, buf[child_ifd..][0..2], @intCast(child_entries.len), .little);
    for (child_entries, 0..) |entry, i| {
        const at: usize = @as(usize, child_ifd) + 2 + i * 12;
        std.mem.writeInt(u16, buf[at..][0..2], entry.tag, .little);
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], entry.typ, .little);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], 1, .little);
        std.mem.writeInt(u32, buf[at + 8 ..][0..4], entry.val, .little);
    }
    if (child_stored > 0) @memset(buf[child_strip..][0..child_stored], 0x5A);
    return total;
}

pub fn writeClassicEntry(buf: []u8, at: usize, tag: u16, typ: u16, count: u32, val: u32) void {
    std.mem.writeInt(u16, buf[at..][0..2], tag, .little);
    std.mem.writeInt(u16, buf[at + 2 ..][0..2], typ, .little);
    std.mem.writeInt(u32, buf[at + 4 ..][0..4], count, .little);
    std.mem.writeInt(u32, buf[at + 8 ..][0..4], val, .little);
}

/// IFD0 is a valid 1×1 gray page. Tag 330 has `sub_count` values and, when
/// the count is 1, its inline LONG is `sub_off`. No child directory is written.
pub fn writeGrayParentPointingAt(buf: []u8, sub_off: u32, sub_count: u32) usize {
    const ifd: u32 = 8;
    const strip: u32 = ifd + 2 + 8 * 12 + 4;
    const total: usize = @as(usize, strip) + 1;
    @memset(buf[0..total], 0);
    buf[0] = 'I';
    buf[1] = 'I';
    std.mem.writeInt(u16, buf[2..4], 42, .little);
    std.mem.writeInt(u32, buf[4..8], ifd, .little);
    std.mem.writeInt(u16, buf[ifd..][0..2], 8, .little);
    const rows = [_]struct { tag: u16, typ: u16, count: u32, val: u32 }{
        .{ .tag = 256, .typ = 3, .count = 1, .val = 1 },
        .{ .tag = 257, .typ = 3, .count = 1, .val = 1 },
        .{ .tag = 258, .typ = 3, .count = 1, .val = 8 },
        .{ .tag = 259, .typ = 3, .count = 1, .val = 1 },
        .{ .tag = 262, .typ = 3, .count = 1, .val = 1 },
        .{ .tag = 273, .typ = 4, .count = 1, .val = strip },
        .{ .tag = 279, .typ = 4, .count = 1, .val = 1 },
        .{ .tag = 330, .typ = 4, .count = sub_count, .val = sub_off },
    };
    for (rows, 0..) |row, i| {
        writeClassicEntry(buf, @as(usize, ifd) + 2 + i * 12, row.tag, row.typ, row.count, row.val);
    }
    buf[strip] = 0x5A;
    return total;
}

/// IFD0 and IFD1 are chained. Both tag 330 values name one child page.
pub fn writeTwoParentsSharingChild(buf: []u8) usize {
    const ifd_bytes: u32 = 2 + 8 * 12 + 4;
    const child_bytes: u32 = 2 + 7 * 12 + 4;
    const ifd0: u32 = 8;
    const ifd1: u32 = ifd0 + ifd_bytes;
    const child: u32 = ifd1 + ifd_bytes;
    const strip0: u32 = child + child_bytes;
    const strip1: u32 = strip0 + 1;
    const stripc: u32 = strip1 + 1;
    const total: usize = @as(usize, stripc) + 1;
    @memset(buf[0..total], 0);
    buf[0] = 'I';
    buf[1] = 'I';
    std.mem.writeInt(u16, buf[2..4], 42, .little);
    std.mem.writeInt(u32, buf[4..8], ifd0, .little);

    std.mem.writeInt(u16, buf[ifd0..][0..2], 8, .little);
    const parent_rows = [_]struct { tag: u16, val: u32 }{
        .{ .tag = 256, .val = 1 },
        .{ .tag = 257, .val = 1 },
        .{ .tag = 258, .val = 8 },
        .{ .tag = 259, .val = 1 },
        .{ .tag = 262, .val = 1 },
    };
    for (parent_rows, 0..) |row, i| {
        const typ: u16 = if (row.tag == 273 or row.tag == 279 or row.tag == 330) 4 else 3;
        writeClassicEntry(buf, @as(usize, ifd0) + 2 + i * 12, row.tag, typ, 1, row.val);
    }
    writeClassicEntry(buf, @as(usize, ifd0) + 2 + 5 * 12, 273, 4, 1, strip0);
    writeClassicEntry(buf, @as(usize, ifd0) + 2 + 6 * 12, 279, 4, 1, 1);
    writeClassicEntry(buf, @as(usize, ifd0) + 2 + 7 * 12, 330, 4, 1, child);
    std.mem.writeInt(u32, buf[@as(usize, ifd0) + 2 + 8 * 12 ..][0..4], ifd1, .little);

    std.mem.writeInt(u16, buf[ifd1..][0..2], 8, .little);
    for (parent_rows, 0..) |row, i| {
        const typ: u16 = if (row.tag == 273 or row.tag == 279 or row.tag == 330) 4 else 3;
        writeClassicEntry(buf, @as(usize, ifd1) + 2 + i * 12, row.tag, typ, 1, row.val);
    }
    writeClassicEntry(buf, @as(usize, ifd1) + 2 + 5 * 12, 273, 4, 1, strip1);
    writeClassicEntry(buf, @as(usize, ifd1) + 2 + 6 * 12, 279, 4, 1, 1);
    writeClassicEntry(buf, @as(usize, ifd1) + 2 + 7 * 12, 330, 4, 1, child);

    std.mem.writeInt(u16, buf[child..][0..2], 7, .little);
    for (parent_rows, 0..) |row, i| {
        const typ: u16 = if (row.tag == 273 or row.tag == 279 or row.tag == 330) 4 else 3;
        writeClassicEntry(buf, @as(usize, child) + 2 + i * 12, row.tag, typ, 1, row.val);
    }
    writeClassicEntry(buf, @as(usize, child) + 2 + 5 * 12, 273, 4, 1, stripc);
    writeClassicEntry(buf, @as(usize, child) + 2 + 6 * 12, 279, 4, 1, 1);
    buf[strip0] = 0x11;
    buf[strip1] = 0x22;
    buf[stripc] = 0x5A;
    return total;
}

/// The child page is intact and its tag 330 points back at IFD0.
pub fn writeChildPointingAtParent(buf: []u8) usize {
    const ifd0: u32 = 8;
    const dir_bytes: u32 = 2 + 7 * 12 + 4;
    const strip0: u32 = ifd0 + dir_bytes;
    const child: u32 = strip0 + 1;
    const stripc: u32 = child + dir_bytes;
    const total: usize = @as(usize, stripc) + 1;
    @memset(buf[0..total], 0);
    buf[0] = 'I';
    buf[1] = 'I';
    std.mem.writeInt(u16, buf[2..4], 42, .little);
    std.mem.writeInt(u32, buf[4..8], ifd0, .little);
    const rows = [_]struct { tag: u16, typ: u16, val: u32 }{
        .{ .tag = 256, .typ = 3, .val = 1 },
        .{ .tag = 257, .typ = 3, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },
        .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 273, .typ = 4, .val = strip0 },
        .{ .tag = 279, .typ = 4, .val = 1 },
        .{ .tag = 330, .typ = 4, .val = child },
    };
    std.mem.writeInt(u16, buf[ifd0..][0..2], 7, .little);
    for (rows, 0..) |row, i| {
        writeClassicEntry(buf, @as(usize, ifd0) + 2 + i * 12, row.tag, row.typ, 1, row.val);
    }
    buf[strip0] = 0x5A;
    const child_rows = [_]struct { tag: u16, typ: u16, val: u32 }{
        .{ .tag = 256, .typ = 3, .val = 1 },
        .{ .tag = 257, .typ = 3, .val = 1 },
        .{ .tag = 258, .typ = 3, .val = 8 },
        .{ .tag = 259, .typ = 3, .val = 1 },
        .{ .tag = 273, .typ = 4, .val = stripc },
        .{ .tag = 279, .typ = 4, .val = 1 },
        .{ .tag = 330, .typ = 4, .val = ifd0 },
    };
    std.mem.writeInt(u16, buf[child..][0..2], 7, .little);
    for (child_rows, 0..) |row, i| {
        writeClassicEntry(buf, @as(usize, child) + 2 + i * 12, row.tag, row.typ, 1, row.val);
    }
    buf[stripc] = 0x5A;
    return total;
}

// Validate's 131-byte repro: a real 1x1 LZW page chained to an IFD whose
// only entry has field type 0 and no image geometry. Both the type and the
// missing page tags must fail closed. The walk must not treat that failure
// as the end of the chain. Since 2026-11-05 the type-0 entry parses as an
// unknown field (TIFF 6.0 p. 16: readers skip it) and is named by a finding
// 18 reason 1 record, instead of the IFD failing to parse with no record.
/// IFD 0 is a one-pixel image; IFD 1 at 0x71 has one entry, ImageWidth with
/// field type 0. IFD 1's next pointer is at 127.
pub const chained_type_zero = [_]u8{
    0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00,
    0x08, 0x00,
    0x00, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00,
    0x01, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x02, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00,
    0x06, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x6E, 0x00, 0x00, 0x00,
    0x16, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x71, 0x00, 0x00, 0x00,
    0x80, 0x2A, 0x80,
    0x01, 0x00,
    0x00, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
};

/// Counts corrupt type records for `chained_type_zero`'s IFD 1, entry 0.
pub const ChainedTypeZeroRecords = struct {
    count: usize = 0,
    pub fn callback(userdata: ?*anyopaque, source_decoder: i32, code: i32, mapped: i32, verdict: i32, offset: u64, host: u64, flags: u32, payload: ?[*]const u8, len: usize) callconv(.c) void {
        _ = .{ source_decoder, mapped, host, flags };
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        if (code != @intFromEnum(findings_mod.InfoFinding.tag_field_invalid) or verdict != @intFromEnum(findings_mod.Verdict.corrupt)) return;
        const p = (payload orelse return)[0..len];
        // IFD 1, entry 0 at offset 0x71 + 2: ImageWidth, reason 1, raw type 0.
        if (std.mem.readInt(u32, p[0..4], .little) != 1 or offset != 0x73) return;
        if (std.mem.readInt(u16, p[16..18], .little) != 256 or std.mem.readInt(u16, p[18..20], .little) != 1 or std.mem.readInt(u16, p[20..22], .little) != 0) return;
        self.count += 1;
    }
};

/// The bytes of a file under the project root (tests run from it), owned by
/// std.testing.allocator.
pub fn readFixture(path: []const u8) ![]u8 {
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const buf = try std.testing.allocator.alloc(u8, @intCast(stat.size));
    errdefer std.testing.allocator.free(buf);
    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    try reader.interface.readSliceAll(buf);
    return buf;
}
