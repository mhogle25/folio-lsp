//! folio LSP server: lifecycle + folio document model, reusing lish_lsp for the
//! plumbing and for analyzing the lish inside `{...}` blocks.

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");
const lish_lsp = @import("lish_lsp");

const tok = lish.token;
const core = lish_lsp.server_core;
const document_store = lish_lsp.document_store;
const lish_registry = lish_lsp.lish_registry;
const feature_encode = lish_lsp.feature_encode;
const lsp = lish_lsp.lsp_types;
const LineTable = lish_lsp.diagnostics.LineTable;
const semantic_tokens = @import("semantic_tokens.zig");
const diagnostics_mod = @import("diagnostics.zig");
const blocks = @import("blocks.zig");
const scenes = @import("scenes.zig");

pub const DocumentStore = document_store.DocumentStore;
pub const LishRegistry = lish_registry.LishRegistry;

/// Auto-discovered per-project host vocabulary (a game's `--dump-ops` output).
const PROJECT_VOCABULARY_FILE = "folio.ops.json";

const LINE_BREAKS = [_]u8{ tok.NEWLINE, tok.CARRIAGE_RETURN };
/// A scene jump names its scene in a lish string, which these end or escape.
const STRING_BREAKERS = [_]u8{ tok.QUOTE_DOUBLE, tok.BACKSLASH };

