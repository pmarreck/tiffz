//! Byte extents of one decoded strip or tile: the logical sample grid, the
//! padding TIFF tolerates past it, chroma-subsampled YCbCr storage, and the
//! rows one strip contributes. Split from decoder.zig (no behavior change).

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const lzwz = @import("lzwz");

/// Divide a non-zero TIFF dimension, rounding up without an overflow-prone
/// `(numerator + denominator - 1)` intermediate.
pub fn ceilDivU32(numerator: u32, denominator: u32) errors.Error!u32 {
    if (denominator == 0) return error.Malformed;
    return numerator / denominator + @intFromBool(numerator % denominator != 0);
}

/// One decoded strip/tile's permitted byte extent. `min` covers every logical
/// (in-image) sample the directory declares; `max` additionally permits
/// bounded trailing padding (e.g. a final strip padded up to a full
/// RowsPerStrip). `warn_if_above_min` distinguishes tolerated nonconformance
/// from spec-defined subsampled extents.
pub const ExpectedExtent = struct {
    min: usize,
    max: usize,
    warn_if_above_min: bool = false,
};

/// Bound a strip between its logical rows and the stored padding TIFF allows.
/// A short final strip may reach one full RowsPerStrip chunk. A complete
/// chunk may carry one further row of trailing bytes: StripByteCounts is
/// the stored length, and the sample grid stays `min`. Bytes past that row
/// stay Malformed.
pub fn boundedFinalStripExtent(
    bytes_per_row: usize,
    logical_rows: usize,
    full_rows: usize,
    max_bytes: usize,
) errors.Error!ExpectedExtent {
    if (logical_rows > full_rows) return error.Malformed;
    const min = try checkedMul(bytes_per_row, logical_rows);
    const full = try checkedMul(bytes_per_row, full_rows);
    if (logical_rows == full_rows) {
        if (full_rows == std.math.maxInt(usize)) return error.Malformed;
        const max = try checkedMul(bytes_per_row, full_rows + 1);
        if (max > max_bytes) return error.LimitExceededDecompressedStripBytes;
        return .{ .min = min, .max = max, .warn_if_above_min = true };
    }
    if (full > max_bytes) return error.LimitExceededDecompressedStripBytes;
    return .{
        .min = min,
        .max = full,
        .warn_if_above_min = true,
    };
}

/// Classify a missing LZW end marker over the complete bounded extent set.
/// A clean EOF at neither exact bound returns null; entropy errors remain
/// errors so an adapter cannot turn malformed data into a warning.
pub fn compatibleLzwExtent(
    profile: lzwz.Profile,
    src: []const u8,
    ext: ExpectedExtent,
) lzwz.DecodeError!?usize {
    const candidates = [_]usize{ ext.min, ext.max };
    for (candidates, 0..) |expected, index| {
        if (index == 1 and ext.max == ext.min) continue;
        const result = lzwz.decodeExactExtentAllowMissingEnd(profile, src, expected) catch |err| switch (err) {
            error.DecodedLengthMismatch => continue,
            else => return err,
        };
        if (result.end_status != .clean_eof_without_end) return error.MalformedCode;
        return expected;
    }
    return null;
}

/// Ceiling division for usize. Denominators here are subsample factors
/// (1/2/4), always nonzero.
pub fn ceilDivUsize(numerator: usize, denominator: usize) usize {
    return numerator / denominator + @intFromBool(numerator % denominator != 0);
}

/// TIFF 6.0 §21 chunky YCbCr chroma-subsampling storage extent for one chunk.
/// A data unit packs `sub_h × sub_v` luma samples + one Cb + one Cr, each
/// `sample_bytes` wide, so one unit = (sub_h·sub_v + 2)·sample_bytes bytes and
/// `blocks_across = ceil(width / sub_h)` units span a block row. The vertical
/// direction may be padded: a chunk carries at least `ceil(logical_rows /
/// sub_v)` block rows (`min`) and at most `ceil(full_rows / sub_v)` (`max`, the
/// encoder padding the final strip up to RowsPerStrip). libtiff's
/// TIFFVStripSize/TIFFStripSize yield exactly these bounds — verified against
/// ycbcr-cat.tif whose last strip requires 2250 but stores 3750.
pub fn subsampledYCbCrExtent(
    width: usize,
    logical_rows: usize,
    full_rows: usize,
    sub_h: usize,
    sub_v: usize,
    sample_bytes: usize,
    max_bytes: usize,
) errors.Error!ExpectedExtent {
    const blocks_across = ceilDivUsize(width, sub_h);
    const unit_bytes = try checkedMul(sub_h * sub_v + 2, sample_bytes);
    const req_block_rows = ceilDivUsize(logical_rows, sub_v);
    const pad_block_rows = ceilDivUsize(full_rows, sub_v);
    const min = try checkedMul(try checkedMul(blocks_across, req_block_rows), unit_bytes);
    const max = try checkedMul(try checkedMul(blocks_across, pad_block_rows), unit_bytes);
    if (max > max_bytes) return error.LimitExceededDecompressedStripBytes;
    return .{ .min = min, .max = max };
}

