//! Decoder tests: the synthetic Sony ARW KNOWN_DEFECT controls that
//! tests/fixtures/known_defect/gen.pl builds for validate (2026-11-28, after
//! the owner admitted the raw SubIFD layouts L1 to L3). Each file is pinned to
//! its exact verdict-corrupt records, as (finding, IFD, tag, previous tag or
//! reason), to its finding 16 (the raw image skipped as partial coverage), and
//! to its walk outcome: complete for every file but the 32766 near-match.
//!
//! A layout is its set of out-of-order (tag, previous tag) pairs in the raw
//! SubIFD (IFD 1), as finding 17 reports them, with Compression 32767 there
//! (finding 18 reason 3):
//!   L1: (011A,011C) (7000,828E) (0111,7020)
//!   L2: L1 plus (7316,C61D) (74C7,C620)
//!   L3: L1 plus (74C7,C620) (0102,C61D)
//! The *-repaired files are validate's repair-to-pass (the SubIFD sorted,
//! Compression 32768) and must pass.

const std = @import("std");
const parser = @import("tiffz-parser");
const Source = parser.Source;
const BufferHandle = parser.source.BufferHandle;
const Workspace = @import("../workspace.zig").Workspace;
const findings_mod = @import("../findings.zig");
const Decoder = @import("../decoder.zig").Decoder;
const readFixture = @import("test_fixtures.zig").readFixture;

/// One verdict-corrupt record: findings 17, 18 and 20 carry the IFD index
/// at 0..4 and the tag at 16..18; `aux` is 17's previous tag, or 18's and
/// 20's reason. Other findings key on their code alone.
const Key = struct { code: i32, ifd: u32 = 0, tag: u16 = 0, aux: u16 = 0 };

const Records = struct {
    items: [16]Key = undefined,
    len: usize = 0,
    partial: usize = 0,
    fn callback(userdata: ?*anyopaque, source_decoder: i32, code: i32, mapped: i32, verdict: i32, offset: u64, host: u64, flags: u32, payload: ?[*]const u8, len: usize) callconv(.c) void {
        _ = .{ mapped, offset, host, flags };
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        if (source_decoder != @intFromEnum(findings_mod.SourceDecoder.tiffz)) return;
        if (code == @intFromEnum(findings_mod.InfoFinding.unsupported_compression_skipped)) self.partial += 1;
        if (verdict != @intFromEnum(findings_mod.Verdict.corrupt)) return;
        var key: Key = .{ .code = code };
        const keyed = code == @intFromEnum(findings_mod.InfoFinding.ifd_entries_unsorted) or
            code == @intFromEnum(findings_mod.InfoFinding.tag_field_invalid) or
            code == @intFromEnum(findings_mod.InfoFinding.tag_presence_invalid);
        if (keyed and len >= 20) {
            const p = payload.?[0..len];
            key.ifd = std.mem.readInt(u32, p[0..4], .little);
            key.tag = std.mem.readInt(u16, p[16..18], .little);
            key.aux = std.mem.readInt(u16, p[18..20], .little);
        }
        if (self.len < self.items.len) self.items[self.len] = key;
        self.len += 1;
    }
};

fn pair(ifd: u32, tag: u16, previous: u16) Key {
    return .{ .code = 17, .ifd = ifd, .tag = tag, .aux = previous };
}
/// Compression 32767 (or 32766) in IFD `ifd`: finding 18, reason 3 (value).
fn compression(ifd: u32) Key {
    return .{ .code = 18, .ifd = ifd, .tag = 259, .aux = 3 };
}

const l1 = [_]Key{ pair(1, 0x011A, 0x011C), pair(1, 0x7000, 0x828E), pair(1, 0x0111, 0x7020) };
const l2 = l1 ++ [_]Key{ pair(1, 0x7316, 0xC61D), pair(1, 0x74C7, 0xC620) };
const l3 = l1 ++ [_]Key{ pair(1, 0x74C7, 0xC620), pair(1, 0x0102, 0xC61D) };
const b = [_]Key{compression(1)};

