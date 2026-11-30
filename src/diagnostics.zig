//! folio diagnostics: every mistake folio's own compiler finds (a lex error, the
//! scene rules, escapes, and lish mistakes inside `{...}` blocks, all placed in
//! the folio document), plus unknown-op warnings (when a host vocabulary is
//! loaded) and unknown-scene warnings.

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");
const lish_lsp = @import("lish_lsp");
const blocks = @import("blocks.zig");
const scenes = @import("scenes.zig");

const Allocator = std.mem.Allocator;
const Diagnostic = lish_lsp.diagnostics.Diagnostic;
const LineTable = lish_lsp.diagnostics.LineTable;
const LishRegistry = lish_lsp.lish_registry.LishRegistry;

/// Collect every diagnostic for the folio document, as folio-absolute byte
/// spans. `warn_unknown_ops` should be set only when a host vocabulary is
/// loaded, so an unconfigured project doesn't flag its (real) host ops.
pub fn collect(source: []const u8, registry: *const LishRegistry, warn_unknown_ops: bool, allocator: Allocator) Allocator.Error![]Diagnostic {
    var out: std.ArrayList(Diagnostic) = .empty;
    errdefer out.deinit(allocator);

    const lexed = try blocks.lexOnce(source, allocator);
    defer allocator.free(lexed.tokens);

    if (lexed.problem) |problem| {
        try out.append(allocator, .{
            .start_byte = @intCast(problem.offset),
            .end_byte = @intCast(problem.offset + 1),
            .severity = .err,
            .message = try allocator.dupe(u8, folio.lexer.lexErrorMessage(problem.err)),
        });
    } else {
        try collectCompileErrors(source, lexed.tokens, &out, allocator);

        if (warn_unknown_ops) {
            const blks = try blocks.collect(source, lexed.tokens, allocator);
            defer allocator.free(blks);
            for (blks) |block| try collectUnknownOps(try lish.parser.parse(allocator, block.text), block, registry, &out, allocator);
        }
    }

    try collectUnknownScenes(source, lexed.tokens, &out, allocator);

    return out.toOwnedSlice(allocator);
}

fn collectCompileErrors(source: []const u8, tokens: []const folio.token.Token, out: *std.ArrayList(Diagnostic), allocator: Allocator) Allocator.Error!void {
    // Builds the whole programme just to read its errors; lish has no check-only validation yet (roadmap).
    var result = try folio.compileLexed(source, tokens, allocator);
    switch (result) {
        .ok => |*programme| programme.deinit(),
        .err => |*errors| {
            defer errors.deinit();
            for (errors.items()) |problem| try out.append(allocator, try diagnosticOf(source, problem, allocator));
        },
    }
}

fn diagnosticOf(source: []const u8, problem: folio.programme.CompileError, allocator: Allocator) Allocator.Error!Diagnostic {
    // A mistake with no one place, like a missing `::main`, marks the first line.
    const span = problem.span orelse folio.programme.Span{ .start = 0, .end = lineEndFrom(source, 0) };
    return .{
        .start_byte = @intCast(span.start),
        .end_byte = @intCast(span.end),
        .severity = .err,
        .message = try allocator.dupe(u8, problem.message),
    };
}

/// Warn on a `scene "x"` jump where no `::x` declaration exists in the document.
fn collectUnknownScenes(source: []const u8, tokens: []const folio.token.Token, out: *std.ArrayList(Diagnostic), allocator: Allocator) Allocator.Error!void {
    const decls = try scenes.declarations(source, tokens, allocator);
    defer allocator.free(decls);
    const refs = try scenes.references(source, tokens, allocator);
    defer allocator.free(refs);

    for (refs) |ref| {
        if (hasDeclaration(decls, ref.name)) continue;
        try out.append(allocator, .{
            .start_byte = ref.start,
            .end_byte = ref.end,
            .severity = .warning,
            .message = try std.fmt.allocPrint(allocator, "unknown scene: {s}", .{ref.name}),
        });
    }
}

fn hasDeclaration(decls: []const scenes.Declaration, name: []const u8) bool {
    for (decls) |d| if (std.mem.eql(u8, d.name, name)) return true;
    return false;
}

/// Flag each head-position operator the registry doesn't know (a typo, or a host
/// op the loaded vocabulary is missing). Argument identifiers are not checked.
fn collectUnknownOps(root: *const lish.ast.AstNode, block: blocks.Block, registry: *const LishRegistry, out: *std.ArrayList(Diagnostic), allocator: Allocator) Allocator.Error!void {
    const spans = try lish_lsp.ast_walk.collect(root, allocator);
    defer allocator.free(spans);
    for (spans) |span| {
        if (span.role != .operator) continue;
        const name = block.text[span.start..span.end];
        if (registry.classifyOperator(name) != .unknown) continue;
        try out.append(allocator, .{
            .start_byte = span.start + block.start,
            .end_byte = span.end + block.start,
            .severity = .warning,
            .message = try std.fmt.allocPrint(allocator, "unknown operation: {s}", .{name}),
        });
    }
}

fn lineEndFrom(source: []const u8, from: u32) u32 {
    const nl = std.mem.indexOfScalar(u8, source[from..], folio.token.NEWLINE) orelse return @intCast(source.len);
    return from + @as(u32, @intCast(nl));
}

const testing = std.testing;

fn collectStd(source: []const u8, warn_unknown: bool, a: Allocator) ![]Diagnostic {
    var registry = try LishRegistry.init(a);
    defer registry.deinit();
    return collect(source, &registry, warn_unknown, a);
}