pub const Server = struct {
    pub const NAME = "folio-lsp";

    state: core.State = .uninitialized,
    should_exit: bool = false,
    exit_was_unclean: bool = false,
    writer: *std.Io.Writer,
    log: *std.Io.Writer,
    documents: DocumentStore,
    allocator: std.mem.Allocator,
    /// Filesystem io, set by `main`; used to read configured vocabulary files.
    io: std.Io = undefined,
    /// lish core + folio's own ops + configured host vocabularies, built lazily.
    registry: ?LishRegistry = null,
    /// Workspace roots from `initialize`. Owned by `allocator`.
    roots: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Host vocabulary file specs from `initializationOptions`. Owned by `allocator`.
    vocabulary_specs: std.ArrayListUnmanaged([]const u8) = .empty,
    /// True once a game vocabulary file actually merged ops; gates unknown-op
    /// warnings so an unconfigured project (folio core only) stays quiet.
    host_ops_loaded: bool = false,

    pub fn init(allocator: std.mem.Allocator, writer: *std.Io.Writer, log: *std.Io.Writer) Server {
        return .{
            .writer = writer,
            .log = log,
            .documents = DocumentStore.init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(server: *Server) void {
        server.documents.deinit();
        if (server.registry) |*registry| registry.deinit();
        for (server.roots.items) |root| server.allocator.free(root);
        server.roots.deinit(server.allocator);
        for (server.vocabulary_specs.items) |spec| server.allocator.free(spec);
        server.vocabulary_specs.deinit(server.allocator);
    }

    pub fn handle(server: *Server, body: []const u8, arena: std.mem.Allocator) !void {
        return core.handleMessage(server, body, arena);
    }

    pub fn dispatch(server: *Server, method: core.Method, id: ?std.json.Value, params: ?std.json.Value) !void {
        switch (method) {
            .initialize => try server.handleInitialize(id orelse return, params),
            .initialized => {},
            .shutdown => {
                const request_id = id orelse return;
                server.state = .shutdown;
                try server.sendNull(request_id);
            },
            .exit => {
                server.should_exit = true;
                server.exit_was_unclean = server.state != .shutdown;
            },
            .did_open => try server.handleDidOpen(params),
            .did_change => try server.handleDidChange(params),
            .did_close => server.handleDidClose(params),
            .semantic_tokens_full => try server.handleSemanticTokensFull(id orelse return, params),
            .completion => try server.handleCompletion(id orelse return, params),
            .definition => try server.handleDefinition(id orelse return, params),
            .references => try server.handleReferences(id orelse return, params),
            .document_symbol => try server.handleDocumentSymbol(id orelse return, params),
            .rename => try server.handleRename(id orelse return, params),
            .hover => try server.handleHover(id orelse return, params),
            .signature_help => try server.handleSignatureHelp(id orelse return, params),
        }
    }

    fn handleInitialize(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        try core.collectRoots(server.allocator, &server.roots, params);
        try core.collectVocabularySpecs(server.allocator, &server.vocabulary_specs, params);
        server.state = .initialized;

        try server.sendResult(id, lsp.InitializeResult{
            .capabilities = .{
                .semanticTokensProvider = .{
                    .legend = .{
                        .tokenTypes = &semantic_tokens.TOKEN_TYPES,
                        .tokenModifiers = &semantic_tokens.TOKEN_MODIFIERS,
                    },
                },
                .completionProvider = .{ .triggerCharacters = &.{"\""} },
                .hoverProvider = true,
                .definitionProvider = true,
                .referencesProvider = true,
                .documentSymbolProvider = true,
                .renameProvider = true,
                .signatureHelpProvider = .{ .triggerCharacters = &.{ "(", " " }, .retriggerCharacters = &.{" "} },
            },
            .serverInfo = .{ .name = "folio-lsp", .version = "0.0.0" },
        });
    }

    /// lish core plus folio's own ops (folio exposes them as `--dump-ops` JSON,
    /// loaded in process), built lazily on first feature use.
    fn ensureRegistry(server: *Server) !*LishRegistry {
        if (server.registry != null) return &server.registry.?;

        var registry = try LishRegistry.init(server.allocator);
        errdefer registry.deinit();
        var dump: std.Io.Writer.Allocating = .init(server.allocator);
        defer dump.deinit();
        folio.dumpOps(&dump.writer, server.allocator) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |other| return other,
        };
        _ = try registry.loadVocabulary(dump.written(), null);
        server.registry = registry;

        // Layer game-specific host ops from configured / auto-discovered files.
        const merged = try core.loadVocabularies(NAME, PROJECT_VOCABULARY_FILE, server.io, server.log, server.allocator, &server.registry.?, server.vocabulary_specs.items, server.roots.items);
        server.host_ops_loaded = merged > 0;
        return &server.registry.?;
    }

    fn handleSemanticTokensFull(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        const td = textDocumentOf(params) orelse return server.sendNull(id);
        const uri = core.stringField(td, "uri") orelse return server.sendNull(id);
        const doc = server.documents.get(uri) orelse return server.sendNull(id);

        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const registry = try server.ensureRegistry();
        const data = try semantic_tokens.encode(doc.text, registry, a);

        try server.sendResult(id, lsp.SemanticTokens{ .data = data });
    }

    /// The document, cursor byte, and line table for a position request.
    const DocCursor = struct { uri: []const u8, source: []const u8, table: LineTable, cursor: u32 };

    fn docCursor(server: *Server, params: ?std.json.Value, arena: std.mem.Allocator) !?DocCursor {
        const td = textDocumentOf(params) orelse return null;
        const uri = core.stringField(td, "uri") orelse return null;
        const doc = server.documents.get(uri) orelse return null;
        const position = core.positionOf(params) orelse return null;
        const table = try LineTable.build(doc.text, arena);
        return .{ .uri = uri, .source = doc.text, .table = table, .cursor = table.byteAt(position.line, position.character) };
    }

    /// `docCursor` plus the `{...}` block the cursor sits in; null in folio prose,
    /// where the block-delegated features have nothing to say.
    const Located = struct { block: blocks.Block, cursor: u32, table: LineTable, source: []const u8 };

    fn locate(server: *Server, params: ?std.json.Value, arena: std.mem.Allocator) !?Located {
        const dc = (try server.docCursor(params, arena)) orelse return null;
        const blks = try blocks.collect(dc.source, arena);
        const block = blocks.containing(blks, dc.cursor) orelse return null;
        return .{ .block = block, .cursor = dc.cursor, .table = dc.table, .source = dc.source };
    }

    fn handleCompletion(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const loc = (try server.locate(params, a)) orelse return server.sendResult(id, &[_]lsp.CompletionItem{});

        // Inside `scene "..."`, offer the document's scene names instead of lish.
        if (scenes.sceneCompletionStart(loc.block.text, loc.cursor - loc.block.start)) |content_start| {
            return server.completeScenes(id, loc, content_start + loc.block.start, a);
        }

        const registry = try server.ensureRegistry();
        const result = (try lish_lsp.completion.collect(loc.block.text, loc.cursor - loc.block.start, registry, null, .expression, a)) orelse
            return server.sendResult(id, &[_]lsp.CompletionItem{});

        // replace_start is block-local; offset it back into the folio document.
        // The cursor is already folio-absolute.
        const range_start = loc.table.position(result.replace_start + loc.block.start);
        const range_end = loc.table.position(loc.cursor);

        try server.sendResult(id, try feature_encode.completionList(a, result.items, range_start, range_end));
    }

    /// Completion items for the document's scene names, replacing the partial
    /// text from `content_start` (folio-absolute) to the cursor.
    fn completeScenes(server: *Server, id: std.json.Value, loc: Located, content_start: u32, a: std.mem.Allocator) !void {
        const decls = try scenes.declarations(loc.source, a);
        var items: std.ArrayListUnmanaged(lish_lsp.completion.Item) = .empty;
        for (decls) |d| try items.append(a, .{ .label = d.name, .kind = .variable, .detail = "scene", .documentation = "", .snippet = d.name });

        const range_start = loc.table.position(content_start);
        const range_end = loc.table.position(loc.cursor);

        try server.sendResult(id, try feature_encode.completionList(a, items.items, range_start, range_end));
    }

    /// Go-to-definition: a `scene "x"` jump resolves to the `::x` declaration.
    fn handleDefinition(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const dc = (try server.docCursor(params, a)) orelse return server.sendNull(id);
        const refs = try scenes.references(dc.source, a);
        const ref = refContaining(refs, dc.cursor) orelse return server.sendNull(id);
        const decls = try scenes.declarations(dc.source, a);
        const decl = declNamed(decls, ref.name) orelse return server.sendNull(id);

        try server.sendResult(id, locationOf(dc.uri, dc.table, decl.name_start, decl.name_end));
    }

    /// Find-references: every `scene "x"` jump to the scene named at the cursor
    /// (whether the cursor is on the `::x` declaration or a jump), plus the
    /// declaration itself when the client asks for it.
    fn handleReferences(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const dc = (try server.docCursor(params, a)) orelse return server.sendResult(id, &[_]lsp.Location{});
        const decls = try scenes.declarations(dc.source, a);
        const refs = try scenes.references(dc.source, a);
        const name = sceneNameAt(decls, refs, dc.cursor) orelse return server.sendResult(id, &[_]lsp.Location{});

        var locations: std.ArrayList(lsp.Location) = .empty;
        for (refs) |ref| {
            if (!std.mem.eql(u8, ref.name, name)) continue;
            try locations.append(a, locationOf(dc.uri, dc.table, ref.start, ref.end));
        }
        if (includeDeclaration(params)) for (decls) |d| {
            if (!std.mem.eql(u8, d.name, name)) continue;
            try locations.append(a, locationOf(dc.uri, dc.table, d.name_start, d.name_end));
        };
        try server.sendResult(id, locations.items);
    }

    /// Rename a scene: rewrite its `::name` declaration and every `scene "name"`
    /// jump to the new name in one WorkspaceEdit.
    fn handleRename(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const dc = (try server.docCursor(params, a)) orelse return server.sendNull(id);
        const new_name = newNameOf(params) orelse return server.sendNull(id);
        if (try sceneNameProblem(a, new_name)) |problem| return server.sendError(id, .invalid_params, problem);
        const decls = try scenes.declarations(dc.source, a);
        const refs = try scenes.references(dc.source, a);
        const name = sceneNameAt(decls, refs, dc.cursor) orelse return server.sendNull(id);

        const Span = struct { start: u32, end: u32 };
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        for (decls) |d| if (std.mem.eql(u8, d.name, name)) try spans.append(a, .{ .start = d.name_start, .end = d.name_end });
        for (refs) |r| if (std.mem.eql(u8, r.name, name)) try spans.append(a, .{ .start = r.start, .end = r.end });
        std.mem.sort(Span, spans.items, {}, struct {
            fn lt(_: void, x: Span, y: Span) bool {
                return x.start < y.start;
            }
        }.lt);

        const edits = try a.alloc(lsp.TextEdit, spans.items.len);
        for (spans.items, edits) |span, *edit| edit.* = .{
            .range = .{ .start = dc.table.position(span.start), .end = dc.table.position(span.end) },
            .newText = new_name,
        };
        var changes: std.json.ArrayHashMap([]const lsp.TextEdit) = .{};
        try changes.map.put(a, dc.uri, edits);
        try server.sendResult(id, lsp.WorkspaceEdit{ .changes = changes });
    }

    /// Document outline: one symbol per scene, ranged over its body (the `::name`
    /// line up to the next scene), with the name as the selection range.
    fn handleDocumentSymbol(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const td = textDocumentOf(params) orelse return server.sendResult(id, &[_]lsp.DocumentSymbol{});
        const uri = core.stringField(td, "uri") orelse return server.sendResult(id, &[_]lsp.DocumentSymbol{});
        const doc = server.documents.get(uri) orelse return server.sendResult(id, &[_]lsp.DocumentSymbol{});
        const table = try LineTable.build(doc.text, a);
        const decls = try scenes.declarations(doc.text, a);

        const symbols = try a.alloc(lsp.DocumentSymbol, decls.len);
        for (decls, symbols, 0..) |d, *symbol, i| {
            const name_pos = table.position(d.name_start);
            const name_end = table.position(d.name_end);
            // A scene runs to the start of the next scene's line, or to the end of the document.
            const body_end: lsp.Position = if (i + 1 < decls.len)
                .{ .line = table.position(decls[i + 1].name_start).line, .character = 0 }
            else
                table.position(@intCast(doc.text.len));

            symbol.* = .{
                .name = d.name,
                .kind = lsp.SYMBOL_KIND_FUNCTION,
                .range = .{ .start = .{ .line = name_pos.line, .character = 0 }, .end = body_end },
                .selectionRange = .{ .start = name_pos, .end = name_end },
            };
        }
        try server.sendResult(id, symbols);
    }

    fn handleHover(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const loc = (try server.locate(params, a)) orelse return server.sendNull(id);
        const registry = try server.ensureRegistry();
        const result = (try lish_lsp.hover.hoverAt(loc.block.text, loc.cursor - loc.block.start, registry, null, a)) orelse
            return server.sendNull(id);

        const start = loc.table.position(result.start + loc.block.start);
        const end = loc.table.position(result.end + loc.block.start);

        try server.sendResult(id, feature_encode.hover(result.markdown, start, end));
    }

    fn handleSignatureHelp(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const loc = (try server.locate(params, a)) orelse return server.sendNull(id);
        const registry = try server.ensureRegistry();
        // Signature help reports only an active parameter index, no spans, so it
        // needs no offset translation back into the folio document.
        const help = (try lish_lsp.signature_help.at(loc.block.text, loc.cursor - loc.block.start, registry, .expression, a)) orelse
            return server.sendNull(id);

        try server.sendResult(id, try feature_encode.signatureHelp(a, help));
    }

    fn handleDidOpen(server: *Server, params: ?std.json.Value) !void {
        const td = textDocumentOf(params) orelse return;
        const uri = core.stringField(td, "uri") orelse return;
        const text = core.stringField(td, "text") orelse return;
        try server.documents.open(uri, text, core.versionField(td));
        try server.publishDiagnostics(uri);
    }

    fn handleDidChange(server: *Server, params: ?std.json.Value) !void {
        const p = params orelse return;
        if (p != .object) return;
        const td = p.object.get("textDocument") orelse return;
        if (td != .object) return;
        const uri = core.stringField(td.object, "uri") orelse return;
        const changes = p.object.get("contentChanges") orelse return;
        if (changes != .array or changes.array.items.len == 0) return;
        // Full sync (kind 1): take the last change's `text`.
        const last = changes.array.items[changes.array.items.len - 1];
        if (last != .object) return;
        const text = core.stringField(last.object, "text") orelse return;
        try server.documents.replace(uri, text, core.versionField(td.object));
        try server.publishDiagnostics(uri);
    }

    fn handleDidClose(server: *Server, params: ?std.json.Value) void {
        const td = textDocumentOf(params) orelse return;
        const uri = core.stringField(td, "uri") orelse return;
        server.documents.close(uri);
    }

    /// Parse the document and emit a publishDiagnostics notification (always,
    /// even when empty, so the editor clears stale diagnostics).
    fn publishDiagnostics(server: *Server, uri: []const u8) !void {
        const doc = server.documents.get(uri) orelse return;

        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const registry = try server.ensureRegistry();
        const table = try LineTable.build(doc.text, a);
        const diags = try diagnostics_mod.collect(doc.text, registry, server.host_ops_loaded, a);

        try server.sendNotification("textDocument/publishDiagnostics", lsp.PublishDiagnosticsParams{
            .uri = uri,
            .version = doc.version,
            .diagnostics = try feature_encode.diagnostics(a, diags, table, "folio"),
        });
    }

    fn sendResult(server: *Server, id: std.json.Value, result: anytype) !void {
        return core.sendResult(server.writer, server.allocator, id, result);
    }

    fn sendNull(server: *Server, id: std.json.Value) !void {
        return core.sendNull(server.writer, server.allocator, id);
    }

    fn sendNotification(server: *Server, method: []const u8, params: anytype) !void {
        return core.sendNotification(server.writer, server.allocator, method, params);
    }

    fn sendError(server: *Server, id: std.json.Value, code: core.ErrorCode, message: []const u8) !void {
        return core.sendError(server.writer, server.allocator, id, code, message);
    }
};

fn textDocumentOf(params: ?std.json.Value) ?std.json.ObjectMap {
    const p = params orelse return null;
    if (p != .object) return null;
    const td = p.object.get("textDocument") orelse return null;
    if (td != .object) return null;
    return td.object;
}

fn refContaining(refs: []const scenes.Reference, cursor: u32) ?scenes.Reference {
    for (refs) |ref| if (cursor >= ref.start and cursor <= ref.end) return ref;
    return null;
}

fn declNamed(decls: []const scenes.Declaration, name: []const u8) ?scenes.Declaration {
    for (decls) |d| if (std.mem.eql(u8, d.name, name)) return d;
    return null;
}

/// The scene name the cursor is on: a `::name` declaration or a `scene "name"`
/// jump, else null.
fn sceneNameAt(decls: []const scenes.Declaration, refs: []const scenes.Reference, cursor: u32) ?[]const u8 {
    for (decls) |d| if (cursor >= d.name_start and cursor <= d.name_end) return d.name;
    for (refs) |r| if (cursor >= r.start and cursor <= r.end) return r.name;
    return null;
}

fn locationOf(uri: []const u8, table: LineTable, start_byte: u32, end_byte: u32) lsp.Location {
    return .{ .uri = uri, .range = .{ .start = table.position(start_byte), .end = table.position(end_byte) } };
}

/// The `newName` string from a rename request.
fn sceneNameProblem(allocator: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?[]const u8 {
    // The name has to read back the same from its `::name` line and from `scene "name"`.
    if (name.len == 0) return "an empty name can't be a scene name";
    if (std.mem.findAny(u8, name, &LINE_BREAKS) != null) return "a name with a line break can't be a scene name";
    if (std.mem.trim(u8, name, &std.ascii.whitespace).len != name.len) {
        return try std.fmt.allocPrint(allocator, "'{s}' can't be a scene name: it starts or ends with whitespace", .{name});
    }

    const index = std.mem.findAny(u8, name, &STRING_BREAKERS) orelse return null;
    return try std.fmt.allocPrint(allocator, "'{s}' can't be a scene name: it contains '{c}'", .{ name, name[index] });
}

fn newNameOf(params: ?std.json.Value) ?[]const u8 {
    const p = params orelse return null;
    if (p != .object) return null;
    const v = p.object.get("newName") orelse return null;
    return if (v == .string) v.string else null;
}

/// `context.includeDeclaration` from a references request (defaults to true).
fn includeDeclaration(params: ?std.json.Value) bool {
    const p = params orelse return true;
    if (p != .object) return true;
    const ctx = p.object.get("context") orelse return true;
    if (ctx != .object) return true;
    const inc = ctx.object.get("includeDeclaration") orelse return true;
    return if (inc == .bool) inc.bool else true;
}

/// The first message in `out`, read back with the real framing reader.
fn firstMessage(arena: std.mem.Allocator, out: []const u8) !std.json.Value {
    var reader = std.Io.Reader.fixed(out);
    const body = try lish_lsp.protocol.readMessage(&reader, arena);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
}

fn resultOf(arena: std.mem.Allocator, out: []const u8) !std.json.Value {
    return (try firstMessage(arena, out)).object.get("result") orelse error.TestExpectedField;
}

fn expectJson(expected: []const u8, value: ?std.json.Value) !void {
    const present = value orelse return error.TestExpectedField;
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(present, .{}, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "initialize transitions state and advertises folio capabilities" {
    var out_buf: [4096]u8 = undefined;
    var out_writer = std.Io.Writer.fixed(&out_buf);
    var log_buf: [256]u8 = undefined;
    var log_writer = std.Io.Writer.fixed(&log_buf);
    var server = Server.init(std.testing.allocator, &out_writer, &log_writer);
    defer server.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try server.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
        arena.allocator(),
    );

    try std.testing.expectEqual(core.State.initialized, server.state);
    const result = try resultOf(arena.allocator(), out_writer.buffered());
    const capabilities = (result.object.get("capabilities") orelse return error.TestExpectedField).object;

    try std.testing.expectEqual(@as(usize, 9), capabilities.count());
    try expectJson("1", capabilities.get("textDocumentSync"));
    try expectJson("{\"triggerCharacters\":[\"\\\"\"]}", capabilities.get("completionProvider"));
    try expectJson("true", capabilities.get("hoverProvider"));
    try expectJson("true", capabilities.get("definitionProvider"));
    try expectJson("true", capabilities.get("referencesProvider"));
    try expectJson("true", capabilities.get("documentSymbolProvider"));
    try expectJson("true", capabilities.get("renameProvider"));
    try expectJson("{\"triggerCharacters\":[\"(\",\" \"],\"retriggerCharacters\":[\" \"]}", capabilities.get("signatureHelpProvider"));

    const semantic = (capabilities.get("semanticTokensProvider") orelse return error.TestExpectedField).object;
    try expectJson("true", semantic.get("full"));
    const legend = (semantic.get("legend") orelse return error.TestExpectedField).object;
    const token_types = (legend.get("tokenTypes") orelse return error.TestExpectedField).array.items;
    try std.testing.expectEqual(semantic_tokens.TOKEN_TYPES.len, token_types.len);
    for (semantic_tokens.TOKEN_TYPES, token_types) |expected, sent| try std.testing.expectEqualStrings(expected, sent.string);
    try expectJson("[\"instant\",\"typewriter\",\"deferred\"]", legend.get("tokenModifiers"));

    try expectJson("{\"name\":\"folio-lsp\",\"version\":\"0.0.0\"}", result.object.get("serverInfo"));
}

test "semanticTokens/full encodes folio structure plus delegated lish blocks" {
    var out_buf: [8192]u8 = undefined;
    var out_writer = std.Io.Writer.fixed(&out_buf);
    var log_buf: [256]u8 = undefined;
    var log_writer = std.Io.Writer.fixed(&log_buf);
    var server = Server.init(std.testing.allocator, &out_writer, &log_writer);
    defer server.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try server.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}", a);
    try server.handle(
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":" ++
            "{\"uri\":\"file:///x.folio\",\"languageId\":\"folio\",\"version\":0,\"text\":\"::main\\n{ + 1 2 }\\n\"}}}",
        a,
    );
    out_writer = std.Io.Writer.fixed(&out_buf);
    server.writer = &out_writer;
    try server.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/semanticTokens/full\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"}}}",
        a,
    );

    const out = out_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"data\":[") != null);
    // A non-empty data array means structure + block tokens were encoded.
    try std.testing.expect(std.mem.indexOf(u8, out, "\"data\":[]") == null);
}

