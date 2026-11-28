//! Findings held while one strip or tile is decoded into a growing buffer.
//!
//! `Decoder.runWithGrowingDest` reruns a chunk's whole decode each time the
//! destination proves too small, and every attempt emits the chunk's
//! findings again. A capture holds each attempt's records and, when the
//! chunk is done, delivers every distinct record as many times as the attempt
//! with the most copies of it produced, in first-seen order. So a record every
//! attempt repeats is delivered once, a one-shot record only the first attempt
//! emitted (its fired flag stops later attempts) is still delivered, and a
//! record one attempt emits twice is delivered twice.
//!
//! A record's identity is all of it: source, codes, verdict, offsets, flags
//! and payload bytes. Payloads are copied when recorded.

const std = @import("std");
const Allocator = std.mem.Allocator;
const findings_mod = @import("../findings.zig");

/// One finding as `findings_mod.Callback` receives it.
pub const Record = struct {
    source: i32,
    code: i32,
    mapped: i32,
    verdict: i32,
    offset: u64,
    host: u64,
    flags: u32,
    payload: []const u8,

    fn deliver(self: Record, cb: Callback, userdata: ?*anyopaque) void {
        cb(userdata, self.source, self.code, self.mapped, self.verdict, self.offset, self.host, self.flags, if (self.payload.len > 0) self.payload.ptr else null, self.payload.len);
    }
};

const Callback = @typeInfo(findings_mod.Callback).optional.child;

pub const Capture = struct {
    arena: std.heap.ArenaAllocator,
    /// Distinct records in first-seen order, with the largest count one
    /// attempt produced.
    merged: std.ArrayListUnmanaged(Merged) = .empty,
    /// Key (the record's bytes) to its index in `merged`.
    index: std.StringHashMapUnmanaged(usize) = .empty,
    /// The current attempt's records, in order.
    attempt: std.ArrayListUnmanaged(Keyed) = .empty,

    const Merged = struct { record: Record, count: usize };
    const Keyed = struct { key: []const u8, record: Record };

    pub fn init(allocator: Allocator) Capture {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Capture) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Hold one record of the current attempt, its payload copied.
    pub fn record(self: *Capture, r: Record) Allocator.Error!void {
        const a = self.arena.allocator();
        const key = try keyOf(a, r);
        // The key ends with the payload bytes; the stored record points there.
        var held = r;
        held.payload = key[key.len - r.payload.len ..];
        try self.attempt.append(a, .{ .key = key, .record = held });
    }

    /// Close the current attempt: fold its counts into the merged set.
    pub fn endAttempt(self: *Capture) Allocator.Error!void {
        const a = self.arena.allocator();
        var counts: std.StringHashMapUnmanaged(usize) = .empty;
        for (self.attempt.items) |item| {
            const c = try counts.getOrPut(a, item.key);
            c.value_ptr.* = if (c.found_existing) c.value_ptr.* + 1 else 1;
            const slot = try self.index.getOrPut(a, item.key);
            if (!slot.found_existing) {
                slot.value_ptr.* = self.merged.items.len;
                try self.merged.append(a, .{ .record = item.record, .count = 0 });
            }
            const m = &self.merged.items[slot.value_ptr.*];
            m.count = @max(m.count, c.value_ptr.*);
        }
        self.attempt.clearRetainingCapacity();
    }

    /// Deliver the merged records, then any of an attempt left unclosed
    /// (an allocation failed while closing it), so nothing is dropped.
    pub fn deliver(self: *const Capture, cb: Callback, userdata: ?*anyopaque) void {
        for (self.merged.items) |m| {
            for (0..m.count) |_| m.record.deliver(cb, userdata);
        }
        for (self.attempt.items) |item| item.record.deliver(cb, userdata);
    }
};

