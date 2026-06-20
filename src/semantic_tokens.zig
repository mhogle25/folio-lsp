//! folio semantic tokens: folio's own structure (scene declarations, beat
//! breaks, sigil strings) plus the lish inside each `{...}` block, delegated to
//! the lish_lsp engine and offset into the outer document. The merged,
//! source-ordered tokens become LSP's delta-encoded u32 stream.
//!
//! We reuse lish-lsp's legend verbatim, so a theme styles lish-in-folio
//! identically to standalone lish; folio's structure tokens borrow the same
//! standard types (scenes as keywords, sigil strings as strings).

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");
const lish_lsp = @import("lish_lsp");
const blocks_mod = @import("blocks.zig");

const Allocator = std.mem.Allocator;
const LineTable = lish_lsp.diagnostics.LineTable;
const Token = lish_lsp.semantic_tokens.Token;
const LishRegistry = lish_lsp.lish_registry.LishRegistry;
const TokenType = folio.token.TokenType;

/// The legend advertised to clients: lish-lsp's, reused unchanged.
pub const TOKEN_TYPES = lish_lsp.semantic_tokens.TOKEN_TYPES;
pub const TOKEN_MODIFIERS = lish_lsp.semantic_tokens.TOKEN_MODIFIERS;

/// Resolve a legend index by name at compile time, so folio's structure tokens
/// track lish-lsp's legend instead of copying brittle literal indices.
fn typeIndex(comptime name: []const u8) u32 {
    return comptime blk: {
        for (TOKEN_TYPES, 0..) |entry, i| {
            if (std.mem.eql(u8, entry, name)) break :blk @as(u32, @intCast(i));
        }
        @compileError("token type not in legend: " ++ name);
    };
}

const TYPE_STRING = typeIndex("string");
const TYPE_FUNCTION = typeIndex("function");
const TYPE_KEYWORD = typeIndex("keyword");

/// Byte offset of `value` within `source`. folio's lexer returns token values as
/// sub-slices of the source (scene names, string bodies), so pointer arithmetic
/// recovers their exact byte position even though tokens carry only line/column.
fn offsetOf(source: []const u8, value: []const u8) u32 {
    return @intCast(@intFromPtr(value.ptr) - @intFromPtr(source.ptr));
}

fn lessByStart(_: void, a: Token, b: Token) bool {
    return a.start < b.start;
}

/// Emit semantic tokens for folio's own surface forms (everything but the lish
/// blocks, which `collect` delegates). Scene `::` and beat `;;` are keywords;
/// the scene name is a function (a navigable label); sigil strings are strings.
fn structureTokens(source: []const u8, table: LineTable, allocator: Allocator) Allocator.Error![]Token {
    const tokens = folio.lexer.tokenize(source, allocator) catch return allocator.alloc(Token, 0);
    defer allocator.free(tokens);

    var out: std.ArrayList(Token) = .empty;
    errdefer out.deinit(allocator);

    for (tokens) |t| {
        const start = table.byteAt(t.line - 1, t.column - 1);
        switch (t.token_type) {
            .scene_decl => {
                // `::` sigil, then the trimmed scene name (a source sub-slice).
                try out.append(allocator, .{ .start = start, .end = start + 2, .type_index = TYPE_KEYWORD });
                const name_start = offsetOf(source, t.value);
                try out.append(allocator, .{ .start = name_start, .end = name_start + @as(u32, @intCast(t.value.len)), .type_index = TYPE_FUNCTION });
            },
            .beat_break => {
                try out.append(allocator, .{ .start = start, .end = start + 2, .type_index = TYPE_KEYWORD });
            },
            .instant_string, .char_string => {
                // Span the whole literal: sigil + open quote + body + close quote.
                const body_start = offsetOf(source, t.value);
                const literal_end = body_start + @as(u32, @intCast(t.value.len)) + 1;
                try out.append(allocator, .{ .start = start, .end = literal_end, .type_index = TYPE_STRING });
            },
            else => {},
        }
    }

    return out.toOwnedSlice(allocator);
}

