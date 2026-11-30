//! Enumerate the lish `{...}` blocks in a folio document with byte-precise
//! content ranges, so the server can delegate each block's lish to lish_lsp.
//! folio's lexer finds which `{...}` are blocks; `lish.findExpressionBoundary`
//! gives the exact range (the lexer trims the value, so offsets can't come from
//! the token text).

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");

const Allocator = std.mem.Allocator;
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

pub const LexProblem = struct {
    err: folio.lexer.LexError,
    offset: usize,
};

pub const Lexed = struct {
    /// Caller owns this slice, including the empty slice on a lex error.
    tokens: []Token,
    problem: ?LexProblem,
};

/// Lex the document once, keeping the place of a folio lex error for diagnostics.
pub fn lexOnce(source: []const u8, allocator: std.mem.Allocator) Allocator.Error!Lexed {
    var error_offset: usize = 0;
    const tokens = folio.lexer.tokenizeReporting(source, allocator, &error_offset) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |problem| return .{
            .tokens = try allocator.alloc(Token, 0),
            .problem = .{ .err = problem, .offset = error_offset },
        },
    };
    return .{ .tokens = tokens, .problem = null };
}

/// Lex for a feature that has no diagnostic of its own; a document that won't lex has no blocks.
pub fn tokensAt(source: []const u8, allocator: std.mem.Allocator) Allocator.Error![]Token {
    return (try lexOnce(source, allocator)).tokens;
}

/// Enumerate the blocks in `source`; the caller owns the returned slice and each `text` aliases `source`.
pub fn collect(source: []const u8, tokens: []const Token, allocator: std.mem.Allocator) ![]Block {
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

fn collected(source: []const u8, allocator: Allocator) ![]Block {
    const tokens = try tokensAt(source, allocator);
    defer allocator.free(tokens);
    return collect(source, tokens, allocator);
}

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

    const blocks = try collected(source, a);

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

    const blocks = try collected(source, arena.allocator());
    try testing.expectEqual(@as(usize, 2), blocks.len);
    try testing.expectEqualStrings(" say 1 ", blocks[0].text);
    try testing.expectEqualStrings(" say 2 ", blocks[1].text);
    for (blocks) |block| try testing.expectEqualStrings(block.text, source[block.start..block.end]);
}

test "collect never drops a block: it finds it or fails with OutOfMemory" {
    const source = "::s\n{ say 1 }\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try tokensAt(source, arena.allocator());
    defer arena.allocator().free(tokens);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var attempt = std.heap.ArenaAllocator.init(testing.allocator);
        defer attempt.deinit();
        var fail_once = lish.fail_once.FailOnceAllocator.init(attempt.allocator(), fail_index);
        const found = collect(source, tokens, fail_once.allocator()) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expectEqual(@as(usize, 1), found.len);
        if (!fail_once.failed) break;
    }
}

test "lexOnce reports a folio lex error and its place" {
    const unlexable = "::main\n{ unclosed\n";
    const lexed = try lexOnce(unlexable, testing.allocator);
    defer testing.allocator.free(lexed.tokens);
    try testing.expectEqual(@as(usize, 0), lexed.tokens.len);
    const problem = lexed.problem orelse return error.TestExpectedProblem;
    try testing.expectEqual(error.UnclosedBrace, problem.err);
    try testing.expectEqual(@as(usize, 7), problem.offset);
}
