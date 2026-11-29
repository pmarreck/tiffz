//! Fixture tests: decoding, validation and findings on the committed TIFF
//! fixtures (tests/fixtures/, so they reproduce in the Nix sandbox) and on
//! synthetic files built in memory. Each file under tests/fixture_test/
//! covers one area, in the order below; helpers that several of them share
//! live in tests/fixture_test/common/.

const std = @import("std");

test {
    _ = @import("fixture_test/oracle_basic.zig");
    _ = @import("fixture_test/findings.zig");
    _ = @import("fixture_test/oracle_codecs.zig");
    _ = @import("fixture_test/decoder_api.zig");
    _ = @import("fixture_test/audit.zig");
    _ = @import("fixture_test/jpeg_in_tiff.zig");
    _ = @import("fixture_test/jpeg_dng.zig");
    _ = @import("fixture_test/codecs_rare.zig");
    _ = @import("fixture_test/ifd_entry_values.zig");
    _ = @import("fixture_test/ifd_entry_rows.zig");
    _ = @import("fixture_test/ifd_entry_walk.zig");
    _ = @import("fixture_test/finding19_predictor.zig");
    _ = @import("fixture_test/deferral_extent_jxl.zig");
    _ = @import("fixture_test/geokey.zig");
    _ = @import("fixture_test/codecs_generated.zig");
}

// A test file left out of the block above would compile and never run, so the
// directory listing is compared with the imports here. Tests run from the
// repository root, as the fixture paths assume.
test "every tests/fixture_test/*.zig file is imported by tests/fixture_test.zig" {
    const io = std.testing.io;
    const self_source = @embedFile("fixture_test.zig");
    const import_prefix = "    _ = @import(\"fixture_test/";
    var dir = try std.Io.Dir.cwd().openDir(io, "tests/fixture_test", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        files += 1;
        var buf: [160]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{s}{s}\");\n", .{ import_prefix, entry.name });
        if (std.mem.indexOf(u8, self_source, line) == null) {
            std.debug.print("tests/fixture_test/{s} is not imported by tests/fixture_test.zig\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
    // Every import names a file the compiler found, so equal counts mean the
    // two lists are the same set.
    try std.testing.expectEqual(std.mem.count(u8, self_source, import_prefix), files);
}
