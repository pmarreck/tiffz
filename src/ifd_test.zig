//! Tests for src/ifd.zig: entry parsing, inline and out-of-line values,
//! declared extents past the end of the file, caps and BigTIFF.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const Limits = @import("limits.zig").Limits;
const source_mod = @import("source.zig");
const Source = source_mod.Source;
const BufferHandle = source_mod.BufferHandle;
const header_mod = @import("header.zig");
const Endian = header_mod.Endian;
const tags = @import("tags.zig");
const ifd_mod = @import("ifd.zig");
const FieldType = ifd_mod.FieldType;
const OffsetWidth = ifd_mod.OffsetWidth;
const Entry = ifd_mod.Entry;
const Ifd = ifd_mod.Ifd;
const ExtentPastEof = ifd_mod.ExtentPastEof;
const parse = ifd_mod.parse;
const parseExtent = ifd_mod.parseExtent;

/// Build a minimal little-endian classic TIFF in memory:
///   header (8 bytes) + IFD0 (entry_count + N×12-byte entries + next_offset)
fn fakeTiff(comptime N: comptime_int, entries: [N][12]u8) [8 + 2 + N * 12 + 4]u8 {
    var out: [8 + 2 + N * 12 + 4]u8 = undefined;
    // Header: II 0x002A, ifd0_offset = 8
    out[0] = 'I';
    out[1] = 'I';
    out[2] = 0x2A;
    out[3] = 0x00;
    out[4] = 0x08;
    out[5] = 0x00;
    out[6] = 0x00;
    out[7] = 0x00;
    // entry_count
    out[8] = @intCast(N & 0xFF);
    out[9] = @intCast((N >> 8) & 0xFF);
    inline for (entries, 0..) |e, i| {
        @memcpy(out[10 + i * 12 ..][0..12], &e);
    }
    // next_offset = 0
    @memset(out[10 + N * 12 ..][0..4], 0);
    return out;
}

test "ifd.parse: zero entries returns empty IFD" {
    const bytes = fakeTiff(0, .{});

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var ifd = try parse(std.testing.allocator, src, .little, 8, .{}, .classic);
    defer ifd.deinit();

    try std.testing.expectEqual(@as(usize, 0), ifd.entries.len);
    try std.testing.expectEqual(@as(u32, 0), ifd.next_offset);
}

test "ifd.parse: one entry with inline SHORT value" {
    // ImageWidth (256) tag=0x0100, type=SHORT (3), count=1, value=512 inline
    const entry: [12]u8 = .{
        0x00, 0x01, // tag = 256
        0x03, 0x00, // type = 3 (SHORT)
        0x01, 0x00, 0x00, 0x00, // count = 1
        0x00, 0x02, 0x00, 0x00, // value = 512 (low 2 bytes used for SHORT)
    };
    const bytes = fakeTiff(1, .{entry});

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var ifd = try parse(std.testing.allocator, src, .little, 8, .{}, .classic);
    defer ifd.deinit();

    try std.testing.expectEqual(@as(usize, 1), ifd.entries.len);
    const e = ifd.get(256) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FieldType.short, e.field_type);
    try std.testing.expectEqual(@as(u64, 1), e.count);

    var value_bytes: [2]u8 = undefined;
    try Ifd.readEntryValue(e.*, .little, src, .classic, &value_bytes);
    try std.testing.expectEqual(@as(u16, 512), header_mod.readU16(&value_bytes, .little));
}

test "ifd.parse: an unknown field type is skipped, not fatal (TIFF 6.0 p. 16)" {
    // StripOffsets with type 0 and a huge count: the entry parses as
    // `.unknown` with its raw code kept, no value is read, and a later read
    // is UnsupportedTagType. ifd_conformance faults the entry.
    for ([_]u16{ 0, 14, 19, 0xFFFF }) |code| {
        var entry: [12]u8 = .{
            0x11, 0x01, // tag = 273
            0x00, 0x00, // type, below
            0xFF, 0xFF, 0xFF, 0x7F, // count
            0x08, 0x00, 0x00, 0x00,
        };
        std.mem.writeInt(u16, entry[2..4], code, .little);
        const bytes = fakeTiff(1, .{entry});
        var handle = BufferHandle.init(&bytes);
        const src = Source.fromBuffer(&handle);
        var ifd = try parse(std.testing.allocator, src, .little, 8, .{}, .classic);
        defer ifd.deinit();
        const e = ifd.get(273) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(FieldType.unknown, e.field_type);
        try std.testing.expectEqual(code, e.raw_type);
        try std.testing.expectError(error.UnsupportedTagType, ifd.arrayElementU64(273, 0, .little, src));
    }
}

