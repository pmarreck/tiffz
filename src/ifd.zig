//! IFD (Image File Directory) parser.
//!
//! Per TIFF 6.0 §2 (sections 1-3), classic TIFF:
//!
//!   IFD = [u16 entry_count] [Entry × N] [u32 next_ifd_offset]
//!   Entry = [u16 tag] [u16 type] [u32 count] [u32 value_or_offset]
//!
//! The 4-byte value_or_offset slot holds the value inline if the
//! total value size (count × bytes-per-element) is ≤ 4; otherwise
//! it's an offset into the file where the values live.
//!
//! BigTIFF widens the wire format:
//!
//!   IFD = [u64 entry_count] [Entry × N] [u64 next_ifd_offset]
//!   Entry = [u16 tag] [u16 type] [u64 count] [u64 value_or_offset]
//!
//! The 8-byte value_or_offset slot raises the inline-fit cap to 8.
//! parse() takes an `OffsetWidth` discriminator and normalizes both
//! variants into the unified Entry shape (u64 count, [8]u8 slot).

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const Limits = @import("limits.zig").Limits;
const Source = @import("source.zig").Source;
const header_mod = @import("header.zig");
const Endian = header_mod.Endian;
const tags = @import("tags.zig");

/// TIFF tag-value type codes per §2 + TIFF 6.0 Table 2 + BigTIFF
/// extensions (LONG8/SLONG8/IFD8 added 2002).
pub const FieldType = enum(u16) {
    byte = 1,
    ascii = 2,
    short = 3,
    long = 4,
    rational = 5,
    sbyte = 6,
    undefined = 7,
    sshort = 8,
    slong = 9,
    srational = 10,
    float = 11,
    double = 12,
    /// 8-byte unsigned integer. BigTIFF-only by spec; some classic
    /// TIFF writers emit it too (libtiff with BigTIFF flag).
    long8 = 16,
    /// 8-byte signed integer.
    slong8 = 17,
    /// 8-byte IFD offset (BigTIFF analogue of TIFF Tech Note 1's IFD = 13).
    ifd8 = 18,
    /// Anything outside the known set — we surface it but don't synthesize values.
    unknown = 0,

    pub fn fromU16(v: u16) FieldType {
        return switch (v) {
            1 => .byte,
            2 => .ascii,
            3 => .short,
            4 => .long,
            5 => .rational,
            6 => .sbyte,
            7 => .undefined,
            8 => .sshort,
            9 => .slong,
            10 => .srational,
            11 => .float,
            12 => .double,
            16 => .long8,
            17 => .slong8,
            18 => .ifd8,
            else => .unknown,
        };
    }

    /// Bytes per element for this field type. Returns 0 for unknown.
    pub fn elementBytes(self: FieldType) u8 {
        return switch (self) {
            .byte, .ascii, .sbyte, .undefined => 1,
            .short, .sshort => 2,
            .long, .slong, .float => 4,
            .rational, .srational, .double, .long8, .slong8, .ifd8 => 8,
            .unknown => 0,
        };
    }
};

/// Whether IFD offsets/counts in this file are 32-bit (classic TIFF)
/// or 64-bit (BigTIFF). Threads through the parser + readEntryValue
/// because the inline-fit slot width (4 vs 8 bytes) and out-of-line
/// pointer width follow from it.
pub const OffsetWidth = enum {
    classic,
    big,

    pub fn inlineCap(self: OffsetWidth) usize {
        return switch (self) {
            .classic => 4,
            .big => 8,
        };
    }

    pub fn pointerBytes(self: OffsetWidth) usize {
        return switch (self) {
            .classic => 4,
            .big => 8,
        };
    }
};

/// A single IFD entry — one row of the directory.
///
/// Storage shape is uniform across classic TIFF and BigTIFF: `count`
/// is widened to u64 (classic u32 zero-extends), and the inline value
/// slot is 8 bytes (classic uses only the low 4, zero-padded). The
/// per-entry overhead delta is negligible (~80 bytes per IFD) and the
/// uniform shape eliminates a sum-type ripple through every consumer.
pub const Entry = struct {
    tag: u16,
    field_type: FieldType,
    /// The type code as stored, so a code `FieldType` folds to `.unknown`
    /// (13 to 15) can still be reported exactly.
    raw_type: u16,
    count: u64,
    /// Raw value/offset slot, in file byte order. Width is 8 bytes for
    /// BigTIFF; classic TIFF zero-fills bytes 4-7. Resolve via
    /// `readEntryValue` (handles inline-vs-offset and reads from the
    /// Source if needed).
    raw_value_or_offset: [8]u8,
};