/// The record's identity as bytes: every scalar field, then the payload.
fn keyOf(a: Allocator, r: Record) Allocator.Error![]u8 {
    const head = 4 * 4 + 8 * 2 + 4;
    const key = try a.alloc(u8, head + r.payload.len);
    std.mem.writeInt(i32, key[0..4], r.source, .little);
    std.mem.writeInt(i32, key[4..8], r.code, .little);
    std.mem.writeInt(i32, key[8..12], r.mapped, .little);
    std.mem.writeInt(i32, key[12..16], r.verdict, .little);
    std.mem.writeInt(u64, key[16..24], r.offset, .little);
    std.mem.writeInt(u64, key[24..32], r.host, .little);
    std.mem.writeInt(u32, key[32..36], r.flags, .little);
    @memcpy(key[head..], r.payload);
    return key;
}

const Log = struct {
    codes: [16]i32 = undefined,
    payload_first: [16]u8 = undefined,
    n: usize = 0,
    fn cb(userdata: ?*anyopaque, source: i32, code: i32, mapped: i32, verdict: i32, offset: u64, host: u64, flags: u32, payload: ?[*]const u8, len: usize) callconv(.c) void {
        _ = .{ source, mapped, verdict, offset, host, flags };
        const self: *Log = @ptrCast(@alignCast(userdata.?));
        self.codes[self.n] = code;
        self.payload_first[self.n] = if (len > 0) payload.?[0] else 0;
        self.n += 1;
    }
};

fn rec(code: i32, offset: u64) Record {
    return .{ .source = 2, .code = code, .mapped = 0, .verdict = 0, .offset = offset, .host = 0, .flags = 0, .payload = &.{} };
}

fn run(attempts: []const []const Record) !Log {
    var c = Capture.init(std.testing.allocator);
    defer c.deinit();
    for (attempts) |attempt| {
        for (attempt) |r| try c.record(r);
        try c.endAttempt();
    }
    var log: Log = .{};
    c.deliver(&Log.cb, &log);
    return log;
}

test "capture: records every attempt repeats are delivered once" {
    const a = [_]Record{ rec(201, 6), rec(78, 900) };
    const log = try run(&.{ &a, &a, &a, &a, &a, &a, &a });
    try std.testing.expectEqualSlices(i32, &.{ 201, 78 }, log.codes[0..log.n]);
}

test "capture: a one-shot record only the first attempt emitted is kept" {
    // Attempt 1 emits a one-shot A, then B; attempt 2 skips A (already
    // fired) and goes further: B, then C.
    const first = [_]Record{ rec(13, 0), rec(201, 6) };
    const second = [_]Record{ rec(201, 6), rec(78, 900) };
    const log = try run(&.{ &first, &second });
    try std.testing.expectEqualSlices(i32, &.{ 13, 201, 78 }, log.codes[0..log.n]);
}

test "capture: a record one attempt emits twice is delivered twice" {
    const a = [_]Record{ rec(63, 10), rec(63, 10), rec(205, 2) };
    const log = try run(&.{ &a, &a });
    try std.testing.expectEqualSlices(i32, &.{ 63, 63, 205 }, log.codes[0..log.n]);
}

test "capture: records differing only in payload or offset stay distinct, payloads copied" {
    var c = Capture.init(std.testing.allocator);
    defer c.deinit();
    var buf = [_]u8{ 3, 0 };
    var r = rec(63, 10);
    r.payload = &buf;
    try c.record(r);
    buf[0] = 4; // the caller reuses its buffer
    try c.record(r);
    try c.record(rec(63, 11));
    try c.endAttempt();
    var log: Log = .{};
    c.deliver(&Log.cb, &log);
    try std.testing.expectEqual(@as(usize, 3), log.n);
    try std.testing.expectEqualSlices(u8, &.{ 3, 4, 0 }, log.payload_first[0..3]);
}

test "capture: an attempt left unclosed is still delivered" {
    var c = Capture.init(std.testing.allocator);
    defer c.deinit();
    try c.record(rec(201, 6));
    try c.endAttempt();
    try c.record(rec(78, 900)); // no endAttempt: closing it failed
    var log: Log = .{};
    c.deliver(&Log.cb, &log);
    try std.testing.expectEqualSlices(i32, &.{ 201, 78 }, log.codes[0..log.n]);
}
