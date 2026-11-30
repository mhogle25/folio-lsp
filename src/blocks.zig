//! Enumerate the lish `{...}` blocks in a folio document with byte-precise
//! content ranges, so the server can delegate each block's lish to lish_lsp.
//! folio's lexer finds which `{...}` are blocks; `lish.findExpressionBoundary`
//! gives the exact range (the lexer trims the value, so offsets can't come from
//! the token text).

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");

const tok = folio.token;
const Token = folio.token.Token;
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
/// The document's folio tokens, or none when it doesn't lex (diagnostics report that error).
pub fn tokensOrNone(source: []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![]Token {
    return folio.lexer.tokenize(source, allocator) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnclosedBrace, error.UnclosedString, error.EmptySceneName => allocator.alloc(Token, 0),
    };
}

pub fn collect(source: []const u8, allocator: std.mem.Allocator) ![]Block {
    const tokens = try tokensOrNone(source, allocator);
    defer allocator.free(tokens);

    var blocks: std.ArrayListUnmanaged(Block) = .empty;
    errdefer blocks.deinit(allocator);

    for (tokens) |t| {
        if (!isBlock(t.token_type)) continue;
        const brace: u32 = @intCast(t.start + braceOffset(t.token_type));
        if (brace >= source.len or source[brace] != tok.BLOCK_OPEN) continue;
        const content_start = brace + 1;
        const boundary = lish.findExpressionBoundary(source[content_start..], tok.BLOCK_OPEN, tok.BLOCK_CLOSE) orelse continue;
        const content_end = content_start + @as(u32, @intCast(boundary));
        try blocks.append(allocator, .{
            .start = content_start,
            .end = content_end,
            .text = source[content_start..content_end],
        });
    }

    return blocks.toOwnedSlice(allocator);
}

/// The block whose lish content contains `cursor`, if any. The bounds are
/// inclusive of both ends, so completion fires right after the opening `{` and
/// right before the closing `}`.
pub fn containing(blocks: []const Block, cursor: u32) ?Block {
    for (blocks) |block| {
        if (cursor >= block.start and cursor <= block.end) return block;
    }
    return null;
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

    const blocks = try collect(source, a);

    try testing.expectEqual(@as(usize, 3), blocks.len);
    try testing.expectEqualStrings(" delay medium ", blocks[0].text);
    try testing.expectEqualStrings(" concat \"a\" \"b\" ", blocks[1].text);
    try testing.expectEqualStrings(" scene market ", blocks[2].text);
    // Ranges are exact: source[start..end] == text.
    for (blocks) |b| try testing.expectEqualStrings(b.text, source[b.start..b.end]);
}

test "a block after a sigil string or non-ASCII dialogue is still found" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source = "::main\n#\"hi\" { say 1 }\n\u{e9}t\u{e9} \u{1f600} %{ say 2 }\n";

    const blocks = try collect(source, arena.allocator());
    try testing.expectEqual(@as(usize, 2), blocks.len);
    try testing.expectEqualStrings(" say 1 ", blocks[0].text);
    try testing.expectEqualStrings(" say 2 ", blocks[1].text);
    for (blocks) |block| try testing.expectEqualStrings(block.text, source[block.start..block.end]);
}

test "collect never drops a block: it finds it or fails with OutOfMemory; a file that won't lex has none" {
    const source = "::s\n{ say 1 }\n";
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var fail_once = lish.fail_once.FailOnceAllocator.init(arena.allocator(), fail_index);
        const found = collect(source, fail_once.allocator()) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expectEqual(@as(usize, 1), found.len);
        if (!fail_once.failed) break;
    }

    const unlexable = try tokensOrNone("::main\n{ unclosed\n", testing.allocator);
    defer testing.allocator.free(unlexable);
    try testing.expectEqual(@as(usize, 0), unlexable.len);
}