pub const Ifd = struct {
    entries: []Entry,
    /// Offset of the next IFD in the chain, or 0 for the last IFD.
    next_offset: u64,
    /// Source offset width (4 bytes for classic TIFF, 8 for BigTIFF).
    /// Threaded through so consumers know the inline-fit cap.
    offset_width: OffsetWidth,
    allocator: Allocator,
    /// Eagerly-cached out-of-line value bytes, one slot per entry.
    /// Slot `i` corresponds to `entries[i]`: null when the value
    /// fits inline (already in `raw_value_or_offset`), allocated
    /// owned bytes when the value lives out of line and was loaded
    /// at parse time.
    ///
    /// Why eager: after Ifd parse the decoder may walk strips in any
    /// order (random-access strip decode) or re-read scalar tags as
    /// it dispatches codecs. With a streaming Source the sliding
    /// cache would have to span the entire file otherwise. Loading
    /// out-of-line values once up front lets the streaming Source's
    /// cache stay small (just the strip-data window) — at the cost
    /// of `Σ entryValueBytes` of allocator overhead per IFD, bounded
    /// by `limits.max_tag_value_bytes` × entry count.
    cached_values: []?[]u8,

    pub fn deinit(self: *Ifd) void {
        for (self.cached_values) |maybe_buf| {
            if (maybe_buf) |buf| self.allocator.free(buf);
        }
        self.allocator.free(self.cached_values);
        self.allocator.free(self.entries);
    }

    /// Look up an entry by tag number. Returns null if not present.
    /// Linear scan — IFDs are small (typically 10-50 entries).
    pub fn get(self: *const Ifd, tag: u16) ?*const Entry {
        for (self.entries) |*e| {
            if (e.tag == tag) return e;
        }
        return null;
    }

    /// Find the entry index for a tag. Used by the cache accessor.
    fn indexOf(self: *const Ifd, tag: u16) ?usize {
        for (self.entries, 0..) |e, i| {
            if (e.tag == tag) return i;
        }
        return null;
    }

    /// Return the eagerly-cached out-of-line value bytes for `tag` if
    /// the IFD parser populated them; null otherwise (inline-fit
    /// values and missing tags both return null).
    pub fn cachedValueBytes(self: *const Ifd, tag: u16) ?[]const u8 {
        const idx = self.indexOf(tag) orelse return null;
        return if (self.cached_values[idx]) |b| b else null;
    }

    /// Read element `index` of an array-typed tag as a u64. Checks the
    /// eager out-of-line cache first; falls back to inline-slot reads
    /// for inline-fit values, and to a single-element Source pread
    /// only when the value is out-of-line but somehow wasn't cached
    /// (shouldn't happen post-parse but kept for defense).
    pub fn arrayElementU64(
        self: *const Ifd,
        tag: u16,
        index: u32,
        endian: Endian,
        source: Source,
    ) errors.Error!u64 {
        const entry = self.get(tag) orelse return error.Malformed;
        if (index >= entry.count) return error.InvalidArgument;

        const elem_bytes = entry.field_type.elementBytes();
        if (elem_bytes == 0) return error.UnsupportedTagType;

        if (self.cachedValueBytes(tag)) |buf| {
            return readArrayElementFromBytes(buf, index, entry.field_type, endian);
        }

        const total_bytes = entryValueBytes(entry.*);
        if (total_bytes <= self.offset_width.inlineCap()) {
            return readArrayInline(entry.*, index, endian, self.offset_width);
        }

        const value_offset: u64 = switch (self.offset_width) {
            .classic => header_mod.readU32(entry.raw_value_or_offset[0..4], endian),
            .big => header_mod.readU64(&entry.raw_value_or_offset, endian),
        };
        const elem_offset = value_offset + @as(u64, index) * @as(u64, elem_bytes);
        var buf: [8]u8 = undefined;
        if (elem_bytes > buf.len) return error.UnsupportedTagType;
        const got = source.readAt(buf[0..elem_bytes], elem_offset) catch |err| return @import("source.zig").preserveReadError(err);
        if (got < elem_bytes) return error.SourceShortRead;
        return switch (entry.field_type) {
            .short => @as(u64, header_mod.readU16(buf[0..2], endian)),
            .long => @as(u64, header_mod.readU32(buf[0..4], endian)),
            // IFD8 (type 18) is a u64 offset — same on-disk shape as LONG8.
            .long8, .ifd8 => header_mod.readU64(buf[0..8], endian),
            else => error.UnsupportedTagType,
        };
    }

    /// The value bytes of entry `index` (by position, so a duplicated tag
    /// reads its own entry): the eagerly cached out-of-line buffer, or the
    /// inline part of the slot. Parsing caches every out-of-line value or
    /// fails, so this never touches the Source.
    pub fn entryValueSlice(self: *const Ifd, index: usize) []const u8 {
        if (self.cached_values[index]) |buf| return buf;
        const total: usize = @intCast(@min(entryValueBytes(self.entries[index]), self.offset_width.inlineCap()));
        return self.entries[index].raw_value_or_offset[0..total];
    }

    /// Total bytes required for an entry's value array.
    /// Saturates: a BigTIFF count near 2^64 times 8 does not wrap.
    pub fn entryValueBytes(entry: Entry) u64 {
        return std.math.mul(u64, entry.field_type.elementBytes(), entry.count) catch std.math.maxInt(u64);
    }

    /// Read an entry's value bytes into `dest`. Static-form (no Ifd
    /// access). Used in contexts where the caller has the Entry but
    /// not the owning Ifd (e.g. fixture-test helpers that walk entries
    /// directly). Prefers `readEntryValueCached` when an Ifd is
    /// available — that path serves from the eager cache and avoids
    /// re-reading from the Source.
    ///
    /// If the value fits inline (≤ inline-cap), copies the inline bytes
    /// from `raw_value_or_offset`. Otherwise dereferences the offset
    /// stored there (u32 for classic, u64 for BigTIFF) and reads from
    /// the Source.
    ///
    /// `dest.len` must equal `entryValueBytes(entry)`.
    pub fn readEntryValue(
        entry: Entry,
        endian: Endian,
        source: Source,
        offset_width: OffsetWidth,
        dest: []u8,
    ) errors.Error!void {
        const total = entryValueBytes(entry);
        if (total != dest.len) return error.InvalidArgument;

        if (total <= offset_width.inlineCap()) {
            std.mem.copyForwards(u8, dest, entry.raw_value_or_offset[0..@intCast(total)]);
            return;
        }
        const offset: u64 = switch (offset_width) {
            .classic => header_mod.readU32(entry.raw_value_or_offset[0..4], endian),
            .big => header_mod.readU64(&entry.raw_value_or_offset, endian),
        };
        const n = source.readAt(dest, offset) catch |err| return @import("source.zig").preserveReadError(err);
        if (n < dest.len) return error.SourceShortRead;
    }

    /// Read an entry's value bytes into `dest`, preferring the Ifd's
    /// eager cache when available. Falls back to the Source only for
    /// inline-fit values (no source touch anyway) or out-of-line
    /// values that escaped pre-caching.
    pub fn readEntryValueCached(
        self: *const Ifd,
        tag: u16,
        endian: Endian,
        source: Source,
        dest: []u8,
    ) errors.Error!void {
        const entry = self.get(tag) orelse return error.Malformed;
        const total = entryValueBytes(entry.*);
        if (total != dest.len) return error.InvalidArgument;

        if (self.cachedValueBytes(tag)) |buf| {
            std.mem.copyForwards(u8, dest, buf);
            return;
        }
        return readEntryValue(entry.*, endian, source, self.offset_width, dest);
    }
};

