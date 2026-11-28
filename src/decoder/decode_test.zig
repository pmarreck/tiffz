//! Decoder tests: strip and tile decoding, compression support, raster
//! limits, CCITT early EOFB and the validation pass. Split from decoder.zig
//! (no test changes).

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

test "decodeStrip: uncompressed RGB single strip" {
    // 2x2 RGB image, photometric=2, compression=1, 1 strip of 12 bytes.
    // Strip bytes at offset 0x60.
    const w_entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }; // ImageWidth = 2 (SHORT)
    const h_entry: [12]u8 = .{ 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }; // ImageLength = 2
    const bps_entry: [12]u8 = .{ 0x02, 0x01, 0x03, 0x00, 0x03, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00 }; // BitsPerSample = 3*SHORT @ offset 0x80
    const comp_entry: [12]u8 = .{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }; // Compression = 1
    const photo_entry: [12]u8 = .{ 0x06, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }; // PhotoInterp = 2 (RGB)
    const so_entry: [12]u8 = .{ 0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00 }; // StripOffsets = 0x80 (LONG, count=1, inline)
    const spp_entry: [12]u8 = .{ 0x15, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00 }; // SamplesPerPixel = 3
    const rps_entry: [12]u8 = .{ 0x16, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }; // RowsPerStrip = 2
    const sbc_entry: [12]u8 = .{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x00, 0x00 }; // StripByteCounts = 12

    const strip = [_]u8{
        0xFF, 0x00, 0x00, // pixel 0,0 — red
        0x00, 0xFF, 0x00, // pixel 0,1 — green
        0x00, 0x00, 0xFF, // pixel 1,0 — blue
        0xFF, 0xFF, 0x00, // pixel 1,1 — yellow
    };

    const bytes = synthesize(9, .{ w_entry, h_entry, bps_entry, comp_entry, photo_entry, so_entry, spp_entry, rps_entry, sbc_entry }, &strip, 0x80);

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();

    try std.testing.expectEqual(@as(usize, 1), dec.ifdCount());

    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();

    var dest: [12]u8 = undefined;
    const n = try dec.decodeStrip(0, 0, &dest, &ws);
    try std.testing.expectEqual(@as(usize, 12), n);
    try std.testing.expectEqualSlices(u8, &strip, dest[0..12]);
}

// MFIC: the supported-compression predicate as a classifier over a SET of
// codes, not a presence check — every code the decodeBytes dispatch owns must
// classify supported; the undecoded and unknown codes must
// classify unsupported. Oracles are hand-derived from the dispatch switch, so
// adding a codec to one side without the other fails here.
test "compressionSupported: classifier over supported / never-supported / unknown codes" {
    const supported = [_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 32946, 32773, 32766, 32809, 34676, 34677, 50000, 34925, 50001, 50002, 52546, 34887, 34892 };
    for (supported) |c| {
        try std.testing.expect(Decoder.compressionSupported(c));
    }
    const unsupported = [_]u16{
        0, // not a legal Compression value
        34661, // JBIG: no exemplar yet
        9, 10, // T.85 / T.43 reserved
        34712, // JPEG2000-in-TIFF
        0xFFFF,
    };
    for (unsupported) |c| {
        try std.testing.expect(!Decoder.compressionSupported(c));
    }
}

test "decodeStrip: an undecoded compression (JBIG, 34661) is rejected as Unsupported" {
    const w_entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 };
    const h_entry: [12]u8 = .{ 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 };
    const comp_entry: [12]u8 = .{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x65, 0x87, 0x00, 0x00 }; // Compression = 34661 (JBIG)
    const so_entry: [12]u8 = .{ 0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x60, 0x00, 0x00, 0x00 };
    const sbc_entry: [12]u8 = .{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00 };

    const strip = [_]u8{ 0x01, 0x02, 0x03, 0x04 };
    const bytes = synthesize(5, .{ w_entry, h_entry, comp_entry, so_entry, sbc_entry }, &strip, 0x60);

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();

    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();

    var dest: [4]u8 = undefined;
    try std.testing.expectError(
        error.UnsupportedCompression,
        dec.decodeStrip(0, 0, &dest, &ws),
    );
}

