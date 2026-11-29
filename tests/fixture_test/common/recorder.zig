//! The finding recorder and the validate-and-record helpers built on it.
//! Shared by the tests/fixture_test/ files that import it.

const std = @import("std");
const tiffz = @import("tiffz");
const loadFile = @import("io.zig").loadFile;


// ---- finding-callback tests ----

/// Per-test accumulator for INFO findings emitted via the callback API.
/// Lives in a thread-local-friendly shape (the callback gets a pointer
/// to one of these via userdata).
pub const FindingRecorder = struct {
    findings: std.ArrayListUnmanaged(Record),
    allocator: std.mem.Allocator,

    pub const Record = struct {
        source: tiffz.findings.SourceDecoder,
        finding_code: i32,
        mapped_finding_code: ?i32,
        verdict: tiffz.findings.Verdict,
        byte_offset: ?u64,
        host_byte_offset: ?u64,
        offset_is_exact: bool,
        after_stop: bool,
        presence_deferred: bool,
        payload_u32: ?u32, // decoded from a 4-byte little-endian payload, else null
        payload_u32_2: ?u32, // second LE u32 (bytes 4..8) for 8-byte payloads, else null
        payload_len: usize,
        /// The first `payload_bytes.len` payload bytes, zero-filled past `payload_len`.
        payload_bytes: [64]u8,
    };

    pub fn init(allocator: std.mem.Allocator) FindingRecorder {
        return .{ .findings = .empty, .allocator = allocator };
    }

    pub fn deinit(self: *FindingRecorder) void {
        self.findings.deinit(self.allocator);
    }

    pub fn callback(
        userdata: ?*anyopaque,
        source_decoder: i32,
        finding_id: i32,
        mapped_finding_id: i32,
        verdict: i32,
        byte_offset: u64,
        host_byte_offset: u64,
        metadata_flags: u32,
        payload: ?[*]const u8,
        payload_len: usize,
    ) callconv(.c) void {
        const self: *FindingRecorder = @ptrCast(@alignCast(userdata.?));
        const payload_u32: ?u32 = if (payload_len >= 4 and payload != null) blk: {
            const slice = payload.?[0..4];
            break :blk std.mem.readInt(u32, slice, .little);
        } else null;
        const payload_u32_2: ?u32 = if (payload_len >= 8 and payload != null) blk: {
            const slice = payload.?[4..8];
            break :blk std.mem.readInt(u32, slice, .little);
        } else null;
        var payload_bytes = [_]u8{0} ** 64;
        if (payload) |p| {
            const n = @min(payload_len, payload_bytes.len);
            @memcpy(payload_bytes[0..n], p[0..n]);
        }
        self.findings.append(self.allocator, .{
            .source = @enumFromInt(source_decoder),
            .finding_code = finding_id,
            .mapped_finding_code = if ((metadata_flags & tiffz.findings.MetadataFlags.mapped_code_present) != 0)
                mapped_finding_id
            else
                null,
            .verdict = @enumFromInt(verdict),
            .byte_offset = if ((metadata_flags & tiffz.findings.MetadataFlags.byte_offset_present) != 0)
                byte_offset
            else
                null,
            .host_byte_offset = if ((metadata_flags & tiffz.findings.MetadataFlags.host_offset_present) != 0)
                host_byte_offset
            else
                null,
            .offset_is_exact = (metadata_flags & tiffz.findings.MetadataFlags.offset_is_exact) != 0,
            .after_stop = (metadata_flags & tiffz.findings.MetadataFlags.after_stop) != 0,
            .presence_deferred = (metadata_flags & tiffz.findings.MetadataFlags.presence_deferred) != 0,
            .payload_u32 = payload_u32,
            .payload_u32_2 = payload_u32_2,
            .payload_len = payload_len,
            .payload_bytes = payload_bytes,
        }) catch unreachable;
    }

    pub fn has(self: *const FindingRecorder, finding: tiffz.findings.InfoFinding) bool {
        for (self.findings.items) |r| {
            if (r.source == .tiffz and r.finding_code == @intFromEnum(finding)) return true;
        }
        return false;
    }

    pub fn count(self: *const FindingRecorder, finding: tiffz.findings.InfoFinding) usize {
        var total: usize = 0;
        for (self.findings.items) |r| {
            if (r.source == .tiffz and r.finding_code == @intFromEnum(finding)) total += 1;
        }
        return total;
    }

    pub fn payloadFor(self: *const FindingRecorder, finding: tiffz.findings.InfoFinding) ?u32 {
        for (self.findings.items) |r| {
            if (r.source == .tiffz and r.finding_code == @intFromEnum(finding)) return r.payload_u32;
        }
        return null;
    }
};

/// Assert `validateAllStripsAndTiles` ACCEPTS a labeled-good fixture through
/// the product path — the positive form of `characterizeCurrentReject`, used
/// once a gate is corrected and the characterization assertion is flipped.
pub fn expectFixtureValidates(fixture_path: []const u8) !void {
    const allocator = std.testing.allocator;
    const bytes = try loadFile(allocator, fixture_path);
    defer allocator.free(bytes);
    var handle = tiffz.source.BufferHandle.init(bytes);
    const source = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, source);
    defer dec.deinit();
    var workspace = tiffz.Workspace.init(allocator);
    defer workspace.deinit();
    try dec.validateAllStripsAndTiles(&workspace);
}

/// Validate every strip of `bytes`, recording findings. Returns the
/// validation error, if any.
pub fn validateRecording(allocator: std.mem.Allocator, bytes: []const u8, recorder: *FindingRecorder) !void {
    var handle = tiffz.source.BufferHandle.init(bytes);
    const src = tiffz.Source.fromBuffer(&handle);
    var dec = try tiffz.Decoder.open(allocator, src);
    defer dec.deinit();
    dec.setFindingCallback(&FindingRecorder.callback, @ptrCast(recorder));
    var ws = tiffz.Workspace.init(allocator);
    defer ws.deinit();
    try dec.validateAllStripsAndTiles(&ws);
}

pub fn countConformance(recorder: *const FindingRecorder) usize {
    var n: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz) continue;
        if (f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.ifd_entries_unsorted) or
            f.finding_code == @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) n += 1;
    }
    return n;
}

/// The finding-18 records on `tag` in IFD `ifd`.
pub fn conformanceHits(recorder: *const FindingRecorder, ifd: u32, tag: u16) usize {
    var hits: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid)) continue;
        if (std.mem.readInt(u32, f.payload_bytes[0..4], .little) == ifd and std.mem.readInt(u16, f.payload_bytes[16..18], .little) == tag) hits += 1;
    }
    return hits;
}

/// The `conformanceHits` records that carry MetadataFlags.after_stop.
pub fn afterStopHits(recorder: *const FindingRecorder, ifd: u32, tag: u16) usize {
    var hits: usize = 0;
    for (recorder.findings.items) |f| {
        if (f.source != .tiffz or f.finding_code != @intFromEnum(tiffz.findings.InfoFinding.tag_field_invalid) or !f.after_stop) continue;
        if (std.mem.readInt(u32, f.payload_bytes[0..4], .little) == ifd and std.mem.readInt(u16, f.payload_bytes[16..18], .little) == tag) hits += 1;
    }
    return hits;
}