/// Parse the IFD at `offset` in the source. Allocates `entries`
/// from `allocator`; caller must `deinit()` the returned Ifd.
///
/// Wire format differs by offset_width:
///   classic: u16 entry_count + N × 12-byte entries + u32 next_offset
///   big:     u64 entry_count + N × 20-byte entries + u64 next_offset
/// Entries also differ: classic uses u32 count + 4-byte slot; big
/// uses u64 count + 8-byte slot. We normalize both into the unified
/// Entry shape (u64 count, [8]u8 slot) so consumers don't care.
/// Every field type parses; one tiffz cannot read is `.unknown` with
/// its code in `raw_type`, and ifd_conformance faults it.
///
/// A declared extent that cannot fit in the file (an entry table, or a
/// value array of count times element size) is SourceShortRead, even
/// when it also exceeds a cap: a cap is a limit only for a structure
/// the file can hold (validate, 2026-11-05).
pub fn parse(
    allocator: Allocator,
    source: Source,
    endian: Endian,
    offset: u64,
    limits: Limits,
    offset_width: OffsetWidth,
) errors.Error!Ifd {
    return parseExtent(allocator, source, endian, offset, limits, offset_width, null);
}

/// A declared structure that runs past the end of the file: finding 23,
/// `extent_past_eof` (docs/plan_context/extent-past-eof.md).
pub const ExtentPastEof = struct {
    pub const Kind = enum(u16) { entry_table = 1, value_array = 2, chunk = 3 };
    kind: Kind,
    /// The declaring tag: 0 for an entry table.
    tag: u16,
    start: u64,
    /// Saturated at maxInt(u64) when count times size overflows.
    length: u64,
    file_size: u64,
    /// The declaring entry's offset; null for an entry table.
    entry_offset: ?u64,
};

