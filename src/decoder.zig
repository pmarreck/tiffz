//! The Decoder primitive: random-access TIFF decode engine. All four
//! access patterns (validate / pipeline / random / eager) build on
//! this. See `docs/superpowers/specs/2026-05-04-tiffz-api-design.md`.
//!
//! `open` parses the file header and IFD 0; the rest of the IFD graph is
//! parsed on demand. This file holds the decoder's state and its public
//! surface. The work lives in `src/decoder/`, as free functions over a
//! `*Decoder` that only this package can reach:
//!
//!   ifd_graph.zig       next-IFD chain and tag 330 children, on demand
//!   report.zig          findings, discrepancies and limit sites
//!   dir_rules.zig       directory rules and JPEG segment geometry per IFD
//!   walk.zig            the validation walk over every page and chunk
//!   chunk_geometry.zig  chunk arrays, planes, decoded extents, raster caps
//!   chunk_decode.zig    strip and tile decode, then the Predictor
//!   codecs.zig          Compression dispatch and FillOrder
//!   codec_jpeg.zig      JPEG-in-TIFF, DNG Lossy JPEG and JPEG XL
//!   ojpeg.zig           old-style JPEG (Compression 6), best-effort

const std = @import("std");
const Allocator = std.mem.Allocator;

const parser = @import("tiffz-parser");
const errors = parser.errors;
const Limits = parser.Limits;
const Source = parser.Source;
const header_mod = parser.header;
const Endian = header_mod.Endian;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const findings_mod = @import("findings.zig");
const presence = @import("ifd_presence.zig");
const report = @import("decoder/report.zig");
const ifd_graph = @import("decoder/ifd_graph.zig");
const dir_rules = @import("decoder/dir_rules.zig");
const walk = @import("decoder/walk.zig");
const chunk_decode = @import("decoder/chunk_decode.zig");
const codecs = @import("decoder/codecs.zig");
const ojpeg = @import("decoder/ojpeg.zig");
const finding_capture = @import("decoder/finding_capture.zig");

/// Where a resource cap fired. Offset is a file byte, ifd_index is the
/// directory being entered, and bytes is how many Source bytes had been read.
pub const LimitProgress = struct {
    offset: u64,
    ifd_index: u64,
    bytes: u64,
};

/// How a discrepancy is reported. `known_failure` is reserved for an
/// admitted pattern. This library does not admit patterns; the consumer
/// registry does. A resource cap is not a discrepancy.
pub const ReportClass = enum(i32) {
    warning = 1,
    @"error" = 2,
    known_failure = 3,
};

/// One validation record. The decoded samples are not the result.
/// `offset` is a real file position when known, and is never a
/// fabricated zero. `type_name` is a static error or finding name.
pub const Discrepancy = struct {
    class: ReportClass,
    offset: ?u64,
    type_name: [:0]const u8,
};