/// Drive initialize + didOpen + one request through a fresh server, returning the
/// last response written. `text` is the folio document; `request` is the JSON-RPC
/// request body (id 2). The caller's arena backs the parse.
fn runRequest(arena: std.mem.Allocator, out_buf: []u8, text: []const u8, request: []const u8) ![]const u8 {
    var out_writer = std.Io.Writer.fixed(out_buf);
    var log_buf: [256]u8 = undefined;
    var log_writer = std.Io.Writer.fixed(&log_buf);
    var server = Server.init(std.testing.allocator, &out_writer, &log_writer);
    defer server.deinit();

    try server.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}", arena);
    var open_buf: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{
        .jsonrpc = "2.0",
        .method = "textDocument/didOpen",
        .params = .{ .textDocument = .{ .uri = "file:///x.folio", .languageId = "folio", .version = 0, .text = text } },
    }, .{}, &open_buf.writer);
    try server.handle(open_buf.written(), arena);

    out_writer = std.Io.Writer.fixed(out_buf);
    server.writer = &out_writer;
    try server.handle(request, arena);
    return out_writer.buffered();
}

test "completion inside a block delegates to lish and offsets the edit range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [8192]u8 = undefined;

    // Cursor after `ma` (line 1, char 4) inside `{ ma }`: lish completes it.
    const out = try runRequest(
        arena.allocator(),
        &out_buf,
        "::s\n{ ma }\n",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/completion\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"},\"position\":{\"line\":1,\"character\":4}}}",
    );
    try std.testing.expect(std.mem.indexOf(u8, out, "\"label\":\"map\"") != null);
    // The edit range must point at the block (line 1), not the document origin.
    try std.testing.expect(std.mem.indexOf(u8, out, "\"line\":1") != null);
}