test "decodeStrip: compression 6 with neither JPEG markers nor table tags is Malformed" {
    const w_entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 };
    const h_entry: [12]u8 = .{ 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 };
    const comp_entry: [12]u8 = .{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00 }; // Compression = 6 (old-style JPEG)
    const so_entry: [12]u8 = .{ 0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x60, 0x00, 0x00, 0x00 };
    const sbc_entry: [12]u8 = .{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00 };

    const strip = [_]u8{ 0x01, 0x02, 0x03, 0x04 };
    const bytes = synthesize(5, .{ w_entry, h_entry, comp_entry, so_entry, sbc_entry }, &strip, 0x60);

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);

    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();

    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();

    var dest: [4]u8 = undefined;
    try std.testing.expectError(
        error.Malformed,
        dec.decodeStrip(0, 0, &dest, &ws),
    );
}

test "raster limit: ImageLength at u32 max is LimitExceededDimension on decode and validate" {
    // RowsPerStrip is absent, so the row span is the declared length.
    // length + rows-per-strip overflows u32; the pre-limit decode path
    // divided by a wrapped strip count (0) and aborted.
    var storage: [128]u8 = undefined;
    const n = writeGrayStrip(&storage, 1, 0xFFFFFFFF, 1);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    var dest: [1]u8 = undefined;
    try std.testing.expectError(error.LimitExceededDimension, dec.decodeStrip(0, 0, &dest, &ws));
    try std.testing.expectError(error.LimitExceededDimension, dec.validateAllStripsAndTiles(&ws));
}

test "raster limit: ImageWidth above the default max_dim is LimitExceededDimension" {
    var storage: [128]u8 = undefined;
    const n = writeGrayStrip(&storage, (1 << 30) + 1, 1, 1);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    var dest: [1]u8 = undefined;
    try std.testing.expectError(error.LimitExceededDimension, dec.decodeStrip(0, 0, &dest, &ws));
    try std.testing.expectError(error.LimitExceededDimension, dec.validateAllStripsAndTiles(&ws));
}

test "raster limit: sample count above max_total_samples is rejected, and the cap itself still decodes" {
    var limits = Limits.default;
    limits.max_dim = 8;
    limits.max_total_samples = 4;

    var over: [128]u8 = undefined;
    const over_n = writeGrayStrip(&over, 3, 2, 6);
    var over_handle = BufferHandle.init(over[0..over_n]);
    const over_src = Source.fromBuffer(&over_handle);
    var over_dec = try Decoder.openWithLimits(std.testing.allocator, over_src, limits);
    defer over_dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    var dest: [8]u8 = undefined;
    try std.testing.expectError(error.LimitExceededTotalSamples, over_dec.decodeStrip(0, 0, &dest, &ws));
    try std.testing.expectError(error.LimitExceededTotalSamples, over_dec.validateAllStripsAndTiles(&ws));

    var at_cap: [128]u8 = undefined;
    const cap_n = writeGrayStrip(&at_cap, 2, 2, 4);
    var cap_handle = BufferHandle.init(at_cap[0..cap_n]);
    const cap_src = Source.fromBuffer(&cap_handle);
    var cap_dec = try Decoder.openWithLimits(std.testing.allocator, cap_src, limits);
    defer cap_dec.deinit();
    const written = try cap_dec.decodeStrip(0, 0, &dest, &ws);
    try std.testing.expectEqual(@as(usize, 4), written);
    try std.testing.expectEqualSlices(u8, &.{ 0x5A, 0x5A, 0x5A, 0x5A }, dest[0..written]);
    try cap_dec.validateAllStripsAndTiles(&ws);
}

