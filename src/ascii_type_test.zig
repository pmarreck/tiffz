//! Tests for src/ascii_type.zig: its ASCII test agrees with
//! `ifd_conformance`'s byte case by byte case, and over every conformance row
//! and DNG context an invalid ASCII entry gets exactly one of finding 18 (a
//! row applies) or finding 26 (none does).

const std = @import("std");
const parser = @import("tiffz-parser");
const ifd_mod = parser.ifd;
const Source = parser.Source;
const BufferHandle = parser.source.BufferHandle;
const conformance = @import("ifd_conformance.zig");
const ascii_type = @import("ascii_type.zig");

/// A little-endian classic TIFF whose IFD 0 has one ASCII entry, `tag`,
/// holding `value` inline (at most 4 bytes).
fn oneAsciiEntry(buf: *[26]u8, tag: u16, value: []const u8) []const u8 {
    std.debug.assert(value.len <= 4);
    @memset(buf, 0);
    @memcpy(buf[0..8], &[_]u8{ 'I', 'I', 42, 0, 8, 0, 0, 0 });
    std.mem.writeInt(u16, buf[8..10], 1, .little);
    std.mem.writeInt(u16, buf[10..12], tag, .little);
    std.mem.writeInt(u16, buf[12..14], 2, .little); // ASCII
    std.mem.writeInt(u32, buf[14..18], @intCast(value.len), .little);
    @memcpy(buf[18..][0..value.len], value);
    return buf;
}

const Seen = struct { finding18: bool, finding26: bool };

/// Run both checks over the one-entry file for `tag` and `value`.
fn checkBoth(tag: u16, value: []const u8, dng: ?conformance.Dng) !Seen {
    const allocator = std.testing.allocator;
    var buf: [26]u8 = undefined;
    var handle = BufferHandle.init(oneAsciiEntry(&buf, tag, value));
    var dir = try ifd_mod.parse(allocator, Source.fromBuffer(&handle), .little, 8, .{}, .classic);
    defer dir.deinit();
    var faults18: std.ArrayListUnmanaged(conformance.Fault) = .empty;
    defer faults18.deinit(allocator);
    try conformance.check(allocator, &dir, .little, dng, &faults18);
    var faults26: std.ArrayListUnmanaged(conformance.Fault) = .empty;
    defer faults26.deinit(allocator);
    try ascii_type.check(allocator, &dir, .little, dng, &faults26);
    for (faults26.items) |f| {
        try std.testing.expectEqual(conformance.Reason.value, f.field_invalid.reason);
        try std.testing.expectEqual(tag, f.field_invalid.tag);
    }
    var any18 = false;
    for (faults18.items) |f| switch (f) {
        .field_invalid => any18 = true,
        .unsorted => return error.TestUnexpectedResult,
    };
    return .{ .finding18 = any18, .finding26 = faults26.items.len > 0 };
}

const artist: u16 = 315; // an ASCII row with no count or value extras (TIFF 6.0 p. 28)
const unruled: u16 = 65000; // private, no row

test "ascii_type.isAscii agrees with ifd_conformance's ASCII rows, case by case" {
    const Case = struct { bytes: []const u8, ok: bool };
    const cases = [_]Case{
        .{ .bytes = "a\x00", .ok = true },
        .{ .bytes = "\x00", .ok = true },
        .{ .bytes = "a\x00b\x00", .ok = true }, // two strings
        .{ .bytes = "ab\x00\x00", .ok = true }, // NUL padding
        .{ .bytes = "", .ok = false },
        .{ .bytes = "ab", .ok = false }, // no NUL
        .{ .bytes = "a\xff\x00", .ok = false }, // 8-bit
        .{ .bytes = "\xc3\xa9\x00", .ok = false }, // UTF-8 is still 8-bit
        .{ .bytes = "a\x00\x00b", .ok = false }, // text after the padding
        .{ .bytes = "abc\xff", .ok = false }, // the overwritten-NUL shape
    };
    for (cases) |c| {
        errdefer std.debug.print("case {any}\n", .{c.bytes});
        try std.testing.expectEqual(c.ok, ascii_type.isAscii(c.bytes));
        // A ruled ASCII tag: finding 18 exactly when the bytes break the rule.
        const ruled = try checkBoth(artist, c.bytes, null);
        try std.testing.expectEqual(!c.ok, ruled.finding18);
        try std.testing.expect(!ruled.finding26);
        // An unruled tag: finding 26 exactly then.
        const private = try checkBoth(unruled, c.bytes, null);
        try std.testing.expect(!private.finding18);
        try std.testing.expectEqual(!c.ok, private.finding26);
    }
}

test "every conformance row: an invalid ASCII entry gets finding 18 or finding 26, never both or neither" {
    // "a\xff": no NUL, an 8-bit byte, not UTF-8. A row that applies faults it
    // (type, count or value); with no applicable row it is a finding 26. DNG
    // rows apply only in a DNG file from their edition, so each context
    // moves some rows from one side to the other.
    const bad = "a\xff";
    const contexts = [_]?conformance.Dng{
        null,
        .{ .version = conformance.Dng.cited },
        .{ .version = 0x01000000 },
        .{ .version = 0x01070000 }, // newer than the cited edition
    };
    var applied = [_]usize{0} ** contexts.len;
    for (contexts, 0..) |dng, ci| {
        for (conformance.rules) |rule| {
            errdefer std.debug.print("tag {d}, context {d}\n", .{ rule.tag, ci });
            const seen = try checkBoth(rule.tag, bad, dng);
            try std.testing.expect(seen.finding18 != seen.finding26);
            if (seen.finding18) applied[ci] += 1;
        }
    }
    // The contexts differ, so the test reaches both sides: without DNG only
    // the TIFF rows apply; in a 1.6.0.0 DNG every row does.
    try std.testing.expect(applied[0] < applied[1]);
    try std.testing.expectEqual(conformance.rules.len, applied[1]);
    try std.testing.expect(applied[2] <= applied[1]);
}

test "an unknown DNG version keeps every row applicable, so no finding 26" {
    // DNGVersion malformed: DNG rows keep their type and count checks (D2),
    // so the tag is ruled even when its value check is off.
    for (conformance.rules) |rule| {
        const seen = try checkBoth(rule.tag, "a\xff", .{ .version = null });
        try std.testing.expect(!seen.finding26);
    }
}

test "a valid ASCII value and a non-ASCII type never give finding 26" {
    const seen = try checkBoth(unruled, "ok\x00", null);
    try std.testing.expect(!seen.finding26);
    // The same bad bytes typed BYTE: not an ASCII field, so not this rule.
    const allocator = std.testing.allocator;
    var buf: [26]u8 = undefined;
    _ = oneAsciiEntry(&buf, unruled, "a\xff");
    std.mem.writeInt(u16, buf[12..14], 1, .little); // BYTE
    var handle = BufferHandle.init(&buf);
    var dir = try ifd_mod.parse(allocator, Source.fromBuffer(&handle), .little, 8, .{}, .classic);
    defer dir.deinit();
    var faults: std.ArrayListUnmanaged(conformance.Fault) = .empty;
    defer faults.deinit(allocator);
    try ascii_type.check(allocator, &dir, .little, null, &faults);
    try std.testing.expectEqual(@as(usize, 0), faults.items.len);
}
