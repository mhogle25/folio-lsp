//! folio scene awareness: declarations (`::name`) and references (`scene "..."`
//! inside blocks). Drives scene-name completion, go-to-definition, and the
//! unknown-scene diagnostic.

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");
const lish_lsp = @import("lish_lsp");
const blocks = @import("blocks.zig");

const Allocator = std.mem.Allocator;
const tok = lish.token;
const LineTable = lish_lsp.diagnostics.LineTable;
const AstNode = lish.ast.AstNode;

pub const Declaration = struct { name: []const u8, name_start: u32, name_end: u32 };
pub const Reference = struct { name: []const u8, start: u32, end: u32 };

/// Every `::name` in the document, spanning just the name.
pub fn declarations(source: []const u8, tokens: []const folio.token.Token, allocator: Allocator) Allocator.Error![]Declaration {
    var out: std.ArrayListUnmanaged(Declaration) = .empty;
    errdefer out.deinit(allocator);
    for (tokens) |token| {
        if (token.token_type != .scene_decl) continue;
        const start: u32 = @intCast(folio.lexer.offsetOf(source, token.value));
        try out.append(allocator, .{ .name = token.value, .name_start = start, .name_end = start + @as(u32, @intCast(token.value.len)) });
    }
    return out.toOwnedSlice(allocator);
}

/// Every `scene "..."` jump with a literal name, spanning the text between the quotes; a computed name is skipped.
pub fn references(source: []const u8, tokens: []const folio.token.Token, allocator: Allocator) Allocator.Error![]Reference {
    var out: std.ArrayListUnmanaged(Reference) = .empty;
    errdefer out.deinit(allocator);

    const document_blocks = try blocks.collect(source, tokens, allocator);
    defer allocator.free(document_blocks);
    for (document_blocks) |block| {
        const root = try lish.parser.parse(allocator, block.text);
        try walk(root, block.start, &out, allocator);
    }
    return out.toOwnedSlice(allocator);
}

pub fn declarationsAt(source: []const u8, allocator: Allocator) Allocator.Error![]Declaration {
    const tokens = try blocks.tokensAt(source, allocator);
    defer allocator.free(tokens);
    return declarations(source, tokens, allocator);
}

pub fn referencesAt(source: []const u8, allocator: Allocator) Allocator.Error![]Reference {
    const tokens = try blocks.tokensAt(source, allocator);
    defer allocator.free(tokens);
    return references(source, tokens, allocator);
}

fn walk(node: *const AstNode, block_start: u32, out: *std.ArrayListUnmanaged(Reference), allocator: Allocator) Allocator.Error!void {
    switch (node.body) {
        .expression => |expression| {
            if (sceneArg(expression)) |arg| try out.append(allocator, .{
                .name = arg.name,
                .start = arg.node.position.start + 1 + block_start,
                .end = arg.node.position.end - 1 + block_start,
            });
            try walk(expression.id, block_start, out, allocator);
            for (expression.args) |memory| try walk(memory, block_start, out, allocator);
        },
        .scope_thunk => |inner| try walk(inner, block_start, out, allocator),
        else => {},
    }
}

/// A `scene` call's quoted-string first argument: its node, whose position
/// includes both quotes (a reference spans only the name between them), and the name.
const SceneArgument = struct {
    node: *const AstNode,
    name: []const u8,
};

fn sceneArg(expression: lish.ast.AstExpression) ?SceneArgument {
    const op = lish_lsp.ast_walk.bareIdentifierName(expression.id) orelse return null;
    if (!std.mem.eql(u8, op, folio.ops.SCENE_ID)) return null;
    if (expression.args.len == 0) return null;
    const arg = expression.args[0];
    return .{ .node = arg, .name = quotedString(arg) orelse return null };
}

