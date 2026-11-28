//! Decoder tests: a chunk decoded into a growing buffer reports each finding
//! once, however many attempts the buffer takes.

const std = @import("std");
const parser = @import("tiffz-parser");
const Source = parser.Source;
const BufferHandle = parser.source.BufferHandle;
const Workspace = @import("../workspace.zig").Workspace;
const findings_mod = @import("../findings.zig");
const Decoder = @import("../decoder.zig").Decoder;

/// Counts jpegz records by code.
const JpegzCodes = struct {
    twelve_bit: usize = 0,
    total: usize = 0,
    fn callback(userdata: ?*anyopaque, source_decoder: i32, code: i32, mapped: i32, verdict: i32, offset: u64, host: u64, flags: u32, payload: ?[*]const u8, len: usize) callconv(.c) void {
        _ = .{ mapped, verdict, offset, host, flags, payload, len };
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        if (source_decoder != @intFromEnum(findings_mod.SourceDecoder.jpegz)) return;
        self.total += 1;
        if (code == @intFromEnum(@import("jpegz").FindingCode.twelve_bit_precision)) self.twelve_bit += 1;
    }
};

fn entry(out: []u8, at: usize, tag: u16, typ: u16, value: u32) void {
    std.mem.writeInt(u16, out[at..][0..2], tag, .little);
    std.mem.writeInt(u16, out[at + 2 ..][0..2], typ, .little);
    std.mem.writeInt(u32, out[at + 4 ..][0..4], 1, .little);
    std.mem.writeInt(u32, out[at + 8 ..][0..4], value, .little);
}

test "a strip that takes two buffer attempts reports each jpegz finding once (seen 2026-11-28)" {
    // A 1024x700 gray page, BitsPerSample 12, Compression 7: 1,075,200 decoded
    // bytes, past the 1 MiB first buffer, so the strip is decoded twice. Its
    // lossless stream is hand-built: SOF3 P=12, one Huffman code (category 0
    // is the 1-bit code 0), predictor 1, and every sample 2048, so every
    // difference is 0 and the entropy data is 716,800 zero bits. jpegz reports
    // INFO 201 (twelve_bit_precision) once per validation; before the capture
    // in runWithGrowingDest it arrived once per attempt.
    const allocator = std.testing.allocator;
    const width = 1024;
    const height = 700;
    const head = [_]u8{
        0xFF, 0xD8, // SOI
        0xFF, 0xC3, 0x00, 0x0B, 0x0C, 0x02, 0xBC, 0x04, 0x00, 0x01, 0x01, 0x11, 0x00, // SOF3 P=12 Y=700 X=1024 Nf=1
        0xFF, 0xC4, 0x00, 0x14, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // DHT class 0 table 0: one 1-bit code
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // (counts 9 to 16)
        0x00, // category 0
        0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x01, 0x00, 0x00, // SOS Ns=1 Ss=1 (predictor 1)
    };
    const entropy_len = width * height / 8;
    const jpeg_len = head.len + entropy_len + 2;
    const strip_at = 0x100;
    const file = try allocator.alloc(u8, strip_at + jpeg_len);
    defer allocator.free(file);
    @memset(file, 0);
    @memcpy(file[0..8], &[_]u8{ 'I', 'I', 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00 });
    std.mem.writeInt(u16, file[8..10], 9, .little);
    const tags = [_][3]u32{
        .{ 256, 3, width }, .{ 257, 3, height }, .{ 258, 3, 12 }, .{ 259, 3, 7 }, .{ 262, 3, 1 },
        .{ 273, 4, strip_at }, .{ 277, 3, 1 }, .{ 278, 3, height }, .{ 279, 4, jpeg_len },
    };
    for (tags, 0..) |t, i| entry(file, 10 + 12 * i, @intCast(t[0]), @intCast(t[1]), t[2]);
    @memcpy(file[strip_at..][0..head.len], &head);
    @memcpy(file[strip_at + jpeg_len - 2 ..][0..2], &[_]u8{ 0xFF, 0xD9 });

    var handle = BufferHandle.init(file);
    var dec = try Decoder.open(allocator, Source.fromBuffer(&handle));
    defer dec.deinit();
    var codes: JpegzCodes = .{};
    dec.setFindingCallback(&JpegzCodes.callback, @ptrCast(&codes));
    var ws = Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
    try std.testing.expectEqual(@as(usize, 1), codes.twelve_bit);
    try std.testing.expectEqual(@as(usize, 1), codes.total);
}