test "raster limit: max_dim is inclusive on both axes for strips and tiles" {
    // Custom cap 32 keeps every accepted page small. Strips probe one below,
    // at and one past the cap with the other axis 1. Tiles must be multiples
    // of 16 on both axes (TIFF 6.0 pp. 67-68), so they probe 16, 32 and 48
    // with the other axis 16, on a 1x1 page so that TileWidth/TileLength,
    // not ImageWidth, is the value compared with the cap. Past the cap is
    // LimitExceededDimension before any pixel buffer is required, and within
    // it the page decodes and validates cleanly.
    const cap: u32 = 32;
    var limits = Limits.default;
    limits.max_dim = cap;
    const Axis = enum { width, length };
    const Point = struct { dim: u32, over: bool };
    const strip_points = [_]Point{
        .{ .dim = cap - 1, .over = false },
        .{ .dim = cap, .over = false },
        .{ .dim = cap + 1, .over = true },
    };
    const tile_points = [_]Point{
        .{ .dim = cap - 16, .over = false },
        .{ .dim = cap, .over = false },
        .{ .dim = cap + 16, .over = true },
    };

    var storage: [768]u8 = undefined;
    var dest: [cap * 16]u8 = undefined;
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();

    for ([_]bool{ false, true }) |tiled| {
        const points: []const Point = if (tiled) &tile_points else &strip_points;
        const across: u32 = if (tiled) 16 else 1;
        for ([_]Axis{ .width, .length }) |axis| {
            for (points) |point| {
                const width: u32 = if (axis == .width) point.dim else across;
                const length: u32 = if (axis == .length) point.dim else across;
                const payload: usize = if (point.over) 1 else @as(usize, width) * length;
                const n: usize = if (tiled)
                    writeGrayTile(&storage, 1, 1, width, length, payload)
                else
                    writeGrayStrip(&storage, width, length, payload);
                var handle = BufferHandle.init(storage[0..n]);
                const src = Source.fromBuffer(&handle);
                var dec = try Decoder.openWithLimits(std.testing.allocator, src, limits);
                defer dec.deinit();
                const decoded = if (tiled)
                    dec.decodeTile(0, 0, &dest, &ws)
                else
                    dec.decodeStrip(0, 0, &dest, &ws);
                if (point.over) {
                    try std.testing.expectError(error.LimitExceededDimension, decoded);
                    try std.testing.expectError(error.LimitExceededDimension, dec.validateAllStripsAndTiles(&ws));
                    continue;
                }
                const written = try decoded;
                try std.testing.expectEqual(payload, written);
                for (dest[0..written]) |byte| try std.testing.expectEqual(@as(u8, 0x5A), byte);
                try dec.validateAllStripsAndTiles(&ws);
            }
        }
    }
}

test "tiles that are not multiples of 16 decode, and validation reports them" {
    // TileWidth and TileLength "must be a multiple of 16" (TIFF 6.0 pp. 67-68).
    // A 5x1 tile still decodes; validation fails Malformed after the walk.
    var storage: [160]u8 = undefined;
    var dest: [8]u8 = undefined;
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    const n = writeGrayTile(&storage, 1, 1, 5, 1, 5);
    var handle = BufferHandle.init(storage[0..n]);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    try std.testing.expectEqual(@as(usize, 5), try dec.decodeTile(0, 0, &dest, &ws));
    try std.testing.expectError(error.Malformed, dec.validateAllStripsAndTiles(&ws));
}

test "CCITT T.6 early EOFB surfaces EndOfFacsimileBlock and the row count" {
    var storage: [128]u8 = undefined;
    const payload = [_]u8{ 0xC0, 0x04, 0x00, 0x40 };
    const n = writeGrayStrip(&storage, 8, 4, payload.len);
    const bits_at = 10 + 2 * 12 + 8;
    const comp_at = 10 + 3 * 12 + 8;
    std.mem.writeInt(u16, storage[bits_at..][0..2], 1, .little);
    std.mem.writeInt(u16, storage[comp_at..][0..2], 4, .little);
    const strip_at: usize = 8 + 2 + 7 * 12 + 4;
    @memcpy(storage[strip_at..][0..payload.len], &payload);

    var handle = BufferHandle.init(storage[0..n]);
    var dec = try Decoder.open(std.testing.allocator, Source.fromBuffer(&handle));
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    var dest: [4]u8 = undefined;
    try std.testing.expectError(error.EndOfFacsimileBlock, dec.decodeStrip(0, 0, &dest, &ws));
    try std.testing.expectEqual(@as(?u32, 2), dec.facsimile_rows);
    try std.testing.expectError(error.EndOfFacsimileBlock, dec.validateAllStripsAndTiles(&ws));
    const found = dec.discrepancy orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ReportClass.@"error", found.class);
    try std.testing.expectEqualStrings("EndOfFacsimileBlock", found.type_name);
    try std.testing.expectEqual(@as(?u64, strip_at), found.offset);
}