/// Fill `extent` (when given) and return SourceShortRead.
fn pastEnd(extent: ?*?ExtentPastEof, source: Source, detail: ExtentPastEof) errors.Error {
    if (extent) |slot| {
        var d = detail;
        d.file_size = source.sizeOf() catch 0;
        slot.* = d;
    }
    return error.SourceShortRead;
}

/// `parse`, also describing a declared extent past the end of the file in
/// `extent` when it fails SourceShortRead for that reason. An IFD's declared
/// extent is its count, entries and next-IFD pointer (TIFF 6.0 p. 14), so a
/// file that ends inside the pointer is cut off too (validate, 2026-11-07),
/// and so is one that ends before the count (2026-11-29).
pub fn parseExtent(
    allocator: Allocator,
    source: Source,
    endian: Endian,
    offset: u64,
    limits: Limits,
    offset_width: OffsetWidth,
    extent: ?*?ExtentPastEof,
) errors.Error!Ifd {
    const count_bytes: usize = switch (offset_width) {
        .classic => 2,
        .big => 8,
    };
    const entry_bytes: usize = switch (offset_width) {
        .classic => 12,
        .big => 20,
    };

    var count_buf: [8]u8 = undefined;
    const got = source.readAt(count_buf[0..count_bytes], offset) catch |err| return @import("source.zig").preserveReadError(err);
    // The file ends before the count: the IFD is cut off. Its length is
    // unknown, so the extent is the least any count declares, the count
    // and the next-IFD pointer.
    if (got < count_bytes) return pastEnd(extent, source, .{
        .kind = .entry_table,
        .tag = 0,
        .start = offset,
        .length = count_bytes + offset_width.pointerBytes(),
        .file_size = 0,
        .entry_offset = null,
    });
    const entry_count_u64: u64 = switch (offset_width) {
        .classic => header_mod.readU16(count_buf[0..2], endian),
        .big => header_mod.readU64(count_buf[0..8], endian),
    };

    // The IFD's declared extent: count, entries and next-IFD pointer.
    const next_bytes: usize = offset_width.pointerBytes();
    const declared_table = std.math.mul(u64, entry_count_u64, entry_bytes) catch std.math.maxInt(u64);
    const declared_ifd = declared_table +| count_bytes +| next_bytes;
    if (endsPastFile(source, offset, declared_ifd)) return pastEnd(extent, source, .{
        .kind = .entry_table,
        .tag = 0,
        .start = offset,
        .length = declared_ifd,
        .file_size = 0,
        .entry_offset = null,
    });

    if (entry_count_u64 > limits.max_tags_per_ifd) {
        return error.LimitExceededTagCount;
    }
    // entry_count fits in u32 after the cap check.
    const entry_count: u32 = @intCast(entry_count_u64);

    const entries_bytes_total: u64 = @as(u64, entry_count) * entry_bytes;
    const entries = allocator.alloc(Entry, entry_count) catch return error.OutOfMemory;
    errdefer allocator.free(entries);

    // Read all entries in one shot. For very large IFDs this is much
    // friendlier on the source than per-entry reads.
    const entries_buf = allocator.alloc(u8, @intCast(entries_bytes_total)) catch return error.OutOfMemory;
    defer allocator.free(entries_buf);

    if (entries_bytes_total > 0) {
        const e_got = source.readAt(entries_buf, offset + count_bytes) catch |err| return @import("source.zig").preserveReadError(err);
        if (e_got < entries_bytes_total) return error.SourceShortRead;
    }

    for (entries, 0..) |*entry, i| {
        const base = i * entry_bytes;
        var slot: [8]u8 = .{0} ** 8;
        switch (offset_width) {
            .classic => @memcpy(slot[0..4], entries_buf[base + 8 ..][0..4]),
            .big => @memcpy(&slot, entries_buf[base + 12 ..][0..8]),
        }
        // A type code tiffz does not know (anything but 1-12 and 16-18; TN1's
        // IFD type 13 included, as before) parses as `.unknown`, with no element
        // size, so its value is never read: "Readers should skip over fields
        // containing an unexpected field type" (TIFF 6.0 p. 16). Reading one
        // later is UnsupportedTagType, and ifd_conformance faults the entry
        // (finding 18 reason 1), since a code no writer has used since 1992
        // is a damaged type field (validate, 2026-11-05).
        const type_code = header_mod.readU16(entries_buf[base + 2 ..][0..2], endian);
        entry.* = .{
            .tag = header_mod.readU16(entries_buf[base..][0..2], endian),
            .field_type = FieldType.fromU16(type_code),
            .raw_type = type_code,
            .count = switch (offset_width) {
                .classic => @as(u64, header_mod.readU32(entries_buf[base + 4 ..][0..4], endian)),
                .big => header_mod.readU64(entries_buf[base + 4 ..][0..8], endian),
            },
            .raw_value_or_offset = slot,
        };

        // Check tag value byte cap before any later read of the value array.
        // errdefer above handles cleanup of `entries` on the error path.
        const value_bytes = Ifd.entryValueBytes(entry.*);
        if (value_bytes > limits.max_tag_value_bytes) {
            const value_offset: u64 = switch (offset_width) {
                .classic => header_mod.readU32(entry.raw_value_or_offset[0..4], endian),
                .big => header_mod.readU64(&entry.raw_value_or_offset, endian),
            };
            if (endsPastFile(source, value_offset, value_bytes)) return pastEnd(extent, source, .{
                .kind = .value_array,
                .tag = entry.tag,
                .start = value_offset,
                .length = value_bytes,
                .file_size = 0,
                .entry_offset = offset + count_bytes + i * entry_bytes,
            });
            return error.LimitExceededTagValueBytes;
        }
    }

    // After the entries: next_ifd_offset (u32 classic, u64 big). The
    // declared-extent check above has already failed a file that ends inside
    // it; a source of unknown size still reads a cut pointer as 0.
    var next_buf: [8]u8 = undefined;
    const next_offset_pos = offset + count_bytes + entries_bytes_total;
    const n_got = source.readAt(next_buf[0..next_bytes], next_offset_pos) catch |err| return @import("source.zig").preserveReadError(err);
    const next_offset: u64 = if (n_got < next_bytes) 0 else switch (offset_width) {
        .classic => @as(u64, header_mod.readU32(next_buf[0..4], endian)),
        .big => header_mod.readU64(next_buf[0..8], endian),
    };

    const cached_values = allocator.alloc(?[]u8, entry_count) catch return error.OutOfMemory;
    // Single-owner cleanup: `entries` is owned by `errdefer allocator.free(entries)` above,
    // `cached_values` (the pointer array) by this errdefer, and the out-of-line value bufs by
    // the errdefers below. We deliberately do NOT use `errdefer ifd.deinit()` here — deinit
    // ALSO frees `entries`, which would double-free it on any error after `ifd` is built
    // (rawz M2: allocation failure index 3 crashed exactly this way).
    errdefer allocator.free(cached_values);
    for (cached_values) |*c| c.* = null;
    var ifd: Ifd = .{
        .entries = entries,
        .next_offset = next_offset,
        .offset_width = offset_width,
        .allocator = allocator,
        .cached_values = cached_values,
    };

    // Eagerly load every out-of-line value into the Ifd cache. After
    // this loop the IFD is fully self-contained: subsequent value
    // lookups (per-strip metadata, palette colormap, BitsPerSample,
    // …) don't touch the Source. Inline-fit values already live in
    // each Entry's `raw_value_or_offset` and don't need a cache slot.
    //
    // Reads happen in ascending value-offset order so a streaming
    // Source's sliding cache only ever moves forward. The TIFF spec
    // doesn't require value blocks to be laid out in tag order
    // (libtiff packs them densely after the IFD entries but the
    // permutation by tag is undefined), so naively iterating
    // entries[] could back-seek between tags.
    //
    // Per-entry cap was already enforced above; the cumulative cost
    // is bounded by the sum, which the allocator surfaces as
    // OutOfMemory if it can't service the IFD.
    //
    // Free the out-of-line value bufs already cached (the accumulated ones) on the error
    // path. Not `ifd.deinit()` — see the ownership note above. A buf enters cached_values
    // only after a successful read, so the current in-flight buf is covered by its own
    // loop-scoped errdefer below and is never freed twice.
    errdefer for (cached_values) |maybe| {
        if (maybe) |b| allocator.free(b);
    };

    // Build a forward-order schedule of entry indices that need a
    // source read. Out-of-line entries only; sorted by value_offset.
    const OutOfLine = struct {
        entry_index: usize,
        value_offset: u64,
        total_bytes: usize,
    };
    const scratch = allocator.alloc(OutOfLine, entry_count) catch return error.OutOfMemory;
    defer allocator.free(scratch);
    var scratch_len: usize = 0;
    for (entries, 0..) |entry, i| {
        const total = Ifd.entryValueBytes(entry);
        if (total <= offset_width.inlineCap()) continue;
        const vo: u64 = switch (offset_width) {
            .classic => header_mod.readU32(entry.raw_value_or_offset[0..4], endian),
            .big => header_mod.readU64(&entry.raw_value_or_offset, endian),
        };
        scratch[scratch_len] = .{
            .entry_index = i,
            .value_offset = vo,
            .total_bytes = @intCast(total),
        };
        scratch_len += 1;
    }
    const schedule = scratch[0..scratch_len];
    std.mem.sort(OutOfLine, schedule, {}, struct {
        fn lt(_: void, a: OutOfLine, b: OutOfLine) bool {
            return a.value_offset < b.value_offset;
        }
    }.lt);

    for (schedule) |slot| {
        if (endsPastFile(source, slot.value_offset, slot.total_bytes)) return pastEnd(extent, source, .{
            .kind = .value_array,
            .tag = entries[slot.entry_index].tag,
            .start = slot.value_offset,
            .length = slot.total_bytes,
            .file_size = 0,
            .entry_offset = offset + count_bytes + slot.entry_index * entry_bytes,
        });
        const buf = allocator.alloc(u8, slot.total_bytes) catch return error.OutOfMemory;
        errdefer allocator.free(buf);
        const vg = source.readAt(buf, slot.value_offset) catch |err| return @import("source.zig").preserveReadError(err);
        if (vg < buf.len) return error.SourceShortRead;
        ifd.cached_values[slot.entry_index] = buf;
    }

    return ifd;
}

