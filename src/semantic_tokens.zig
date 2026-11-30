//! folio's structure tokens (scenes, beats, sigil strings) merged with the lish
//! inside each `{...}` block, delta-encoded into LSP's token stream.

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

// Types come from lish-lsp so lish-in-blocks colors identically; modifiers carry
// folio's render modes (`#` instant, `@` typewriter, `%` deferred).
pub const TOKEN_TYPES = lish_lsp.semantic_tokens.TOKEN_TYPES;
pub const TOKEN_MODIFIERS = [_][]const u8{ "instant", "typewriter", "deferred" };

fn typeIndex(comptime name: []const u8) u32 {
    return comptime (indexIn(&TOKEN_TYPES, name) orelse @compileError("token type not in legend: " ++ name));
}

fn modBit(comptime name: []const u8) u32 {
    const bit = comptime (indexIn(&TOKEN_MODIFIERS, name) orelse @compileError("modifier not in legend: " ++ name));
    return @as(u32, 1) << @intCast(bit);
}

fn indexIn(comptime names: []const []const u8, comptime name: []const u8) ?u32 {
    for (names, 0..) |entry, i| {
        if (std.mem.eql(u8, entry, name)) return @intCast(i);
    }
    return null;
}

const TYPE_STRING = typeIndex("string");
const TYPE_FUNCTION = typeIndex("function");
const TYPE_KEYWORD = typeIndex("keyword");

/// Byte offset of `value` within `source`. folio's lexer returns token values as
/// sub-slices of the source (scene names, string bodies), so pointer arithmetic
/// recovers their exact byte position even though tokens carry only line/column.
// Scene `::` and beat `;;` are keywords; the scene name is a function (a
// navigable label); sigil strings are strings tagged with their render mode.
fn structureTokens(source: []const u8, tokens: []const folio.token.Token, allocator: Allocator) Allocator.Error![]Token {
    var out: std.ArrayList(Token) = .empty;
    errdefer out.deinit(allocator);

    for (tokens) |t| {
        const start: u32 = @intCast(t.start);
        switch (t.token_type) {
            .scene_decl => {
                // `::` sigil, then the trimmed scene name (a source sub-slice).
                try out.append(allocator, .{ .start = start, .end = start + 2, .type_index = TYPE_KEYWORD });
                const name_start: u32 = @intCast(folio.lexer.offsetOf(source, t.value));
                try out.append(allocator, .{ .start = name_start, .end = name_start + @as(u32, @intCast(t.value.len)), .type_index = TYPE_FUNCTION });
            },
            .beat_break => {
                try out.append(allocator, .{ .start = start, .end = start + 2, .type_index = TYPE_KEYWORD });
            },
            .instant_string, .char_string => {
                // Whole literal: sigil + open quote + body + close quote.
                const body_start: u32 = @intCast(folio.lexer.offsetOf(source, t.value));
                const literal_end = body_start + @as(u32, @intCast(t.value.len)) + 1;
                const mode = if (t.token_type == .instant_string) modBit("instant") else modBit("typewriter");
                try out.append(allocator, .{ .start = start, .end = literal_end, .type_index = TYPE_STRING, .modifiers = mode });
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
pub fn collect(source: []const u8, tokens: []const folio.token.Token, registry: *const LishRegistry, allocator: Allocator) Allocator.Error![]Token {
    var out: std.ArrayList(Token) = .empty;
    errdefer out.deinit(allocator);

    const structure = try structureTokens(source, tokens, allocator);
    defer allocator.free(structure);
    try out.appendSlice(allocator, structure);

    const blks = try blocks_mod.collect(source, tokens, allocator);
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

    lish_lsp.sorting.sortByStart(Token, out.items);
    return out.toOwnedSlice(allocator);
}

/// Return LSP's delta-encoded semantic-token stream for `source`.
pub fn encode(source: []const u8, registry: *const LishRegistry, allocator: Allocator) Allocator.Error![]u32 {
    const lexed = try blocks_mod.lexOnce(source, allocator);
    defer allocator.free(lexed.tokens);
    const table = try LineTable.build(source, allocator);
    const tokens = try collect(source, lexed.tokens, registry, allocator);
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

test "sigil strings span the whole literal and carry their render mode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `#"hi"` instant: line 1, char 0, length 5, string + instant modifier.
    const instant = try encodeStd("::s\n#\"hi\"\n", a);
    try testing.expectEqualSlices(u32, &.{ 1, 0, 5, TYPE_STRING, modBit("instant") }, instant[10..15]);

    // `@"hi"` typewriter: same span, typewriter modifier.
    const typewriter = try encodeStd("::s\n@\"hi\"\n", a);
    try testing.expectEqualSlices(u32, &.{ 1, 0, 5, TYPE_STRING, modBit("typewriter") }, typewriter[10..15]);
}

test "modifier bits follow the legend's order" {
    try testing.expectEqual(@as(u32, 1), modBit("instant"));
    try testing.expectEqual(@as(u32, 2), modBit("typewriter"));
    try testing.expectEqual(@as(u32, 4), modBit("deferred"));
}

test "collect returns structure and block tokens in source order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var registry = try LishRegistry.init(a);
    defer registry.deinit();

    // The block precedes the scene line: structure tokens are appended first,
    // so they must be merged back into source order before delta encoding.
    const source = "{ + 1 2 }\n::main\n";
    const lexed = try blocks_mod.lexOnce(source, a);
    defer a.free(lexed.tokens);
    const tokens = try collect(source, lexed.tokens, &registry, a);
    defer a.free(tokens);
    try testing.expect(tokens.len > 2);
    for (tokens[1..], 1..) |token, i| try testing.expect(tokens[i - 1].start <= token.start);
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
