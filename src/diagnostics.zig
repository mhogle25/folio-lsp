//! folio diagnostics: lish parse errors inside `{...}` blocks (offset into the
//! folio document) and unknown-op warnings (when a host vocabulary is loaded),
//! plus a coarse error when the folio document itself won't lex.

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
pub fn collect(source: []const u8, registry: *const LishRegistry, warn_unknown_ops: bool, table: LineTable, allocator: Allocator) Allocator.Error![]Diagnostic {
    var out: std.ArrayList(Diagnostic) = .empty;
    errdefer out.deinit(allocator);

    // A document that won't lex gets one diagnostic at the offending token;
    // without a token stream there are no blocks to inspect.
    var err_offset: usize = 0;
    if (folio.lexer.tokenizeReporting(source, allocator, &err_offset)) |toks| {
        allocator.free(toks);
    } else |err| {
        const start: u32 = @intCast(err_offset);
        try out.append(allocator, .{ .start_byte = start, .end_byte = lineEndFrom(source, start), .severity = .err, .message = folioLexMessage(err) });
        return out.toOwnedSlice(allocator);
    }

    const blks = try blocks.collect(source, table, allocator);
    defer allocator.free(blks);
    for (blks) |block| {
        const root = try lish.parser.parse(allocator, block.text);

        var block_diags: std.ArrayList(Diagnostic) = .empty;
        defer block_diags.deinit(allocator);
        try lish_lsp.diagnostics.collect(root, &block_diags, allocator);
        for (block_diags.items) |d| try out.append(allocator, offset(d, block.start));

        if (warn_unknown_ops) try collectUnknownOps(root, block, registry, &out, allocator);
    }

    try collectUnknownScenes(source, table, &out, allocator);

    return out.toOwnedSlice(allocator);
}

/// Warn on a `scene "x"` jump where no `::x` declaration exists in the document.
fn collectUnknownScenes(source: []const u8, table: LineTable, out: *std.ArrayList(Diagnostic), allocator: Allocator) Allocator.Error!void {
    const decls = try scenes.declarations(source, allocator);
    defer allocator.free(decls);
    const refs = try scenes.references(source, table, allocator);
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

fn offset(d: Diagnostic, by: u32) Diagnostic {
    return .{ .start_byte = d.start_byte + by, .end_byte = d.end_byte + by, .severity = d.severity, .message = d.message };
}

fn lineEndFrom(source: []const u8, from: u32) u32 {
    const nl = std.mem.indexOfScalar(u8, source[from..], folio.token.NEWLINE) orelse return @intCast(source.len);
    return from + @as(u32, @intCast(nl));
}

fn folioLexMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.UnclosedBrace => "unclosed '{' block",
        error.UnclosedString => "unclosed sigil string",
        error.EmptySceneName => "scene marker '::' needs a name",
        else => "folio syntax error",
    };
}

const testing = std.testing;

fn collectStd(source: []const u8, warn_unknown: bool, a: Allocator) ![]Diagnostic {
    var registry = try LishRegistry.init(a);
    defer registry.deinit();
    const table = try LineTable.build(source, a);
    return collect(source, &registry, warn_unknown, table, a);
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

test "diagnostics never lose a block's error: they report it or fail with OutOfMemory" {
    var registry = try LishRegistry.init(testing.allocator);
    defer registry.deinit();
    const source = "::main\n{ (concat \"a\" }\n";
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var fail_once = lish.fail_once.FailOnceAllocator.init(arena.allocator(), fail_index);
        const table = try LineTable.build(source, arena.allocator());
        const found = collect(source, &registry, false, table, fail_once.allocator()) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expectEqual(@as(usize, 1), found.len);
        if (!fail_once.failed) break;
    }
}