test "ifd.parse: tag count over limit is rejected" {
    // entry_count = 0x0003, but limits cap at 2.
    const entry: [12]u8 = .{0x00} ** 12;
    const bytes = fakeTiff(3, .{ entry, entry, entry });

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    const limits: Limits = .{ .max_tags_per_ifd = 2 };
    try std.testing.expectError(
        error.LimitExceededTagCount,
        parse(std.testing.allocator, src, .little, 8, limits, .classic),
    );
}

test "ifd.parse: tag value bytes over limit rejected, when the value fits in the file" {
    // SHORT count 10 (20 bytes) at offset 26, right after the IFD, over a
    // cap of 16. The file holds the value, so this is a limit.
    const entry: [12]u8 = .{
        0x00, 0x01,
        0x03, 0x00, // SHORT (2 bytes/elem)
        0x0A, 0x00, 0x00, 0x00, // count = 10
        0x1A, 0x00, 0x00, 0x00, // offset = 26
    };
    const bytes = fakeTiff(1, .{entry}) ++ [_]u8{0} ** 20;

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    const limits: Limits = .{ .max_tag_value_bytes = 16 };
    try std.testing.expectError(
        error.LimitExceededTagValueBytes,
        parse(std.testing.allocator, src, .little, 8, limits, .classic),
    );
}

test "ifd.parse: a declared extent past the end of the file is SourceShortRead, not a limit" {
    // validate, 2026-11-05: a cap is a limit only for a structure the file
    // can hold. Corruption-reader shotgun cases: a DOUBLE of 16.9M elements
    // in a 598-byte file, and an IFD of 61,635 entries in 3,490 bytes.
    const limits: Limits = .{ .max_tag_value_bytes = 16, .max_tags_per_ifd = 2 };
    // The value: one byte short of fitting.
    const short_value: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x1A, 0x00, 0x00, 0x00 };
    const value_bytes = fakeTiff(1, .{short_value}) ++ [_]u8{0} ** 19;
    var value_handle = BufferHandle.init(&value_bytes);
    try std.testing.expectError(error.SourceShortRead, parse(std.testing.allocator, Source.fromBuffer(&value_handle), .little, 8, limits, .classic));
    // A count whose byte length overflows u64 in BigTIFF saturates, and is past the end.
    var big_value: [20]u8 = .{0} ** 20;
    std.mem.writeInt(u16, big_value[0..2], 256, .little);
    std.mem.writeInt(u16, big_value[2..4], 16, .little); // LONG8
    std.mem.writeInt(u64, big_value[4..12], 1 << 62, .little); // times 8 wraps to exactly 0
    var big = [_]u8{0} ** (8 + 20 + 8);
    big[0] = 1; // one entry
    @memcpy(big[8..28], &big_value);
    var big_handle = BufferHandle.init(&big);
    try std.testing.expectError(error.SourceShortRead, parse(std.testing.allocator, Source.fromBuffer(&big_handle), .little, 0, limits, .big));
    // The entry table: 3 entries declared over a cap of 2. Two fit and the
    // third does not; with all three present, it is the limit.
    const entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const full = fakeTiff(3, .{ entry, entry, entry });
    var table_handle = BufferHandle.init(full[0 .. 8 + 2 + 3 * 12 - 1]);
    try std.testing.expectError(error.SourceShortRead, parse(std.testing.allocator, Source.fromBuffer(&table_handle), .little, 8, limits, .classic));
    var full_handle = BufferHandle.init(&full);
    try std.testing.expectError(error.LimitExceededTagCount, parse(std.testing.allocator, Source.fromBuffer(&full_handle), .little, 8, limits, .classic));
}