fn quotedString(node: *const AstNode) ?[]const u8 {
    if (node.quote == null) return null;
    const value = switch (node.body) {
        .value_literal => |value| value,
        else => return null,
    };
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

/// Where the scene name being typed starts (block-local, just after the quote) when `cursor` is inside `scene "..."`.
pub fn sceneCompletionStart(block_text: []const u8, cursor: u32) ?u32 {
    const open = openQuoteBefore(block_text, cursor) orelse return null;
    var i = open; // index of the opening quote
    while (i > 0 and std.ascii.isWhitespace(block_text[i - 1])) i -= 1;
    const word_end = i;
    while (i > 0 and isWordCharacter(block_text[i - 1])) i -= 1;
    if (!std.mem.eql(u8, block_text[i..word_end], folio.ops.SCENE_ID)) return null;
    return open + 1;
}

fn openQuoteBefore(text: []const u8, cursor: u32) ?u32 {
    var i: u32 = 0;
    var in_string = false;
    var quote: u8 = 0;
    var open_index: u32 = 0;
    const limit = @min(cursor, @as(u32, @intCast(text.len)));
    while (i < limit) : (i += 1) {
        const character = text[i];
        if (in_string) {
            if (character == tok.BACKSLASH) {
                i += 1;
            } else if (character == quote) {
                in_string = false;
            }
        } else if (character == tok.QUOTE_DOUBLE or character == tok.QUOTE_SINGLE) {
            in_string = true;
            quote = character;
            open_index = i;
        }
    }
    return if (in_string) open_index else null;
}

fn isWordBoundary(character: u8) bool {
    return switch (character) {
        tok.EXPRESSION_OPEN,
        tok.EXPRESSION_CLOSE,
        tok.LIST_OPEN,
        tok.LIST_CLOSE,
        tok.BLOCK_OPEN,
        tok.BLOCK_CLOSE,
        tok.QUOTE_DOUBLE,
        tok.QUOTE_SINGLE,
        => true,
        else => false,
    };
}

fn isWordCharacter(character: u8) bool {
    return !std.ascii.isWhitespace(character) and !isWordBoundary(character);
}

const testing = std.testing;

test "declarations enumerates scene names with spans" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source = "::intro\nHi.\n::shop\nWelcome.\n";
    const declared = try declarationsAt(source, arena.allocator());
    try testing.expectEqual(@as(usize, 2), declared.len);
    try testing.expectEqualStrings("intro", declared[0].name);
    try testing.expectEqualStrings("shop", declared[1].name);
    try testing.expectEqualStrings("shop", source[declared[1].name_start..declared[1].name_end]);
}

test "references finds scene jumps with folio-absolute spans" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const source = "::main\nGo %{ scene \"shop\" } now.\n";
    const table = try LineTable.build(source, memory);
    const jumps = try referencesAt(source, memory);
    try testing.expectEqual(@as(usize, 1), jumps.len);
    try testing.expectEqualStrings("shop", jumps[0].name);
    // The span is the string content, offset to line 1 (inside the block).
    try testing.expectEqualStrings("shop", source[jumps[0].start..jumps[0].end]);
    try testing.expectEqual(@as(u32, 1), table.position(jumps[0].start).line);
}

test "references span the text between the quotes, even with an escaped quote inside" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const source = "::main\nGo %{ scene \"say \\\"hi\\\"\" } now.\n";
    const jumps = try referencesAt(source, memory);
    try testing.expectEqual(@as(usize, 1), jumps.len);
    try testing.expectEqualStrings("say \"hi\"", jumps[0].name);
    try testing.expectEqualStrings("say \\\"hi\\\"", source[jumps[0].start..jumps[0].end]);
}

test "an unquoted scene argument is not a jump" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const jumps = try referencesAt("::main\n{ scene shop }\n::shop\n", arena.allocator());
    try testing.expectEqual(@as(usize, 0), jumps.len);
}

test "sceneCompletionStart detects a scene name being typed" {
    // `scene "sh|` -> content starts at index 7 (after the quote at 6).
    try testing.expectEqual(@as(?u32, 7), sceneCompletionStart("scene \"sh", 9));
    try testing.expectEqual(@as(?u32, 7), sceneCompletionStart("scene \"\"", 7));
    // not inside the string
    try testing.expectEqual(@as(?u32, null), sceneCompletionStart("scene \"x\" ", 10));
    // a different op
    try testing.expectEqual(@as(?u32, null), sceneCompletionStart("say \"hi", 7));
}

test "references never drop a jump: they find it or fail with OutOfMemory" {
    const source = "::main\n%{ scene \"shop\" }\n::shop\nHi.\n";
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var fail_once = lish.fail_once.FailOnceAllocator.init(arena.allocator(), fail_index);
        const found = referencesAt(source, fail_once.allocator()) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expectEqual(@as(usize, 1), found.len);
        if (!fail_once.failed) break;
    }
}
