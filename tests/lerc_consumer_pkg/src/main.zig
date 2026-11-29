//! Calls the LERC, Zstandard, liblzma and libwebp C ABIs through tiffz's
//! exported artifacts. The extern declarations avoid module imports and
//! headers, so missing symbols fail at link time. Runtime calls reject garbage
//! or satisfy stable API invariants, proving these are callable libraries
//! rather than empty named artifacts; the liblzma and libwebp version checks
//! pin the upstream releases tiffz builds. Silent on success; nonzero exit on
//! any failure.
const std = @import("std");

// Signatures per Lerc_c_api.h (lerc_status = unsigned int).
extern fn lerc_getBlobInfo(
    blob: [*]const u8,
    blob_size: c_uint,
    info_array: [*]c_uint,
    data_range_array: [*]f64,
    info_array_size: c_int,
    data_range_array_size: c_int,
) c_uint;

extern fn lerc_decode(
    blob: [*]const u8,
    blob_size: c_uint,
    n_masks: c_int,
    valid_bytes: ?[*]u8,
    n_dim: c_int,
    n_cols: c_int,
    n_rows: c_int,
    n_bands: c_int,
    data_type: c_uint,
    data: ?*anyopaque,
) c_uint;

const ZstdContext = opaque {};

const ZstdInput = extern struct {
    src: ?*const anyopaque,
    size: usize,
    pos: usize,
};

const ZstdOutput = extern struct {
    dst: ?*anyopaque,
    size: usize,
    pos: usize,
};

extern fn ZSTD_decompress(dst: ?*anyopaque, dst_capacity: usize, src: ?*const anyopaque, compressed_size: usize) usize;
extern fn ZSTD_isError(code: usize) c_uint;
extern fn ZSTD_createDCtx() ?*ZstdContext;
extern fn ZSTD_freeDCtx(dctx: ?*ZstdContext) usize;
extern fn ZSTD_DStreamInSize() usize;
extern fn ZSTD_DStreamOutSize() usize;
extern fn ZSTD_decompressStream(dctx: *ZstdContext, output: *ZstdOutput, input: *ZstdInput) usize;

// Signatures per xz 5.8.3 lzma/base.h, lzma/container.h and lzma/version.h
// (lzma_ret is a C enum).
extern fn lzma_version_number() u32;
extern fn lzma_stream_buffer_decode(
    memlimit: *u64,
    flags: u32,
    allocator: ?*const anyopaque,
    in: [*]const u8,
    in_pos: *usize,
    in_size: usize,
    out: [*]u8,
    out_pos: *usize,
    out_size: usize,
) c_int;
const LZMA_OK: c_int = 0;
const LZMA_FORMAT_ERROR: c_int = 7;
/// xz 5.8.3 stable: major * 10000000 + minor * 10000 + patch * 10 + 2.
const lzma_pinned_version: u32 = 50080032;

// Signatures per libwebp 1.6.0 src/webp/decode.h.
extern fn WebPGetDecoderVersion() c_int;
extern fn WebPGetInfo(data: [*]const u8, data_size: usize, width: ?*c_int, height: ?*c_int) c_int;
/// libwebp 1.6.0: (major << 16) | (minor << 8) | revision.
const webp_pinned_version: c_int = 0x010600;

pub fn main() !void {
    const garbage = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01, 0x02, 0x03 };
    var info: [16]c_uint = undefined;
    var range: [3]f64 = undefined;

    const info_status = lerc_getBlobInfo(&garbage, garbage.len, &info, &range, info.len, range.len);
    if (info_status == 0) return error.LercAcceptedGarbageBlobInfo;

    var out: [16]u8 = undefined;
    const decode_status = lerc_decode(&garbage, garbage.len, 0, null, 1, 2, 2, 1, 0, &out);
    if (decode_status == 0) return error.LercAcceptedGarbageDecode;

    const decompressed = ZSTD_decompress(&out, out.len, &garbage, garbage.len);
    if (ZSTD_isError(decompressed) == 0) return error.ZstdAcceptedGarbageDecompress;

    const dctx = ZSTD_createDCtx() orelse return error.ZstdContextAllocationFailed;
    defer if (ZSTD_freeDCtx(dctx) != 0) @panic("ZSTD_freeDCtx failed");

    if (ZSTD_DStreamInSize() == 0) return error.ZstdInvalidInputBufferSize;
    if (ZSTD_DStreamOutSize() == 0) return error.ZstdInvalidOutputBufferSize;

    var input = ZstdInput{ .src = &garbage, .size = garbage.len, .pos = 0 };
    var output = ZstdOutput{ .dst = &out, .size = out.len, .pos = 0 };
    const streamed = ZSTD_decompressStream(dctx, &output, &input);
    if (ZSTD_isError(streamed) == 0) return error.ZstdAcceptedGarbageStream;

    if (lzma_version_number() != lzma_pinned_version) return error.LzmaNotTheInstanceTiffzPins;
    // A whole 12-byte Stream Header without the .xz magic. Fewer bytes never
    // reach the magic check: the decoder waits for the full header and the
    // buffer API reports the input as truncated (LZMA_DATA_ERROR).
    const not_xz = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF } ** 3;
    var memlimit: u64 = 1 << 20;
    var in_pos: usize = 0;
    var out_pos: usize = 0;
    const lzma_status = lzma_stream_buffer_decode(&memlimit, 0, null, &not_xz, &in_pos, not_xz.len, &out, &out_pos, out.len);
    if (lzma_status == LZMA_OK) return error.LzmaAcceptedGarbageStream;
    if (lzma_status != LZMA_FORMAT_ERROR) return error.LzmaWrongStatusForGarbageStream;

    if (WebPGetDecoderVersion() != webp_pinned_version) return error.WebpNotTheInstanceTiffzPins;
    var width: c_int = 0;
    var height: c_int = 0;
    if (WebPGetInfo(&garbage, garbage.len, &width, &height) != 0) return error.WebpAcceptedGarbageInfo;
}
