//! InfoFinding 26, `ascii_type_deviation`: TIFF 6.0's ASCII type rule on an
//! ASCII entry that no `ifd_conformance` row checks.
//!
//! TIFF 6.0 p. 15 defines ASCII as a type: "8-bit byte that contains a 7-bit
//! ASCII code; the last byte must be NUL (binary zero)." The rule binds every
//! field of that type, private tags included, unlike private values, which
//! the specification leaves open (validate, 2026-11-29). `ifd_conformance`
//! applies it as finding 18 to the tags it has a row for. This module covers
//! the rest: a private or otherwise unruled tag, and a DNG row that does not
//! apply in this file (no DNGVersion, or an edition older than the row's).
//!
//! The record is a warning, not a fault: for a vendor's private string, a
//! missing NUL or 8-bit bytes (often UTF-8) is a writer habit at least as
//! plausible as damage, so validate grades it WARN; whether it may ever be
//! FAIL is an owner question. Verdict valid, finding 18's 38-byte payload
//! with reason 3 (value). Only the IFDs tiffz walks are checked (the main
//! chain and tag 330 SubIFDs), not the EXIF IFD or MakerNotes.
//!
//! Pure: reads only the parsed `Ifd`, whose out-of-line values are cached.

const std = @import("std");
const parser = @import("tiffz-parser");
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const header_mod = parser.header;
const Endian = header_mod.Endian;
const conformance = @import("ifd_conformance.zig");

/// Append a `field_invalid` fault (reason value) for every ASCII entry of
/// `dir` that no applicable `ifd_conformance` row checks and that breaks
/// TIFF 6.0's ASCII type rule. `dng` is what IFD 0 declares about DNG.
pub fn check(
    allocator: std.mem.Allocator,
    dir: *const Ifd,
    endian: Endian,
    dng: ?conformance.Dng,
    out: *std.ArrayListUnmanaged(conformance.Fault),
) error{OutOfMemory}!void {
    for (dir.entries, 0..) |entry, i| {
        if (entry.field_type != .ascii) continue;
        if (rowApplies(entry.tag, dng)) continue;
        if (isAscii(dir.entryValueSlice(i))) continue;
        try out.append(allocator, .{ .field_invalid = .{
            .entry_index = @intCast(i),
            .tag = entry.tag,
            .reason = .value,
            .raw_type = entry.raw_type,
            .raw_count = entry.count,
            .raw_slot = switch (dir.offset_width) {
                .classic => header_mod.readU32(entry.raw_value_or_offset[0..4], endian),
                .big => header_mod.readU64(&entry.raw_value_or_offset, endian),
            },
        } });
    }
}

/// Whether an `ifd_conformance` row checks `tag` in a file declaring `dng`:
/// the tag has a row, and a DNG row (one with `since`) applies only in a DNG
/// file, from the edition that added its tag, or with an unknown version.
/// This mirrors `ifd_conformance.entryReason`; src/ascii_type_test.zig holds
/// the two together over every row.
fn rowApplies(tag: u16, dng: ?conformance.Dng) bool {
    for (conformance.rules) |rule| {
        if (rule.tag != tag) continue;
        const since = rule.since orelse return true;
        const d = dng orelse return false;
        const version = d.version orelse return true;
        return version >= since;
    }
    return false;
}

/// TIFF 6.0 p. 15: every byte 7-bit and the last byte NUL. An ASCII field
/// may hold several NUL-separated strings; a run of NULs ends them, and only
/// NULs may follow (padding). The same test as `ifd_conformance`'s for its
/// ASCII rows, which src/ascii_type_test.zig checks byte case by byte case.
pub fn isAscii(bytes: []const u8) bool {
    if (bytes.len == 0 or bytes[bytes.len - 1] != 0) return false;
    for (bytes, 0..) |b, i| {
        if (b >= 0x80) return false;
        if (b == 0 and i + 1 < bytes.len and bytes[i + 1] == 0) {
            for (bytes[i + 1 ..]) |rest| if (rest != 0) return false;
            return true;
        }
    }
    return true;
}

test {
    _ = @import("ascii_type_test.zig");
}
