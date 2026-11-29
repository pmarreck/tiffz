//! Decoder tests: `walkCompleted` tells a walk that reached its end and
//! failed only on faults recorded along the way from one an error stopped
//! early (validate, 2026-11-28).

const std = @import("std");
const parser = @import("tiffz-parser");
const Source = parser.Source;
const BufferHandle = parser.source.BufferHandle;
const Workspace = @import("../workspace.zig").Workspace;
const Decoder = @import("../decoder.zig").Decoder;
const writeGrayStrip = @import("test_fixtures.zig").writeGrayStrip;

const Outcome = struct { err: ?anyerror, completed: bool };

fn walkOnce(dec: *Decoder) Outcome {
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    dec.validateAllStripsAndTiles(&ws) catch |err| return .{ .err = err, .completed = dec.walkCompleted() };
    return .{ .err = null, .completed = dec.walkCompleted() };
}

fn walk(bytes: []const u8) !Outcome {
    var handle = BufferHandle.init(bytes);
    var dec = try Decoder.open(std.testing.allocator, Source.fromBuffer(&handle));
    defer dec.deinit();
    try std.testing.expect(!dec.walkCompleted());
    return walkOnce(&dec);
}

/// A 4x4 gray page, one uncompressed strip declaring `payload` bytes.
fn grayPage(buf: *[256]u8, payload: usize) []const u8 {
    return buf[0..writeGrayStrip(buf, 4, 4, payload)];
}

test "walkCompleted: a conforming page completes the walk" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqual(Outcome{ .err = null, .completed = true }, try walk(grayPage(&buf, 16)));
}

test "walkCompleted: a page whose only fault is a directory-rule record completes the walk, then fails Malformed" {
    var buf: [256]u8 = undefined;
    const bytes = grayPage(&buf, 16);
    // Entry 4 is PhotometricInterpretation; as Threshholding (263, value 1,
    // its default) the order stays sorted and Photometric is absent: a
    // finding 20 record, with the strip still decodable.
    try std.testing.expectEqual(@as(u16, 262), std.mem.readInt(u16, buf[10 + 4 * 12 ..][0..2], .little));
    std.mem.writeInt(u16, buf[10 + 4 * 12 ..][0..2], 263, .little);
    try std.testing.expectEqual(Outcome{ .err = error.Malformed, .completed = true }, try walk(bytes));
}

test "walkCompleted: a Malformed strip that stops the walk mid-way leaves it incomplete" {
    // 10 bytes for a 16-byte raster: the decoded extent fails at the strip.
    var buf: [256]u8 = undefined;
    try std.testing.expectEqual(Outcome{ .err = error.Malformed, .completed = false }, try walk(grayPage(&buf, 10)));
}

fn readFixture(path: []const u8) ![]u8 {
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

test "walkCompleted: the Canon EOS 40D CR2 completes the walk and fails Malformed; truncated to half, it stops early" {
    // The real file carries only the admitted Canon KNOWN_DEFECT records
    // (docs/plan_context/canon-cr2-signature.md), which validate gates on a
    // complete walk. Cut in half, its raw strip runs past the end: finding
    // 23 and SourceShortRead, mid-walk.
    const bytes = try readFixture("tests/fixtures/cr2/canon_eos_40d_sraw2.cr2");
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(Outcome{ .err = error.Malformed, .completed = true }, try walk(bytes));
    try std.testing.expectEqual(Outcome{ .err = error.SourceShortRead, .completed = false }, try walk(bytes[0 .. bytes.len / 2]));
}

test "walkCompleted: a walk that stops early after one that completed reads false" {
    var buf: [256]u8 = undefined;
    var handle = BufferHandle.init(grayPage(&buf, 16));
    var dec = try Decoder.open(std.testing.allocator, Source.fromBuffer(&handle));
    defer dec.deinit();
    try std.testing.expectEqual(Outcome{ .err = null, .completed = true }, walkOnce(&dec));
    // The 16-byte strip is now over the compressed-bytes cap: a limit stop.
    dec.limits.max_compressed_strip_bytes = 1;
    const second = walkOnce(&dec);
    try std.testing.expect(second.err != null);
    try std.testing.expect(!second.completed);
}