test "ifd.parseExtent: each declared extent past the end of the file is described" {
    const no_caps: Limits = .{};
    const entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    // Kind 1: the entry table, two entries declared, the file ends inside the second.
    const two = fakeTiff(2, .{ entry, entry });
    var extent: ?ExtentPastEof = null;
    var h1 = BufferHandle.init(two[0 .. 8 + 2 + 12 + 5]);
    try std.testing.expectError(error.SourceShortRead, parseExtent(std.testing.allocator, Source.fromBuffer(&h1), .little, 8, no_caps, .classic, &extent));
    try std.testing.expectEqual(ExtentPastEof{ .kind = .entry_table, .tag = 0, .start = 8, .length = 2 + 2 * 12 + 4, .file_size = 8 + 2 + 12 + 5, .entry_offset = null }, extent.?);
    // Kind 1 again: the entries fit but the file ends inside the next-IFD
    // pointer, which used to read as 0, the end of the chain.
    extent = null;
    var h2 = BufferHandle.init(two[0 .. two.len - 2]);
    try std.testing.expectError(error.SourceShortRead, parseExtent(std.testing.allocator, Source.fromBuffer(&h2), .little, 8, no_caps, .classic, &extent));
    try std.testing.expectEqual(ExtentPastEof.Kind.entry_table, extent.?.kind);
    try std.testing.expectEqual(@as(u64, two.len - 2), extent.?.file_size);
    // Kind 2: a SHORT array of 10 at offset 26 needs 20 bytes; 19 follow.
    extent = null;
    const short_value: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x1A, 0x00, 0x00, 0x00 };
    const value_bytes = fakeTiff(1, .{short_value}) ++ [_]u8{0} ** 19;
    var h3 = BufferHandle.init(&value_bytes);
    try std.testing.expectError(error.SourceShortRead, parseExtent(std.testing.allocator, Source.fromBuffer(&h3), .little, 8, no_caps, .classic, &extent));
    try std.testing.expectEqual(ExtentPastEof{ .kind = .value_array, .tag = 256, .start = 26, .length = 20, .file_size = value_bytes.len, .entry_offset = 10 }, extent.?);
    // Control: the whole file present parses, and nothing is described.
    extent = null;
    var h4 = BufferHandle.init(&two);
    var parsed = try parseExtent(std.testing.allocator, Source.fromBuffer(&h4), .little, 8, no_caps, .classic, &extent);
    parsed.deinit();
    try std.testing.expectEqual(@as(?ExtentPastEof, null), extent);
}

test "ifd.parseExtent: an IFD whose count lies at or past the end of the file is kind 1" {
    // The file ends before the count can be read, so the IFD's length is
    // unknown; the record carries the least any count declares, the count
    // and the next-IFD pointer. This used to be SourceTooShort with no
    // record, so a file cut exactly at an IFD lost the rest of its chain
    // without a finding.
    const no_caps: Limits = .{};
    const entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const one = fakeTiff(1, .{entry});
    const Case = struct { file_len: usize, offset: u64, width: OffsetWidth, length: u64 };
    const cases = [_]Case{
        .{ .file_len = 8, .offset = 8, .width = .classic, .length = 2 + 4 }, // at the end of the file
        .{ .file_len = 9, .offset = 8, .width = .classic, .length = 2 + 4 }, // one byte of the count
        .{ .file_len = 8, .offset = 0x00FF0000, .width = .classic, .length = 2 + 4 }, // far past the end
        .{ .file_len = 12, .offset = 8, .width = .big, .length = 8 + 8 }, // half a BigTIFF count
        .{ .file_len = 8, .offset = std.math.maxInt(u64), .width = .classic, .length = 2 + 4 }, // start + length overflows
    };
    for (cases) |c| {
        var extent: ?ExtentPastEof = null;
        var h = BufferHandle.init(one[0..c.file_len]);
        try std.testing.expectError(error.SourceShortRead, parseExtent(std.testing.allocator, Source.fromBuffer(&h), .little, c.offset, no_caps, c.width, &extent));
        try std.testing.expectEqual(ExtentPastEof{ .kind = .entry_table, .tag = 0, .start = c.offset, .length = c.length, .file_size = c.file_len, .entry_offset = null }, extent.?);
        // parse, which describes nothing, fails the same way.
        try std.testing.expectError(error.SourceShortRead, parse(std.testing.allocator, Source.fromBuffer(&h), .little, c.offset, no_caps, c.width));
    }
}

