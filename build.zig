const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lish_dependency = b.dependency("lish", .{ .target = target, .optimize = optimize });
    const lish_mod = lish_dependency.module("lish");
    const folio_dependency = b.dependency("folio", .{ .target = target, .optimize = optimize });
    const folio_mod = folio_dependency.module("folio");
    // The reusable LSP engine extracted from lish-lsp: analysis (completion,
    // hover, signature help, ...) + plumbing (protocol, document store, the
    // generic server glue). folio-lsp delegates the lish inside `{...}` blocks to
    // it, the LSP analog of how tree-sitter-folio injects the lish grammar.
    const lish_lsp_dependency = b.dependency("lish_lsp", .{ .target = target, .optimize = optimize });
    const lish_lsp_mod = lish_lsp_dependency.module("lish_lsp");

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

    const run_command = b.addRunArtifact(exe);
    run_command.step.dependOn(b.getInstallStep());
    run_command.addPassthruArgs();
    const run_step = b.step("run", "Run the folio LSP server (stdio)");
    run_step.dependOn(&run_command.step);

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