test "hover inside a block resolves the lish name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [8192]u8 = undefined;

    // Cursor on `map` (line 1, char 3) inside `{ map }`.
    const out = try runRequest(
        arena.allocator(),
        &out_buf,
        "::s\n{ map }\n",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/hover\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"},\"position\":{\"line\":1,\"character\":3}}}",
    );
    try std.testing.expect(std.mem.indexOf(u8, out, "\"kind\":\"markdown\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "map") != null);
    // The underline range is offset into the folio document (line 1).
    try std.testing.expect(std.mem.indexOf(u8, out, "\"line\":1") != null);
}

test "completion outside any block returns an empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [4096]u8 = undefined;

    // Cursor in plain dialogue (line 1, char 2): no lish block here.
    const out = try runRequest(
        arena.allocator(),
        &out_buf,
        "::s\nhello\n",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/completion\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"},\"position\":{\"line\":1,\"character\":2}}}",
    );
    try std.testing.expect(std.mem.indexOf(u8, out, "\"result\":[]") != null);
}

test "hover in a block after non-ASCII dialogue is placed by UTF-16 units" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buffer: [8192]u8 = undefined;

    // `\u{e9}t\u{e9} \u{1f600} { ` is 9 UTF-16 units (the emoji is two), so `concat` starts at character 9.
    const out = try runRequest(
        arena.allocator(),
        &out_buffer,
        "::s\n\u{e9}t\u{e9} \u{1f600} { concat \"a\" \"b\" }\n",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/hover\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"},\"position\":{\"line\":1,\"character\":10}}}",
    );
    try std.testing.expect(std.mem.find(u8, out, "concat") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"range\":{\"start\":{\"line\":1,\"character\":9},\"end\":{\"line\":1,\"character\":15}}") != null);
}

