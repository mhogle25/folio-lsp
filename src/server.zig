//! folio LSP server: lifecycle + folio document model, reusing the lish_lsp
//! library for the generic plumbing (server_core, document store) and, in a
//! later pass, for analyzing the lish inside `{...}` blocks.
//!
//! SCAFFOLD STATUS: lifecycle, document sync, and capability advertisement are
//! wired and reuse `server_core`. The feature handlers (completion / hover /
//! signature help) are stubs that return empty results; the real work is folio's
//! outer parse for diagnostics plus delegating a `{...}` block's lish text to
//! `lish_lsp.completion`/`.hover`/`.signature_help` at the block-local offset.

const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");
const lish_lsp = @import("lish_lsp");

const core = lish_lsp.server_core;
const document_store = lish_lsp.document_store;
const lish_registry = lish_lsp.lish_registry;
const semantic_tokens = @import("semantic_tokens.zig");

pub const DocumentStore = document_store.DocumentStore;
pub const LishRegistry = lish_registry.LishRegistry;

pub const Server = struct {
    state: core.State = .uninitialized,
    should_exit: bool = false,
    exit_was_unclean: bool = false,
    writer: *std.Io.Writer,
    log: *std.Io.Writer,
    documents: DocumentStore,
    allocator: std.mem.Allocator,
    /// Filesystem io, set by `main`. Used when folio vocabulary loading lands.
    io: std.Io = undefined,
    /// lish core + folio host ops, built lazily on first feature use. Folio's
    /// `--dump-ops` vocabulary will be merged here (the same path lish-lsp uses).
    registry: ?LishRegistry = null,
    /// Workspace roots from `initialize`. Owned by `allocator`.
    roots: std.ArrayListUnmanaged([]const u8) = .empty,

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
            // STUB: delegate `{...}` block contents to lish_lsp.completion next.
            try core.sendResult(server.writer, id orelse return, "{\"isIncomplete\":false,\"items\":[]}");
        } else if (std.mem.eql(u8, method, "textDocument/hover")) {
            try core.sendResult(server.writer, id orelse return, "null");
        } else if (std.mem.eql(u8, method, "textDocument/signatureHelp")) {
            try core.sendResult(server.writer, id orelse return, "null");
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

        var buf: [2048]u8 = undefined;
        var bw = std.Io.Writer.fixed(&buf);
        try bw.writeAll("{\"capabilities\":{\"textDocumentSync\":1,\"semanticTokensProvider\":{\"legend\":{\"tokenTypes\":[");
        inline for (semantic_tokens.TOKEN_TYPES, 0..) |name, i| {
            if (i != 0) try bw.writeByte(',');
            try bw.print("\"{s}\"", .{name});
        }
        try bw.writeAll("],\"tokenModifiers\":[]},\"full\":true}," ++
            "\"completionProvider\":{}," ++
            "\"hoverProvider\":true," ++
            "\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\",\" \"],\"retriggerCharacters\":[\" \"]}}," ++
            "\"serverInfo\":{\"name\":\"folio-lsp\",\"version\":\"0.0.0\"}}");
        try core.sendResult(server.writer, id, bw.buffered());
    }

    /// lish core registry, built lazily on first feature use. Classifies the lish
    /// operators inside `{...}` blocks. Folio's host vocabulary merge will hook in
    /// here later (the same path lish-lsp uses).
    fn ensureRegistry(server: *Server) std.mem.Allocator.Error!*LishRegistry {
        if (server.registry == null) server.registry = try LishRegistry.init(server.allocator);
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

    fn handleDidOpen(server: *Server, params: ?std.json.Value) !void {
        const td = textDocumentOf(params) orelse return;
        const uri = core.stringField(td, "uri") orelse return;
        const text = core.stringField(td, "text") orelse return;
        try server.documents.open(uri, text, 0);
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
    }

    fn handleDidClose(server: *Server, params: ?std.json.Value) void {
        const td = textDocumentOf(params) orelse return;
        const uri = core.stringField(td, "uri") orelse return;
        server.documents.close(uri);
    }
};

fn textDocumentOf(params: ?std.json.Value) ?std.json.ObjectMap {
    const p = params orelse return null;
    if (p != .object) return null;
    const td = p.object.get("textDocument") orelse return null;
    if (td != .object) return null;
    return td.object;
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
