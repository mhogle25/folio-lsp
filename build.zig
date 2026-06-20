const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lish_dep = b.dependency("lish", .{ .target = target, .optimize = optimize });
    const lish_mod = lish_dep.module("lish");
    const folio_dep = b.dependency("folio", .{ .target = target, .optimize = optimize });
    const folio_mod = folio_dep.module("folio");
    // The reusable LSP engine extracted from lish-lsp: analysis (completion,
    // hover, signature help, ...) + plumbing (protocol, document store, the
    // generic server glue). folio-lsp delegates the lish inside `{...}` blocks to
    // it, the LSP analog of how tree-sitter-folio injects the lish grammar.
    const lish_lsp_dep = b.dependency("lish_lsp", .{ .target = target, .optimize = optimize });
    const lish_lsp_mod = lish_lsp_dep.module("lish_lsp");

    const imports = [_]std.Build.Module.Import{
        .{ .name = "lish", .module = lish_mod },
        .{ .name = "folio", .module = folio_mod },
        .{ .name = "lish_lsp", .module = lish_lsp_mod },
    };

    const exe = b.addExecutable(.{
        .name = "folio-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &imports,
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the folio LSP server (stdio)");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &imports,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run folio-lsp tests");
    test_step.dependOn(&run_tests.step);
}
