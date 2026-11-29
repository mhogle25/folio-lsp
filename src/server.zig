//! folio LSP server: lifecycle + folio document model, reusing lish_lsp for the
//! plumbing and for analyzing the lish inside `{...}` blocks.

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");
const lish_lsp = @import("lish_lsp");

const core = lish_lsp.server_core;
const protocol = lish_lsp.protocol;
const document_store = lish_lsp.document_store;
const lish_registry = lish_lsp.lish_registry;
const feature_encode = lish_lsp.feature_encode;
const LineTable = lish_lsp.diagnostics.LineTable;
const semantic_tokens = @import("semantic_tokens.zig");
const diagnostics_mod = @import("diagnostics.zig");
const blocks = @import("blocks.zig");
const scenes = @import("scenes.zig");

pub const DocumentStore = document_store.DocumentStore;
pub const LishRegistry = lish_registry.LishRegistry;

/// Auto-discovered per-project host vocabulary (a game's `--dump-ops` output).
const PROJECT_VOCABULARY_FILE = "folio.ops.json";

pub const Server = struct {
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

    /// Parse and dispatch one LSP message. `body` is the JSON payload (no
    /// framing); `arena` is reset by the caller between calls.
    pub fn handle(server: *Server, body: []const u8, arena: std.mem.Allocator) !void {
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| {
            server.log.print("folio-lsp: parse error: {s}\n", .{@errorName(err)}) catch {};
            server.log.flush() catch {};
            return;
        };
        if (root != .object) return;
        const method_val = root.object.get("method") orelse return;
        if (method_val != .string) return;
        return server.dispatch(method_val.string, root.object.get("id"), root.object.get("params"));
    }

    fn dispatch(server: *Server, method: []const u8, id: ?std.json.Value, params: ?std.json.Value) !void {
        if (core.lifecycleReject(server.state, method)) |rej| {
            if (id) |req_id| try core.sendError(server.writer, req_id, rej.code, rej.message);
            return;
        }

        if (std.mem.eql(u8, method, "initialize")) {
            try server.handleInitialize(id orelse return, params);
        } else if (std.mem.eql(u8, method, "initialized")) {
            // notification, no response
        } else if (std.mem.eql(u8, method, "shutdown")) {
            server.state = .shutdown;
            try core.sendResult(server.writer, id orelse return, "null");
        } else if (std.mem.eql(u8, method, "exit")) {
            server.should_exit = true;
            server.exit_was_unclean = server.state != .shutdown;
        } else if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            server.handleDidOpen(params) catch {};
        } else if (std.mem.eql(u8, method, "textDocument/didChange")) {
            server.handleDidChange(params) catch {};
        } else if (std.mem.eql(u8, method, "textDocument/didClose")) {
            server.handleDidClose(params);
        } else if (std.mem.eql(u8, method, "textDocument/semanticTokens/full")) {
            try server.handleSemanticTokensFull(id orelse return, params);
        } else if (std.mem.eql(u8, method, "textDocument/completion")) {
            try server.handleCompletion(id orelse return, params);
        } else if (std.mem.eql(u8, method, "textDocument/definition")) {
            try server.handleDefinition(id orelse return, params);
        } else if (std.mem.eql(u8, method, "textDocument/references")) {
            try server.handleReferences(id orelse return, params);
        } else if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
            try server.handleDocumentSymbol(id orelse return, params);
        } else if (std.mem.eql(u8, method, "textDocument/rename")) {
            try server.handleRename(id orelse return, params);
        } else if (std.mem.eql(u8, method, "textDocument/hover")) {
            try server.handleHover(id orelse return, params);
        } else if (std.mem.eql(u8, method, "textDocument/signatureHelp")) {
            try server.handleSignatureHelp(id orelse return, params);
        } else {
            if (id) |req_id| try core.sendError(server.writer, req_id, .method_not_found, "method not supported");
        }
    }

    fn handleInitialize(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        server.state = .initialized;
        core.collectRoots(server.allocator, &server.roots, params) catch |err| {
            server.log.print("folio-lsp: collectRoots failed: {s}\n", .{@errorName(err)}) catch {};
            server.log.flush() catch {};
        };
        core.collectVocabularySpecs(server.allocator, &server.vocabulary_specs, params) catch |err| {
            server.log.print("folio-lsp: collectVocabularySpecs failed: {s}\n", .{@errorName(err)}) catch {};
            server.log.flush() catch {};
        };

        var buf: [2048]u8 = undefined;
        var bw = std.Io.Writer.fixed(&buf);
        try bw.writeAll("{\"capabilities\":{\"textDocumentSync\":1,\"semanticTokensProvider\":{\"legend\":{\"tokenTypes\":[");
        inline for (semantic_tokens.TOKEN_TYPES, 0..) |name, i| {
            if (i != 0) try bw.writeByte(',');
            try bw.print("\"{s}\"", .{name});
        }
        try bw.writeAll("],\"tokenModifiers\":[");
        inline for (semantic_tokens.TOKEN_MODIFIERS, 0..) |name, i| {
            if (i != 0) try bw.writeByte(',');
            try bw.print("\"{s}\"", .{name});
        }
        try bw.writeAll("]},\"full\":true}," ++
            "\"completionProvider\":{\"triggerCharacters\":[\"\\\"\"]}," ++
            "\"hoverProvider\":true," ++
            "\"definitionProvider\":true," ++
            "\"referencesProvider\":true," ++
            "\"documentSymbolProvider\":true," ++
            "\"renameProvider\":true," ++
            "\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\",\" \"],\"retriggerCharacters\":[\" \"]}}," ++
            "\"serverInfo\":{\"name\":\"folio-lsp\",\"version\":\"0.0.0\"}}");
        try core.sendResult(server.writer, id, bw.buffered());
    }

    /// lish core plus folio's own ops (folio exposes them as `--dump-ops` JSON,
    /// loaded in process), built lazily on first feature use.
    fn ensureRegistry(server: *Server) std.mem.Allocator.Error!*LishRegistry {
        if (server.registry != null) return &server.registry.?;

        var registry = try LishRegistry.init(server.allocator);
        var dump: std.Io.Writer.Allocating = .init(server.allocator);
        defer dump.deinit();
        // A dump failure just leaves the writer with lish core, never a crash.
        if (folio.dumpOps(&dump.writer, server.allocator)) |_| {
            _ = registry.loadVocabulary(dump.written()) catch {};
        } else |_| {}
        server.registry = registry;

        // Layer game-specific host ops from configured / auto-discovered files.
        const merged = core.loadVocabularies("folio-lsp", PROJECT_VOCABULARY_FILE, server.io, server.log, server.allocator, &server.registry.?, server.vocabulary_specs.items, server.roots.items);
        server.host_ops_loaded = merged > 0;
        return &server.registry.?;
    }

    fn handleSemanticTokensFull(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        const td = textDocumentOf(params) orelse return core.sendResult(server.writer, id, "null");
        const uri = core.stringField(td, "uri") orelse return core.sendResult(server.writer, id, "null");
        const doc = server.documents.get(uri) orelse return core.sendResult(server.writer, id, "null");

        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const registry = try server.ensureRegistry();
        const data = try semantic_tokens.encode(doc.text, registry, a);

        var body: std.Io.Writer.Allocating = .init(a);
        const bw = &body.writer;
        try bw.writeAll("{\"data\":[");
        for (data, 0..) |v, i| {
            if (i != 0) try bw.writeByte(',');
            try bw.print("{d}", .{v});
        }
        try bw.writeAll("]}");
        try core.sendResult(server.writer, id, body.written());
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
        const blks = try blocks.collect(dc.source, dc.table, arena);
        const block = blocks.containing(blks, dc.cursor) orelse return null;
        return .{ .block = block, .cursor = dc.cursor, .table = dc.table, .source = dc.source };
    }

    fn handleCompletion(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const loc = (try server.locate(params, a)) orelse return core.sendResult(server.writer, id, "[]");

        // Inside `scene "..."`, offer the document's scene names instead of lish.
        if (scenes.sceneCompletionStart(loc.block.text, loc.cursor - loc.block.start)) |content_start| {
            return server.completeScenes(id, loc, content_start + loc.block.start, a);
        }

        const registry = try server.ensureRegistry();
        const result = (try lish_lsp.completion.collect(loc.block.text, loc.cursor - loc.block.start, registry, null, .expression, a)) orelse
            return core.sendResult(server.writer, id, "[]");

        // replace_start is block-local; offset it back into the folio document.
        // The cursor is already folio-absolute.
        const range_start = loc.table.position(result.replace_start + loc.block.start);
        const range_end = loc.table.position(loc.cursor);

        var body: std.Io.Writer.Allocating = .init(a);
        try feature_encode.completionList(&body.writer, result.items, range_start, range_end);
        try core.sendResult(server.writer, id, body.written());
    }

    /// Completion items for the document's scene names, replacing the partial
    /// text from `content_start` (folio-absolute) to the cursor.
    fn completeScenes(server: *Server, id: std.json.Value, loc: Located, content_start: u32, a: std.mem.Allocator) !void {
        const decls = try scenes.declarations(loc.source, a);
        var items: std.ArrayListUnmanaged(lish_lsp.completion.Item) = .empty;
        for (decls) |d| try items.append(a, .{ .label = d.name, .kind = .variable, .detail = "scene", .documentation = "", .snippet = d.name });

        const range_start = loc.table.position(content_start);
        const range_end = loc.table.position(loc.cursor);

        var body: std.Io.Writer.Allocating = .init(a);
        try feature_encode.completionList(&body.writer, items.items, range_start, range_end);
        try core.sendResult(server.writer, id, body.written());
    }

    /// Go-to-definition: a `scene "x"` jump resolves to the `::x` declaration.
    fn handleDefinition(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const dc = (try server.docCursor(params, a)) orelse return core.sendResult(server.writer, id, "null");
        const refs = try scenes.references(dc.source, dc.table, a);
        const ref = refContaining(refs, dc.cursor) orelse return core.sendResult(server.writer, id, "null");
        const decls = try scenes.declarations(dc.source, a);
        const decl = declNamed(decls, ref.name) orelse return core.sendResult(server.writer, id, "null");

        var body: std.Io.Writer.Allocating = .init(a);
        try writeLocation(&body.writer, dc.uri, dc.table, decl.name_start, decl.name_end);
        try core.sendResult(server.writer, id, body.written());
    }

    /// Find-references: every `scene "x"` jump to the scene named at the cursor
    /// (whether the cursor is on the `::x` declaration or a jump), plus the
    /// declaration itself when the client asks for it.
    fn handleReferences(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const dc = (try server.docCursor(params, a)) orelse return core.sendResult(server.writer, id, "[]");
        const decls = try scenes.declarations(dc.source, a);
        const refs = try scenes.references(dc.source, dc.table, a);
        const name = sceneNameAt(decls, refs, dc.cursor) orelse return core.sendResult(server.writer, id, "[]");

        var body: std.Io.Writer.Allocating = .init(a);
        const bw = &body.writer;
        try bw.writeByte('[');
        var first = true;
        for (refs) |ref| {
            if (!std.mem.eql(u8, ref.name, name)) continue;
            if (!first) try bw.writeByte(',');
            first = false;
            try writeLocation(bw, dc.uri, dc.table, ref.start, ref.end);
        }
        if (includeDeclaration(params)) for (decls) |d| {
            if (!std.mem.eql(u8, d.name, name)) continue;
            if (!first) try bw.writeByte(',');
            first = false;
            try writeLocation(bw, dc.uri, dc.table, d.name_start, d.name_end);
        };
        try bw.writeByte(']');
        try core.sendResult(server.writer, id, body.written());
    }

    /// Rename a scene: rewrite its `::name` declaration and every `scene "name"`
    /// jump to the new name in one WorkspaceEdit.
    fn handleRename(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const dc = (try server.docCursor(params, a)) orelse return core.sendResult(server.writer, id, "null");
        const new_name = newNameOf(params) orelse return core.sendResult(server.writer, id, "null");
        const decls = try scenes.declarations(dc.source, a);
        const refs = try scenes.references(dc.source, dc.table, a);
        const name = sceneNameAt(decls, refs, dc.cursor) orelse return core.sendResult(server.writer, id, "null");

        const Span = struct { start: u32, end: u32 };
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        for (decls) |d| if (std.mem.eql(u8, d.name, name)) try spans.append(a, .{ .start = d.name_start, .end = d.name_end });
        for (refs) |r| if (std.mem.eql(u8, r.name, name)) try spans.append(a, .{ .start = r.start, .end = r.end });
        std.mem.sort(Span, spans.items, {}, struct {
            fn lt(_: void, x: Span, y: Span) bool {
                return x.start < y.start;
            }
        }.lt);

        var body: std.Io.Writer.Allocating = .init(a);
        const bw = &body.writer;
        try bw.writeAll("{\"changes\":{\"");
        try core.writeJsonString(bw, dc.uri);
        try bw.writeAll("\":[");
        for (spans.items, 0..) |s, i| {
            if (i != 0) try bw.writeByte(',');
            const start = dc.table.position(s.start);
            const end = dc.table.position(s.end);
            try bw.print(
                "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":\"",
                .{ start.line, start.character, end.line, end.character },
            );
            try core.writeJsonString(bw, new_name);
            try bw.writeAll("\"}");
        }
        try bw.writeAll("]}}");
        try core.sendResult(server.writer, id, body.written());
    }

    /// Document outline: one symbol per scene, ranged over its body (the `::name`
    /// line up to the next scene), with the name as the selection range.
    fn handleDocumentSymbol(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const td = textDocumentOf(params) orelse return core.sendResult(server.writer, id, "[]");
        const doc = (server.documents.get(core.stringField(td, "uri") orelse return)) orelse
            return core.sendResult(server.writer, id, "[]");
        const table = try LineTable.build(doc.text, a);
        const decls = try scenes.declarations(doc.text, a);

        var body: std.Io.Writer.Allocating = .init(a);
        const bw = &body.writer;
        try bw.writeByte('[');
        for (decls, 0..) |d, i| {
            if (i != 0) try bw.writeByte(',');
            const name_pos = table.position(d.name_start);
            const name_end = table.position(d.name_end);
            // Scene body runs to the next scene's line, or to end of document.
            const end_line = if (i + 1 < decls.len)
                table.position(decls[i + 1].name_start).line
            else
                table.position(@intCast(doc.text.len)).line + 1;

            try bw.writeAll("{\"name\":\"");
            try core.writeJsonString(bw, d.name);
            try bw.print(
                "\",\"kind\":12,\"range\":{{\"start\":{{\"line\":{d},\"character\":0}},\"end\":{{\"line\":{d},\"character\":0}}}}," ++
                    "\"selectionRange\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}}}",
                .{ name_pos.line, end_line, name_pos.line, name_pos.character, name_end.line, name_end.character },
            );
        }
        try bw.writeByte(']');
        try core.sendResult(server.writer, id, body.written());
    }

    fn handleHover(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const loc = (try server.locate(params, a)) orelse return core.sendResult(server.writer, id, "null");
        const registry = try server.ensureRegistry();
        const result = (try lish_lsp.hover.hoverAt(loc.block.text, loc.cursor - loc.block.start, registry, null, a)) orelse
            return core.sendResult(server.writer, id, "null");

        const start = loc.table.position(result.start + loc.block.start);
        const end = loc.table.position(result.end + loc.block.start);

        var body: std.Io.Writer.Allocating = .init(a);
        try feature_encode.hover(&body.writer, result.markdown, start, end);
        try core.sendResult(server.writer, id, body.written());
    }

    fn handleSignatureHelp(server: *Server, id: std.json.Value, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const loc = (try server.locate(params, a)) orelse return core.sendResult(server.writer, id, "null");
        const registry = try server.ensureRegistry();
        // Signature help reports only an active parameter index, no spans, so it
        // needs no offset translation back into the folio document.
        const help = (try lish_lsp.signature_help.at(loc.block.text, loc.cursor - loc.block.start, registry, .expression, a)) orelse
            return core.sendResult(server.writer, id, "null");

        var body: std.Io.Writer.Allocating = .init(a);
        try feature_encode.signatureHelp(&body.writer, help);
        try core.sendResult(server.writer, id, body.written());
    }

    fn handleDidOpen(server: *Server, params: ?std.json.Value) !void {
        const td = textDocumentOf(params) orelse return;
        const uri = core.stringField(td, "uri") orelse return;
        const text = core.stringField(td, "text") orelse return;
        try server.documents.open(uri, text, 0);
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
        try server.documents.replace(uri, text, 0);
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
        const diags = try diagnostics_mod.collect(doc.text, registry, server.host_ops_loaded, table, a);

        var body: std.Io.Writer.Allocating = .init(a);
        const bw = &body.writer;
        try bw.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"");
        try core.writeJsonString(bw, uri);
        try bw.print("\",\"version\":{d},\"diagnostics\":", .{doc.version});
        try feature_encode.diagnostics(bw, diags, table, "folio");
        try bw.writeAll("}}");
        try protocol.writeMessage(server.writer, body.written());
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

fn writeLocation(bw: *std.Io.Writer, uri: []const u8, table: LineTable, start_byte: u32, end_byte: u32) !void {
    const start = table.position(start_byte);
    const end = table.position(end_byte);
    try bw.writeAll("{\"uri\":\"");
    try core.writeJsonString(bw, uri);
    try bw.print(
        "\",\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}}}",
        .{ start.line, start.character, end.line, end.character },
    );
}

/// The `newName` string from a rename request.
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
    const out = out_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"serverInfo\":{\"name\":\"folio-lsp\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"hoverProvider\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"semanticTokensProvider\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"tokenTypes\":[\"comment\"") != null);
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
    try open_buf.writer.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///x.folio\",\"languageId\":\"folio\",\"version\":0,\"text\":\"");
    try core.writeJsonString(&open_buf.writer, text);
    try open_buf.writer.writeAll("\"}}}");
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
    // The declaration and the one jump are both rewritten.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\"newText\":\"market\""));
}