test "uncompressed complete strip: 1 trailing byte warns, one row plus a byte is Malformed" {
    // 2×2 gray is 4 sample bytes, one row is 2 bytes. The stored lengths
    // 5 and 6 stay inside that row. 7 does not. This is the Nikon NRW
    // shape: a full SubIFD strip whose byte count is past the sample grid
    // by less than a row.
    const cases = [_]struct { stored: usize, malformed: bool, excess: u32 }{
        .{ .stored = 4, .malformed = false, .excess = 0 },
        .{ .stored = 5, .malformed = false, .excess = 1 },
        .{ .stored = 6, .malformed = false, .excess = 2 },
        .{ .stored = 7, .malformed = true, .excess = 0 },
    };
    for (cases) |case| {
        var storage: [128]u8 = undefined;
        const n = writeGrayStrip(&storage, 2, 2, case.stored);
        var handle = BufferHandle.init(storage[0..n]);
        const src = Source.fromBuffer(&handle);
        var dec = try Decoder.open(std.testing.allocator, src);
        defer dec.deinit();
        var ws = Workspace.init(std.testing.allocator);
        defer ws.deinit();
        if (case.malformed) {
            try std.testing.expectError(error.Malformed, dec.validateAllStripsAndTiles(&ws));
            try std.testing.expect(dec.discrepancy != null);
            try std.testing.expectEqual(ReportClass.@"error", dec.discrepancy.?.class);
        } else {
            try dec.validateAllStripsAndTiles(&ws);
            if (case.excess == 0) {
                try std.testing.expect(dec.discrepancy == null);
            } else {
                const found = dec.discrepancy orelse return error.TestUnexpectedResult;
                try std.testing.expectEqual(ReportClass.warning, found.class);
                try std.testing.expectEqualStrings("final_strip_padding_tolerated", found.type_name);
                try std.testing.expectEqual(@as(?u64, 98), found.offset);
            }
        }
    }
}

test "validateAllStripsAndTiles: tag-absent YCbCrSubSampling uses the {2,2} default extent" {
    // Chunky YCbCr 2×2 image, uncompressed, with NO YCbCrSubSampling tag (530):
    // the decoder must fall back to the TIFF 6.0 default {2,2} when sizing the
    // subsampled chunk. One 2×2 data unit = 4·Y + Cb + Cr = 6 stored bytes; the
    // flat non-subsampled model would demand 2×2×3 = 12, so acceptance proves the
    // default-subsampling path is exercised end-to-end (not the flat fallback).
    const w_entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }; // ImageWidth = 2
    const h_entry: [12]u8 = .{ 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }; // ImageLength = 2
    const bps_entry: [12]u8 = .{ 0x02, 0x01, 0x03, 0x00, 0x03, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00 }; // BitsPerSample = 3×SHORT @ 0x80
    const comp_entry: [12]u8 = .{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }; // Compression = 1 (none)
    const photo_entry: [12]u8 = .{ 0x06, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00 }; // Photometric = 6 (YCbCr)
    const so_entry: [12]u8 = .{ 0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x88, 0x00, 0x00, 0x00 }; // StripOffsets = 0x88
    const spp_entry: [12]u8 = .{ 0x15, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00 }; // SamplesPerPixel = 3
    const rps_entry: [12]u8 = .{ 0x16, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }; // RowsPerStrip = 2
    const sbc_entry: [12]u8 = .{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00 }; // StripByteCounts = 6

    const strip = [_]u8{ 0x10, 0x20, 0x30, 0x40, 0x80, 0x80 }; // 4·Y + Cb + Cr

    var bytes = synthesize(9, .{ w_entry, h_entry, bps_entry, comp_entry, photo_entry, so_entry, spp_entry, rps_entry, sbc_entry }, &strip, 0x88);
    // BitsPerSample {8,8,8} out-of-line at 0x80 (synthesize writes only the strip).
    bytes[0x80] = 8;
    bytes[0x82] = 8;
    bytes[0x84] = 8;

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();

    try dec.validateAllStripsAndTiles(&ws);
}

test "validateAllStripsAndTiles: a limit never hides a corrupt record, and an IFD past the end is not a limit" {
    // IFD 1 (type 0) links to an IFD 2 of 9 entries, over a cap of 8
    // (validate, 2026-11-05). When IFD 2 fits in the file the walk stops on
    // the limit, and IFD 1's type record is still reported, so the file is
    // invalid; when it runs past the end of the file it is SourceShortRead.
    inline for (.{ true, false }) |fits| {
        const tail = if (fits) [_]u8{ 0x09, 0x00 } ++ [_]u8{0} ** (9 * 12 + 4) else [_]u8{ 0x09, 0x00 };
        var bytes = chained_type_zero ++ tail;
        std.mem.writeInt(u32, bytes[127..131], chained_type_zero.len, .little);
        var handle = BufferHandle.init(&bytes);
        var dec = try Decoder.openWithLimits(std.testing.allocator, Source.fromBuffer(&handle), .{ .max_tags_per_ifd = 8 });
        defer dec.deinit();
        var records: ChainedTypeZeroRecords = .{};
        dec.setFindingCallback(&ChainedTypeZeroRecords.callback, @ptrCast(&records));
        var ws = Workspace.init(std.testing.allocator);
        defer ws.deinit();
        const want: errors.Error = if (fits) error.LimitExceededTagCount else error.SourceShortRead;
        try std.testing.expectError(want, dec.validateAllStripsAndTiles(&ws));
        try std.testing.expectEqual(@as(usize, 1), records.count);
    }
}

