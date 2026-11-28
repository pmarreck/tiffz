//! Decoder tests: SubIFD materialization, cycles and the depth and
//! bytes-visited caps. Split from decoder.zig (no test changes).

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const Limits = parser.Limits;
const Source = parser.Source;
const BufferHandle = parser.source.BufferHandle;
const ifd_mod = parser.ifd;
const tags = parser.tags;
const Workspace = @import("../workspace.zig").Workspace;
const findings_mod = @import("../findings.zig");
const presence = @import("../ifd_presence.zig");
const decoder = @import("../decoder.zig");
const Decoder = decoder.Decoder;
const ReportClass = decoder.ReportClass;
const fx = @import("test_fixtures.zig");
const synthesize = fx.synthesize;
const writeGrayStrip = fx.writeGrayStrip;
const writeGrayTile = fx.writeGrayTile;
const writeGrayParentAndChild = fx.writeGrayParentAndChild;
const writeGrayParentPointingAt = fx.writeGrayParentPointingAt;
const writeTwoParentsSharingChild = fx.writeTwoParentsSharingChild;
const writeChildPointingAtParent = fx.writeChildPointingAtParent;
const chained_type_zero = fx.chained_type_zero;
const ChainedTypeZeroRecords = fx.ChainedTypeZeroRecords;

test "SubIFD: an intact uncompressed child decodes to its byte and validates" {
    // Tag 330 is not a next-IFD link. Index 0 stays the parent; index 1 is the child.
    var storage: [224]u8 = undefined;
    const n = writeGrayParentAndChild(&storage, 1);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    var dest: [1]u8 = undefined;
    const parent_n = try dec.decodeStrip(0, 0, &dest, &ws);
    try std.testing.expectEqual(@as(usize, 1), parent_n);
    try std.testing.expectEqual(@as(u8, 0x5A), dest[0]);
    const child_n = try dec.decodeStrip(1, 0, &dest, &ws);
    try std.testing.expectEqual(@as(usize, 1), child_n);
    try std.testing.expectEqual(@as(u8, 0x5A), dest[0]);
    try std.testing.expectEqual(@as(usize, 2), dec.ifdCount());
    try std.testing.expectError(error.InvalidArgument, dec.ifd(2));
    try dec.validateAllStripsAndTiles(&ws);
}

test "SubIFD depth cap: one level keeps the parent and refuses the child" {
    var storage: [224]u8 = undefined;
    const n = writeGrayParentAndChild(&storage, 1);
    var handle = BufferHandle.init(storage[0..n]);
    var limits = Limits.default;
    limits.max_ifd_depth = 1;
    var dec = try Decoder.openWithLimits(std.testing.allocator, Source.fromBuffer(&handle), limits);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    try std.testing.expectError(error.LimitExceededIfdDepth, dec.validateAllStripsAndTiles(&ws));
    try std.testing.expect(dec.discrepancy == null);
    const progress = dec.limit_progress orelse return error.Bug;
    try std.testing.expectEqual(@as(u64, 111), progress.offset);
    try std.testing.expectEqual(@as(u64, 1), progress.ifd_index);
    try std.testing.expect(progress.bytes > 0);
    var dest: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try dec.decodeStrip(0, 0, &dest, &ws));
    try std.testing.expectEqual(@as(u8, 0x5A), dest[0]);
}

test "bytes-visited cap: the next read after open is a limit, with progress" {
    var storage: [224]u8 = undefined;
    const n = writeGrayParentAndChild(&storage, 1);
    var handle = BufferHandle.init(storage[0..n]);
    var probe = try Decoder.open(std.testing.allocator, Source.fromBuffer(&handle));
    const opened = probe.budget.bytes;
    probe.deinit();

    var limits = Limits.default;
    limits.max_bytes_visited = opened;
    var dec = try Decoder.openWithLimits(std.testing.allocator, Source.fromBuffer(&handle), limits);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    try std.testing.expectError(error.LimitExceededBytesVisited, dec.validateAllStripsAndTiles(&ws));
    try std.testing.expect(dec.discrepancy == null);
    const progress = dec.limit_progress orelse return error.Bug;
    try std.testing.expectEqual(opened, progress.bytes);
    try std.testing.expectEqual(@as(u64, 111), progress.offset);
    try std.testing.expectEqual(@as(u64, 1), progress.ifd_index);
}

test "depth cap of zero refuses to open" {
    var storage: [224]u8 = undefined;
    const n = writeGrayParentAndChild(&storage, 1);
    var handle = BufferHandle.init(storage[0..n]);
    var limits = Limits.default;
    limits.max_ifd_depth = 0;
    try std.testing.expectError(
        error.LimitExceededIfdDepth,
        Decoder.openWithLimits(std.testing.allocator, Source.fromBuffer(&handle), limits),
    );
}

test "SubIFD: a short uncompressed child is Malformed" {
    // The parent strip is a real pixel. The child declares 1×1 and stores nothing.
    var storage: [224]u8 = undefined;
    const n = writeGrayParentAndChild(&storage, 0);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    var dest: [1]u8 = undefined;
    const parent_n = try dec.decodeStrip(0, 0, &dest, &ws);
    try std.testing.expectEqual(@as(usize, 1), parent_n);
    try std.testing.expectEqual(@as(u8, 0x5A), dest[0]);
    try std.testing.expectError(error.Malformed, dec.validateAllStripsAndTiles(&ws));
}

test "SubIFD: tag 330 count 0 adds no page" {
    var storage: [128]u8 = undefined;
    const n = writeGrayParentPointingAt(&storage, 0, 0);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
    try std.testing.expectEqual(@as(usize, 1), dec.ifdCount());
    try std.testing.expectError(error.InvalidArgument, dec.ifd(1));
}

test "SubIFD: an offset past the file is SourceTooShort" {
    var storage: [128]u8 = undefined;
    const n = writeGrayParentPointingAt(&storage, 0x00FF0000, 1);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    try std.testing.expectError(error.SourceTooShort, dec.validateAllStripsAndTiles(&ws));
}

test "SubIFD: two parents sharing one child materialize that child once" {
    var storage: [320]u8 = undefined;
    const n = writeTwoParentsSharingChild(&storage);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    var dest: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try dec.decodeStrip(0, 0, &dest, &ws));
    try std.testing.expectEqual(@as(u8, 0x11), dest[0]);
    try std.testing.expectEqual(@as(usize, 1), try dec.decodeStrip(1, 0, &dest, &ws));
    try std.testing.expectEqual(@as(u8, 0x22), dest[0]);
    try std.testing.expectEqual(@as(usize, 1), try dec.decodeStrip(2, 0, &dest, &ws));
    try std.testing.expectEqual(@as(u8, 0x5A), dest[0]);
    try std.testing.expectEqual(@as(usize, 3), dec.ifdCount());
    try std.testing.expectError(error.InvalidArgument, dec.ifd(3));
    try dec.validateAllStripsAndTiles(&ws);
}

test "SubIFD: a pointer at the directory itself is IfdChainCycle" {
    // TIFF 6.0 terminates a chain with a zero next pointer. Tag 330 naming
    // the same directory does not name a new image and does not terminate.
    var storage: [128]u8 = undefined;
    const n = writeGrayParentPointingAt(&storage, 8, 1);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    try std.testing.expectError(error.IfdChainCycle, dec.validateAllStripsAndTiles(&ws));
}

test "SubIFD: a child pointing back at its parent is IfdChainCycle" {
    var storage: [256]u8 = undefined;
    const n = writeChildPointingAtParent(&storage);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    try std.testing.expectError(error.IfdChainCycle, dec.validateAllStripsAndTiles(&ws));
}