test "clean folio document yields no diagnostics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const diags = try collectStd("::main\n{ concat \"a\" \"b\" }\n", false, arena.allocator());
    try testing.expectEqual(@as(usize, 0), diags.len);
}

test "lish parse error inside a block is offset into the folio document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Unbalanced paren inside the block on line 1.
    const diags = try collectStd("::main\n{ (concat \"a\" }\n", false, arena.allocator());
    try testing.expect(diags.len >= 1);
    try testing.expectEqual(lish_lsp.diagnostics.Severity.err, diags[0].severity);
    // The error sits on line 1, not line 0 (offset applied).
    const table = try LineTable.build("::main\n{ (concat \"a\" }\n", arena.allocator());
    try testing.expectEqual(@as(u32, 1), table.position(diags[0].start_byte).line);
}

test "unknown op warns only when host ops are loaded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "::main\n{ nay-such-op 1 }\n";
    try testing.expectEqual(@as(usize, 0), (try collectStd(src, false, a)).len);
    const warned = try collectStd(src, true, a);
    try testing.expect(warned.len >= 1);
    try testing.expectEqual(lish_lsp.diagnostics.Severity.warning, warned[0].severity);
}

test "jump to an undeclared scene warns; a declared one does not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `gone` is never declared; `shop` is.
    const src = "::main\n%{ scene \"gone\" }\n::shop\nHi.\n";
    const diags = try collectStd(src, false, a);
    try testing.expectEqual(@as(usize, 1), diags.len);
    try testing.expectEqual(lish_lsp.diagnostics.Severity.warning, diags[0].severity);

    const ok = try collectStd("::main\n%{ scene \"shop\" }\n::shop\nHi.\n", false, a);
    try testing.expectEqual(@as(usize, 0), ok.len);
}

test "unclosed brace yields a folio error at the offending brace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "::main\nWait { delay\n";
    const diags = try collectStd(src, false, a);
    try testing.expectEqual(@as(usize, 1), diags.len);
    try testing.expectEqual(lish_lsp.diagnostics.Severity.err, diags[0].severity);
    // The error points at the `{` on line 1, not the document origin.
    const table = try LineTable.build(src, a);
    const pos = table.position(diags[0].start_byte);
    try testing.expectEqual(@as(u32, 1), pos.line);
    try testing.expectEqual(folio.token.BLOCK_OPEN, src[diags[0].start_byte]);
}

test "the editor shows folio's own mistakes in folio's words, a missing main on the first line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source = "Early.\n::shop\n#\"a\\q\"\n::shop\nB\n";
    const diags = try collectStd(source, false, arena.allocator());

    const expected = [_]struct { message: []const u8, marks: []const u8 }{
        .{ .message = "this comes before the first scene, so it is never shown", .marks = "Early." },
        .{ .message = "unknown escape sequence: \\q", .marks = "\\q" },
        .{ .message = "scene 'shop' is already defined at 2:1", .marks = "::shop" },
        .{ .message = "there is no '::main' scene, where the story starts", .marks = "Early." },
    };
    try testing.expectEqual(expected.len, diags.len);
    for (expected, diags) |want, diag| {
        try testing.expectEqualStrings(want.message, diag.message);
        try testing.expectEqualStrings(want.marks, source[diag.start_byte..diag.end_byte]);
        try testing.expectEqual(lish_lsp.diagnostics.Severity.err, diag.severity);
    }
}

test "diagnostics never lose a block's error: they report it or fail with OutOfMemory" {
    var registry = try LishRegistry.init(testing.allocator);
    defer registry.deinit();
    const source = "::main\n{ (concat \"a\" }\n";
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var fail_once = lish.fail_once.FailOnceAllocator.init(arena.allocator(), fail_index);
        const found = collect(source, &registry, false, fail_once.allocator()) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expectEqual(@as(usize, 1), found.len);
        if (!fail_once.failed) break;
    }
}

test "one lex still feeds every diagnostics producer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source =
        "::main\n" ++
        "%{ scene \"gone\" }\n" ++
        "{ nay-such-op 1 }\n" ++
        "#\"a\\q\"\n";

    const diags = try collectStd(source, true, arena.allocator());
    const expected = [_]struct { message: []const u8, marks: []const u8, severity: lish_lsp.diagnostics.Severity }{
        .{ .message = "unknown escape sequence: \\q", .marks = "\\q", .severity = .err },
        .{ .message = "unknown operation: scene", .marks = "scene", .severity = .warning },
        .{ .message = "unknown operation: nay-such-op", .marks = "nay-such-op", .severity = .warning },
        .{ .message = "unknown scene: gone", .marks = "gone", .severity = .warning },
    };
    try testing.expectEqual(expected.len, diags.len);
    for (expected, diags) |want, diag| {
        try testing.expectEqualStrings(want.message, diag.message);
        try testing.expectEqualStrings(want.marks, source[diag.start_byte..diag.end_byte]);
        try testing.expectEqual(want.severity, diag.severity);
    }
}

test "a lex error is the only diagnostic even when the scene rules also fail" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source = "{ say 1";
    const diags = try collectStd(source, true, arena.allocator());
    try testing.expectEqual(@as(usize, 1), diags.len);
    try testing.expectEqualStrings("this block is never closed", diags[0].message);
    try testing.expectEqualStrings("{", source[diags[0].start_byte..diags[0].end_byte]);
}
