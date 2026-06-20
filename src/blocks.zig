//! Enumerate the lish `{...}` blocks in a folio document, with byte-precise
//! content ranges, so the server can delegate each block's lish to the lish_lsp
//! analysis engines (the LSP analog of tree-sitter-folio's lish injection).
//!
//! folio's lexer is the source of truth for *which* `{...}` are blocks (it
//! resolves the sigil / string / comment context). We use it to locate each
//! block, then `lish.findExpressionBoundary` (the same shared function folio's
//! lexer itself uses) for the exact content byte range -- folio's lexer trims
//! the block's value, so offsets can't be derived from the token text alone.

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");
const lish_lsp = @import("lish_lsp");

const LineTable = lish_lsp.diagnostics.LineTable;
const TokenType = folio.token.TokenType;

pub const Block = struct {
    /// Byte range of the lish content inside the braces (excludes `{` and `}`).
    start: u32,
    end: u32,
    /// The lish source text of the block; aliases the document source.
    text: []const u8,
};

fn isBlock(t: TokenType) bool {
    return switch (t) {
        .lish_inline, .lish_defer, .instant_lish, .char_lish => true,
        else => false,
    };
}

/// Bytes from the token start to its `{`: 0 for a bare `{` (lish_inline), 1 for
/// a sigil-prefixed `#{` / `%{` / `@{`.
fn braceOffset(t: TokenType) u32 {
    return switch (t) {
        .lish_inline => 0,
        else => 1,
    };
}

/// Enumerate the blocks in `source`. The caller owns the returned slice
/// (allocated in `allocator`); each `text` aliases into `source`. A folio lex
/// error yields no blocks (degraded, never a crash).
pub fn collect(source: []const u8, table: LineTable, allocator: std.mem.Allocator) ![]Block {
    const tokens = folio.lexer.tokenize(source, allocator) catch return allocator.alloc(Block, 0);
    defer allocator.free(tokens);

    var blocks: std.ArrayListUnmanaged(Block) = .empty;
    errdefer blocks.deinit(allocator);

    for (tokens) |t| {
        if (!isBlock(t.token_type)) continue;
        // folio lexer line/col are 1-indexed; LineTable is 0-indexed.
        const token_start = table.byteAt(t.line - 1, t.column - 1);
        const brace = token_start + braceOffset(t.token_type);
        if (brace >= source.len or source[brace] != '{') continue;
        const content_start = brace + 1;
        const boundary = lish.findExpressionBoundary(source[content_start..], '{', '}') orelse continue;
        const content_end = content_start + @as(u32, @intCast(boundary));
        try blocks.append(allocator, .{
            .start = content_start,
            .end = content_end,
            .text = source[content_start..content_end],
        });
    }

    return blocks.toOwnedSlice(allocator);
}

const testing = std.testing;

test "collect finds each block's lish content with byte-precise ranges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source =
        "::main\n" ++
        "You wait{ delay medium } then go.\n" ++
        "#{ concat \"a\" \"b\" }\n" ++
        "%{ scene market }\n" ++
        ";;\n";

    const table = try LineTable.build(source, a);
    const blocks = try collect(source, table, a);

    try testing.expectEqual(@as(usize, 3), blocks.len);
    try testing.expectEqualStrings(" delay medium ", blocks[0].text);
    try testing.expectEqualStrings(" concat \"a\" \"b\" ", blocks[1].text);
    try testing.expectEqualStrings(" scene market ", blocks[2].text);
    // Ranges are exact: source[start..end] == text.
    for (blocks) |b| try testing.expectEqualStrings(b.text, source[b.start..b.end]);
}