test "rename a scene rewrites its declaration and every jump" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [8192]u8 = undefined;

    // Cursor on the `::shop` declaration (line 2, char 3); one jump on line 1.
    const out = try runRequest(
        arena.allocator(),
        &out_buf,
        "::main\n%{ scene \"shop\" } a\n::shop\nHi.\n",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/rename\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"},\"position\":{\"line\":2,\"character\":3},\"newName\":\"market\"}}",
    );
    // The declaration and the one jump are both rewritten, under the document's uri.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\"newText\":\"market\""));
    const changes = ((try resultOf(arena.allocator(), out)).object.get("changes") orelse return error.TestExpectedField).object;
    try std.testing.expectEqual(@as(usize, 1), changes.count());
    const edits = changes.get("file:///x.folio") orelse return error.TestExpectedField;
    try std.testing.expectEqual(@as(usize, 2), edits.array.items.len);
}

test "rename refuses a name that wouldn't read back the same, and keeps one with an inner space" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buffer: [8192]u8 = undefined;
    const text = "::main\n%{ scene \"shop\" } a\n::shop\nHi.\n";

    const cases = [_]struct { new_name: []const u8, message: []const u8 }{
        .{ .new_name = "", .message = "an empty name can't be a scene name" },
        .{ .new_name = "mar\nket", .message = "a name with a line break can't be a scene name" },
        .{ .new_name = "market\r", .message = "a name with a line break can't be a scene name" },
        .{ .new_name = " market", .message = "' market' can't be a scene name: it starts or ends with whitespace" },
        .{ .new_name = "market\t", .message = "'market\t' can't be a scene name: it starts or ends with whitespace" },
        .{ .new_name = "mar\"ket", .message = "'mar\"ket' can't be a scene name: it contains '\"'" },
        .{ .new_name = "mar\\ket", .message = "'mar\\ket' can't be a scene name: it contains '\\'" },
    };
    for (cases) |case| {
        var request: std.Io.Writer.Allocating = .init(arena.allocator());
        try std.json.Stringify.value(.{
            .jsonrpc = "2.0",
            .id = 2,
            .method = "textDocument/rename",
            .params = .{ .textDocument = .{ .uri = "file:///x.folio" }, .position = .{ .line = 2, .character = 3 }, .newName = case.new_name },
        }, .{}, &request.writer);

        const out = try runRequest(arena.allocator(), &out_buffer, text, request.written());
        const reply_error = (try firstMessage(arena.allocator(), out)).object.get("error") orelse return error.TestExpectedField;
        try std.testing.expectEqual(@as(i64, @backingInt(core.ErrorCode.invalid_params)), reply_error.object.get("code").?.integer);
        try std.testing.expectEqualStrings(case.message, reply_error.object.get("message").?.string);
    }

    const out = try runRequest(
        arena.allocator(),
        &out_buffer,
        text,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/rename\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"},\"position\":{\"line\":2,\"character\":3},\"newName\":\"the shop\"}}",
    );
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\"newText\":\"the shop\""));
}

