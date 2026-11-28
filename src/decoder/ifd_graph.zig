//! The IFD graph: the next-IFD chain and tag 330 children, materialized
//! on demand, with cycle, depth and count checks.

const std = @import("std");
const parser = @import("tiffz-parser");
const errors = parser.errors;
const ifd_mod = parser.ifd;
const Ifd = ifd_mod.Ifd;
const tags = parser.tags;
const Decoder = @import("../decoder.zig").Decoder;
const report = @import("report.zig");
const walk = @import("walk.zig");

/// One tag 330 value plus the directory that named it. The parent index is
/// how a pointer back at an ancestor is told from a second name for a page
/// that was already parsed.
pub const SubIfdJob = struct {
    offset: u64,
    parent: usize,
};

/// Get an IFD by index. Lazily walks the next-IFD chain, then tag 330
/// children of directories already materialized. A consumer that only
/// touches IFD0 pays nothing for either. The codec-free parser does not
/// do this walk.
pub fn ifd(self: *Decoder, index: usize) errors.Error!*const Ifd {
    while (index >= self.ifds.items.len) {
        if (self.next_ifd_offset == 0) {
            try queueUnscannedSubifds(self);
            const child = try nextQueuedSubifd(self) orelse return error.InvalidArgument;
            try materializeLinkedIfd(self, child.offset, child.parent);
            continue;
        }
        // A next pointer that revisits a parsed IFD does not terminate.
        // TIFF 6.0 ends the chain with zero. Linear scan is enough:
        // max_ifds caps the list.
        if (offsetAlreadyMaterialized(self, self.next_ifd_offset)) {
            report.noteDiscrepancy(self, .@"error", self.next_ifd_offset, "IfdChainCycle");
            return error.IfdChainCycle;
        }
        const chain_parent: ?usize = self.ifds.items.len - 1;
        try materializeLinkedIfd(self, self.next_ifd_offset, chain_parent);
    }
    return &self.ifds.items[index];
}

/// Depth of a directory whose parent index is `parent`. IFD0 (no parent) is 1.
fn linkedDepth(self: *const Decoder, parent: ?usize) u32 {
    var depth: u32 = 1;
    var cursor = parent;
    var guard: usize = 0;
    while (cursor) |idx| {
        depth += 1;
        guard += 1;
        if (guard > self.ifd_parent.items.len) break;
        if (idx >= self.ifd_parent.items.len) break;
        cursor = self.ifd_parent.items[idx];
    }
    return depth;
}

pub fn progressIfdIndex(self: *const Decoder) u64 {
    if (self.ifds.items.len == 0) return 0;
    return @intCast(self.ifds.items.len - 1);
}

pub fn ifdFileOffset(self: *const Decoder, ifd_index: usize) ?u64 {
    if (ifd_index >= self.ifd_offsets.items.len) return null;
    return self.ifd_offsets.items[ifd_index];
}

/// Parse one IFD and remember its next-link and parent. Findings for
/// that page fire here, before the caller decodes strips.
fn materializeLinkedIfd(self: *Decoder, offset: u64, parent: ?usize) errors.Error!void {
    const prospective: u64 = @intCast(self.ifds.items.len);
    if (self.ifds.items.len >= self.limits.max_ifds) return report.noteLimit(self, error.LimitExceededIfdCount, offset, prospective);
    const depth = linkedDepth(self, parent);
    if (depth > self.limits.max_ifd_depth) return report.noteLimit(self, error.LimitExceededIfdDepth, offset, prospective);
    const offset_width: ifd_mod.OffsetWidth = if (self.bigtiff) .big else .classic;
    var extent: ?ifd_mod.ExtentPastEof = null;
    var parsed = ifd_mod.parseExtent(
        self.allocator,
        self.source,
        self.endian,
        offset,
        self.limits,
        offset_width,
        &extent,
    ) catch |err| {
        if (extent) |e| report.emitExtentPastEof(self, @intCast(prospective), e);
        if (errors.isLimit(err)) return report.noteLimit(self, err, self.budget.last_offset, prospective);
        report.noteFileClaim(self, err, offset);
        return err;
    };
    errdefer parsed.deinit();
    const next_offset = parsed.next_offset;
    self.ifds.append(self.allocator, parsed) catch return error.OutOfMemory;
    self.ifd_offsets.append(self.allocator, offset) catch return error.OutOfMemory;
    self.ifd_parent.append(self.allocator, parent) catch return error.OutOfMemory;
    self.next_ifd_offset = next_offset;
    const new_index = self.ifds.items.len - 1;
    report.scanIfdForFindings(self, &self.ifds.items[new_index], new_index);
}

fn offsetAlreadyMaterialized(self: *const Decoder, offset: u64) bool {
    for (self.ifd_offsets.items) |seen| {
        if (seen == offset) return true;
    }
    return false;
}

/// Queue tag 330 offsets from directories parsed since the last call.
/// Count 0 is an empty array. The drain classifies each offset.
fn queueUnscannedSubifds(self: *Decoder) errors.Error!void {
    while (self.subifd_scan < self.ifds.items.len) {
        const parent = self.subifd_scan;
        self.subifd_scan += 1;
        const dir = &self.ifds.items[parent];
        const entry = dir.get(tags.sub_ifds) orelse continue;
        if (entry.count > std.math.maxInt(u32)) return error.Malformed;
        var index: u32 = 0;
        while (index < @as(u32, @intCast(entry.count))) : (index += 1) {
            const offset = try dir.arrayElementU64(tags.sub_ifds, index, self.endian, self.source);
            self.pending_subifds.append(self.allocator, .{
                .offset = offset,
                .parent = parent,
            }) catch return error.OutOfMemory;
        }
    }
}

/// A tag 330 value that names the queuing directory or one of its
/// ancestors is a cycle. TIFF 6.0 ends a chain with a zero next
/// pointer, and this pointer does not name a new image. A value that
/// names some other already-parsed directory is that same page again.
fn nextQueuedSubifd(self: *Decoder) errors.Error!?SubIfdJob {
    while (self.pending_subifd_read < self.pending_subifds.items.len) {
        const job = self.pending_subifds.items[self.pending_subifd_read];
        self.pending_subifd_read += 1;
        if (offsetIsAncestor(self, job.parent, job.offset)) {
            report.noteDiscrepancy(self, .@"error", job.offset, "IfdChainCycle");
            return error.IfdChainCycle;
        }
        if (offsetAlreadyMaterialized(self, job.offset)) continue;
        return job;
    }
    return null;
}

fn offsetIsAncestor(self: *const Decoder, start: usize, offset: u64) bool {
    var cursor: ?usize = start;
    while (cursor) |idx| {
        if (self.ifd_offsets.items[idx] == offset) return true;
        cursor = self.ifd_parent.items[idx];
    }
    return false;
}