/// Multiply layout quantities only after proving the product fits the native
/// address size, preventing malformed dimensions from wrapping into a small
/// expected output extent.
pub fn checkedMul(a: usize, b: usize) errors.Error!usize {
    if (a != 0 and b > std.math.maxInt(usize) / a) return error.Malformed;
    return a * b;
}

/// Scan-lines contributed by one strip, correct for both PlanarConfiguration
/// values. For planar=separate, StripOffsets spans every sample plane
/// (total strips = ceil(length/rps) × SamplesPerPixel), so a raw
/// `length - strip_index*rps` runs off the end of the image on the 2nd+ plane —
/// a u32 underflow (the ReleaseSafe-only crasher Einstein caught 2026-07-29;
/// under ReleaseFast it wrapped huge and the very next @min clamp masked it into
/// the right answer by accident). Reducing the index into its own plane band via
/// `strip_index % strips_per_plane` fixes it; for chunky, strips_per_plane ==
/// total strips so the modulo is a no-op. The plane count is `ceil(length/rps)`
/// via division, not `length + rps - 1`, which wraps when both are near u32 max
/// and then divides by zero. rps==0 / length==0 yield 0 rows.
pub fn stripRowSpan(length: u32, rps: u32, strip_index: u32) u32 {
    if (rps == 0 or length == 0) return 0;
    // ceil(length / rps) without `length + rps - 1`, which wraps at u32 max
    // and then divides by zero.
    const strips_per_plane = length / rps + @intFromBool(length % rps != 0);
    const band = strip_index % strips_per_plane;
    const remaining_rows = length - band * rps; // > 0: band*rps < length by ceil
    return @min(rps, remaining_rows);
}

test "stripRowSpan: u32-max length and rows-per-strip stay one full band" {
    // Independent of the implementation's old `length + rps - 1` sum,
    // which wraps to 0 at this corner and then divides by zero.
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), stripRowSpan(0xFFFFFFFF, 0xFFFFFFFF, 0));
    // ceil(max / (max-1)) is 2 bands: a full rows-per-strip, then the 1-row remainder.
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFE), stripRowSpan(0xFFFFFFFF, 0xFFFFFFFE, 0));
    try std.testing.expectEqual(@as(u32, 1), stripRowSpan(0xFFFFFFFF, 0xFFFFFFFE, 1));
}

test "subsampledYCbCrExtent: interior 2:2 strip is exact (min == max)" {
    // width 250, H=2 -> 125 blocks; unit=(2*2+2)=6B; 10 rows, V=2 -> 5 block rows.
    // 125*5*6 = 3750, both bounds (full strip, no padding slack).
    const ext = try subsampledYCbCrExtent(250, 10, 10, 2, 2, 1, 1 << 30);
    try std.testing.expectEqual(@as(usize, 3750), ext.min);
    try std.testing.expectEqual(@as(usize, 3750), ext.max);
}

test "subsampledYCbCrExtent: final 2:2 strip permits pad from required to full" {
    // ycbcr-cat.tif last strip: 5 logical rows in a RowsPerStrip=10 strip.
    // required = 125*ceil(5/2)*6 = 125*3*6 = 2250 (libtiff TIFFVStripSize).
    // padded   = 125*ceil(10/2)*6 = 125*5*6 = 3750 (libtiff TIFFStripSize).
    const ext = try subsampledYCbCrExtent(250, 5, 10, 2, 2, 1, 1 << 30);
    try std.testing.expectEqual(@as(usize, 2250), ext.min);
    try std.testing.expectEqual(@as(usize, 3750), ext.max);
}

test "subsampledYCbCrExtent: horizontal-only 2:1 with odd width rounds blocks up" {
    // width 251, H=2 -> ceil(251/2)=126 blocks; unit=(2*1+2)=4B; V=1 -> 8 block rows.
    // 126*8*4 = 4032, exact.
    const ext = try subsampledYCbCrExtent(251, 8, 8, 2, 1, 1, 1 << 30);
    try std.testing.expectEqual(@as(usize, 4032), ext.min);
    try std.testing.expectEqual(@as(usize, 4032), ext.max);
}

test "subsampledYCbCrExtent: vertical-only 1:2 final strip pads vertically" {
    // width 100, H=1 -> 100 blocks; unit=(1*2+2)=4B; logical 5 rows -> ceil(5/2)=3,
    // full 8 rows -> ceil(8/2)=4. min=100*3*4=1200, max=100*4*4=1600.
    const ext = try subsampledYCbCrExtent(100, 5, 8, 1, 2, 1, 1 << 30);
    try std.testing.expectEqual(@as(usize, 1200), ext.min);
    try std.testing.expectEqual(@as(usize, 1600), ext.max);
}