test "references list every jump, and the declaration only when asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [8192]u8 = undefined;
    const text = "::main\n%{ scene \"shop\" } a\n::shop\nHi.\n";
    const jump = "{\"uri\":\"file:///x.folio\",\"range\":{\"start\":{\"line\":1,\"character\":10},\"end\":{\"line\":1,\"character\":14}}}";
    const declaration = "{\"uri\":\"file:///x.folio\",\"range\":{\"start\":{\"line\":2,\"character\":2},\"end\":{\"line\":2,\"character\":6}}}";

    // Cursor on the `::shop` declaration (line 2, char 3).
    const with_declaration = try runRequest(
        arena.allocator(),
        &out_buf,
        text,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/references\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"},\"position\":{\"line\":2,\"character\":3},\"context\":{\"includeDeclaration\":true}}}",
    );
    try expectJson("[" ++ jump ++ "," ++ declaration ++ "]", try resultOf(arena.allocator(), with_declaration));

    const without_declaration = try runRequest(
        arena.allocator(),
        &out_buf,
        text,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/references\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"},\"position\":{\"line\":2,\"character\":3},\"context\":{\"includeDeclaration\":false}}}",
    );
    try expectJson("[" ++ jump ++ "]", try resultOf(arena.allocator(), without_declaration));
}

