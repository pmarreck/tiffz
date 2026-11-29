//! IFD chain cycles, photometricAfterDecode, CMYK and ICCLab expansion, and LZW strip edges.
//! Part of tests/fixture_test.zig; shared helpers live in common/.

const std = @import("std");
const tiffz = @import("tiffz");
const loadFile = @import("common/io.zig").loadFile;


// quad-lzw.tif: deferred. Triggers ImageMagick's "Old-style LZW codes,
// convert file" warning. Both my new-style (MSB-first + early-change)
// and old-style (LSB-first + late-change) decode paths return Malformed
// on this file. Likely needs an additional variant combination or a
// libtiff-style pre-decode header sniff (the LZWFixupTags path in
// tif_lzw.c) to pick the right combo. Deferred to a follow-up; bali
// + strike's other-issue prove the basic LZW path works.
//
// strike.tif: deferred. Has ExtraSamples=1 (assoc-alpha = pre-multiplied
// alpha per TIFF 6.0 §18). My LZW decode produces the literal stored
// bytes (e.g. R = 0x80 × A = 0x02 / 255 ≈ 0x01); ImageMagick's RGBA:
// output un-pre-multiplies (so R = 0x80 stays 0x80). Need un-pre-multiply
// step keyed on ExtraSamples tag. Deferred to M9 (Pro photometrics)
// where assoc/unassoc alpha lands properly.

// ── #H: IFD chain cycle detection ─────────────────────────────────
//
// Adversarial TIFF: IFD0's next_ifd_offset points back to itself.
// Currently the decoder walks the same IFD up to max_ifds (1024)
// times before failing with LimitExceededIfdCount. With cycle
// detection it should fail immediately with IfdChainCycle the
// moment a previously-seen offset reappears in the chain.

test "ifd chain cycle: self-loop fails with IfdChainCycle not LimitExceededIfdCount" {
    const allocator = std.testing.allocator;

    // Minimal classic TIFF, little-endian, IFD0 at offset 8,
    // entry_count = 0, next_ifd_offset = 8 (back to itself).
    const cyclic = [_]u8{
        'I', 'I',             // little-endian magic
        0x2A, 0x00,           // TIFF version 42
        0x08, 0x00, 0x00, 0x00, // IFD0 offset = 8
        0x00, 0x00,           // entry_count = 0
        0x08, 0x00, 0x00, 0x00, // next_ifd_offset = 8 (CYCLE)
    };

    var handle = tiffz.source.BufferHandle.init(&cyclic);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    // Reach for IFD index 1 — forces the walker to follow the
    // cycle. With cycle detection, this fires IfdChainCycle on
    // first reappearance. Without it, max_ifds is hit after 1024
    // redundant parses.
    const result = dec.ifd(1);
    try std.testing.expectError(error.IfdChainCycle, result);
}

// ── #C: photometricAfterDecode public-API getter ─────────────────
//
// JPEG-in-TIFF case: jpegz silently converts YCbCr→RGB internally
// (matching libjpeg-turbo default). The IFD photometric tag says
// YCbCr but the bytes returned from decodeStrip are RGB-ordered.
// Without an API to surface this, callers either get wrong colors
// or have to know about the quirk and hardcode the override. The
// new Decoder.photometricAfterDecode(ifd_index) returns the
// effective photometric the caller should pass to expansion.

test "photometricAfterDecode: Compression=7 + YCbCr returns RGB override" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/jpeg/ycbcr_jpeg.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const effective = try dec.photometricAfterDecode(0);
    try std.testing.expectEqual(tiffz.tags.photometric_rgb, effective);
}

test "photometricAfterDecode: non-JPEG passes IFD photometric through unchanged" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/uncompressed/rgb-3c-8b.tiff");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const effective = try dec.photometricAfterDecode(0);
    try std.testing.expectEqual(tiffz.tags.photometric_rgb, effective);
}

test "photometricAfterDecode: PackBits MinIsWhite returns MinIsWhite" {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, "tests/fixtures/packbits/cramps.tif");
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();

    const effective = try dec.photometricAfterDecode(0);
    try std.testing.expectEqual(tiffz.tags.photometric_white_is_zero, effective);
}

// ── #2: True u16 CMYK composition ─────────────────────────────────
//
// Current path downscales each u16 channel to u8 before subtractive
// composition: `(255-C)*(255-K)/255`. True u16 path keeps the full
// precision: `(65535-C)*(65535-K)/65535` and downscales the final
// RGB to u8 at the end. For values where the high byte of K is N
// but K (as u16) has lower-byte contribution, the two paths differ
// by 1 LSB.
//
// Test case: 1 pixel, C=K=0x8000, M=Y=0.
//   u8-first: sampleU8(0x8000)=128. R = (255-128)*(255-128)/255 = 63
//   true u16: (65535-32768)*(65535-32768)/65535 = 16383
//             downscale: (16383*255+32767)/65535 = 64
// → assert R=64 (the spec-precise answer). Test fails under the
// current u8-first path (which returns 63); passes after the fix.
// G and B are unaffected (M=Y=0 means the C channel quirk doesn'''t apply).