const Case = struct {
    name: []const u8,
    /// null: the walk passes.
    err: ?anyerror = error.Malformed,
    records: []const Key,
    /// Finding 16 records: the raw image skipped for its private
    /// compression. 0 when the raw SubIFD's compression is one tiffz reads.
    partial: usize = 1,
    /// `walkCompleted` after the walk.
    completed: bool = true,
};

const cases = [_]Case{
    .{ .name = "sony-arw-l1-exemplar.tif", .records = &(l1 ++ b) },
    .{ .name = "sony-arw-l2-exemplar.tif", .records = &(l2 ++ b) },
    .{ .name = "sony-arw-l3-exemplar.tif", .records = &(l3 ++ b) },
    .{ .name = "sony-arw-l1-repaired.tif", .err = null, .records = &.{} },
    .{ .name = "sony-arw-l2-repaired.tif", .err = null, .records = &.{} },
    .{ .name = "sony-arw-l3-repaired.tif", .err = null, .records = &.{} },
    // Near-matches, each from L1.
    .{ .name = "sony-arw-near-pair-missing.tif", .records = &([_]Key{ pair(1, 0x011A, 0x011C), pair(1, 0x7000, 0x828E) } ++ b) },
    .{ .name = "sony-arw-near-extra-pair.tif", .records = &(l1 ++ [_]Key{pair(1, 0x0116, 0x0117)} ++ b) },
    .{ .name = "sony-arw-near-pair-outside.tif", .records = &([_]Key{ pair(0, 0x011A, 0x011C), pair(1, 0x7000, 0x828E), pair(1, 0x0111, 0x7020) } ++ b) },
    // NeXT (32766) is a codec tiffz reads, so no finding 16, but 32766 is in
    // no published specification, so finding 18 stays. NeXT has no 12-bit
    // form: the strip stops the walk with UnsupportedBitDepth (reach), after
    // the directory records.
    .{ .name = "sony-arw-near-compression-32766.tif", .err = error.UnsupportedBitDepth, .records = &(l1 ++ b), .partial = 0, .completed = false },
    // IFD0 skipped for 32767; the SubIFD decodes as uncompressed 12-bit.
    .{ .name = "sony-arw-near-32767-in-ifd0.tif", .records = &(l1 ++ [_]Key{compression(0)}) },
    .{ .name = "sony-arw-near-make-not-sony.tif", .records = &(l1 ++ b) },
    // 32769 is a private value: never a fault, and skipped.
    .{ .name = "sony-arw-near-pairs-without-32767.tif", .records = &l1 },
    .{ .name = "sony-arw-near-32767-without-pairs.tif", .records = &b },
};

test "Sony ARW KNOWN_DEFECT controls: each file has exactly its records, its finding 16 and its walk outcome" {
    const allocator = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    for (cases) |case| {
        const path = try std.fmt.bufPrint(&path_buf, "tests/fixtures/known_defect/{s}", .{case.name});
        const bytes = try readFixture(path);
        defer allocator.free(bytes);
        var handle = BufferHandle.init(bytes);
        var dec = try Decoder.open(allocator, Source.fromBuffer(&handle));
        defer dec.deinit();
        var records: Records = .{};
        dec.setFindingCallback(&Records.callback, @ptrCast(&records));
        var ws = Workspace.init(allocator);
        defer ws.deinit();
        const got_err: ?anyerror = if (dec.validateAllStripsAndTiles(&ws)) |_| null else |err| err;
        errdefer std.debug.print("{s}: {d} records, {d} finding 16, error {any}\n", .{ case.name, records.len, records.partial, got_err });
        try std.testing.expectEqual(case.err, got_err);
        try std.testing.expectEqual(case.completed, dec.walkCompleted());
        try std.testing.expectEqual(case.partial, records.partial);
        try std.testing.expectEqual(case.records.len, records.len);
        var used = [_]bool{false} ** 16;
        for (case.records) |want| {
            const found = for (records.items[0..records.len], 0..) |got, i| {
                if (!used[i] and std.meta.eql(want, got)) {
                    used[i] = true;
                    break true;
                }
            } else false;
            if (!found) std.debug.print("{s}: missing record {any}\n", .{ case.name, want });
            try std.testing.expect(found);
        }
    }
}