test "document symbols give each scene its name, kind, and body range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [8192]u8 = undefined;

    const out = try runRequest(
        arena.allocator(),
        &out_buf,
        "::main\n%{ scene \"shop\" } a\n::shop\nHi.\n",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"}}}",
    );
    const symbols = (try resultOf(arena.allocator(), out)).array.items;
    try std.testing.expectEqual(@as(usize, 2), symbols.len);
    // `main` runs from its own line to the line `shop` starts on.
    try expectJson(
        "{\"name\":\"main\",\"kind\":12,\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":2,\"character\":0}}," ++
            "\"selectionRange\":{\"start\":{\"line\":0,\"character\":2},\"end\":{\"line\":0,\"character\":6}}}",
        symbols[0],
    );
    // `shop`, the last scene, runs to the end of the text: line 4, after the final newline.
    try expectJson(
        "{\"name\":\"shop\",\"kind\":12,\"range\":{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":4,\"character\":0}}," ++
            "\"selectionRange\":{\"start\":{\"line\":2,\"character\":2},\"end\":{\"line\":2,\"character\":6}}}",
        symbols[1],
    );
}

test "the last scene's range ends where the text ends, with no final newline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [8192]u8 = undefined;

    const out = try runRequest(
        arena.allocator(),
        &out_buf,
        "::main\nA\n::shop\nHi.",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\"}}}",
    );
    const symbols = (try resultOf(arena.allocator(), out)).array.items;
    try std.testing.expectEqual(@as(usize, 2), symbols.len);
    try expectJson("{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":3,\"character\":3}}", symbols[1].object.get("range"));
}