test "expandCmyk u16: high-precision composition diverges by 1 LSB from u8-first" {
    const allocator = std.testing.allocator;

    // One pixel of 16-bit CMYK, little-endian: C=0x8000, M=0, Y=0, K=0x8000.
    const src = [_]u8{
        0x00, 0x80, // C=0x8000
        0x00, 0x00, // M=0
        0x00, 0x00, // Y=0
        0x00, 0x80, // K=0x8000
    };

    var dest: [4]u8 = .{ 0xAA, 0xAA, 0xAA, 0xAA };

    const fmt: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_separated_cmyk,
        .bits_per_sample = 16,
        .samples_per_pixel = 4,
        .width = 1,
        .colormap = null,
        .endian = .little,
    };

    try tiffz.photometrics.expandRowsToRgba(&src, 1, fmt, &dest);
    _ = allocator;

    // u8-first path (current): R=63, G=127, B=127. Asserts true-u16: R=64.
    try std.testing.expectEqual(@as(u8, 64), dest[0]); // R (diverges)
    try std.testing.expectEqual(@as(u8, 127), dest[1]); // G (M=0 → no divergence)
    try std.testing.expectEqual(@as(u8, 127), dest[2]); // B (Y=0 → no divergence)
    try std.testing.expectEqual(@as(u8, 0xFF), dest[3]); // A (opaque, no extra sample)
}

test "expandCmyk u8: 8-bit input behavior unchanged after u16 fix" {
    const allocator = std.testing.allocator;
    _ = allocator;

    // One pixel: C=0, M=0, Y=0, K=128 (matches the u16 sample's
    // sampleU8(0x8000)=127 quantization, but the u8 input is exact).
    const src = [_]u8{ 0, 0, 0, 128 };
    var dest: [4]u8 = .{ 0xAA, 0xAA, 0xAA, 0xAA };

    const fmt: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_separated_cmyk,
        .bits_per_sample = 8,
        .samples_per_pixel = 4,
        .width = 1,
        .colormap = null,
        .endian = .little,
    };

    try tiffz.photometrics.expandRowsToRgba(&src, 1, fmt, &dest);

    // u8 path: (255-0)*(255-128)/255 = 255*127/255 = 127 (with +127 rounding)
    // → 32512/255 = 127. Path unchanged by u16 fix.
    try std.testing.expectEqual(@as(u8, 127), dest[0]);
    try std.testing.expectEqual(@as(u8, 127), dest[1]);
    try std.testing.expectEqual(@as(u8, 127), dest[2]);
}

// ── #4: photometric=9 (ICCLab) — TIFF Tech Note 3 variant ────────
//
// CIELAB (photometric=8): a/b stored as signed two's-complement bytes
//   (-128..127 maps to L*a*b* a/b in roughly -127..127 spec range).
// ICCLab  (photometric=9): a/b stored as UNSIGNED bytes with bias 128
//   (so a_star = a_byte - 128). Same L* encoding either way.
//
// For an achromatic mid-gray pixel:
//   CIELAB encoding: a_byte=0, b_byte=0 → a_star=0, b_star=0
//   ICCLab encoding: a_byte=128, b_byte=128 → a_star=0, b_star=0
// Both should produce the same RGB. The dispatch needs to switch on
// fmt.photometric or the result differs by ~100 LSBs in each channel.

test "expandIccLab photometric=9 mid-gray matches photometric=8 mid-gray" {
    const allocator = std.testing.allocator;
    _ = allocator;

    // Mid-gray pixel encoded both ways.
    const src_cielab = [_]u8{ 128, 0, 0 }; // L=50%, a=0, b=0 (signed)
    const src_icclab = [_]u8{ 128, 128, 128 }; // L=50%, a=0, b=0 (biased)

    var dest_cielab: [4]u8 = .{ 0, 0, 0, 0 };
    var dest_icclab: [4]u8 = .{ 0, 0, 0, 0 };

    const fmt_cielab: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_cielab,
        .bits_per_sample = 8,
        .samples_per_pixel = 3,
        .width = 1,
        .colormap = null,
    };
    const fmt_icclab: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_icclab,
        .bits_per_sample = 8,
        .samples_per_pixel = 3,
        .width = 1,
        .colormap = null,
    };

    try tiffz.photometrics.expandRowsToRgba(&src_cielab, 1, fmt_cielab, &dest_cielab);
    try tiffz.photometrics.expandRowsToRgba(&src_icclab, 1, fmt_icclab, &dest_icclab);

    try std.testing.expectEqual(dest_cielab[0], dest_icclab[0]); // R
    try std.testing.expectEqual(dest_cielab[1], dest_icclab[1]); // G
    try std.testing.expectEqual(dest_cielab[2], dest_icclab[2]); // B
}