pub const Decoder = struct {
    allocator: Allocator,
    source: Source,
    limits: Limits,
    endian: Endian,
    bigtiff: bool,
    /// IFD chain. We populate IFD0 eagerly in open(); siblings are
    /// resolved on demand by ifd().
    ifds: std.ArrayListUnmanaged(Ifd),
    /// File offsets each IFD in `ifds` was parsed from. Parallel to
    /// `ifds.items`. Used for cycle detection: before parsing the
    /// next IFD we check `next_ifd_offset` against this list; a
    /// repeat means the chain loops back on itself (malformed file
    /// defense — TIFF spec doesn't permit cycles).
    ifd_offsets: std.ArrayListUnmanaged(u64),
    /// Parent index for each materialized IFD, parallel to `ifds`.
    /// Null is IFD0. A next-IFD link parents the new page on the page
    /// that pointed at it. A tag 330 link does the same. Walking this
    /// chain decides whether a child offset is an ancestor.
    ifd_parent: std.ArrayListUnmanaged(?usize),
    /// Tag 330 jobs waiting to be parsed. Drained only once the
    /// current next-IFD link is 0, so existing chain indices stay put
    /// and children follow that chain.
    pending_subifds: std.ArrayListUnmanaged(ifd_graph.SubIfdJob) = .empty,
    /// How many IFDs, in walk order, have had their directory rules checked
    /// by the current validation walk; a stop checks the rest.
    rules_checked: usize = 0,
    /// Whether the last validation walk finished (`walkCompleted`).
    walk_completed: bool = false,
    /// True while `checkUnreachedConformance` runs: every record emitted
    /// then carries `MetadataFlags.after_stop`.
    after_stop_pass: bool = false,
    /// True while the walk or the post-stop pass handles an IFD whose
    /// presence check is deferred: its records carry
    /// `MetadataFlags.presence_deferred`.
    presence_deferred_ifd: bool = false,
    /// IFDs whose presence check did not run, in walk order, covering the
    /// post-stop pass (`presenceDeferred`).
    presence_deferred_list: std.ArrayListUnmanaged(presence.DeferredPresence) = .empty,
    pending_subifd_read: usize = 0,
    /// Next materialized IFD whose tag 330 list has not been queued.
    subifd_scan: usize = 0,
    /// Offset of the next-IFD pointer for the last IFD we've parsed
    /// — 0 if we've reached the end of the chain.
    next_ifd_offset: u64,
    /// Optional callback for native and nested findings emitted during decode.
    /// See `src/findings.zig` for the per-finding payload semantics.
    finding_cb: findings_mod.Callback = null,
    finding_userdata: ?*anyopaque = null,
    /// Set while one chunk is decoded into a growing buffer: findings are held
    /// there and delivered once the chunk is done (see finding_capture.zig).
    capture: ?*finding_capture.Capture = null,
    /// One-shot flag for `old_style_lzw_codes` — LZW falls back from
    /// new-style to old-style per strip on malformed streams; surface
    /// the file-level compatibility fact only once.
    lzw_old_style_fired: bool = false,
    /// One-shot warning for bounded, nonconformant final-strip padding.
    final_strip_padding_fired: bool = false,
    /// One-shot warning for an exact-extent LZW stream missing its EOD code.
    lzw_missing_eod_fired: bool = false,
    /// One-shot warning for tile geometry whose chunks use strip tag arrays.
    tiled_via_strip_tags_fired: bool = false,
    /// The decode of the Compression 6 IFD read last (its strips and tiles
    /// are row bands of one decode). Owned by this decoder.
    ojpeg_decode: ?ojpeg.OjpegDecode = null,
    /// Counts Source bytes for max_bytes_visited. Owned by this decoder.
    budget: *parser.source.ByteBudget,
    /// Filled when a LimitExceeded error is returned. Absent otherwise.
    limit_progress: ?LimitProgress = null,
    /// First file discrepancy. An error replaces a warning. A later
    /// error does not replace the first error. Limits never land here.
    discrepancy: ?Discrepancy = null,
    /// File offset of the chunk currently being checked. Null when the
    /// offset array itself could not be read.
    active_chunk_offset: ?u64 = null,
    /// Rows fully decoded before CCITT T.6 EOFB. Absent unless that outcome fired.
    facsimile_rows: ?u32 = null,

    pub fn open(allocator: Allocator, source: Source) errors.Error!Decoder {
        return openWithLimits(allocator, source, .{});
    }

    pub fn openWithLimits(
        allocator: Allocator,
        source: Source,
        limits: Limits,
    ) errors.Error!Decoder {
        return openWithCallback(allocator, source, limits, null, null);
    }

    /// `openWithLimits` with the finding callback installed from the start, so
    /// a record about IFD 0 reaches it even when open fails: an IFD 0 that runs
    /// past the end of the file emits finding 23 here, then open fails
    /// SourceShortRead as before (validate, 2026-11-07).
    pub fn openWithCallback(
        allocator: Allocator,
        source: Source,
        limits: Limits,
        cb: findings_mod.Callback,
        userdata: ?*anyopaque,
    ) errors.Error!Decoder {
        if (limits.max_ifd_depth < 1) return error.LimitExceededIfdDepth;

        const budget = allocator.create(parser.source.ByteBudget) catch return error.OutOfMemory;
        budget.* = .{ .inner = source, .max_bytes = limits.max_bytes_visited };
        errdefer allocator.destroy(budget);
        const metered = budget.source();

        const h = try header_mod.parse(metered);
        const offset_width: ifd_mod.OffsetWidth = if (h.bigtiff) .big else .classic;

        var ifds: std.ArrayListUnmanaged(Ifd) = .empty;
        errdefer ifds.deinit(allocator);

        var ifd_offsets: std.ArrayListUnmanaged(u64) = .empty;
        errdefer ifd_offsets.deinit(allocator);

        var ifd_parent: std.ArrayListUnmanaged(?usize) = .empty;
        errdefer ifd_parent.deinit(allocator);

        var ifd0_extent: ?ifd_mod.ExtentPastEof = null;
        var ifd0 = ifd_mod.parseExtent(allocator, metered, h.endian, h.ifd0_offset, limits, offset_width, &ifd0_extent) catch |err| {
            if (ifd0_extent) |e| report.emitExtentTo(cb, userdata, 0, e);
            return err;
        };
        errdefer ifd0.deinit();
        ifds.append(allocator, ifd0) catch return error.OutOfMemory;
        ifd_offsets.append(allocator, h.ifd0_offset) catch return error.OutOfMemory;
        ifd_parent.append(allocator, null) catch return error.OutOfMemory;

        return .{
            .allocator = allocator,
            .source = metered,
            .budget = budget,
            .limits = limits,
            .endian = h.endian,
            .bigtiff = h.bigtiff,
            .ifds = ifds,
            .ifd_offsets = ifd_offsets,
            .ifd_parent = ifd_parent,
            .next_ifd_offset = ifd0.next_offset,
            .finding_cb = cb,
            .finding_userdata = userdata,
        };
    }

    /// Install a callback for native and nested findings emitted during decode.
    /// `cb` may be null to clear. `userdata` is passed through as-is
    /// to each invocation. Thread safety: the callback fires from
    /// whatever thread calls the decode method that detected the
    /// finding; tiffz itself is single-threaded so the callback
    /// inherits the caller's thread context.
    ///
    /// Call this AFTER `Decoder.open` but BEFORE the first IFD walk
    /// or strip decode to receive all findings. Findings detected at
    /// IFD parse time on IFD 0 fire on the next call to `ifd(0)` or
    /// when `scanFindings()` is invoked explicitly.
    pub fn setFindingCallback(
        self: *Decoder,
        cb: findings_mod.Callback,
        userdata: ?*anyopaque,
    ) void {
        self.finding_cb = cb;
        self.finding_userdata = userdata;
    }

    pub fn deinit(self: *Decoder) void {
        ojpeg.dropOjpegDecode(self);
        for (self.ifds.items) |*i| i.deinit();
        self.ifds.deinit(self.allocator);
        self.ifd_offsets.deinit(self.allocator);
        self.ifd_parent.deinit(self.allocator);
        self.pending_subifds.deinit(self.allocator);
        self.presence_deferred_list.deinit(self.allocator);
        self.allocator.destroy(self.budget);
    }

    pub fn ifdCount(self: *const Decoder) usize {
        return self.ifds.items.len;
    }

    // The rest of the public surface. Each is documented where it is
    // implemented.

    pub const ifd = ifd_graph.ifd;
    pub const scanFindings = report.scanFindings;
    pub const emitStrictValidationFindings = report.emitStrictValidationFindings;
    pub const decodeStrip = chunk_decode.decodeStrip;
    pub const decodeTile = chunk_decode.decodeTile;
    pub const photometricAfterDecode = chunk_decode.photometricAfterDecode;
    pub const validateAllStripsAndTiles = walk.validateAllStripsAndTiles;
    pub const walkCompleted = walk.walkCompleted;
    pub const presenceDeferred = dir_rules.presenceDeferred;
    pub const ojpeg_payload_len = ojpeg.ojpeg_payload_len;
    pub const supported_compressions = codecs.supported_compressions;
    pub const compressionSupported = codecs.compressionSupported;
    pub const FillOrderHandling = codecs.FillOrderHandling;
    pub const fillOrderHandling = codecs.fillOrderHandling;
};

// ---- tests ----

test {
    _ = @import("decoder/finding_capture.zig");
    _ = @import("decoder/chunk_extent.zig");
    _ = @import("decoder/ifd_scalars.zig");
    _ = @import("decoder/decode_test.zig");
    _ = @import("decoder/subifd_test.zig");
    _ = @import("decoder/retry_test.zig");
    _ = @import("decoder/ojpeg_test.zig");
    _ = @import("decoder/walk_test.zig");
    _ = @import("decoder/sony_known_defect_test.zig");
    _ = @import("decoder/nested_severity_test.zig");
}
