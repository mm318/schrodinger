const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mfem_dep = b.dependency("mfem", .{
        .target = target,
        .optimize = optimize,
    });
    const arkode_dep = mfem_dep.builder.dependency("arkode_zig", .{
        .target = target,
        .optimize = optimize,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    exe_mod.addImport("cmfem", mfem_dep.module("cmfem"));
    exe_mod.addImport("arkode-zig", arkode_dep.module("arkode-zig"));

    const writer_dep = b.dependency("vtu_writer", .{ .target = target, .optimize = optimize });
    exe_mod.addImport("vtu_writer", writer_dep.module("vtu_writer"));
    for ([_][]const u8{ "hamiltonian", "density" }) |name| {
        const shader = b.addSystemCommand(&.{ "slangc", "-target", "spirv", "-profile", "cs_6_2", "-entry", "main", "-O3" });
        shader.addFileArg(b.path(b.fmt("src/{s}.slang", .{name})));
        shader.addArg("-o");
        exe_mod.addAnonymousImport(name, .{ .root_source_file = shader.addOutputFileArg(b.fmt("{s}.spv", .{name})) });
    }
    const test_step = b.step("test", "Check the spectral-element tables and the time-step limit");
    for ([_][]const u8{ "src/spectral.zig", "src/stability.zig" }) |path| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const exe = b.addExecutable(.{
        .name = "schrodinger",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);
}