test "opening a document publishes its diagnostics under the folio source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [8192]u8 = undefined;

    // Reopening at version 4 with a jump to an undeclared scene: one warning.
    const out = try runRequest(
        arena.allocator(),
        &out_buf,
        "::main\n",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":" ++
            "{\"uri\":\"file:///x.folio\",\"languageId\":\"folio\",\"version\":4,\"text\":\"::main\\n%{ scene \\\"gone\\\" }\\n\"}}}",
    );
    const message = try firstMessage(arena.allocator(), out);
    try expectJson("\"textDocument/publishDiagnostics\"", message.object.get("method"));
    const params = (message.object.get("params") orelse return error.TestExpectedField).object;
    try expectJson("\"file:///x.folio\"", params.get("uri"));
    try expectJson("4", params.get("version"));
    const diagnostics = (params.get("diagnostics") orelse return error.TestExpectedField).array.items;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try expectJson("2", diagnostics[0].object.get("severity"));
    try expectJson("\"folio\"", diagnostics[0].object.get("source"));
}

test "an edit publishes diagnostics under the edit's version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [8192]u8 = undefined;

    const out = try runRequest(
        arena.allocator(),
        &out_buf,
        "::main\n",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\",\"version\":5}," ++
            "\"contentChanges\":[{\"text\":\"::main\\nHi.\\n\"}]}}",
    );
    const message = try firstMessage(arena.allocator(), out);
    try expectJson("{\"uri\":\"file:///x.folio\",\"version\":5,\"diagnostics\":[]}", message.object.get("params"));
}

test "document symbols for a request with no URI is an empty list, not silence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buffer: [8192]u8 = undefined;

    const out = try runRequest(
        arena.allocator(),
        &out_buffer,
        "::main\n",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{}}}",
    );
    try expectJson("[]", try resultOf(arena.allocator(), out));
}

test "initialize that can't record its workspace answers internal_error and stays uninitialized" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var out_buffer: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buffer);
    var log_buffer: [256]u8 = undefined;
    var log = std.Io.Writer.fixed(&log_buffer);
    var server = Server.init(failing.allocator(), &out, &log);
    defer server.deinit();

    try server.handle(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///work"}}
    , arena.allocator());
    const message = try firstMessage(arena.allocator(), out.buffered());
    try expectJson("{\"code\":-32603,\"message\":\"OutOfMemory\"}", message.object.get("error"));
    try std.testing.expectEqual(core.State.uninitialized, server.state);
}

test "the registry has folio's own ops, or building it fails with OutOfMemory" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var fail_once = lish.fail_once.FailOnceAllocator.init(std.testing.allocator, fail_index);
        var out_buffer: [64]u8 = undefined;
        var out = std.Io.Writer.fixed(&out_buffer);
        var log_buffer: [64]u8 = undefined;
        var log = std.Io.Writer.fixed(&log_buffer);
        var server = Server.init(fail_once.allocator(), &out, &log);
        defer server.deinit();
        server.io = std.testing.io;

        const registry = server.ensureRegistry() catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expect(registry.classifyOperator("scene") != .unknown);
        if (!fail_once.failed) break;
    }
}
