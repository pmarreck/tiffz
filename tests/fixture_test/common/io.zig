//! Fixture loading, scalar IFD probes and little-endian patch helpers.
//! Shared by the tests/fixture_test/ files that import it.

const std = @import("std");
const tiffz = @import("tiffz");

pub fn loadFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const buf = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(buf);
    var read_buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    try file_reader.interface.readSliceAll(buf);
    return buf;
}

/// Read scalar u16 tag (count==1, SHORT or LONG-tolerant).
pub fn ifdScalarU16(dir: *const tiffz.ifd.Ifd, tag: u16, endian: tiffz.header.Endian) ?u16 {
    const e = dir.get(tag) orelse return null;
    if (e.count != 1) return null;
    return switch (e.field_type) {
        .short => tiffz.header.readU16(e.raw_value_or_offset[0..2], endian),
        .long => @intCast(tiffz.header.readU32(&e.raw_value_or_offset, endian)),
        else => null,
    };
}

pub fn ifdScalarU32(dir: *const tiffz.ifd.Ifd, tag: u16, endian: tiffz.header.Endian) ?u32 {
    const e = dir.get(tag) orelse return null;
    if (e.count != 1) return null;
    return switch (e.field_type) {
        .short => @intCast(tiffz.header.readU16(e.raw_value_or_offset[0..2], endian)),
        .long => tiffz.header.readU32(&e.raw_value_or_offset, endian),
        else => null,
    };
}

/// Replace exactly one classic-TIFF IFD0 tag while preserving its value. Test
/// mutations use this to classify layout presence/absence without fabricating
/// unrelated decoder state.
pub fn replaceClassicIfd0Tag(bytes: []u8, old_tag: u16, new_tag: u16) !void {
    if (bytes.len < 8) return error.Malformed;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, bytes[0..2], "II"))
        .little
    else if (std.mem.eql(u8, bytes[0..2], "MM"))
        .big
    else
        return error.Malformed;
    const ifd_offset: usize = switch (endian) {
        .little => std.mem.readInt(u32, bytes[4..8], .little),
        .big => std.mem.readInt(u32, bytes[4..8], .big),
    };
    if (ifd_offset > bytes.len - 2) return error.Malformed;
    const count: usize = switch (endian) {
        .little => std.mem.readInt(u16, bytes[ifd_offset..][0..2], .little),
        .big => std.mem.readInt(u16, bytes[ifd_offset..][0..2], .big),
    };
    var replacements: usize = 0;
    for (0..count) |index| {
        const tag_offset = ifd_offset + 2 + index * 12;
        if (tag_offset > bytes.len - 12) return error.Malformed;
        const tag = switch (endian) {
            .little => std.mem.readInt(u16, bytes[tag_offset..][0..2], .little),
            .big => std.mem.readInt(u16, bytes[tag_offset..][0..2], .big),
        };
        if (tag != old_tag) continue;
        switch (endian) {
            .little => std.mem.writeInt(u16, bytes[tag_offset..][0..2], new_tag, .little),
            .big => std.mem.writeInt(u16, bytes[tag_offset..][0..2], new_tag, .big),
        }
        replacements += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), replacements);
}

pub fn putU16(buf: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, buf[at..][0..2], v, .little);
}

pub fn putU32(buf: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, buf[at..][0..4], v, .little);
}