// MFIC: allocation-failure sweep over ifd.parse — a classifier over the whole set of
// allocation-failure indices, not a single point. std.testing.checkAllAllocationFailures
// runs parse once per allocation index, injects failure at each, and asserts EVERY path
// returns error.OutOfMemory with no leak and no invalid free. rawz's M2 sweep found a
// double-free at failure index 3 (the `scratch` alloc, which lands after
// `errdefer ifd.deinit()` is registered while the earlier `errdefer allocator.free(entries)`
// is still live — both free `entries`). One inline-SHORT entry reaches exactly index 3 with
// no out-of-line value allocs, so this set pins the reported crash.
test "ifd.parse: allocation-failure sweep is leak- and double-free-clean at every index" {
    const entry: [12]u8 = .{
        0x00, 0x01, // tag = 256
        0x03, 0x00, // type = 3 (SHORT)
        0x01, 0x00, 0x00, 0x00, // count = 1
        0x00, 0x02, 0x00, 0x00, // value = 512 inline
    };
    const bytes = fakeTiff(1, .{entry});
    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    const Run = struct {
        fn go(allocator: Allocator, source: Source) !void {
            var ifd = try parse(allocator, source, .little, 8, .{}, .classic);
            ifd.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Run.go, .{src});
}

// Second classifier member: two OUT-OF-LINE values, so the sweep reaches the per-value
// `buf` allocations (indices 4,5) and their accumulation across schedule iterations.
// The inline-only test above stops at index 3; this proves fixing index 3 didn't hide a
// sibling invalid-free in the out-of-line loop (Einstein's explicit follow-up). Layout:
// header(8) + IFD@8 [count(2) + entry0(12) + entry1(12) + next(4)] + value0(8) + value1(8).
// Both entries are LONG×2 = 8 bytes > classic inline cap (4), so both go out-of-line.
test "ifd.parse: allocation-failure sweep covers out-of-line value buffers" {
    const bytes = [_]u8{
        'I', 'I', 0x2A, 0x00, // header magic
        0x08, 0x00, 0x00, 0x00, // ifd0_offset = 8
        0x02, 0x00, // entry_count = 2
        // entry0: tag=0x0111, type=LONG(4), count=2, value_offset=38
        0x11, 0x01, 0x04, 0x00, 0x02, 0x00, 0x00, 0x00, 0x26, 0x00, 0x00, 0x00,
        // entry1: tag=0x0117, type=LONG(4), count=2, value_offset=46
        0x17, 0x01, 0x04, 0x00, 0x02, 0x00, 0x00, 0x00, 0x2E, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, // next_offset = 0
        0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, // value0 @38 (two LONGs)
        0x03, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, // value1 @46 (two LONGs)
    };
    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    const Run = struct {
        fn go(allocator: Allocator, source: Source) !void {
            var ifd = try parse(allocator, source, .little, 8, .{}, .classic);
            ifd.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Run.go, .{src});
}

/// Build a minimal little-endian BigTIFF in memory:
///   header (16 bytes) + IFD0 (u64 entry_count + N×20-byte entries + u64 next_offset)
/// Header layout: II 0x002B / offset-byte-size=8 / reserved=0 / IFD0 offset @ 16.
fn fakeBigTiff(comptime N: comptime_int, entries: [N][20]u8) [16 + 8 + N * 20 + 8]u8 {
    var out: [16 + 8 + N * 20 + 8]u8 = .{0} ** (16 + 8 + N * 20 + 8);
    // Header — II 0x002B, offset-size=8, reserved=0, ifd0_offset=16.
    out[0] = 'I';
    out[1] = 'I';
    out[2] = 0x2B;
    out[3] = 0x00;
    out[4] = 0x08;
    out[5] = 0x00;
    out[6] = 0x00;
    out[7] = 0x00;
    out[8] = 0x10; // ifd0 offset = 16 (little-endian u64)
    // entry_count u64 at offset 16
    out[16] = @intCast(N & 0xFF);
    out[17] = @intCast((N >> 8) & 0xFF);
    inline for (entries, 0..) |e, i| {
        @memcpy(out[24 + i * 20 ..][0..20], &e);
    }
    // next_offset u64 (zero) after the entries
    return out;
}

test "ifd.parse: BigTIFF one entry with inline SHORT value (8-byte slot)" {
    // ImageWidth (256) tag=0x0100, type=SHORT (3), count=1, value=512
    // inline in the 8-byte value slot (low 2 bytes used for SHORT).
    const entry: [20]u8 = .{
        0x00, 0x01, // tag = 256
        0x03, 0x00, // type = 3 (SHORT)
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // count = 1 (u64)
        0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // value = 512 inline (low 2 bytes)
    };
    const bytes = fakeBigTiff(1, .{entry});

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var ifd = try parse(std.testing.allocator, src, .little, 16, .{}, .big);
    defer ifd.deinit();

    try std.testing.expectEqual(@as(usize, 1), ifd.entries.len);
    const e = ifd.get(256) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FieldType.short, e.field_type);
    try std.testing.expectEqual(@as(u64, 1), e.count);

    var value_bytes: [2]u8 = undefined;
    try Ifd.readEntryValue(e.*, .little, src, .big, &value_bytes);
    try std.testing.expectEqual(@as(u16, 512), header_mod.readU16(&value_bytes, .little));
}

test "ifd.parse: BigTIFF inline-fit cap is 8 bytes, not 4" {
    // BitsPerSample tag=0x0102, type=SHORT, count=3 → 6 bytes total.
    // In classic TIFF this would need to be out-of-line (>4); in
    // BigTIFF it fits inline in the 8-byte value slot.
    const entry: [20]u8 = .{
        0x02, 0x01, // tag = 258
        0x03, 0x00, // type = SHORT
        0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // count = 3 (u64)
        // 3 × u16 = 6 bytes inline: 8, 8, 8 (low 6 bytes of slot)
        0x08, 0x00, 0x08, 0x00, 0x08, 0x00, 0x00, 0x00,
    };
    const bytes = fakeBigTiff(1, .{entry});

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var ifd = try parse(std.testing.allocator, src, .little, 16, .{}, .big);
    defer ifd.deinit();

    const e = ifd.get(258) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 3), e.count);
    try std.testing.expectEqual(@as(u64, 6), Ifd.entryValueBytes(e.*));

    var value_bytes: [6]u8 = undefined;
    try Ifd.readEntryValue(e.*, .little, src, .big, &value_bytes);
    try std.testing.expectEqual(@as(u16, 8), header_mod.readU16(value_bytes[0..2], .little));
    try std.testing.expectEqual(@as(u16, 8), header_mod.readU16(value_bytes[2..4], .little));
    try std.testing.expectEqual(@as(u16, 8), header_mod.readU16(value_bytes[4..6], .little));
}