/// Collect every semantic token in the folio document as absolute byte spans,
/// sorted by start: folio's structure tokens merged with the lish tokens from
/// each `{...}` block (offset into the outer document). `registry` classifies
/// the lish operators inside blocks.
pub fn collect(source: []const u8, table: LineTable, registry: *const LishRegistry, allocator: Allocator) Allocator.Error![]Token {
    var out: std.ArrayList(Token) = .empty;
    errdefer out.deinit(allocator);

    const structure = try structureTokens(source, table, allocator);
    defer allocator.free(structure);
    try out.appendSlice(allocator, structure);

    const blks = try blocks_mod.collect(source, table, allocator);
    defer allocator.free(blks);
    for (blks) |block| {
        const lish_tokens = try lish_lsp.semantic_tokens.collect(block.text, registry, null, .expression, allocator);
        defer allocator.free(lish_tokens);
        for (lish_tokens) |lt| {
            try out.append(allocator, .{
                .start = lt.start + block.start,
                .end = lt.end + block.start,
                .type_index = lt.type_index,
            });
        }
    }

    std.mem.sort(Token, out.items, {}, lessByStart);
    return out.toOwnedSlice(allocator);
}

/// Parse `source` and return LSP's delta-encoded semantic-token stream.
pub fn encode(source: []const u8, registry: *const LishRegistry, allocator: Allocator) Allocator.Error![]u32 {
    const table = try LineTable.build(source, allocator);
    const tokens = try collect(source, table, registry, allocator);
    defer allocator.free(tokens);
    return lish_lsp.semantic_tokens.deltaEncode(tokens, table, allocator);
}

const testing = std.testing;

fn encodeStd(source: []const u8, allocator: Allocator) ![]u32 {
    var registry = try LishRegistry.init(allocator);
    defer registry.deinit();
    return encode(source, &registry, allocator);
}

test "scene declaration emits keyword sigil then function name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tokens = try encodeStd("::main\n", a);
    // `::` at line 0 char 0, length 2: keyword.
    try testing.expectEqualSlices(u32, &.{ 0, 0, 2, TYPE_KEYWORD, 0 }, tokens[0..5]);
    // `main` at char 2 (delta 2), length 4: function.
    try testing.expectEqualSlices(u32, &.{ 0, 2, 4, TYPE_FUNCTION, 0 }, tokens[5..10]);
}

test "beat break emits a keyword span" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tokens = try encodeStd("::s\n;;\n", a);
    // Tokens: `::`(kw), `s`(fn), `;;`(kw). The beat is the third, on line 1.
    try testing.expectEqualSlices(u32, &.{ 1, 0, 2, TYPE_KEYWORD, 0 }, tokens[10..15]);
}

test "sigil string spans sigil quote body and close quote" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `#"hi"` -> the whole 5-byte literal is a string.
    const tokens = try encodeStd("::s\n#\"hi\"\n", a);
    // third token (index 10..15): the string on line 1, char 0, length 5.
    try testing.expectEqualSlices(u32, &.{ 1, 0, 5, TYPE_STRING, 0 }, tokens[10..15]);
}

test "lish block tokens are offset into the outer folio document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `{ + 1 2 }` sits after the scene line; the lish inside is delegated, so a
    // builtin `+` (function) and two numbers must appear among the tokens.
    const tokens = try encodeStd("::s\n{ + 1 2 }\n", a);
    var functions: usize = 0;
    var numbers: usize = 0;
    var i: usize = 0;
    while (i + 5 <= tokens.len) : (i += 5) {
        if (tokens[i + 3] == TYPE_FUNCTION and tokens[i + 2] == 1) functions += 1;
        if (tokens[i + 3] == typeIndex("number")) numbers += 1;
    }
    // The `+` (length 1) plus the scene name `s` are both functions; require >=2.
    try testing.expect(functions >= 2);
    try testing.expectEqual(@as(usize, 2), numbers);
}