test "complete strip tolerates at most one trailing row past the sample grid" {
    // RowsPerStrip equals the image, so the sample grid has no short-strip
    // slack. TIFF 6.0 records StripByteCounts as the stored length. Up to
    // one extra row of trailing bytes is padding. One byte past that row
    // is still a damaged extent.
    const ext = try boundedFinalStripExtent(2, 2, 2, 64 * 1024);
    try std.testing.expectEqual(@as(usize, 4), ext.min);
    try std.testing.expectEqual(@as(usize, 6), ext.max);
    try std.testing.expect(ext.warn_if_above_min);

    const members = [_]struct { written: usize, accepted: bool, warns: bool }{
        .{ .written = 3, .accepted = false, .warns = false },
        .{ .written = 4, .accepted = true, .warns = false },
        .{ .written = 5, .accepted = true, .warns = true },
        .{ .written = 6, .accepted = true, .warns = true },
        .{ .written = 7, .accepted = false, .warns = false },
    };
    for (members) |member| {
        const accepted = member.written >= ext.min and member.written <= ext.max;
        try std.testing.expectEqual(member.accepted, accepted);
        try std.testing.expectEqual(member.warns, accepted and member.written > ext.min);
    }
}


test "boundedFinalStripExtent classifies logical exact padded and beyond-max lengths" {
    const ext = try boundedFinalStripExtent(500, 4, 16, 64 * 1024);
    try std.testing.expectEqual(@as(usize, 2000), ext.min);
    try std.testing.expectEqual(@as(usize, 8000), ext.max);
    try std.testing.expect(ext.warn_if_above_min);

    const members = [_]struct { written: usize, accepted: bool, warns: bool }{
        .{ .written = 1999, .accepted = false, .warns = false },
        .{ .written = 2000, .accepted = true, .warns = false },
        .{ .written = 2001, .accepted = true, .warns = true },
        .{ .written = 8000, .accepted = true, .warns = true },
        .{ .written = 8001, .accepted = false, .warns = false },
    };
    for (members) |member| {
        const accepted = member.written >= ext.min and member.written <= ext.max;
        try std.testing.expectEqual(member.accepted, accepted);
        try std.testing.expectEqual(member.warns, accepted and member.written > ext.min);
    }
}

test "subsampledYCbCrExtent: 4:4 subsampling with odd small dims" {
    // width 10, H=4 -> ceil(10/4)=3 blocks; unit=(4*4+2)=18B; logical 10 rows ->
    // ceil(10/4)=3, full 16 rows -> ceil(16/4)=4. min=3*3*18=162, max=3*4*18=216.
    const ext = try subsampledYCbCrExtent(10, 10, 16, 4, 4, 1, 1 << 30);
    try std.testing.expectEqual(@as(usize, 162), ext.min);
    try std.testing.expectEqual(@as(usize, 216), ext.max);
}

test "subsampledYCbCrExtent: exceeding the decompressed-byte limit errors" {
    try std.testing.expectError(
        error.LimitExceededDecompressedStripBytes,
        subsampledYCbCrExtent(1_000_000, 1_000_000, 1_000_000, 2, 2, 1, 1000),
    );
}

test "stripRowSpan: classifier over chunky/separate × single/multi-strip × short-last band" {
    // Hand-derived oracle (MFIC — independent of the implementation formula).
    // Bites in BOTH build modes: several separate-plane cases below produce a
    // WRONG this_rows under the pre-fix `length - strip_index*rps` even under
    // ReleaseFast (not merely a ReleaseSafe panic), because the @min clamp does
    // not always mask the wrap back to the correct answer.
    const S = struct {
        len: u32,
        rps: u32,
        idx: u32,
        want: u32,
    };
    const cases = [_]S{
        // chunky single strip: one full strip.
        .{ .len = 16, .rps = 16, .idx = 0, .want = 16 },
        // chunky multi-strip, length divisible by rps.
        .{ .len = 32, .rps = 16, .idx = 0, .want = 16 },
        .{ .len = 32, .rps = 16, .idx = 1, .want = 16 },
        // chunky multi-strip, short final band (length % rps != 0).
        .{ .len = 20, .rps = 16, .idx = 0, .want = 16 },
        .{ .len = 20, .rps = 16, .idx = 1, .want = 4 },
        // planar=separate, 3 planes × 2 strips/plane over length=20, rps=16.
        // strips_per_plane = ceil(20/16) = 2, total StripOffsets = 6.
        // The odd indices on the 2nd/3rd plane are the killers: pre-fix they
        // underflow (idx 3,5) and clamp to a wrong 16 instead of 4.
        .{ .len = 20, .rps = 16, .idx = 2, .want = 16 }, // plane1 band0
        .{ .len = 20, .rps = 16, .idx = 3, .want = 4 }, // plane1 band1  (pre-fix: 16, WRONG)
        .{ .len = 20, .rps = 16, .idx = 4, .want = 16 }, // plane2 band0
        .{ .len = 20, .rps = 16, .idx = 5, .want = 4 }, // plane2 band1  (pre-fix: 16, WRONG)
        // degenerate guards: no divide-by-zero, yields 0 rows.
        .{ .len = 16, .rps = 0, .idx = 0, .want = 0 },
        .{ .len = 0, .rps = 16, .idx = 5, .want = 0 },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.want, stripRowSpan(c.len, c.rps, c.idx));
    }
}