test "validateAllStripsAndTiles: a strip over the compressed cap is a limit only when the file holds it" {
    // validate, 2026-11-05: a declared extent past the end of the file is
    // not a limit. A 1x1 gray page, its strip at 0xF0 of a 256-byte file,
    // under a 4-byte cap: 8 declared bytes fit, 0x20 run past the end.
    const w_entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const h_entry: [12]u8 = .{ 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const bps_entry: [12]u8 = .{ 0x02, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00 };
    const comp_entry: [12]u8 = .{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const photo_entry: [12]u8 = .{ 0x06, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const so_entry: [12]u8 = .{ 0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0xF0, 0x00, 0x00, 0x00 };
    const rps_entry: [12]u8 = .{ 0x16, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const strip = [_]u8{0x7F};
    inline for (.{ .{ 0x08, error.LimitExceededCompressedStripBytes }, .{ 0x20, error.SourceShortRead } }) |case| {
        const sbc_entry: [12]u8 = .{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, case[0], 0x00, 0x00, 0x00 };
        const bytes = synthesize(8, .{ w_entry, h_entry, bps_entry, comp_entry, photo_entry, so_entry, rps_entry, sbc_entry }, &strip, 0xF0);
        var handle = BufferHandle.init(&bytes);
        var dec = try Decoder.openWithLimits(std.testing.allocator, Source.fromBuffer(&handle), .{ .max_compressed_strip_bytes = 4 });
        defer dec.deinit();
        var ws = Workspace.init(std.testing.allocator);
        defer ws.deinit();
        try std.testing.expectError(case[1], dec.validateAllStripsAndTiles(&ws));
    }
}

test "validateAllStripsAndTiles: chained IFD with field type 0 is Malformed" {
    var handle = BufferHandle.init(&chained_type_zero);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    var records: ChainedTypeZeroRecords = .{};
    dec.setFindingCallback(&ChainedTypeZeroRecords.callback, @ptrCast(&records));
    const second = try dec.ifd(1);
    try std.testing.expectEqual(ifd_mod.FieldType.unknown, second.entries[0].field_type);
    try std.testing.expectEqual(@as(u16, 0), second.entries[0].raw_type);
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    try std.testing.expectError(error.Malformed, dec.validateAllStripsAndTiles(&ws));
    try std.testing.expectEqual(@as(usize, 1), records.count);
}

// Same shape as the type-0 chain, but IFD1's single entry is a legal ASCII
// tag and still carries no ImageWidth, ImageLength, or strip/tile offsets.
test "validateAllStripsAndTiles: main-chain IFD without image tags is Malformed" {
    const w_entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const h_entry: [12]u8 = .{ 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const bps_entry: [12]u8 = .{ 0x02, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00 };
    const comp_entry: [12]u8 = .{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const photo_entry: [12]u8 = .{ 0x06, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const so_entry: [12]u8 = .{ 0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x6E, 0x00, 0x00, 0x00 };
    const rps_entry: [12]u8 = .{ 0x16, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const sbc_entry: [12]u8 = .{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const strip = [_]u8{0x7F};
    var bytes = synthesize(8, .{ w_entry, h_entry, bps_entry, comp_entry, photo_entry, so_entry, rps_entry, sbc_entry }, &strip, 0x6E);
    // next IFD at 116. synthesize leaves the pointer at 0.
    bytes[106] = 116;
    bytes[116] = 1;
    // ImageDescription, ASCII, count 1, inline 'A'.
    const desc = [_]u8{ 0x0E, 0x01, 0x02, 0x00, 0x01, 0x00, 0x00, 0x00, 0x41, 0x00, 0x00, 0x00 };
    @memcpy(bytes[118..130], &desc);

    var handle = BufferHandle.init(&bytes);
    const src = Source.fromBuffer(&handle);
    var dec = try Decoder.open(std.testing.allocator, src);
    defer dec.deinit();
    _ = try dec.ifd(1);
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();
    try std.testing.expectError(error.Malformed, dec.validateAllStripsAndTiles(&ws));
}

/// Counts jpegz finding 78 (lossless_sample_out_of_range) records and checks
/// each is WARN-class: verdict valid.
const LosslessRangeRecords = struct {
    count: usize = 0,
    not_valid: usize = 0,
    fn callback(userdata: ?*anyopaque, source_decoder: i32, code: i32, mapped: i32, verdict: i32, offset: u64, host: u64, flags: u32, payload: ?[*]const u8, len: usize) callconv(.c) void {
        _ = .{ mapped, offset, host, flags, payload, len };
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        if (source_decoder != @intFromEnum(findings_mod.SourceDecoder.jpegz)) return;
        if (code != @intFromEnum(@import("jpegz").FindingCode.lossless_sample_out_of_range)) return;
        self.count += 1;
        if (verdict != @intFromEnum(findings_mod.Verdict.valid)) self.not_valid += 1;
    }
};

test "lossless JPEG: a sample above 2^P - 1 is jpegz WARN 78 and stores as 2^bps - 1 (BDFN via validate, 2026-11-28)" {
    // A 2x1 gray page, BitsPerSample 12, Compression 7, one hand-encoded
    // lossless strip: SOF3 P=12, one component, predictor 1, one Huffman
    // table (category 12 is code 00, category 8 is 01). Sample 0 is the
    // first-sample prediction 2^(P-1) = 2048 plus 2135 (00, then the 12 bits
    // 100001010111) = 4183, above 4095. Sample 1 is 4183 plus -183 (01, then
    // the 8 bits 01001000, 72 - 255) = 4000. T.81 H.1.2 and Annex F, worked
    // by hand, so the oracle does not come from jpegz. A Samsung Galaxy S23
    // DNG writes component-1 samples up to 4183 in a P=12 stream the same way.
    const jpeg = [_]u8{
        0xFF, 0xD8, // SOI
        0xFF, 0xC3, 0x00, 0x0B, 0x0C, 0x00, 0x01, 0x00, 0x02, 0x01, 0x01, 0x11, 0x00, // SOF3 P=12 Y=1 X=2 Nf=1
        0xFF, 0xC4, 0x00, 0x15, 0x00, // DHT class 0 table 0
        0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // two 2-bit codes
        0x0C, 0x08, // categories 12 and 8
        0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x01, 0x00, 0x00, // SOS Ns=1 Ss=1 (predictor 1)
        0x21, 0x5D, 0x48, // 00 100001010111 01 01001000
        0xFF, 0xD9, // EOI
    };
    const w_entry: [12]u8 = .{ 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }; // ImageWidth 2
    const h_entry: [12]u8 = .{ 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }; // ImageLength 1
    const bps_entry: [12]u8 = .{ 0x02, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x00, 0x00 }; // BitsPerSample 12
    const comp_entry: [12]u8 = .{ 0x03, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00 }; // Compression 7
    const photo_entry: [12]u8 = .{ 0x06, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }; // BlackIsZero
    const so_entry: [12]u8 = .{ 0x11, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00 }; // StripOffsets 0x80
    const spp_entry: [12]u8 = .{ 0x15, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }; // SamplesPerPixel 1
    const rps_entry: [12]u8 = .{ 0x16, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }; // RowsPerStrip 1
    const sbc_entry: [12]u8 = .{ 0x17, 0x01, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, jpeg.len, 0x00, 0x00, 0x00 }; // StripByteCounts
    const bytes = synthesize(9, .{ w_entry, h_entry, bps_entry, comp_entry, photo_entry, so_entry, spp_entry, rps_entry, sbc_entry }, &jpeg, 0x80);

    var handle = BufferHandle.init(&bytes);
    var dec = try Decoder.open(std.testing.allocator, Source.fromBuffer(&handle));
    defer dec.deinit();
    var records: LosslessRangeRecords = .{};
    dec.setFindingCallback(&LosslessRangeRecords.callback, @ptrCast(&records));
    var ws = Workspace.init(std.testing.allocator);
    defer ws.deinit();

    // The walk finishes: a WARN, not a bare Malformed.
    try dec.validateAllStripsAndTiles(&ws);
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try std.testing.expectEqual(@as(usize, 0), records.not_valid);

    // 4183 saturates to FFF and 4000 stays FA0; the 24 bits pack as FF FF A0.
    var dest: [8]u8 = undefined;
    const n = try dec.decodeStrip(0, 0, &dest, &ws);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0xA0 }, dest[0..n]);
}
