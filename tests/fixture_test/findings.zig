//! The finding callback ABI, strict JPEG-family forwarding and the per-fixture INFO findings.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const loadFile = @import("common/io.zig").loadFile;
const FindingRecorder = @import("common/recorder.zig").FindingRecorder;


test "finding ABI identity is source plus code and preserves unknown sources" {
    var recorder = FindingRecorder.init(std.testing.allocator);
    defer recorder.deinit();
    FindingRecorder.callback(
        @ptrCast(&recorder),
        @intFromEnum(tiffz.findings.SourceDecoder.tiffz),
        1,
        0,
        @intFromEnum(tiffz.findings.Verdict.valid),
        0,
        0,
        0,
        null,
        0,
    );
    FindingRecorder.callback(
        @ptrCast(&recorder),
        @intFromEnum(tiffz.findings.SourceDecoder.jpegz),
        1,
        0,
        @intFromEnum(tiffz.findings.Verdict.corrupt),
        7,
        107,
        tiffz.findings.MetadataFlags.byte_offset_present |
            tiffz.findings.MetadataFlags.host_offset_present |
            tiffz.findings.MetadataFlags.offset_is_exact,
        null,
        0,
    );
    FindingRecorder.callback(
        @ptrCast(&recorder),
        99,
        1,
        0,
        @intFromEnum(tiffz.findings.Verdict.indeterminate),
        0,
        0,
        0,
        null,
        0,
    );

    try std.testing.expectEqual(@as(usize, 3), recorder.findings.items.len);
    try std.testing.expect(recorder.findings.items[0].source != recorder.findings.items[1].source);
    try std.testing.expectEqual(recorder.findings.items[0].finding_code, recorder.findings.items[1].finding_code);
    try std.testing.expectEqual(@as(i32, 99), @intFromEnum(recorder.findings.items[2].source));
    try std.testing.expectEqual(@as(?u64, 107), recorder.findings.items[1].host_byte_offset);
    try std.testing.expect(recorder.findings.items[1].offset_is_exact);
}

test "strict JPEG-family forwarding preserves mapped code offsets and four-way outcomes" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpeg/ycbcr_jpeg.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));

    var strict = tiffz.jpegz.StrictValidationResult{
        .verdict = .unsupported,
        .format = .jpeg2000,
    };
    defer strict.deinit(allocator);
    try strict.findings.append(allocator, .{
        .source = .jp2z,
        .leaf_code = 177,
        .code = .jp2_unsupported_marker_ignored,
        .severity = .warn,
        .offset = 12,
        .host_offset = 212,
        .offset_is_exact = true,
    });
    try strict.findings.append(allocator, .{
        .source = .libjxlz,
        .leaf_code = 99,
        .code = null,
        .severity = .warn,
        .offset = 7,
        .host_offset = null,
        .offset_is_exact = false,
    });
    // jpegz's own T.81/T.87 leg (validateAny, added 2026-08-06). Classify the
    // whole jpegz verdict range: .fail → corrupt; a recovered deviation
    // (.warn/.info) → valid; the validator-meta code → indeterminate. Mirrors
    // jpegz.strictFromReport + validateAny's unknown/unavailable branches.
    try strict.findings.append(allocator, .{
        .source = .jpegz,
        .leaf_code = 3,
        .code = null,
        .severity = .fail,
        .offset = 5,
        .host_offset = 300,
        .offset_is_exact = true,
    });
    try strict.findings.append(allocator, .{
        .source = .jpegz,
        .leaf_code = 1,
        .code = null,
        .severity = .warn,
    });
    try strict.findings.append(allocator, .{
        .source = .jpegz,
        .leaf_code = @intFromEnum(tiffz.jpegz.FindingCode.unrecognized_container),
        .code = .unrecognized_container,
        .severity = .warn,
    });

    dec.emitStrictValidationFindings(&strict);
    try std.testing.expectEqual(@as(usize, 5), recorder.findings.items.len);
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.jp2z, recorder.findings.items[0].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.unsupported, recorder.findings.items[0].verdict);
    try std.testing.expect(recorder.findings.items[0].mapped_finding_code != null);
    try std.testing.expectEqual(@as(?u64, 212), recorder.findings.items[0].host_byte_offset);
    try std.testing.expect(recorder.findings.items[0].offset_is_exact);
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.libjxlz, recorder.findings.items[1].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.indeterminate, recorder.findings.items[1].verdict);
    try std.testing.expect(recorder.findings.items[1].mapped_finding_code == null);
    // jpegz source identity + verdict split.
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.jpegz, recorder.findings.items[2].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.corrupt, recorder.findings.items[2].verdict);
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.jpegz, recorder.findings.items[3].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.valid, recorder.findings.items[3].verdict);
    try std.testing.expectEqual(tiffz.findings.SourceDecoder.jpegz, recorder.findings.items[4].source);
    try std.testing.expectEqual(tiffz.findings.Verdict.indeterminate, recorder.findings.items[4].verdict);
}