/// Read element `index` from a contiguous array byte buffer (the
/// shape produced by eager array caching). `field_type` selects the
/// element size and endian-aware read width.
fn readArrayElementFromBytes(buf: []const u8, index: u32, field_type: FieldType, endian: Endian) errors.Error!u64 {
    const elem_bytes: usize = field_type.elementBytes();
    const off: usize = @as(usize, index) * elem_bytes;
    if (off + elem_bytes > buf.len) return error.Malformed;
    return switch (field_type) {
        .short => @as(u64, header_mod.readU16(buf[off..][0..2], endian)),
        .long => @as(u64, header_mod.readU32(buf[off..][0..4], endian)),
        .long8, .ifd8 => header_mod.readU64(buf[off..][0..8], endian),
        else => error.UnsupportedTagType,
    };
}

/// Read element `index` from an inline-fitting array stored in the
/// entry's 8-byte slot. Mirrors decoder.zig's helper of the same name
/// before this file took ownership of array lookups; kept here for
/// `Ifd.arrayElementU64`.
fn readArrayInline(entry: Entry, index: u32, endian: Endian, offset_width: OffsetWidth) errors.Error!u64 {
    const cap = offset_width.inlineCap();
    return switch (entry.field_type) {
        .short => blk: {
            const start: usize = @as(usize, index) * 2;
            if (start + 2 > cap) return error.Malformed;
            break :blk @as(u64, header_mod.readU16(entry.raw_value_or_offset[start..][0..2], endian));
        },
        .long => blk: {
            const start: usize = @as(usize, index) * 4;
            if (start + 4 > cap) return error.Malformed;
            break :blk @as(u64, header_mod.readU32(entry.raw_value_or_offset[start..][0..4], endian));
        },
        .long8, .ifd8 => blk: {
            if (entry.count != 1 or offset_width != .big) return error.Malformed;
            break :blk header_mod.readU64(&entry.raw_value_or_offset, endian);
        },
        else => error.UnsupportedTagType,
    };
}

/// True when `len` bytes from `start` run past the end of the source. A
/// source whose size is unknown answers false, so the caller's cap applies.
pub fn endsPastFile(source: Source, start: u64, len: u64) bool {
    const size = source.sizeOf() catch return false;
    return start > size or len > size - start;
}

test {
    _ = @import("ifd_test.zig");
}
