//! Decoder tests: a Compression 6 (old-style JPEG) strip whose declared
//! extent runs past the end of the file is finding 23, even when the IFD
//! already has a directory fault and gives no chunk geometry.
//!
//! Seen 2026-11-28: a Canon CR2 truncated to half its length gave exactly
//! the records of the intact file. Its IFD 0 (BitsPerSample count 3 with
//! SamplesPerPixel absent) and its raw IFD 3 (no ImageWidth or ImageLength)
//! each have a directory fault, so the old-style JPEG walk skipped their
//! strips without reading the declared extents, and IFD 3's strip, which
//! ran 2.9 MB past the cut, went unreported.

const std = @import("std");
const parser = @import("tiffz-parser");
const Source = parser.Source;
const BufferHandle = parser.source.BufferHandle;
const Workspace = @import("../workspace.zig").Workspace;
const findings_mod = @import("../findings.zig");
const Decoder = @import("../decoder.zig").Decoder;

/// The finding-23 records seen, decoded from their 40-byte payloads.
const ExtentRecords = struct {
    const Record = struct { ifd: u32, kind: u16, tag: u16, start: u64, length: u64, file_size: u64, entry_offset: u64 };
    items: [4]Record = undefined,
    len: usize = 0,
    /// `walkCompleted` after the walk.
    walk_completed: bool = false,
    fn callback(userdata: ?*anyopaque, source_decoder: i32, code: i32, mapped: i32, verdict: i32, offset: u64, host: u64, flags: u32, payload: ?[*]const u8, len: usize) callconv(.c) void {
        _ = .{ mapped, offset, host, flags };
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        if (source_decoder != @intFromEnum(findings_mod.SourceDecoder.tiffz)) return;
        if (code != @intFromEnum(findings_mod.InfoFinding.extent_past_eof)) return;
        std.debug.assert(verdict == @intFromEnum(findings_mod.Verdict.corrupt));
        std.debug.assert(len == findings_mod.extent_past_eof_payload_len);
        const p = payload.?[0..len];
        if (self.len == self.items.len) return;
        self.items[self.len] = .{
            .ifd = std.mem.readInt(u32, p[0..4], .little),
            .kind = std.mem.readInt(u16, p[4..6], .little),
            .tag = std.mem.readInt(u16, p[6..8], .little),
            .start = std.mem.readInt(u64, p[8..16], .little),
            .length = std.mem.readInt(u64, p[16..24], .little),
            .file_size = std.mem.readInt(u64, p[24..32], .little),
            .entry_offset = std.mem.readInt(u64, p[32..40], .little),
        };
        self.len += 1;
    }
};

const Shape = enum {
    /// The CR2 IFD 0 shape: ImageWidth and ImageLength present,
    /// BitsPerSample [8, 8, 8] with SamplesPerPixel absent (finding 18
    /// reason 2), PhotometricInterpretation absent.
    bps_count,
    /// The CR2 raw IFD 3 shape: Compression and the strip arrays only.
    no_geometry,
};

const strip_at: u32 = 0x80;
const strip_bytes = 16;

/// One-IFD little-endian classic TIFF of `shape`, Compression 6, one strip
/// at 0x80 holding 16 bytes, with StripByteCounts `declared`. Returns the
/// file and the offset of the StripOffsets entry.
fn file(buf: *[strip_at + strip_bytes]u8, shape: Shape, declared: u32) u64 {
    @memset(buf, 0);
    @memcpy(buf[0..8], &[_]u8{ 'I', 'I', 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00 });
    const bps_at: u32 = 0x70;
    const all = [_][4]u32{
        .{ 256, 3, 1, 8 },        .{ 257, 3, 1, 8 },        .{ 258, 3, 3, bps_at }, .{ 259, 3, 1, 6 },
        .{ 273, 4, 1, strip_at }, .{ 279, 4, 1, declared },
    };
    const entries: []const [4]u32 = switch (shape) {
        .bps_count => &all,
        .no_geometry => all[3..],
    };
    std.mem.writeInt(u16, buf[8..10], @intCast(entries.len), .little);
    var offsets_entry: u64 = 0;
    for (entries, 0..) |e, i| {
        const at = 10 + 12 * i;
        std.mem.writeInt(u16, buf[at..][0..2], @intCast(e[0]), .little);
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], @intCast(e[1]), .little);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], e[2], .little);
        std.mem.writeInt(u32, buf[at + 8 ..][0..4], e[3], .little);
        if (e[0] == 273) offsets_entry = at;
    }
    for (0..3) |k| std.mem.writeInt(u16, buf[bps_at + 2 * k ..][0..2], 8, .little);
    @memcpy(buf[strip_at..][0..4], &[_]u8{ 0xFF, 0xD8, 0xFF, 0xD9 });
    return offsets_entry;
}

fn walk(bytes: []const u8, records: *ExtentRecords) !void {
    const allocator = std.testing.allocator;
    var handle = BufferHandle.init(bytes);
    var dec = try Decoder.open(allocator, Source.fromBuffer(&handle));
    defer dec.deinit();
    dec.setFindingCallback(&ExtentRecords.callback, @ptrCast(records));
    defer records.walk_completed = dec.walkCompleted();
    var ws = Workspace.init(allocator);
    defer ws.deinit();
    return dec.validateAllStripsAndTiles(&ws);
}

test "a Compression 6 strip past the end of the file is finding 23 when the IFD's directory fault leaves no geometry (seen 2026-11-28)" {
    for ([_]Shape{ .bps_count, .no_geometry }) |shape| {
        var buf: [strip_at + strip_bytes]u8 = undefined;
        const offsets_entry = file(&buf, shape, 1000);
        var records: ExtentRecords = .{};
        try std.testing.expectError(error.SourceShortRead, walk(&buf, &records));
        try std.testing.expectEqual(@as(usize, 1), records.len);
        try std.testing.expectEqual(ExtentRecords.Record{
            .ifd = 0,
            .kind = 3,
            .tag = 273,
            .start = strip_at,
            .length = 1000,
            .file_size = buf.len,
            .entry_offset = offsets_entry,
        }, records.items[0]);
        try std.testing.expect(!records.walk_completed);

        // Control: the same file with the strip inside it fails on the
        // directory fault alone, with no finding 23, after a complete walk
        // (the Canon KNOWN_DEFECT gate, validate 2026-11-28).
        _ = file(&buf, shape, strip_bytes);
        var clean: ExtentRecords = .{};
        try std.testing.expectError(error.Malformed, walk(&buf, &clean));
        try std.testing.expectEqual(@as(usize, 0), clean.len);
        try std.testing.expect(clean.walk_completed);
    }
}