test "expandIccLab photometric=9 max-positive-a encodes a*=127 (red shift)" {
    const allocator = std.testing.allocator;
    _ = allocator;

    // ICCLab a=255 → a_star = 255-128 = 127 (max positive a → red shift)
    const src = [_]u8{ 128, 255, 128 }; // L=50%, a=+127, b=0
    var dest: [4]u8 = .{ 0, 0, 0, 0 };

    const fmt: tiffz.photometrics.PixelFormat = .{
        .photometric = tiffz.tags.photometric_icclab,
        .bits_per_sample = 8,
        .samples_per_pixel = 3,
        .width = 1,
        .colormap = null,
    };

    try tiffz.photometrics.expandRowsToRgba(&src, 1, fmt, &dest);
    // Strong red shift: R should be substantially higher than G and B.
    try std.testing.expect(dest[0] > dest[1]);
    try std.testing.expect(dest[0] > dest[2]);
}

// The 1-bit LZW route must stay in the general TIFF decoder. Validate used
// to carry a duplicate TIFF parser/decoder solely for this case; this compact
// TIFF proves `Decoder.decodeStrip` handles a packed bilevel LZW strip before
// that fallback is removed.
test "Decoder decodes inline 1-bit LZW strip through the general path" {
    // Little-endian classic TIFF: 8×1, 1-bit MinisBlack, LZW, one strip.
    // Payload codes are CLEAR(256), literal 0xAA, EOD(257), MSB-packed.
    const bytes = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0,
        8, 0,
        // ImageWidth = 8
        0x00, 0x01, 0x04, 0x00, 1, 0, 0, 0, 8, 0, 0, 0,
        // ImageLength = 1
        0x01, 0x01, 0x04, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        // BitsPerSample = 1
        0x02, 0x01, 0x03, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        // Compression = LZW (5)
        0x03, 0x01, 0x03, 0x00, 1, 0, 0, 0, 5, 0, 0, 0,
        // PhotometricInterpretation = MinisBlack (1)
        0x06, 0x01, 0x03, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        // StripOffsets = 110 (after this IFD)
        0x11, 0x01, 0x04, 0x00, 1, 0, 0, 0, 110, 0, 0, 0,
        // RowsPerStrip = 1
        0x16, 0x01, 0x04, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        // StripByteCounts = 4
        0x17, 0x01, 0x04, 0x00, 1, 0, 0, 0, 4, 0, 0, 0,
        0, 0, 0, 0, // no next IFD
        0x80, 0x2A, 0xA0, 0x20,
    };

    var handle = tiffz.source.BufferHandle.init(&bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(std.testing.allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(std.testing.allocator);
    defer workspace.deinit();
    var decoded: [1]u8 = undefined;

    const written = try dec.decodeStrip(0, 0, &decoded, &workspace);
    try std.testing.expectEqual(@as(usize, 1), written);
    try std.testing.expectEqual(@as(u8, 0xAA), decoded[0]);
}

test "Decoder maps an LZW strip without EOD to SourceTooShort" {
    // Same valid 8×1 bilevel directory as the positive integration fixture,
    // but CLEAR + literal 0xAA reaches physical EOF without TIFF's required
    // EOD code. This locks the tiffz adapter's mapping to its public error
    // vocabulary while the shared lzwz core owns the actual LZW state machine.
    const bytes = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0,
        8, 0,
        0x00, 0x01, 0x04, 0x00, 1, 0, 0, 0, 8, 0, 0, 0,
        0x01, 0x01, 0x04, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        0x02, 0x01, 0x03, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        0x03, 0x01, 0x03, 0x00, 1, 0, 0, 0, 5, 0, 0, 0,
        0x06, 0x01, 0x03, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        0x11, 0x01, 0x04, 0x00, 1, 0, 0, 0, 110, 0, 0, 0,
        0x16, 0x01, 0x04, 0x00, 1, 0, 0, 0, 1, 0, 0, 0,
        0x17, 0x01, 0x04, 0x00, 1, 0, 0, 0, 3, 0, 0, 0,
        0, 0, 0, 0,
        // CLEAR(256), literal 0xAA, no EOD(257).
        0x80, 0x2A, 0x80,
    };

    var handle = tiffz.source.BufferHandle.init(&bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(std.testing.allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(std.testing.allocator);
    defer workspace.deinit();
    var decoded: [1]u8 = undefined;

    try std.testing.expectError(error.SourceTooShort, dec.decodeStrip(0, 0, &decoded, &workspace));
}
