//! Scalar and two-element tag reads for decoding: one SHORT or LONG value,
//! YCbCrSubSampling, and LercParameters. Split from decoder.zig (no behavior
//! change).

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const Source = parser.Source;
const header_mod = parser.header;
const Endian = header_mod.Endian;
const Ifd = parser.ifd.Ifd;
const tags = parser.tags;

/// Read YCbCrSubSampling (tag 530): two SHORTs [ChromaSubsampleHoriz,
/// ChromaSubsampleVert]. Absent ⇒ TIFF 6.0 default {2,2}. Only {1,2,4} are
/// spec-legal per axis; anything else is Malformed.
pub fn readYCbCrSubSampling(dir: Ifd, endian: Endian) errors.Error![2]u16 {
    const e = dir.get(tags.ycbcr_subsampling) orelse return .{ 2, 2 };
    if (e.count != 2) return error.Malformed;
    if (e.field_type != .short) return error.UnsupportedTagType;
    const h = header_mod.readU16(e.raw_value_or_offset[0..2], endian);
    const v = header_mod.readU16(e.raw_value_or_offset[2..4], endian);
    if ((h != 1 and h != 2 and h != 4) or (v != 1 and v != 2 and v != 4)) return error.Malformed;
    return .{ h, v };
}

/// Read a single u32-shaped scalar tag (ImageWidth / ImageLength /
/// RowsPerStrip / etc.). Tolerates SHORT-typed encoders too.
/// Returns null if the tag isn't present.
pub fn readScalarU32(dir: Ifd, tag: u16, endian: Endian) errors.Error!?u32 {
    const e = dir.get(tag) orelse return null;
    if (e.count != 1) return error.Malformed;
    return switch (e.field_type) {
        .short => @intCast(header_mod.readU16(e.raw_value_or_offset[0..2], endian)),
        .long => header_mod.readU32(&e.raw_value_or_offset, endian),
        else => error.UnsupportedTagType,
    };
}

/// Read a single u16-shaped scalar tag (BitsPerSample / Compression /
/// Photometric / etc.). Returns null if the tag isn't present.
/// Single-element scalars always fit inline — no Source read needed.
pub fn readScalarU16(dir: Ifd, tag: u16, endian: Endian) errors.Error!?u16 {
    const e = dir.get(tag) orelse return null;
    if (e.count != 1) return error.Malformed;
    if (e.field_type != .short) {
        // Some encoders stuff Compression into a LONG; tolerate it.
        if (e.field_type == .long) {
            const v32 = header_mod.readU32(&e.raw_value_or_offset, endian);
            if (v32 > std.math.maxInt(u16)) return error.Malformed;
            return @intCast(v32);
        }
        return error.UnsupportedTagType;
    }
    return header_mod.readU16(e.raw_value_or_offset[0..2], endian);
}

/// Read a two-element u32 array tag (LercParameters payload — count
/// must be exactly 2 and field_type LONG). Fails Malformed on any
/// other shape. Strict by design: LercParameters is a small private
/// tag with a well-known schema, so a permissive read would only hide
/// producer bugs.
///
/// Two u32 = 8 bytes, which OVERFLOWS classic TIFF's 4-byte inline
/// value slot — the payload is stored out-of-line at `raw_value_or_offset`.
/// We read via `arrayElementU64`, which honors the eager out-of-line
/// value cache and the inline / read-through fallbacks.
pub fn readTwoU32(dir: Ifd, tag: u16, endian: Endian, source: Source) errors.Error![2]u32 {
    const e = dir.get(tag) orelse return error.Malformed;
    if (e.count != 2) return error.Malformed;
    if (e.field_type != .long) return error.Malformed;
    const a = try dir.arrayElementU64(tag, 0, endian, source);
    const b = try dir.arrayElementU64(tag, 1, endian, source);
    if (a > std.math.maxInt(u32) or b > std.math.maxInt(u32)) return error.Malformed;
    return .{ @intCast(a), @intCast(b) };
}