test "ifd.parse: BigTIFF LONG8 element type recognized" {
    // A single LONG8 (type=16) value, e.g. a StripOffsets u64 inline.
    // tag = 273 (StripOffsets), type = 16, count = 1, value = 0x1234567890ABCDEF.
    const entry: [20]u8 = .{
        0x11, 0x01, // tag = 273
        0x10, 0x00, // type = 16 (LONG8)
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // count = 1
        0xEF, 0xCD, 0xAB, 0x90, 0x78, 0x56, 0x34, 0x12, // value (little-endian)
    };
    const bytes = fakeBigTiff(1, .{entry});

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var ifd = try parse(std.testing.allocator, src, .little, 16, .{}, .big);
    defer ifd.deinit();

    const e = ifd.get(273) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FieldType.long8, e.field_type);
    try std.testing.expectEqual(@as(u64, 1), e.count);
    try std.testing.expectEqual(@as(u8, 8), FieldType.long8.elementBytes());
}

test "ifd.parse: out-of-line value resolves through the source" {
    // BitsPerSample (258) tag=0x0102, type=SHORT, count=3 → 6 bytes (>4),
    // so value is an offset. Lay the values out at offset 0x40.
    const entry: [12]u8 = .{
        0x02, 0x01, // tag = 258 (BitsPerSample)
        0x03, 0x00, // type = SHORT
        0x03, 0x00, 0x00, 0x00, // count = 3
        0x40, 0x00, 0x00, 0x00, // offset = 0x40
    };

    // We can't use fakeTiff for the full picture because we need to
    // place 6 bytes at offset 0x40. Build manually.
    var bytes: [0x40 + 6]u8 = undefined;
    @memset(&bytes, 0);
    // header
    bytes[0] = 'I';
    bytes[1] = 'I';
    bytes[2] = 0x2A;
    bytes[3] = 0x00;
    bytes[4] = 0x08;
    bytes[5] = 0x00;
    bytes[6] = 0x00;
    bytes[7] = 0x00;
    // entry_count = 1
    bytes[8] = 0x01;
    bytes[9] = 0x00;
    // entry
    @memcpy(bytes[10..22], &entry);
    // next_offset (4 bytes, zero) at 22..26
    @memset(bytes[22..26], 0);
    // values: u16 8, u16 8, u16 8 little-endian
    bytes[0x40] = 0x08;
    bytes[0x41] = 0x00;
    bytes[0x42] = 0x08;
    bytes[0x43] = 0x00;
    bytes[0x44] = 0x08;
    bytes[0x45] = 0x00;

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var ifd = try parse(std.testing.allocator, src, .little, 8, .{}, .classic);
    defer ifd.deinit();

    const e = ifd.get(258) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 3), e.count);
    try std.testing.expectEqual(@as(u64, 6), Ifd.entryValueBytes(e.*));

    var value_bytes: [6]u8 = undefined;
    try Ifd.readEntryValue(e.*, .little, src, .classic, &value_bytes);
    try std.testing.expectEqual(@as(u16, 8), header_mod.readU16(value_bytes[0..2], .little));
    try std.testing.expectEqual(@as(u16, 8), header_mod.readU16(value_bytes[2..4], .little));
    try std.testing.expectEqual(@as(u16, 8), header_mod.readU16(value_bytes[4..6], .little));
}

