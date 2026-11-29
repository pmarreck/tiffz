//! External-consumer contract for tiffz's exported native codec artifacts.
//! This package is the downstream shape that failed for validate: an
//! independent build resolves artifacts from `b.dependency("tiffz", ...)` and
//! links their C ABIs without tiffz's module graph. If tiffz stops installing
//! any of them, the dependency lookup here fails and the contract goes red.
const std = @import("std");

/// Every native codec archive tiffz installs for static-archive consumers;
/// src/main.zig calls each one's C ABI. A consumer that merges archives needs
/// all of them (validate hit unresolved lzma_* symbols when one was missing),
/// so the build also fails when tiffz installs a static library this list
/// does not name.
const codec_archives = [_][]const u8{ "lerc", "zstd", "lzma", "webp" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode (default: ReleaseFast)") orelse .ReleaseFast;

    const tiffz_dep = b.dependency("tiffz", .{
        .target = target,
        .optimize = optimize,
    });
    requireListedArchives(tiffz_dep);

    // The contract under test: every archive is discoverable by name from a
    // downstream package (`artifact` panics on a missing one), and each is the
    // instance tiffz's module uses.
    const exe = b.addExecutable(.{
        .name = "lerc-consumer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    for (codec_archives) |name| {
        exe.root_module.linkLibrary(tiffz_dep.artifact(name));
    }
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the LERC, Zstandard, liblzma and libwebp C ABI consumer proof");
    run_step.dependOn(&run.step);
}

/// Panics when tiffz installs a static library other than libtiffz that
/// `codec_archives` does not list. Walks the same install steps that
/// `Dependency.artifact` searches.
fn requireListedArchives(dep: *std.Build.Dependency) void {
    for (dep.builder.install_tls.step.dependencies.items) |step| {
        const installed = step.cast(std.Build.Step.InstallArtifact) orelse continue;
        const artifact = installed.artifact;
        if (artifact.kind != .lib) continue;
        const linkage = artifact.linkage orelse continue;
        if (linkage != .static) continue;
        if (std.mem.eql(u8, artifact.name, "tiffz")) continue;
        if (isListed(artifact.name)) continue;
        std.debug.panic(
            "tiffz installs static library '{s}', which this contract does not cover: add it to codec_archives, call its C ABI in src/main.zig, and tell static-archive consumers such as validate",
            .{artifact.name},
        );
    }
}

fn isListed(name: []const u8) bool {
    for (codec_archives) |listed| {
        if (std.mem.eql(u8, listed, name)) return true;
    }
    return false;
}
