//! IFD-entry row fields and the faults the directory rules report for one.
//! Shared by the tests/fixture_test/ files that import it.

const std = @import("std");
const tiffz = @import("tiffz");
const isDngTag = @import("builders.zig").isDngTag;


pub const RowField = struct { typ: u16, count: u32, raw: []const u8 };

/// Rule-level verdict of one field in the 8-bit grayscale context.
pub fn rowFaults(allocator: std.mem.Allocator, tag: u16, field: RowField) !std.ArrayListUnmanaged(tiffz.ifd_conformance.Fault) {
    const Entry = tiffz.ifd.Entry;
    // One-sample 8-bit BlackIsZero. So that only the field itself is under
    // test, ExtraSamples gets SamplesPerPixel 1 + m and a
    // PhotometricInterpretation gets the SamplesPerPixel it implies (TIFF 6.0
    // p. 32); with more than one sample, BitsPerSample is left to its default.
    const spp: u16 = if (tag == 338)
        @intCast(1 + field.count)
    else if (tag == 262 and field.count == 1 and field.raw.len >= 2) switch (std.mem.readInt(u16, field.raw[0..2], .little)) {
        2, 6 => 3,
        5 => 4,
        else => 1,
    } else 1;
    // A DNG row is checked in a DNG 1.6.0.0 file, in a preview IFD
    // (NewSubFileType 1, where BlackIsZero is allowed) two pixels wide and
    // one long, so that counts derived from the image size have a value.
    const dng_row = isDngTag(tag);
    const dng_context: tiffz.ifd_conformance.Dng = .{ .version = tiffz.ifd_conformance.Dng.cited };
    const Context = struct { tag: u16, value: u16 };
    const gray = [_]Context{ .{ .tag = 258, .value = 8 }, .{ .tag = 262, .value = 1 }, .{ .tag = 277, .value = spp } };
    const dng_gray = [_]Context{ .{ .tag = 254, .value = 1 }, .{ .tag = 256, .value = 2 }, .{ .tag = 257, .value = 1 } } ++ gray;
    const context: []const Context = if (dng_row) &dng_gray else &gray;
    var entries: [7]Entry = undefined;
    var cached = [_]?[]u8{null} ** 7;
    var n: usize = 0;
    var placed = false;
    const copy = try allocator.dupe(u8, field.raw);
    errdefer allocator.free(copy);
    for (context) |c| {
        if (!placed and tag < c.tag) {
            entries[n] = fieldEntry(tag, field);
            if (field.raw.len > 4) cached[n] = copy;
            n += 1;
            placed = true;
        }
        if (c.tag == tag or (c.tag == 258 and spp != 1)) continue;
        var slot = [_]u8{0} ** 8;
        std.mem.writeInt(u16, slot[0..2], c.value, .little);
        // NewSubFileType is LONG; the other context fields are SHORT.
        const long_field = c.tag == 254;
        entries[n] = .{ .tag = c.tag, .field_type = if (long_field) .long else .short, .raw_type = if (long_field) 4 else 3, .count = 1, .raw_value_or_offset = slot };
        n += 1;
    }
    if (!placed) {
        entries[n] = fieldEntry(tag, field);
        if (field.raw.len > 4) cached[n] = copy;
        n += 1;
    }
    const dir = tiffz.ifd.Ifd{ .entries = entries[0..n], .next_offset = 0, .offset_width = .classic, .allocator = allocator, .cached_values = cached[0..n] };
    var out: std.ArrayListUnmanaged(tiffz.ifd_conformance.Fault) = .empty;
    errdefer out.deinit(allocator);
    try tiffz.ifd_conformance.check(allocator, &dir, .little, if (dng_row) dng_context else null, &out);
    allocator.free(copy);
    return out;
}

pub fn fieldEntry(tag: u16, field: RowField) tiffz.ifd.Entry {
    var slot = [_]u8{0} ** 8;
    if (field.raw.len <= 4) @memcpy(slot[0..field.raw.len], field.raw) else std.mem.writeInt(u32, slot[0..4], 4096, .little);
    return .{ .tag = tag, .field_type = tiffz.ifd.FieldType.fromU16(field.typ), .raw_type = field.typ, .count = field.count, .raw_value_or_offset = slot };
}