test "findings: bali.btf fires bigtiff_format finding" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/bigtiff/bali.btf");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.bigtiff_format));
}

test "findings: predictor2_lzw.tif fires predictor_applied=2" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor2_lzw.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.predictor_applied));
    try std.testing.expectEqual(@as(?u32, 2), recorder.payloadFor(.predictor_applied));
}

test "findings: gray16_lerc.tif fires lerc_compression" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/lerc/gray16_lerc.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.lerc_compression));
}

test "findings: ycbcr_jpeg.tif fires jpeg_in_tiff" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/jpeg/ycbcr_jpeg.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.jpeg_in_tiff));
}

test "findings: cramps-tile.tif fires tiled_layout" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/tiled/cramps-tile.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.tiled_layout));
}

test "findings: rgb_separate.tif fires planar_separate" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/photometric/rgb_separate.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.planar_separate));
}

test "findings: predictor3_deflate_fp32.tif fires predictor_applied=3" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/predictor/predictor3_deflate_fp32.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expect(recorder.has(.predictor_applied));
    try std.testing.expectEqual(@as(?u32, 3), recorder.payloadFor(.predictor_applied));
}

test "findings: rgb-3c-8b.tiff (uncompressed, no special tags) fires no findings" {
    const allocator = std.testing.allocator;
    var recorder = FindingRecorder.init(allocator);
    defer recorder.deinit();

    const bytes = try loadFile(allocator, "tests/fixtures/uncompressed/rgb-3c-8b.tiff");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(&recorder));
    dec.scanFindings();

    try std.testing.expectEqual(@as(usize, 0), recorder.findings.items.len);
}

// The C header spells each verdict and source value by hand. Every named Zig
// value must have its TIFFZ_ constant with the same number, so appending a
// value without its #define fails here.
test "C header defines every finding verdict and source with the Zig value" {
    const allocator = std.testing.allocator;
    const header = try loadFile(allocator, "include/tiffz.h");
    defer allocator.free(header);
    inline for (.{
        .{ tiffz.findings.Verdict, "TIFFZ_VERDICT_", "tiffz_finding_verdict_t" },
        .{ tiffz.findings.SourceDecoder, "TIFFZ_SOURCE_", "tiffz_source_decoder_t" },
    }) |spec| {
        inline for (@typeInfo(spec[0]).@"enum".fields) |field| {
            const upper = comptime blk: {
                var u: [field.name.len]u8 = undefined;
                for (field.name, 0..) |c, i| u[i] = std.ascii.toUpper(c);
                break :blk u;
            };
            const line = std.fmt.comptimePrint("#define {s}{s} (({s}){d})", .{ spec[1], &upper, spec[2], field.value });
            std.testing.expect(std.mem.indexOf(u8, header, line) != null) catch |err| {
                std.debug.print("include/tiffz.h lacks: {s}\n", .{line});
                return err;
            };
        }
    }
}