// MFIC: BigTIFF IFD8 (type 18) is the standard SubIFD offset-array type. rawz's M2 found
// arrayElementU64 rejected it as UnsupportedTagType — all three u64 read paths (cached,
// inline, raw out-of-line) listed .long8 but not .ifd8, though IFD8 is a u64 offset read
// identically. Classifier over {inline count=1, out-of-line count=2} — the two paths a
// parsed BigTIFF reaches: inline stays in the entry slot -> readArrayInline; out-of-line is
// eagerly cached during parse -> readArrayElementFromBytes.
test "ifd.arrayElementU64: BigTIFF IFD8 SubIFD offsets decode (inline + out-of-line)" {
    // Inline: SubIFDs (330) type IFD8, count=1 — the u64 offset fits in the 8-byte slot.
    {
        const entry: [20]u8 = .{
            0x4A, 0x01, // tag = 330 (SubIFDs)
            0x12, 0x00, // type = 18 (IFD8)
            0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // count = 1 (u64)
            0xCC, 0xBB, 0xAA, 0x00, 0x00, 0x00, 0x00, 0x00, // offset = 0x00AABBCC inline
        };
        const bytes = fakeBigTiff(1, .{entry});
        var handle = BufferHandle.init(&bytes);
        const src = Source.fromBuffer(&handle);
        var ifd = try parse(std.testing.allocator, src, .little, 16, .{}, .big);
        defer ifd.deinit();

        const e = ifd.get(330) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(FieldType.ifd8, e.field_type);
        try std.testing.expectEqual(@as(u64, 1), e.count);
        try std.testing.expectEqual(
            @as(u64, 0x00AABBCC),
            try ifd.arrayElementU64(330, 0, .little, src),
        );
    }

    // Out-of-line: SubIFDs (330) type IFD8, count=2 — two u64 offsets in a value block past
    // the IFD. count(2)×8 = 16 > BigTIFF inline cap (8), so parse caches them.
    // Layout: header(16) + IFD@16 [count u64 + entry(20) + next u64] + value0(8) + value1(8).
    {
        const bytes = [_]u8{
            'I', 'I', 0x2B, 0x00, 0x08, 0x00, 0x00, 0x00, // BigTIFF magic + offset size 8
            0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // ifd0_offset = 16
            0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // entry_count = 1
            // entry0 @24: tag=330, type=IFD8, count=2, value_offset=52
            0x4A, 0x01, 0x12, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x34, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // next_offset = 0 @44
            0x22, 0x11, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // value[0] @52 = 0x1122
            0x44, 0x33, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // value[1] @60 = 0x3344
        };
        var handle = BufferHandle.init(&bytes);
        const src = Source.fromBuffer(&handle);
        var ifd = try parse(std.testing.allocator, src, .little, 16, .{}, .big);
        defer ifd.deinit();

        const e = ifd.get(330) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(FieldType.ifd8, e.field_type);
        try std.testing.expectEqual(@as(u64, 2), e.count);
        try std.testing.expectEqual(
            @as(u64, 0x1122),
            try ifd.arrayElementU64(330, 0, .little, src),
        );
        try std.testing.expectEqual(
            @as(u64, 0x3344),
            try ifd.arrayElementU64(330, 1, .little, src),
        );
    }
}
