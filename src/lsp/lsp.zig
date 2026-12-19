//! `specrail lsp`: a Language Server Protocol server on stdin and stdout, so
//! that editors can move between specs and tests. It keeps the project's files
//! and check's analysis of them in memory, and updates both as documents
//! change, so that requests do not rescan the repository.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;

const cli = @import("../cli.zig");
const complete = @import("complete.zig");
const diag = @import("../diag.zig");
const editing = @import("edit.zig");
const files = @import("../files.zig");
const nav = @import("nav.zig");
const project = @import("../project.zig");
const text = @import("text.zig");
const verdicts = @import("../judge/verdicts.zig");

/// Help text for `specrail lsp --help`.
pub const usage =
    \\Usage: specrail lsp
    \\
    \\Run a Language Server Protocol server on stdin and stdout, for editors. The
    \\editor starts it once per workspace. It serves the project of the
    \\workspace's first folder, keeps its index in memory, and offers check's
    \\diagnostics, go to definition, find references, hover, and completion of
    \\spec file paths and headings. Rename, formatting, the renumber action and
    \\moving spec files in the editor rewrite references as fmt and mv would.
    \\
    \\Options:
    \\  --stdio   Accepted and ignored: stdin and stdout are the only transport
    \\  --help    Show this help
    \\
;

const parse_error = -32700;
const invalid_request = -32600;
const method_not_found = -32601;
const server_not_initialized = -32002;
const request_failed = -32803;

/// Where the server is in the protocol's lifecycle.
const State = enum { initialized, shut_down, uninitialized };

/// A document the editor has open.
const Document = struct {
    uri: []const u8,
    text: []const u8,
};

/// A position in a document, as a project path, a line counted from 0, and a
/// byte in that line.
const At = struct {
    path: []const u8,
    index: u32,
    byte: usize,
};

/// A diagnostic as LSP has it.
const Diagnostic = struct {
    range: nav.Range,
    severity: u8,
    source: []const u8 = "specrail",
    /// The diagnostic's code; null for a note, which has none.
    code: ?[]const u8,
    message: []const u8,

    /// Writes the diagnostic, with no `code` when it has none.
    pub fn jsonStringify(d: Diagnostic, w: *json.Stringify) json.Stringify.Error!void {
        const code = d.code orelse return w.write(.{
            .range = d.range,
            .severity = d.severity,
            .source = d.source,
            .message = d.message,
        });
        try w.write(.{
            .range = d.range,
            .severity = d.severity,
            .source = d.source,
            .code = code,
            .message = d.message,
        });
    }
};

fn field(v: ?json.Value, key: []const u8) ?json.Value {
    const value = v orelse return null;
    if (value != .object) return null;
    return value.object.get(key);
}

fn string(v: ?json.Value) ?[]const u8 {
    const value = v orelse return null;
    return if (value == .string) value.string else null;
}

fn integer(v: ?json.Value) ?i64 {
    const value = v orelse return null;
    return if (value == .integer) value.integer else null;
}

fn element(v: ?json.Value, i: usize) ?json.Value {
    const value = v orelse return null;
    if (value != .array or value.array.items.len <= i) return null;
    return value.array.items[i];
}

/// The server, between messages.
const Server = struct {
    ctx: *cli.Ctx,
    gpa: Allocator,
    state: State = .uninitialized,
    encoding: text.Encoding = .utf16,
    /// The client lets the server ask to hear of changes to files.
    watch: bool = false,
    /// Why there is no project, until the user has been told.
    missing: ?[]const u8 = null,
    /// The absolute path the project is looked for from; owned by `gpa`.
    workspace: ?[]const u8 = null,
    /// The project as it is on disk, in `disk_arena`.
    disk: ?project.Project = null,
    disk_arena: std.heap.ArenaAllocator,
    /// What `specrail.verdicts` holds on disk, in `disk_arena`; null when
    /// the project does not use the judge, or the file cannot be read or is
    /// in a newer format, which check reports, so that the editor shows none
    /// of the judge's diagnostics.
    recorded: ?verdicts.Verdicts = null,
    /// Open documents, by project path; keys and values are owned by `gpa`.
    open: std.array_hash_map.String(Document) = .empty,
    /// The index of the project with the open documents' text, in
    /// `index_arena`.
    index: ?nav.Index = null,
    index_arena: std.heap.ArenaAllocator,
    next_id: u32 = 1,

    fn init(ctx: *cli.Ctx) Server {
        return .{
            .ctx = ctx,
            .gpa = ctx.gpa,
            .disk_arena = .init(ctx.gpa),
            .index_arena = .init(ctx.gpa),
        };
    }

    fn deinit(s: *Server) void {
        for (s.open.keys(), s.open.values()) |path, d| s.free(path, d);
        s.open.deinit(s.gpa);
        s.disk_arena.deinit();
        s.index_arena.deinit();
        if (s.workspace) |w| s.gpa.free(w);
        if (s.missing) |m| s.gpa.free(m);
    }

    fn free(s: *Server, path: []const u8, d: Document) void {
        s.gpa.free(path);
        s.gpa.free(d.uri);
        s.gpa.free(d.text);
    }

    /// Reads and answers messages until the client says to exit, and returns
    /// the exit status.
    fn serve(s: *Server) cli.Error!u8 {
        const in = s.ctx.stdin orelse return 1;
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        while (try readMessage(in, arena_state.allocator())) |body| {
            defer _ = arena_state.reset(.retain_capacity);
            if (try s.handle(arena_state.allocator(), body)) |status| return status;
        }
        // The stream ended without an exit notification.
        return if (s.state == .shut_down) 0 else 1;
    }

    /// Answers one message, and returns the exit status once the client
    /// says to exit.
    fn handle(s: *Server, arena: Allocator, body: []const u8) cli.Error!?u8 {
        const message = json.parseFromSliceLeaky(json.Value, arena, body, .{}) catch {
            try s.fail(arena, .null, parse_error, "the message is not JSON");
            return null;
        };
        const method = string(field(message, "method")) orelse {
            // A response to a request of the server's, which needs nothing.
            if (field(message, "id") == null) {
                try s.fail(arena, .null, invalid_request, "no method");
            }
            return null;
        };
        const params = field(message, "params");
        if (field(message, "id")) |id| {
            try s.request(arena, id, method, params);
            return null;
        }
        return s.notification(arena, method, params);
    }

    fn request(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        method: []const u8,
        params: ?json.Value,
    ) cli.Error!void {
        const is = struct {
            fn is(m: []const u8, name: []const u8) bool {
                return std.mem.eql(u8, m, name);
            }
        }.is;
        if (s.state == .uninitialized and !is(method, "initialize")) {
            return s.fail(arena, id, server_not_initialized, "initialize first");
        }
        if (s.state == .shut_down) return s.fail(arena, id, invalid_request, "shutting down");
        if (is(method, "initialize")) return s.initialize(arena, id, params);
        if (is(method, "shutdown")) {
            s.state = .shut_down;
            return s.respond(arena, id, @as(?u8, null));
        }
        if (is(method, "textDocument/definition")) {
            const target = try s.targetAt(arena, params);
            const found = if (target) |t| try nav.definition(&s.index.?, arena, t) else null;
            return s.respond(arena, id, found);
        }
        if (is(method, "textDocument/references")) {
            const target = try s.targetAt(arena, params);
            const declaration = field(field(params, "context"), "includeDeclaration");
            const with_heading = if (declaration) |d| d == .bool and d.bool else false;
            const ix = if (s.index) |*ix| ix else null;
            const found = if (target) |t|
                try nav.references(ix.?, arena, t, with_heading)
            else
                &.{};
            return s.respond(arena, id, found);
        }
        if (is(method, "textDocument/hover")) return s.hover(arena, id, params);
        if (is(method, "textDocument/completion")) return s.completion(arena, id, params);
        if (is(method, "textDocument/prepareRename")) return s.prepareRename(arena, id, params);
        if (is(method, "textDocument/rename")) return s.rename(arena, id, params);
        if (is(method, "textDocument/formatting")) return s.formatting(arena, id, params);
        if (is(method, "textDocument/codeAction")) return s.codeAction(arena, id, params);
        if (is(method, "workspace/willRenameFiles")) return s.willRename(arena, id, params);
        return s.fail(arena, id, method_not_found, "specrail does not offer this");
    }

    fn notification(
        s: *Server,
        arena: Allocator,
        method: []const u8,
        params: ?json.Value,
    ) cli.Error!?u8 {
        const is = struct {
            fn is(m: []const u8, name: []const u8) bool {
                return std.mem.eql(u8, m, name);
            }
        }.is;
        if (is(method, "exit")) return if (s.state == .shut_down) 0 else 1;
        if (s.state != .initialized) return null;
        if (is(method, "initialized")) {
            try s.initialized(arena);
        } else if (is(method, "textDocument/didOpen")) {
            const doc = field(params, "textDocument");
            try s.store(arena, string(field(doc, "uri")), string(field(doc, "text")));
        } else if (is(method, "textDocument/didChange")) {
            const changes = field(params, "contentChanges");
            const count = if (changes) |c| (if (c == .array) c.array.items.len else 0) else 0;
            // With full synchronization, the last change holds the whole text.
            const latest = if (count > 0) element(changes, count - 1) else null;
            const uri = string(field(field(params, "textDocument"), "uri"));
            try s.store(arena, uri, string(field(latest, "text")));
        } else if (is(method, "textDocument/didClose")) {
            try s.close(arena, string(field(field(params, "textDocument"), "uri")));
        } else if (is(method, "textDocument/didSave") or
            is(method, "workspace/didChangeWatchedFiles"))
        {
            try s.load();
            try s.refresh(arena);
        }
        return null;
    }

    fn send(s: *Server, arena: Allocator, message: anytype) cli.Error!void {
        const body = try json.Stringify.valueAlloc(arena, message, .{});
        try s.ctx.stdout.print("Content-Length: {d}\r\n\r\n", .{body.len});
        try s.ctx.stdout.writeAll(body);
        try s.ctx.stdout.flush();
    }

    fn respond(s: *Server, arena: Allocator, id: json.Value, result: anytype) cli.Error!void {
        try s.send(arena, .{ .jsonrpc = "2.0", .id = id, .result = result });
    }

    fn fail(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        code: i32,
        message: []const u8,
    ) cli.Error!void {
        const err = .{ .code = code, .message = message };
        try s.send(arena, .{ .jsonrpc = "2.0", .id = id, .@"error" = err });
    }

    fn notify(s: *Server, arena: Allocator, method: []const u8, params: anytype) cli.Error!void {
        try s.send(arena, .{ .jsonrpc = "2.0", .method = method, .params = params });
    }

    /// Settles the position encoding, finds the project, and says what the
    /// server offers.
    fn initialize(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        params: ?json.Value,
    ) cli.Error!void {
        const capabilities = field(params, "capabilities");
        const encodings = field(field(capabilities, "general"), "positionEncodings");
        if (encodings) |list| if (list == .array) for (list.array.items) |e| {
            if (e == .string and std.mem.eql(u8, e.string, "utf-8")) s.encoding = .utf8;
        };
        const watched = field(field(capabilities, "workspace"), "didChangeWatchedFiles");
        const dynamic = field(watched, "dynamicRegistration");
        s.watch = dynamic != null and dynamic.? == .bool and dynamic.?.bool;
        const folder = string(field(element(field(params, "workspaceFolders"), 0), "uri"));
        const root_uri = folder orelse string(field(params, "rootUri"));
        const root_path = string(field(params, "rootPath"));
        const root = if (root_uri) |u| try text.uriToPath(arena, u) else root_path;
        if (root) |r| {
            s.workspace = try s.gpa.dupe(u8, r);
            try s.load();
            try s.rebuild();
        } else {
            s.missing = try s.gpa.dupe(u8, "specrail: the editor named no workspace folder");
        }
        s.state = .initialized;
        try s.respond(arena, id, .{
            .capabilities = .{
                .positionEncoding = if (s.encoding == .utf8) "utf-8" else "utf-16",
                .textDocumentSync = .{ .openClose = true, .change = 1, .save = true },
                .definitionProvider = true,
                .referencesProvider = true,
                .hoverProvider = true,
                .completionProvider = .{ .triggerCharacters = .{ "§", "%" } },
                .renameProvider = .{ .prepareProvider = true },
                .documentFormattingProvider = true,
                .codeActionProvider = true,
                .workspace = .{ .fileOperations = .{ .willRename = .{ .filters = .{
                    .{ .pattern = .{ .glob = "**/*.spec.md" } },
                    .{ .pattern = .{ .glob = "**", .matches = "folder" } },
                } } } },
            },
            .serverInfo = .{ .name = "specrail" },
        });
    }

    /// Tells the user why there is no project, and asks to hear of changes
    /// to files.
    fn initialized(s: *Server, arena: Allocator) cli.Error!void {
        if (s.disk == null) {
            if (s.missing) |why| {
                try s.notify(arena, "window/showMessage", .{ .type = 2, .message = why });
                s.gpa.free(why);
                s.missing = null;
            }
        }
        if (!s.watch) return;
        const watcher = .{ .globPattern = "**/*" };
        const registration = .{
            .id = "specrail-files",
            .method = "workspace/didChangeWatchedFiles",
            .registerOptions = .{ .watchers = .{watcher} },
        };
        try s.send(arena, .{
            .jsonrpc = "2.0",
            .id = s.next_id,
            .method = "client/registerCapability",
            .params = .{ .registrations = .{registration} },
        });
        s.next_id += 1;
    }

    /// Reads the project from disk again. The index pointed into the old
    /// files, so it is dropped until `rebuild`.
    fn load(s: *Server) cli.Error!void {
        const workspace = s.workspace orelse return;
        s.index = null;
        s.disk = null;
        s.recorded = null;
        _ = s.disk_arena.reset(.free_all);
        const arena = s.disk_arena.allocator();
        var why: Io.Writer.Allocating = .init(arena);
        var local = s.ctx.*;
        local.cwd = workspace;
        local.arena = arena;
        local.stderr = &why.writer;
        s.disk = try project.open(&local);
        if (s.disk == null and s.missing == null) {
            const reason = std.mem.trim(u8, why.written(), " \t\r\n");
            s.missing = try s.gpa.dupe(u8, reason);
        }
        const disk = s.disk orelse return;
        if (disk.config.judge == null) return;
        const parsed = verdicts.load(arena, s.ctx.io, disk.root) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        s.recorded = switch (parsed) {
            .ok => |v| v,
            .newer => null,
        };
    }

    /// Analyzes the project again, with the open documents' text in place of
    /// what is on disk.
    fn rebuild(s: *Server) cli.Error!void {
        const disk = s.disk orelse {
            s.index = null;
            return;
        };
        var next: std.heap.ArenaAllocator = .init(s.gpa);
        errdefer next.deinit();
        const arena = next.allocator();
        var spec_files: std.ArrayList(project.SourceFile) = .empty;
        errdefer spec_files.deinit(arena);
        var source_files: std.ArrayList(project.SourceFile) = .empty;
        errdefer source_files.deinit(arena);
        try s.overlay(arena, disk.spec_files, &spec_files);
        try s.overlay(arena, disk.source_files, &source_files);
        for (s.open.keys(), s.open.values()) |path, d| {
            if (listed(disk, path)) continue;
            if (files.nestedProject(path, disk.nested) != null) continue;
            // A new file the listing does not have yet, which the project
            // reads only as it would read the file once listed.
            const list = switch (try files.roleOf(arena, path, disk.config)) {
                .ignored => continue,
                .scanned => &source_files,
                .spec => &spec_files,
            };
            try list.append(arena, .{ .path = path, .content = d.text });
        }
        const overlaid: project.Project = .{
            .root = disk.root,
            .config = disk.config,
            .spec_files = spec_files.items,
            .source_files = source_files.items,
            .nested = disk.nested,
        };
        const now = s.ctx.now;
        const index = try nav.Index.buildJudged(arena, overlaid, s.encoding, now, s.recorded);
        s.index_arena.deinit();
        s.index_arena = next;
        s.index = index;
    }

    fn overlay(
        s: *const Server,
        arena: Allocator,
        from: []const project.SourceFile,
        to: *std.ArrayList(project.SourceFile),
    ) Allocator.Error!void {
        for (from) |f| {
            const content = if (s.open.get(f.path)) |d| d.text else f.content;
            try to.append(arena, .{ .path = f.path, .content = content });
        }
    }

    /// The project path of a document; null outside the project.
    fn projectPath(
        s: *const Server,
        arena: Allocator,
        uri: []const u8,
    ) Allocator.Error!?[]const u8 {
        const disk = s.disk orelse return null;
        const abs = (try text.uriToPath(arena, uri)) orelse return null;
        const path = (try project.projectPath(arena, disk.root, disk.root, abs)) orelse return null;
        return if (path.len == 0) null else path;
    }

    /// Keeps the text of a document the editor opened or changed, and
    /// updates the index and the diagnostics.
    fn store(
        s: *Server,
        arena: Allocator,
        uri_given: ?[]const u8,
        text_given: ?[]const u8,
    ) cli.Error!void {
        const uri = uri_given orelse return;
        const content = text_given orelse return;
        const path = (try s.projectPath(arena, uri)) orelse return;
        const owned = try s.gpa.dupe(u8, content);
        errdefer s.gpa.free(owned);
        var old: ?[]const u8 = null;
        if (s.open.getPtr(path)) |d| {
            old = d.text;
            d.text = owned;
        } else {
            const key = try s.gpa.dupe(u8, path);
            errdefer s.gpa.free(key);
            const owned_uri = try s.gpa.dupe(u8, uri);
            errdefer s.gpa.free(owned_uri);
            try s.open.put(s.gpa, key, .{ .uri = owned_uri, .text = owned });
        }
        try s.refresh(arena);
        // The old index pointed into the old text until the refresh.
        if (old) |o| s.gpa.free(o);
    }

    fn close(s: *Server, arena: Allocator, uri_given: ?[]const u8) cli.Error!void {
        const uri = uri_given orelse return;
        const path = (try s.projectPath(arena, uri)) orelse return;
        const removed = s.open.fetchSwapRemove(path) orelse return;
        defer s.free(removed.key, removed.value);
        try s.refresh(arena);
        // Diagnostics for a closed document are cleared.
        try s.notify(arena, "textDocument/publishDiagnostics", .{
            .uri = removed.value.uri,
            .diagnostics = &[_]Diagnostic{},
        });
    }

    /// Rebuilds the index, and publishes diagnostics for every open
    /// document, since a change to one file can change another's.
    fn refresh(s: *Server, arena: Allocator) cli.Error!void {
        try s.rebuild();
        // As check reports them, with the warnings the project makes errors.
        const promotion: diag.Promotion = .{
            .codes = if (s.disk) |disk| disk.config.warnings_as_errors else &.{},
        };
        for (s.open.keys(), s.open.values()) |path, d| {
            var found: std.ArrayList(Diagnostic) = .empty;
            defer found.deinit(arena);
            if (s.index) |ix| diagnostics: for (ix.analysis.diagnostics.items) |x| {
                if (!std.mem.eql(u8, x.path, path)) continue :diagnostics;
                try found.append(arena, s.diagnostic(d.text, promotion.apply(x)));
            };
            try s.notify(arena, "textDocument/publishDiagnostics", .{
                .uri = d.uri,
                .diagnostics = found.items,
            });
        }
    }

    fn diagnostic(s: *const Server, content: []const u8, x: diag.Diagnostic) Diagnostic {
        const index = if (x.line > 0) x.line - 1 else 0;
        const l = text.lineAt(content, index);
        const start = text.column(l, if (x.column > 0) x.column - 1 else 0, s.encoding);
        const end = @max(start, text.column(l, l.len, s.encoding));
        return .{
            .range = .{
                .start = .{ .line = index, .character = start },
                .end = .{ .line = index, .character = end },
            },
            .severity = switch (x.severity) {
                .err => 1,
                .note => 3,
                .warning => 2,
            },
            .code = if (x.code) |c| c.name() else null,
            .message = x.message,
        };
    }

    /// The document, line and byte that a request's position names; null
    /// without an index, or outside the project.
    fn positionOf(s: *const Server, arena: Allocator, params: ?json.Value) Allocator.Error!?At {
        const ix = if (s.index) |*ix| ix else return null;
        const uri = string(field(field(params, "textDocument"), "uri")) orelse return null;
        const position = field(params, "position");
        const line = integer(field(position, "line")) orelse return null;
        const character = integer(field(position, "character")) orelse return null;
        if (line < 0 or character < 0) return null;
        const path = (try s.projectPath(arena, uri)) orelse return null;
        const content = ix.contents.get(path) orelse return null;
        // LSP positions are unsigned 32-bit numbers. A line past that is on
        // no line, and a character past it is past the end of any line.
        const index = std.math.cast(u32, line) orelse return null;
        const col = std.math.cast(u32, character) orelse std.math.maxInt(u32);
        const byte = text.byteOffset(text.lineAt(content, index), col, s.encoding);
        return .{ .path = path, .index = index, .byte = byte };
    }

    /// What the position a request names is on.
    fn targetAt(
        s: *const Server,
        arena: Allocator,
        params: ?json.Value,
    ) Allocator.Error!?nav.Target {
        const at = (try s.positionOf(arena, params)) orelse return null;
        return nav.targetAt(&s.index.?, at.path, at.index, at.byte);
    }

    fn completion(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        params: ?json.Value,
    ) cli.Error!void {
        const none = &[_]complete.Item{};
        const at = (try s.positionOf(arena, params)) orelse return s.respond(arena, id, none);
        const items = try complete.complete(&s.index.?, arena, at.path, at.index, at.byte);
        try s.respond(arena, id, items);
    }

    fn prepareRename(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        params: ?json.Value,
    ) cli.Error!void {
        const nothing = @as(?u8, null);
        const at = (try s.positionOf(arena, params)) orelse return s.respond(arena, id, nothing);
        const ix = &s.index.?;
        const target = nav.targetAt(ix, at.path, at.index, at.byte) orelse
            return s.respond(arena, id, nothing);
        return s.respond(arena, id, editing.prepare(ix, target, at.path, at.index));
    }

    fn rename(s: *Server, arena: Allocator, id: json.Value, params: ?json.Value) cli.Error!void {
        const target = (try s.targetAt(arena, params)) orelse {
            return s.fail(arena, id, request_failed, "there is no section to rename here");
        };
        const new_name = string(field(params, "newName")) orelse "";
        return s.answer(arena, id, try editing.rename(&s.index.?, arena, target, new_name));
    }

    /// Answers with a workspace edit, or with the reason there is none.
    fn answer(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        outcome: editing.Outcome,
    ) cli.Error!void {
        switch (outcome) {
            .edit => |e| return s.respond(arena, id, e),
            .refused => |why| return s.fail(arena, id, request_failed, why),
        }
    }

    /// The project path of the document a request names.
    fn documentPath(
        s: *const Server,
        arena: Allocator,
        params: ?json.Value,
    ) Allocator.Error!?[]const u8 {
        if (s.index == null) return null;
        const uri = string(field(field(params, "textDocument"), "uri")) orelse return null;
        return s.projectPath(arena, uri);
    }

    fn formatting(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        params: ?json.Value,
    ) cli.Error!void {
        const none = &[_]editing.TextEdit{};
        const path = (try s.documentPath(arena, params)) orelse return s.respond(arena, id, none);
        switch (try editing.format(&s.index.?, arena, path)) {
            .edits => |edits| return s.respond(arena, id, edits),
            .refused => |why| return s.fail(arena, id, request_failed, why),
        }
    }

    fn codeAction(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        params: ?json.Value,
    ) cli.Error!void {
        const Action = struct { title: []const u8, kind: []const u8, edit: editing.WorkspaceEdit };
        const none = &[_]Action{};
        const path = (try s.documentPath(arena, params)) orelse return s.respond(arena, id, none);
        const renumbered = (try editing.renumber(&s.index.?, arena, path)) orelse
            return s.respond(arena, id, none);
        const action: Action = .{
            .title = "Renumber sections by position",
            .kind = "quickfix",
            .edit = renumbered,
        };
        return s.respond(arena, id, &[_]Action{action});
    }

    fn willRename(
        s: *Server,
        arena: Allocator,
        id: json.Value,
        params: ?json.Value,
    ) cli.Error!void {
        if (s.index == null) return s.respond(arena, id, @as(?u8, null));
        var moves: std.ArrayList(editing.Move) = .empty;
        defer moves.deinit(arena);
        const renamed = field(params, "files");
        const count = if (renamed) |r| (if (r == .array) r.array.items.len else 0) else 0;
        for (0..count) |i| {
            const pair = element(renamed, i);
            const old_uri = string(field(pair, "oldUri")) orelse continue;
            const new_uri = string(field(pair, "newUri")) orelse continue;
            const old = (try s.projectPath(arena, old_uri)) orelse continue;
            const new = (try s.projectPath(arena, new_uri)) orelse continue;
            try moves.append(arena, .{ .old = old, .new = new });
        }
        return s.answer(arena, id, try editing.moveFiles(&s.index.?, arena, moves.items));
    }

    fn hover(s: *Server, arena: Allocator, id: json.Value, params: ?json.Value) cli.Error!void {
        const target = try s.targetAt(arena, params);
        const markdown = if (target) |t| try nav.hover(&s.index.?, arena, t) else null;
        const Contents = struct { kind: []const u8, value: []const u8 };
        const Hover = struct { contents: Contents };
        const found: ?Hover = if (markdown) |m|
            .{ .contents = .{ .kind = "markdown", .value = m } }
        else
            null;
        try s.respond(arena, id, found);
    }
};

fn listed(disk: project.Project, path: []const u8) bool {
    for ([_][]const project.SourceFile{ disk.spec_files, disk.source_files }) |list| {
        for (list) |f| {
            if (std.mem.eql(u8, f.path, path)) return true;
        }
    }
    return false;
}

/// Reads one JSON-RPC message, framed by its `Content-Length` header, and
/// returns its body; null at the end of the stream.
fn readMessage(in: *Io.Reader, arena: Allocator) Allocator.Error!?[]const u8 {
    var length: ?u64 = null;
    // Each header line is read whole; the empty line ends the headers.
    while (in.takeDelimiter('\n') catch return null) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        length = std.fmt.parseInt(u64, value, 10) catch null;
    } else return null;
    const n = length orelse return "";
    // The body grows as its bytes arrive, so a length that the client claims
    // but never sends costs nothing.
    var body: Io.Writer.Allocating = .init(arena);
    in.streamExact64(&body.writer, n) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.ReadFailed, error.EndOfStream => return null,
    };
    return body.written();
}

/// Runs `specrail lsp` and returns its exit status.
pub fn run(ctx: *cli.Ctx) cli.Error!u8 {
    var server: Server = .init(ctx);
    defer server.deinit();
    return server.serve();
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const gemini = @import("../judge/gemini.zig");

const fuzzing = @import("../testing/fuzzing.zig");
const judge = @import("../judge/judge.zig");
const sandbox = @import("../testing/sandbox.zig");
const spec = @import("../spec/spec.zig");

const Sandbox = sandbox.Sandbox;

/// Reads messages from `input` until the stream ends. Each message takes at
/// least the empty line that ends its headers, so there are no more messages
/// than bytes.
fn readEvery(_: void, smith: *testing.Smith) !void {
    var buf: [600]u8 = undefined;
    const input = fuzzing.bytes(smith, &buf);
    var in: Io.Reader = .fixed(input);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var count: usize = 0;
    while (try readMessage(&in, arena_state.allocator())) |_| {
        count += 1;
        try testing.expect(count <= input.len);
    }
}

/// The methods a made-up session calls. `initialize`, which would look for
/// a project on disk, is left out: the session's project is in memory.
const fuzz_methods = [_][]const u8{
    "textDocument/definition",
    "textDocument/references",
    "textDocument/hover",
    "textDocument/completion",
    "textDocument/prepareRename",
    "textDocument/rename",
    "textDocument/formatting",
    "textDocument/codeAction",
    "workspace/willRenameFiles",
    "textDocument/didOpen",
    "textDocument/didChange",
    "textDocument/didClose",
    "textDocument/didSave",
    "shutdown",
    "no/such/method",
};

/// The URIs a made-up session names: the project's files, a new one, and
/// some outside it.
const fuzz_uris = [_][]const u8{
    "file:///fuzz/specs/a.spec.md",
    "file:///fuzz/specs/b.spec.md",
    "file:///fuzz/src/t.zig",
    "file:///fuzz/specs/new.spec.md",
    "file:///fuzz/specs",
    "file:///elsewhere/x.zig",
    "untitled:1",
};

/// A count from a client: usually small, sometimes negative or huge.
fn fuzzCount(smith: *testing.Smith, at_most: i64) i64 {
    if (smith.boolWeighted(15, 1)) return smith.value(i64);
    return smith.valueRangeAtMost(i64, -1, at_most);
}

/// The parameters of a made-up message: every field some method reads.
fn fuzzParams(smith: *testing.Smith, arena: Allocator, w: *json.Stringify) !void {
    const position = .{ .line = fuzzCount(smith, 40), .character = fuzzCount(smith, 120) };
    const uri = fuzzing.pick(smith, &fuzz_uris);
    const content = if (smith.boolWeighted(1, 1))
        try fuzzing.specText(smith, arena)
    else
        try fuzzing.sourceText(smith, arena);
    const old_uri = fuzzing.pick(smith, &fuzz_uris);
    const rename = .{ .oldUri = old_uri, .newUri = fuzzing.pick(smith, &fuzz_uris) };
    var buf: [16]u8 = undefined;
    const name = fuzzing.bytes(smith, &buf);
    try w.write(.{
        .textDocument = .{ .uri = uri, .text = content, .version = 1 },
        .position = position,
        .range = .{ .start = position, .end = position },
        .contentChanges = .{.{ .text = content }},
        .newName = name,
        .context = .{ .includeDeclaration = smith.value(bool), .diagnostics = .{} },
        .options = .{ .tabSize = 4, .insertSpaces = true },
        .files = .{rename},
    });
}

/// Frames `body` as the client would and adds it to `input`.
fn frame(arena: Allocator, input: *std.ArrayList(u8), body: []const u8) !void {
    try input.print(arena, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// Made-up messages for the session, and how many of them want an answer.
fn fuzzSession(smith: *testing.Smith, arena: Allocator) !struct { []const u8, usize } {
    var input: std.ArrayList(u8) = .empty;
    errdefer input.deinit(arena);
    var asked: usize = 0;
    // The fuzzer ends the session; a seed ends it when its bytes run out.
    while (!smith.eosWeightedSimple(4, 1)) {
        var body: Io.Writer.Allocating = .init(arena);
        var w: json.Stringify = .{ .writer = &body.writer };
        const method = fuzzing.pick(smith, &fuzz_methods);
        const is_request = !std.mem.startsWith(u8, method, "textDocument/did");
        try w.beginObject();
        try w.objectField("jsonrpc");
        try w.write("2.0");
        if (is_request) {
            try w.objectField("id");
            try w.write(asked);
            asked += 1;
        }
        try w.objectField("method");
        try w.write(method);
        try w.objectField("params");
        try fuzzParams(smith, arena, &w);
        try w.endObject();
        try frame(arena, &input, body.written());
    }
    try frame(arena, &input, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}");
    return .{ input.items, asked };
}

/// A server for a made-up project, without a disk: its files are in memory.
fn fuzzServer(smith: *testing.Smith, ctx: *cli.Ctx) !Server {
    const arena = ctx.arena;
    const specs = try arena.alloc(project.SourceFile, fuzzing.spec_paths.len);
    for (specs, fuzzing.spec_paths) |*f, path| {
        f.* = .{ .path = path, .content = try fuzzing.specText(smith, arena) };
    }
    const sources = try arena.alloc(project.SourceFile, 1);
    sources[0] = .{ .path = "src/t.zig", .content = try fuzzing.sourceText(smith, arena) };
    var server: Server = .init(ctx);
    errdefer server.deinit();
    server.state = .initialized;
    server.encoding = if (smith.value(bool)) .utf8 else .utf16;
    server.disk = .{
        .root = "/fuzz",
        .config = .{ .spec_root = "specs" },
        .spec_files = specs,
        .source_files = sources,
    };
    try server.rebuild();
    return server;
}

/// The server answers every request of any session about any project
/// exactly once, with JSON, and does not fail.
fn serveMadeUp(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input, const asked = try fuzzSession(smith, arena);
    var stdin: Io.Reader = .fixed(input);
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    var ctx: cli.Ctx = .{
        .arena = arena,
        .io = testing.io,
        .stdout = &out.writer,
        .stderr = &err.writer,
        .cwd = "/fuzz",
        .now = 20774 * 86400,
        .stdin = &stdin,
        .gpa = testing.allocator,
    };
    var server = try fuzzServer(smith, &ctx);
    defer server.deinit();
    _ = try server.serve();
    var replies: Io.Reader = .fixed(out.written());
    var answered: usize = 0;
    while (try readMessage(&replies, arena)) |body| {
        const reply = try json.parseFromSliceLeaky(json.Value, arena, body, .{});
        if (field(reply, "method") == null) answered += 1;
    }
    try testing.expectEqual(asked, answered);
}

// specrail: see specs/lsp.spec.md § 1.7.1 Every request
test "fuzz: the server answers every request about any project, once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, serveMadeUp, .{ .corpus = corpus });
}

// specrail: see specs/lsp.spec.md § 1.1 Transport
// specrail: see specs/lsp.spec.md § 1.7.2 Any bytes
test "fuzz: any bytes from the client are read as messages, or end the stream" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const extra = [_][]const u8{
        fuzzing.sliceSeed("Content-Length: 2\r\n\r\n{}Content-Length: 5\r\n\r\nhello"),
        fuzzing.sliceSeed("content-length:3\nX-Other: y\n\nabc"),
        fuzzing.sliceSeed("Content-Length: 18446744073709551615\r\n\r\n{}"),
    };
    const corpus = try fuzzing.seeds(arena_state.allocator(), &extra);
    try testing.fuzz({}, readEvery, .{ .corpus = corpus });
}

const a_spec =
    \\# § 1 Login
    \\
    \\## § 1.1 Password
    \\```toml
    \\x-owner = "auth"
    \\```
    \\
    \\It MUST accept a password.
    \\
    \\## § 1.2 Google
    \\
    \\It MUST accept Google.
    \\
;

const b_spec =
    \\# § 1 Waits
    \\```toml
    \\dependencies = ["specs/a.spec.md § 1.2 Google"]
    \\```
    \\
    \\It MUST wait.
    \\
;

const t_zig =
    \\// specrail: verifies specs/a.spec.md § 1.1 Password
    \\// specrail: verifies specs/a.spec.md § 1.2 Google
    \\// specrail: verifies specs/b.spec.md § 1 Waits
    \\
;

/// Two spec files, one with a dependency entry naming the other, and a file
/// of tests that references every leaf.
fn lspProject(s: *Sandbox) !void {
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", a_spec);
    try s.write("specs/b.spec.md", b_spec);
    try s.write("src/t.zig", t_zig);
}

/// A session with the server: messages to send, and what came back.
const Session = struct {
    box: *Sandbox,
    input: std.ArrayList(u8) = .empty,

    fn arena(se: *Session) Allocator {
        return se.box.arena_state.allocator();
    }

    fn uri(se: *Session, path: []const u8) ![]const u8 {
        const abs = try std.Io.Dir.path.join(se.arena(), &.{ se.box.root, path });
        return text.pathToUri(se.arena(), abs);
    }

    fn send(se: *Session, message: anytype) !void {
        const body = try json.Stringify.valueAlloc(se.arena(), message, .{});
        try se.input.print(se.arena(), "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    }

    /// Initializes with the project as the first workspace folder.
    fn start(se: *Session, encodings: []const []const u8) !void {
        const folder = .{ .uri = try se.uri(""), .name = "project" };
        const elsewhere = .{ .uri = "file:///nonexistent/specrail", .name = "other" };
        try se.send(.{ .jsonrpc = "2.0", .id = 1, .method = "initialize", .params = .{
            .workspaceFolders = .{ folder, elsewhere },
            .rootUri = "file:///nonexistent/specrail-root",
            .capabilities = .{ .general = .{ .positionEncodings = encodings } },
        } });
        try se.send(.{ .jsonrpc = "2.0", .method = "initialized", .params = .{} });
    }

    /// A request about position `line`:`character` of the file at `path`.
    fn ask(se: *Session, id: i64, method: []const u8, path: []const u8, at: nav.Position) !void {
        try se.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = .{
            .textDocument = .{ .uri = try se.uri(path) },
            .position = at,
            .context = .{ .includeDeclaration = false },
        } });
    }

    fn finish(se: *Session) !void {
        try se.send(.{ .jsonrpc = "2.0", .id = 99, .method = "shutdown" });
        try se.send(.{ .jsonrpc = "2.0", .method = "exit" });
    }

    fn run(se: *Session) !Replies {
        const o = try se.box.runIn("", &.{"lsp"}, .{ .stdin = se.input.items });
        return .{ .code = o.code, .messages = try framed(se.arena(), o.stdout) };
    }
};

/// What the server wrote, and its exit status.
const Replies = struct {
    code: u8,
    messages: []const json.Value,

    fn result(r: Replies, id: i64) ?json.Value {
        for (r.messages) |m| {
            if (integer(field(m, "id")) == id) return field(m, "result") orelse field(m, "error");
        }
        return null;
    }

    fn notifications(r: Replies, arena: Allocator, method: []const u8) ![]const json.Value {
        var out: std.ArrayList(json.Value) = .empty;
        errdefer out.deinit(arena);
        for (r.messages) |m| {
            const name = string(field(m, "method")) orelse continue;
            if (std.mem.eql(u8, name, method)) try out.append(arena, field(m, "params").?);
        }
        return out.toOwnedSlice(arena);
    }
};

/// The messages in `stream`, each framed by its `Content-Length` header.
fn framed(arena: Allocator, stream: []const u8) ![]const json.Value {
    var out: std.ArrayList(json.Value) = .empty;
    errdefer out.deinit(arena);
    var reader: Io.Reader = .fixed(stream);
    while (try readMessage(&reader, arena)) |body| {
        try out.append(arena, try json.parseFromSliceLeaky(json.Value, arena, body, .{}));
    }
    return out.toOwnedSlice(arena);
}

fn startLine(location: ?json.Value) ?i64 {
    return integer(field(field(field(location, "range"), "start"), "line"));
}

// specrail: verifies specs/lsp.spec.md § 1.1 Transport
test "the server answers framed JSON-RPC on stdin and stdout" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    // A request before initialize, then initialize and one about the
    // project, each framed with a Content-Length header on the server's
    // stdin.
    try se.send(.{ .jsonrpc = "2.0", .id = 0, .method = "textDocument/hover", .params = .{} });
    try se.start(&.{"utf-16"});
    try se.ask(2, "textDocument/definition", "src/t.zig", .{ .line = 0, .character = 5 });
    try se.finish();
    // Each answer came back on stdout, framed the same way.
    const r = try se.run();
    try testing.expectEqual(@as(?i64, server_not_initialized), integer(field(r.result(0), "code")));
    const capabilities = field(r.result(1), "capabilities");
    try testing.expectEqual(true, field(capabilities, "definitionProvider").?.bool);
    const heading = try se.uri("specs/a.spec.md");
    try testing.expectEqualStrings(heading, string(field(r.result(2), "uri")).?);
    try testing.expectEqual(@as(?i64, 2), startLine(r.result(2)));
    // The shutdown request that finish sends, with id 99, is answered too.
    try testing.expectEqual(json.Value.null, r.result(99).?);
}

// specrail: verifies specs/lsp.spec.md § 1.3 Exit status
test "the server exits 0 after a shutdown request, and 1 without one" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var orderly: Session = .{ .box = &s };
    try orderly.start(&.{"utf-16"});
    try orderly.send(.{ .jsonrpc = "2.0", .id = 99, .method = "shutdown" });
    try orderly.send(.{ .jsonrpc = "2.0", .method = "exit" });
    try testing.expectEqual(@as(u8, 0), (try orderly.run()).code);
    var abrupt: Session = .{ .box = &s };
    try abrupt.start(&.{"utf-16"});
    try abrupt.send(.{ .jsonrpc = "2.0", .method = "exit" });
    try testing.expectEqual(@as(u8, 1), (try abrupt.run()).code);
}

// specrail: verifies specs/lsp.spec.md § 1.6 Workspace folders
test "the server serves the project of the first workspace folder, not of a later one" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    const arena = s.arena_state.allocator();
    // Session.start names the project's folder first, a folder without a
    // project second, and a root without a project.
    var first: Session = .{ .box = &s };
    try first.start(&.{"utf-16"});
    try first.ask(2, "textDocument/definition", "src/t.zig", .{ .line = 0, .character = 5 });
    try first.finish();
    const served = try first.run();
    try testing.expectEqual(@as(?i64, 2), startLine(served.result(2)));
    const no_message = try served.notifications(arena, "window/showMessage");
    try testing.expectEqual(@as(usize, 0), no_message.len);
    // With the folders the other way around, there is no project to serve.
    var second: Session = .{ .box = &s };
    const project_folder = .{ .uri = try second.uri(""), .name = "project" };
    const elsewhere = .{ .uri = "file:///nonexistent/specrail", .name = "other" };
    try second.send(.{ .jsonrpc = "2.0", .id = 1, .method = "initialize", .params = .{
        .workspaceFolders = .{ elsewhere, project_folder },
    } });
    try second.send(.{ .jsonrpc = "2.0", .method = "initialized", .params = .{} });
    try second.ask(2, "textDocument/definition", "src/t.zig", .{ .line = 0, .character = 5 });
    try second.finish();
    const unserved = try second.run();
    try testing.expectEqual(json.Value.null, unserved.result(2).?);
    const why = try unserved.notifications(arena, "window/showMessage");
    try testing.expectEqual(@as(usize, 1), why.len);
}

// specrail: verifies specs/lsp.spec.md § 1.6 Workspace folders
test "without workspace folders, the server serves the project of the root" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    const params = .{ .rootUri = try se.uri("") };
    try se.send(.{ .jsonrpc = "2.0", .id = 1, .method = "initialize", .params = params });
    try se.ask(2, "textDocument/definition", "src/t.zig", .{ .line = 1, .character = 5 });
    try se.finish();
    try testing.expectEqual(@as(?i64, 9), startLine((try se.run()).result(2)));
}

// specrail: verifies specs/lsp.spec.md § 1.1 Transport
test "a workspace below the project root finds the specrail.toml above it, as the CLI does" {
    var s = try Sandbox.init();
    defer s.deinit();
    // The server runs in the sandbox's root, which holds no project, and the
    // workspace is proj/src, below the project root proj.
    try s.write("proj/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("proj/specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("proj/src/t.zig", "// specrail: verifies specs/a.spec.md § 1 One\n");
    var se: Session = .{ .box = &s };
    const folder = .{ .uri = try se.uri("proj/src"), .name = "src" };
    const params = .{ .workspaceFolders = .{folder} };
    try se.send(.{ .jsonrpc = "2.0", .id = 1, .method = "initialize", .params = params });
    try se.send(.{ .jsonrpc = "2.0", .method = "initialized", .params = .{} });
    try se.ask(2, "textDocument/definition", "proj/src/t.zig", .{ .line = 0, .character = 5 });
    try se.finish();
    const r = try se.run();
    const shown = try r.notifications(se.arena(), "window/showMessage");
    try testing.expectEqual(@as(usize, 0), shown.len);
    const heading = try se.uri("proj/specs/a.spec.md");
    try testing.expectEqualStrings(heading, string(field(r.result(2), "uri")).?);
    try testing.expectEqual(@as(?i64, 0), startLine(r.result(2)));
}

// specrail: verifies specs/lsp.spec.md § 1.4 Position encoding
test "positions count UTF-8 bytes when the client offers them, and UTF-16 code units otherwise" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    const line = text.lineAt(t_zig, 1);
    for ([_][]const u8{ "utf-8", "utf-16" }) |encoding| {
        var se: Session = .{ .box = &s };
        try se.start(&.{ "utf-16", encoding });
        try se.ask(2, "textDocument/references", "specs/a.spec.md", .{ .line = 9, .character = 0 });
        try se.finish();
        const r = try se.run();
        const offered = string(field(field(r.result(1), "capabilities"), "positionEncoding")).?;
        try testing.expectEqualStrings(encoding, offered);
        const range = field(element(r.result(2), 0), "range");
        const end = integer(field(field(range, "end"), "character"));
        // § is two bytes, and one UTF-16 code unit.
        const length: i64 = @intCast(line.len);
        const expected = if (std.mem.eql(u8, encoding, "utf-8")) length else length - 1;
        try testing.expectEqual(@as(?i64, expected), end);
    }
}

// specrail: verifies specs/lsp.spec.md § 1.5 Without a project
test "without a project, the server keeps running, answers emptily, and says why once" {
    var s = try Sandbox.init();
    defer s.deinit();
    try s.write("src/t.zig", t_zig);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try se.ask(2, "textDocument/definition", "src/t.zig", .{ .line = 0, .character = 5 });
    try se.ask(3, "textDocument/references", "src/t.zig", .{ .line = 0, .character = 5 });
    try se.finish();
    const r = try se.run();
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(field(r.result(1), "capabilities") != null);
    try testing.expectEqual(json.Value.null, r.result(2).?);
    try testing.expectEqual(@as(usize, 0), r.result(3).?.array.items.len);
    const shown = try r.notifications(s.arena_state.allocator(), "window/showMessage");
    try testing.expectEqual(@as(usize, 1), shown.len);
    try sandbox.expectContains(string(field(shown[0], "message")).?, "specrail.toml");
}

// specrail: verifies specs/lsp.spec.md § 2.1 Reference to section
test "go to definition leads from a reference line or dependency entry to the heading" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try se.ask(2, "textDocument/definition", "src/t.zig", .{ .line = 1, .character = 5 });
    try se.ask(3, "textDocument/definition", "specs/b.spec.md", .{ .line = 2, .character = 20 });
    try se.ask(4, "textDocument/definition", "specs/b.spec.md", .{ .line = 5, .character = 2 });
    try se.finish();
    const r = try se.run();
    const heading = try se.uri("specs/a.spec.md");
    for ([_]i64{ 2, 3 }) |id| {
        try testing.expectEqualStrings(heading, string(field(r.result(id), "uri")).?);
        try testing.expectEqual(@as(?i64, 9), startLine(r.result(id)));
    }
    try testing.expectEqual(json.Value.null, r.result(4).?);
}

// specrail: verifies specs/lsp.spec.md § 1.7.1 Every request
test "every request is answered exactly once, whatever its parameters hold" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const document = .{ .uri = try se.uri("src/t.zig") };
    const definition = "textDocument/definition";
    // No parameters, parameters of the wrong type, and positions past the
    // document, before its start, and past what LSP allows.
    try se.send(.{ .jsonrpc = "2.0", .id = 2, .method = definition });
    try se.send(.{ .jsonrpc = "2.0", .id = 3, .method = "textDocument/hover", .params = "none" });
    try se.send(.{ .jsonrpc = "2.0", .id = 4, .method = definition, .params = .{
        .textDocument = document,
        .position = .{ .line = 1000, .character = 0 },
    } });
    try se.send(.{ .jsonrpc = "2.0", .id = 5, .method = "textDocument/hover", .params = .{
        .textDocument = document,
        .position = .{ .line = -1, .character = -1 },
    } });
    try se.send(.{ .jsonrpc = "2.0", .id = 6, .method = definition, .params = .{
        .textDocument = document,
        .position = .{ .line = 1, .character = 1 << 40 },
    } });
    try se.send(.{ .jsonrpc = "2.0", .id = 7, .method = "textDocument/completion", .params = .{
        .textDocument = .{ .uri = 7 },
    } });
    try se.finish();
    const r = try se.run();
    // The server kept running until it was shut down, and answered each
    // request once.
    try testing.expectEqual(@as(u8, 0), r.code);
    for (2..8) |id| {
        var replies: usize = 0;
        for (r.messages) |m| {
            const reply = field(m, "method") == null;
            if (reply and integer(field(m, "id")) == @as(i64, @intCast(id))) replies += 1;
        }
        try testing.expectEqual(@as(usize, 1), replies);
    }
}

// specrail: verifies specs/lsp.spec.md § 1.7.1 Every request
test "positions beyond what LSP allows are answered, not trusted" {
    // Found by fuzzing: a character past 32 bits stopped the server.
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const huge: i64 = 1 << 40;
    const document = .{ .uri = try se.uri("src/t.zig") };
    const past_line = .{ .line = huge, .character = 0 };
    const past_character = .{ .line = 1, .character = huge };
    try se.send(.{ .jsonrpc = "2.0", .id = 2, .method = "textDocument/definition", .params = .{
        .textDocument = document,
        .position = past_line,
    } });
    try se.send(.{ .jsonrpc = "2.0", .id = 3, .method = "textDocument/definition", .params = .{
        .textDocument = document,
        .position = past_character,
    } });
    try se.finish();
    const r = try se.run();
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqual(json.Value.null, r.result(2).?);
    // Past the end of a reference line is still on it.
    try testing.expectEqual(@as(?i64, 9), startLine(r.result(3)));
}

// specrail: verifies specs/lsp.spec.md § 1.7.1 Every request
test "requests of every method, with parameters of every shape, are each answered once" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    const arena = se.arena();
    const uri = try se.uri("src/t.zig");
    const position = "{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{s},\"newName\":\"x\"}}";
    const shapes = [_][]const u8{
        "null",
        "7",
        "\"text\"",
        "[]",
        "{}",
        "{\"textDocument\":[],\"position\":7,\"files\":{},\"context\":null}",
        "{\"textDocument\":{\"uri\":7},\"files\":[7,{\"oldUri\":[]},{\"oldUri\":\"x\"}]}",
        try arena.print(position, .{ uri, "null" }),
        try arena.print(position, .{ uri, "{\"line\":\"0\",\"character\":{}}" }),
        try arena.print(position, .{ uri, "{\"line\":0.5,\"character\":1e300}" }),
        // Past the last line and the end of a line, and before the first.
        try arena.print(position, .{ uri, "{\"line\":5000,\"character\":0}" }),
        try arena.print(position, .{ uri, "{\"line\":0,\"character\":5000}" }),
        try arena.print(position, .{ uri, "{\"line\":-1,\"character\":-1}" }),
        // LSP counts in 31 bits: past those, and past 32, 63 and 64.
        try arena.print(position, .{ uri, "{\"line\":2147483648,\"character\":2147483648}" }),
        try arena.print(position, .{ uri, "{\"line\":4294967296,\"character\":0}" }),
        try arena.print(position, .{ uri, "{\"line\":0,\"character\":4294967296}" }),
        try arena.print(position, .{ uri, "{\"line\":0,\"character\":9223372036854775808}" }),
        try arena.print(position, .{ uri, "{\"line\":0,\"character\":18446744073709551616}" }),
    };
    const methods = [_][]const u8{
        "textDocument/definition",
        "textDocument/references",
        "textDocument/hover",
        "textDocument/completion",
        "textDocument/prepareRename",
        "textDocument/rename",
        "textDocument/formatting",
        "textDocument/codeAction",
        "workspace/willRenameFiles",
        "no/such/method",
    };
    // What is no request, which the server passes over or refuses: no JSON,
    // JSON that is no message, a response, and notifications it cannot use.
    const between = [_][]const u8{
        "{",
        "",
        "[]",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":7}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":[]}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"no/such/notification\"}",
    };
    try se.start(&.{"utf-16"});
    var asked: std.ArrayList(i64) = .empty;
    const request = "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}";
    for (methods) |method| {
        for (shapes) |params| {
            const id: i64 = @intCast(100 + asked.items.len);
            try frame(arena, &se.input, try arena.print(request, .{ id, method, params }));
            try asked.append(arena, id);
        }
        for (between) |body| try frame(arena, &se.input, body);
    }
    try se.finish();
    const r = try se.run();
    // It ran until the shutdown request, and exited when it was told to.
    try testing.expectEqual(@as(u8, 0), r.code);
    var answered: std.ArrayList(i64) = .empty;
    for (r.messages) |m| {
        const id = integer(field(m, "id")) orelse continue;
        if (id >= 100 and field(m, "method") == null) try answered.append(arena, id);
    }
    try testing.expectEqualSlices(i64, asked.items, answered.items);
}

// specrail: verifies specs/lsp.spec.md § 1.7.2 Any bytes
test "the server reads any bytes as messages until the stream ends, holding only what arrived" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Messages back to back, a header name in lowercase, lines that end in
    // \n alone, a header the server does not know, and a line that is no
    // header at all, then a stream that ends inside a message.
    var stream: Io.Reader = .fixed("Content-Length: 2\r\n\r\n{}" ++
        "content-length:5\nX-Other: y\nnot a header\n\nhello" ++
        "Content-Length: 1");
    try testing.expectEqualStrings("{}", (try readMessage(&stream, arena)).?);
    try testing.expectEqualStrings("hello", (try readMessage(&stream, arena)).?);
    try testing.expectEqual(@as(?[]const u8, null), try readMessage(&stream, arena));
    // A length that the client claims but never sends costs nothing: in 1
    // KiB, a message that claims 2^64 - 1 bytes and sends two is read to the
    // end of the stream.
    var buffer: [1024]u8 = undefined;
    var small: std.heap.FixedBufferAllocator = .init(&buffer);
    var claimed: Io.Reader = .fixed("Content-Length: 18446744073709551615\r\n\r\n{}");
    try testing.expectEqual(@as(?[]const u8, null), try readMessage(&claimed, small.allocator()));
}

// specrail: verifies specs/lsp.spec.md § 2.2 Section to references
test "find references on a heading lists everything naming the section or one below it" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try se.ask(2, "textDocument/references", "specs/a.spec.md", .{ .line = 0, .character = 3 });
    try se.finish();
    const r = try se.run();
    var found: std.ArrayList([]const u8) = .empty;
    const arena = se.arena();
    for (r.result(2).?.array.items) |location| {
        const file = std.Io.Dir.path.basename(string(field(location, "uri")).?);
        try found.append(arena, try arena.print("{s}:{d}", .{ file, startLine(location).? }));
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    const joined = try std.mem.join(arena, " ", found.items);
    try testing.expectEqualStrings("b.spec.md:2 t.zig:0 t.zig:1", joined);
}

// specrail: verifies specs/lsp.spec.md § 2.3 Hover
test "hover on a reference shows the section's heading, metadata block and prose" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try se.ask(2, "textDocument/hover", "src/t.zig", .{ .line = 0, .character = 5 });
    try se.finish();
    const r = try se.run();
    const contents = field(r.result(2), "contents");
    try testing.expectEqualStrings("markdown", string(field(contents, "kind")).?);
    try testing.expectEqualStrings(
        "## § 1.1 Password\n```toml\nx-owner = \"auth\"\n```\n\nIt MUST accept a password.",
        string(field(contents, "value")).?,
    );
}

// specrail: verifies specs/lsp.spec.md § 2.3 Hover
test "hover on a dependency entry shows the section's heading, metadata block and prose" {
    var s = try Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const a =
        \\# § 1 Password
        \\```toml
        \\x-owner = "auth"
        \\```
        \\
        \\It MUST accept a password.
        \\
    ;
    try s.write("specs/a.spec.md", a);
    const b =
        \\# § 1 Waits
        \\```toml
        \\dependencies = ["specs/a.spec.md § 1 Password"]
        \\```
        \\
        \\It MUST wait.
        \\
    ;
    try s.write("specs/b.spec.md", b);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    // Inside the entry's quotes, on its path.
    try se.ask(2, "textDocument/hover", "specs/b.spec.md", .{ .line = 2, .character = 20 });
    try se.finish();
    const r = try se.run();
    const contents = field(r.result(2), "contents");
    try testing.expectEqualStrings("markdown", string(field(contents, "kind")).?);
    try testing.expectEqualStrings(
        "# § 1 Password\n```toml\nx-owner = \"auth\"\n```\n\nIt MUST accept a password.",
        string(field(contents, "value")).?,
    );
}

/// The diagnostics last published for `uri`, by their messages.
fn published(arena: Allocator, r: Replies, uri: []const u8, nth: usize) ![]const json.Value {
    const all = try r.notifications(arena, "textDocument/publishDiagnostics");
    var seen: usize = 0;
    for (all) |p| {
        if (!std.mem.eql(u8, string(field(p, "uri")).?, uri)) continue;
        if (seen == nth) return field(p, "diagnostics").?.array.items;
        seen += 1;
    }
    return error.TestUnexpectedResult;
}

/// Sends the whole of `content` as the new, unsaved text of the open
/// document at `path`.
fn edited(se: *Session, path: []const u8, content: []const u8) !void {
    try se.send(.{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{
        .textDocument = .{ .uri = try se.uri(path), .version = 2 },
        .contentChanges = .{.{ .text = content }},
    } });
}

// specrail: verifies specs/lsp.spec.md § 1.2 Live index
test "an open document's unsaved changes update the index" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    // On disk, the reference to § 1.1 Password is on line 0 of src/t.zig.
    const password: nav.Position = .{ .line = 2, .character = 5 };
    try se.ask(2, "textDocument/references", "specs/a.spec.md", password);
    // Unsaved, it moves to line 2, and the reference to § 1.2 Google goes.
    const moved = "// specrail: verifies specs/b.spec.md § 1 Waits\n\n" ++
        "// specrail: verifies specs/a.spec.md § 1.1 Password\n";
    try opened(&se, "src/t.zig", t_zig);
    try edited(&se, "src/t.zig", moved);
    try se.ask(3, "textDocument/references", "specs/a.spec.md", password);
    try se.ask(4, "textDocument/references", "specs/a.spec.md", .{ .line = 9, .character = 5 });
    try se.finish();
    const r = try se.run();
    try testing.expectEqual(@as(usize, 1), r.result(2).?.array.items.len);
    try testing.expectEqual(@as(?i64, 0), startLine(element(r.result(2), 0)));
    try testing.expectEqual(@as(usize, 1), r.result(3).?.array.items.len);
    try testing.expectEqual(@as(?i64, 2), startLine(element(r.result(3), 0)));
    // Only b.spec.md's dependency entry still names § 1.2 Google.
    const google = r.result(4).?.array.items;
    try testing.expectEqual(@as(usize, 1), google.len);
    const b_uri = try se.uri("specs/b.spec.md");
    try testing.expectEqualStrings(b_uri, string(field(google[0], "uri")).?);
    try testing.expectEqualStrings(t_zig, try s.read("src/t.zig"));
}

// specrail: verifies specs/lsp.spec.md § 3.1 Diagnostics
test "a change to one open document republishes check's diagnostics for every open document" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const spec_uri = try se.uri("specs/a.spec.md");
    const test_uri = try se.uri("src/t.zig");
    const stale = try std.mem.replaceOwned(u8, se.arena(), t_zig, "1.2 Google", "1.2 Gogle");
    try se.send(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{
        .textDocument = .{
            .uri = spec_uri,
            .languageId = "markdown",
            .version = 1,
            .text = a_spec,
        },
    } });
    try se.send(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{
        .textDocument = .{ .uri = test_uri, .languageId = "zig", .version = 1, .text = t_zig },
    } });
    for ([_][]const u8{ stale, t_zig }) |content| try edited(&se, "src/t.zig", content);
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    // Published once for the spec at its opening, once more with the test's.
    try testing.expectEqual(@as(usize, 0), (try published(arena, r, spec_uri, 1)).len);
    const broken = try published(arena, r, test_uri, 1);
    try testing.expectEqual(@as(usize, 1), broken.len);
    try testing.expectEqual(@as(?i64, 1), integer(field(broken[0], "severity")));
    // The spec's leaf lost its test, and the open spec says so.
    const untested = try published(arena, r, spec_uri, 2);
    try testing.expectEqual(@as(usize, 1), untested.len);
    try testing.expectEqual(@as(?i64, 9), startLine(untested[0]));
    // The check command, given the same files, says the same in each.
    try s.write("src/t.zig", stale);
    const checked = try s.runIn("", &.{"check"}, .{});
    const stale_message = string(field(broken[0], "message")).?;
    const stale_code = string(field(broken[0], "code")).?;
    const in_test = try arena.print("src/t.zig:2:4: error: {s} [{s}]\n", .{
        stale_message,
        stale_code,
    });
    try sandbox.expectContains(checked.stdout, in_test);
    const untested_message = string(field(untested[0], "message")).?;
    const untested_code = string(field(untested[0], "code")).?;
    const in_spec = try arena.print("specs/a.spec.md:10:1: error: {s} [{s}]\n", .{
        untested_message,
        untested_code,
    });
    try sandbox.expectContains(checked.stdout, in_spec);
    // The change back clears both.
    try testing.expectEqual(@as(usize, 0), (try published(arena, r, spec_uri, 3)).len);
    try testing.expectEqual(@as(usize, 0), (try published(arena, r, test_uri, 2)).len);
}

// specrail: verifies specs/config.spec.md § 3.2 Nested projects
test "an open document in a nested project stays out of the index" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    try s.write("lib/pkg/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("lib/pkg/specs/inner.spec.md", "# § 1 Inner\n\nIt MUST work.\n");
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const reference = "// specrail: verifies specs/inner.spec.md § 1 Inner\n";
    try opened(&se, "lib/pkg/t.zig", reference);
    try opened(&se, "src/new.zig", reference);
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    const nested = try published(arena, r, try se.uri("lib/pkg/t.zig"), 0);
    try testing.expectEqual(@as(usize, 0), nested.len);
    const outer = try published(arena, r, try se.uri("src/new.zig"), 0);
    try testing.expectEqual(@as(usize, 1), outer.len);
    try sandbox.expectContains(string(field(outer[0], "message")).?, "dangling reference");
}

// specrail: verifies specs/config.spec.md § 2.3 Include patterns
test "an open document that include leaves out, or exclude takes back, stays out of the index" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\include   = ["src/**"]
        \\exclude   = ["src/vendor/**"]
        \\
    );
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const dangling = "// specrail: verifies specs/none.spec.md § 1 Gone\n";
    for ([_][]const u8{ "docs/new.md", "src/vendor/new.zig", "src/new.zig" }) |path| {
        try opened(&se, path, dangling);
    }
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    // docs/new.md matches no include pattern, and src/vendor/new.zig an
    // exclude pattern too, so neither one's dangling reference is read.
    const docs = try se.uri("docs/new.md");
    try testing.expectEqual(@as(usize, 0), (try published(arena, r, docs, 0)).len);
    const vendor = try se.uri("src/vendor/new.zig");
    try testing.expectEqual(@as(usize, 0), (try published(arena, r, vendor, 0)).len);
    const scanned = try published(arena, r, try se.uri("src/new.zig"), 0);
    try testing.expectEqual(@as(usize, 1), scanned.len);
    try sandbox.expectContains(string(field(scanned[0], "message")).?, "dangling reference");
}

// specrail: verifies specs/config.spec.md § 2.2 Exclude patterns
test "an open document that exclude leaves out stays out of the index" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\exclude   = ["src/vendor/**"]
        \\
    );
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const dangling = "// specrail: verifies specs/none.spec.md § 1 Gone\n";
    for ([_][]const u8{ "src/vendor/new.zig", "src/new.zig", "docs/new.md" }) |path| {
        try opened(&se, path, dangling);
    }
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    // Only the file that matches the exclude pattern goes unread.
    const vendor = try se.uri("src/vendor/new.zig");
    try testing.expectEqual(@as(usize, 0), (try published(arena, r, vendor, 0)).len);
    for ([_][]const u8{ "src/new.zig", "docs/new.md" }) |path| {
        const scanned = try published(arena, r, try se.uri(path), 0);
        try testing.expectEqual(@as(usize, 1), scanned.len);
        try sandbox.expectContains(string(field(scanned[0], "message")).?, "dangling reference");
    }
}

/// A context like the command line's, for driving the server one message at
/// a time, with its stdout.
fn drive(s: *Sandbox) !struct { *cli.Ctx, *Io.Writer.Allocating } {
    const arena = s.arena_state.allocator();
    const out = try arena.create(Io.Writer.Allocating);
    out.* = .init(arena);
    const err = try arena.create(Io.Writer.Allocating);
    err.* = .init(arena);
    const ctx = try arena.create(cli.Ctx);
    ctx.* = .{
        .arena = arena,
        .io = testing.io,
        .stdout = &out.writer,
        .stderr = &err.writer,
        .cwd = s.root,
        .now = 20774 * 86400,
        .git_env = &s.env,
        .root_ceiling = s.root,
        .gpa = testing.allocator,
    };
    return .{ ctx, out };
}

fn deliver(server: *Server, message: anytype) !void {
    const arena = server.ctx.arena;
    _ = try server.handle(arena, try json.Stringify.valueAlloc(arena, message, .{}));
}

// specrail: verifies specs/lsp.spec.md § 3.1 Diagnostics
test "in a project that uses the judge, the editor shows what check says of its verdicts" {
    var s = try Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root      = "specs"
        \\judge_provider = "gemini"
        \\judge_model    = "gemini-decision-1"
        \\
    );
    const leaf = "# § 1 One\n\nIt MUST work.\n";
    const t = "// specrail: verifies specs/a.spec.md § 1 One\ntest \"one\" {}\n";
    try s.write("specs/a.spec.md", leaf);
    try s.write("src/a_test.zig", t);
    const ctx, const out = try drive(&s);
    const arena = ctx.arena;
    var server: Server = .init(ctx);
    defer server.deinit();
    var se: Session = .{ .box = &s };
    const spec_uri = try se.uri("specs/a.spec.md");
    const init_params = .{ .rootUri = try se.uri("") };
    try deliver(&server, .{
        .jsonrpc = "2.0",
        .id = 1,
        .method = "initialize",
        .params = init_params,
    });
    const document = .{ .uri = spec_uri, .languageId = "markdown", .version = 1, .text = leaf };
    const open = .{ .textDocument = document };
    try deliver(&server, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = open });
    // A verdict that doubts the requirement lands on disk, and the editor
    // says that files changed.
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try spec.parse(arena, "specs/a.spec.md", leaf, .default, &found);
    const k = try verdicts.key(arena, .{
        .wording = gemini.wording,
        .platform = null,
        .file = &file,
        .leaf = 0,
        .tests = &.{try judge.testLines(arena, "src/a_test.zig", t, 1)},
    });
    const judged = "format 2\n{s} - gemini gemini-decision-1 judged 50 specs/a.spec.md § 1 One\n";
    const line = try arena.print(judged, .{&k});
    try s.write(verdicts.file_name, line);
    const watched = "workspace/didChangeWatchedFiles";
    try deliver(&server, .{ .jsonrpc = "2.0", .method = watched, .params = .{} });
    const r: Replies = .{ .code = 0, .messages = try framed(arena, out.written()) };
    const unjudged = try published(arena, r, spec_uri, 0);
    try testing.expectEqual(@as(usize, 1), unjudged.len);
    try sandbox.expectContains(string(field(unjudged[0], "message")).?, "§ 1 One has no verdict");
    const doubted = try published(arena, r, spec_uri, 1);
    try testing.expectEqual(@as(usize, 1), doubted.len);
    try sandbox.expectContains(string(field(doubted[0], "message")).?, "'MUST' is in doubt");
    try testing.expectEqual(@as(?i64, 2), startLine(doubted[0]));
}

// specrail: verifies specs/lsp.spec.md § 1.2 Live index
test "files created, changed or deleted on disk reach the index when the client says so" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    try s.write("src/t.zig", t_zig ++ "// specrail: verifies specs/c.spec.md § 1 New\n");
    const ctx, const out = try drive(&s);
    var server: Server = .init(ctx);
    defer server.deinit();
    var se: Session = .{ .box = &s };
    const root = try se.uri("");
    const init_params = .{ .rootUri = root };
    const initialize = .{
        .jsonrpc = "2.0",
        .id = 1,
        .method = "initialize",
        .params = init_params,
    };
    try deliver(&server, initialize);
    const t = try se.uri("src/t.zig");
    const where = .{ .textDocument = .{ .uri = t }, .position = .{ .line = 3, .character = 5 } };
    const definition = "textDocument/definition";
    const ask = .{ .jsonrpc = "2.0", .id = 2, .method = definition, .params = where };
    const watched = "workspace/didChangeWatchedFiles";
    const changed = .{ .jsonrpc = "2.0", .method = watched, .params = .{} };
    try deliver(&server, ask);
    try s.write("specs/c.spec.md", "# § 1 New\n\nIt MUST be new.\n");
    try deliver(&server, changed);
    try deliver(&server, ask);
    try s.tmp.dir.deleteFile(testing.io, "specs/c.spec.md");
    try deliver(&server, changed);
    try deliver(&server, ask);
    const r: Replies = .{ .code = 0, .messages = try framed(ctx.arena, out.written()) };
    var answers: std.ArrayList(?json.Value) = .empty;
    for (r.messages) |m| {
        if (integer(field(m, "id")) == 2) try answers.append(ctx.arena, field(m, "result"));
    }
    try testing.expectEqual(@as(usize, 3), answers.items.len);
    try testing.expectEqual(json.Value.null, answers.items[0].?);
    try testing.expectEqual(@as(?i64, 0), startLine(answers.items[1]));
    try testing.expectEqual(json.Value.null, answers.items[2].?);
}

/// Where a completion item's edit starts in its line.
fn editStart(item: ?json.Value) ?i64 {
    const range = field(field(item, "textEdit"), "range");
    return integer(field(field(range, "start"), "character"));
}

/// The labels of a list of completion items.
fn labels(arena: Allocator, items: ?json.Value) ![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(arena);
    for (items.?.array.items) |item| try out.append(arena, string(field(item, "label")).?);
    return std.mem.join(arena, ", ", out.items);
}

fn opened(se: *Session, path: []const u8, content: []const u8) !void {
    const document = .{
        .uri = try se.uri(path),
        .languageId = "text",
        .version = 1,
        .text = content,
    };
    try se.send(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{
        .textDocument = document,
    } });
}

// specrail: verifies specs/lsp.spec.md § 2.4 Completion
test "completion offers spec file paths, then that file's headings, inserted with §" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const typing =
        \\// specrail: verifies specs/
        \\// specrail: verifies specs/a.spec.md § 1.
        \\// specrail: verifies specs/a.spec.md % 1.2
        \\const x = 1; // specs/
        \\
    ;
    try opened(&se, "src/t.zig", typing);
    const entry = "dependencies = [\"specs/a.spec.md § 1.2 Google\", \"specs/a.spec.md § ";
    try opened(&se, "specs/b.spec.md", try std.mem.replaceOwned(
        u8,
        se.arena(),
        b_spec,
        "dependencies = [\"specs/a.spec.md § 1.2 Google\"]",
        entry,
    ));
    for (0..4) |i| {
        const end: u32 = @intCast(text.lineAt(typing, i).len);
        const at: nav.Position = .{ .line = @intCast(i), .character = end };
        try se.ask(@intCast(i + 2), "textDocument/completion", "src/t.zig", at);
    }
    // In UTF-16, each § before the cursor takes one unit.
    const entry_end: u32 = @intCast(entry.len - 2);
    const in_entry: nav.Position = .{ .line = 2, .character = entry_end };
    try se.ask(6, "textDocument/completion", "specs/b.spec.md", in_entry);
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    const paths = try labels(arena, r.result(2));
    try testing.expectEqualStrings("specs/a.spec.md, specs/b.spec.md", paths);

    try testing.expectEqual(@as(?i64, 22), editStart(element(r.result(2), 0)));
    const headings = "§ 1 Login, § 1.1 Password, § 1.2 Google";
    try testing.expectEqualStrings(headings, try labels(arena, r.result(3)));
    const google = element(r.result(4), 2);
    const inserted = string(field(field(google, "textEdit"), "newText")).?;
    try testing.expectEqualStrings("§ 1.2 Google", inserted);
    try testing.expectEqualStrings("% 1.2 Google", string(field(google, "filterText")).?);
    const sign_at = editStart(google);
    try testing.expectEqual(@as(?i64, 38), sign_at);
    try testing.expectEqual(@as(usize, 0), r.result(5).?.array.items.len);
    try testing.expectEqualStrings(headings, try labels(arena, r.result(6)));
}

// specrail: verifies specs/lsp.spec.md § 2.4 Completion
test "completion offers the words after the marker, and only see in a spec file" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const typing = "// specrail: \n// specrail: s\n// specrail: x\n// specrail: see specs/b\n";
    try opened(&se, "src/t.zig", typing);
    const context = "Context.\nspecrail: \n\n---\n\n";
    const cited = try std.mem.concat(se.arena(), u8, &.{ context, b_spec });
    try opened(&se, "specs/b.spec.md", cited);
    for (0..4) |i| {
        const end: u32 = @intCast(text.lineAt(typing, i).len);
        const at: nav.Position = .{ .line = @intCast(i), .character = end };
        try se.ask(@intCast(i + 2), "textDocument/completion", "src/t.zig", at);
    }
    try se.ask(6, "textDocument/completion", "specs/b.spec.md", .{ .line = 1, .character = 10 });
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    try testing.expectEqualStrings("verifies, see", try labels(arena, r.result(2)));
    const see = element(r.result(3), 0);
    try testing.expectEqualStrings("see", try labels(arena, r.result(3)));
    try testing.expectEqualStrings("see ", string(field(field(see, "textEdit"), "newText")).?);
    try testing.expectEqual(@as(?i64, 13), editStart(see));
    try testing.expectEqual(@as(usize, 0), r.result(4).?.array.items.len);
    const paths = "specs/a.spec.md, specs/b.spec.md";
    try testing.expectEqualStrings(paths, try labels(arena, r.result(5)));
    try testing.expectEqualStrings("see", try labels(arena, r.result(6)));
}

/// The edits a workspace edit makes to `uri`, as `line: new text` pieces.
fn changesFor(arena: Allocator, workspace_edit: ?json.Value, uri: []const u8) ![]const u8 {
    const list = field(field(workspace_edit, "changes"), uri) orelse return "";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    for (list.array.items) |e| {
        const line = integer(field(field(field(e, "range"), "start"), "line")).?;
        try out.print(arena, "{d}: {s}", .{ line, string(field(e, "newText")).? });
    }
    return out.toOwnedSlice(arena);
}

fn renameAt(se: *Session, id: i64, path: []const u8, at: nav.Position, new_name: []const u8) !void {
    try se.send(.{ .jsonrpc = "2.0", .id = id, .method = "textDocument/rename", .params = .{
        .textDocument = .{ .uri = try se.uri(path) },
        .position = at,
        .newName = new_name,
    } });
}

/// A spec file that cites sections of `a_spec`, in its context and its prose.
const c_spec =
    \\Context.
    \\specrail: see specs/a.spec.md § 1.2 Google
    \\
    \\---
    \\
    \\# § 1 Cites
    \\
    \\It MUST cite.
    \\- specrail: see specs/a.spec.md § 1 Login
    \\
;

/// The project of `lspProject`, with `c_spec`, and a source file that cites
/// § 1.2 Google in a comment.
fn citingProject(s: *Sandbox) !void {
    try lspProject(s);
    try s.write("specs/c.spec.md", c_spec);
    try s.write("src/c.zig", "// specrail: see specs/a.spec.md § 1.2 Google\n");
}

// specrail: verifies specs/lsp.spec.md § 2.1 Reference to section
test "go to definition leads from a citation in a spec or in code to the heading" {
    var s = try Sandbox.init();
    defer s.deinit();
    try citingProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    // The citation of § 1.2 Google in c.spec.md's context, and in src/c.zig.
    try se.ask(2, "textDocument/definition", "specs/c.spec.md", .{ .line = 1, .character = 20 });
    try se.ask(3, "textDocument/definition", "src/c.zig", .{ .line = 0, .character = 5 });
    try se.finish();
    const r = try se.run();
    const heading = try se.uri("specs/a.spec.md");
    for ([_]i64{ 2, 3 }) |id| {
        try testing.expectEqualStrings(heading, string(field(r.result(id), "uri")).?);
        try testing.expectEqual(@as(?i64, 9), startLine(r.result(id)));
    }
}

// specrail: verifies specs/lsp.spec.md § 2.2 Section to references
test "find references on a heading lists the citations of the section and those below it" {
    var s = try Sandbox.init();
    defer s.deinit();
    try citingProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try se.ask(2, "textDocument/references", "specs/a.spec.md", .{ .line = 0, .character = 3 });
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    var found: std.ArrayList([]const u8) = .empty;
    for (r.result(2).?.array.items) |location| {
        const file = std.Io.Dir.path.basename(string(field(location, "uri")).?);
        try found.append(arena, try arena.print("{s}:{d}", .{ file, startLine(location).? }));
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    // The citations of § 1 Login and § 1.2 Google in c.spec.md and of § 1.2
    // Google in c.zig, with the references and the dependency entry.
    const everything = "b.spec.md:2 c.spec.md:1 c.spec.md:8 c.zig:0 t.zig:0 t.zig:1";
    try testing.expectEqualStrings(everything, try std.mem.join(arena, " ", found.items));
}

// specrail: verifies specs/lsp.spec.md § 2.3 Hover
test "hover on a citation shows the section's heading, metadata block and prose" {
    var s = try Sandbox.init();
    defer s.deinit();
    try citingProject(&s);
    try s.write("src/d.zig", "// specrail: see specs/a.spec.md § 1.1 Password\n");
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try se.ask(2, "textDocument/hover", "specs/c.spec.md", .{ .line = 1, .character = 5 });
    try se.ask(3, "textDocument/hover", "src/d.zig", .{ .line = 0, .character = 5 });
    try se.finish();
    const r = try se.run();
    // § 1.2 Google has no metadata block, and § 1.1 Password has one.
    const google = string(field(field(r.result(2), "contents"), "value")).?;
    try testing.expectEqualStrings("## § 1.2 Google\n\nIt MUST accept Google.", google);
    const password = string(field(field(r.result(3), "contents"), "value")).?;
    try testing.expectEqualStrings(
        "## § 1.1 Password\n```toml\nx-owner = \"auth\"\n```\n\nIt MUST accept a password.",
        password,
    );
}

// specrail: verifies specs/lsp.spec.md § 3.2 Rename
test "rename from a citation retitles the section and rewrites everything that names it" {
    var s = try Sandbox.init();
    defer s.deinit();
    try citingProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try renameAt(&se, 2, "specs/c.spec.md", .{ .line = 1, .character = 40 }, "Google sign-in");
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    const e = r.result(2);
    const heading = try changesFor(arena, e, try se.uri("specs/a.spec.md"));
    try testing.expectEqualStrings("9: ## § 1.2 Google sign-in\n", heading);
    const cited = try changesFor(arena, e, try se.uri("specs/c.spec.md"));
    const renamed = "1: specrail: see specs/a.spec.md § 1.2 Google sign-in\n";
    try testing.expectEqualStrings(renamed, cited);
    const c = try changesFor(arena, e, try se.uri("src/c.zig"));
    try testing.expectEqualStrings("0: // specrail: see specs/a.spec.md § 1.2 Google sign-in\n", c);
    const t = try changesFor(arena, e, try se.uri("src/t.zig"));
    const reference = "1: // specrail: verifies specs/a.spec.md § 1.2 Google sign-in\n";
    try testing.expectEqualStrings(reference, t);
    const b = try changesFor(arena, e, try se.uri("specs/b.spec.md"));
    const entry = "2: dependencies = [\"specs/a.spec.md § 1.2 Google sign-in\"]\n";
    try testing.expectEqualStrings(entry, b);
}

// specrail: verifies specs/lsp.spec.md § 3.2 Rename
test "rename from a heading, a reference or a dependency entry rewrites all that names it" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try se.ask(2, "textDocument/prepareRename", "specs/a.spec.md", .{ .line = 9, .character = 12 });
    try renameAt(&se, 3, "specs/a.spec.md", .{ .line = 9, .character = 12 }, "Google sign-in");
    try renameAt(&se, 4, "src/t.zig", .{ .line = 1, .character = 5 }, "Google sign-in");
    try renameAt(&se, 5, "specs/b.spec.md", .{ .line = 2, .character = 20 }, " Google sign-in ");
    const stale = try std.mem.replaceOwned(u8, se.arena(), t_zig, "1.1 Password", "1.1 Pasword");
    try opened(&se, "src/t.zig", stale);
    try renameAt(&se, 6, "src/t.zig", .{ .line = 0, .character = 5 }, "Passphrase");
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    try testing.expectEqualStrings("Google", string(field(r.result(2), "placeholder")).?);
    try testing.expectEqual(@as(?i64, 9), startLine(r.result(2)));
    for ([_]i64{ 3, 4, 5 }) |id| {
        const e = r.result(id);
        const spec_a = try changesFor(arena, e, try se.uri("specs/a.spec.md"));
        try testing.expectEqualStrings("9: ## § 1.2 Google sign-in\n", spec_a);
        const t = try changesFor(arena, e, try se.uri("src/t.zig"));
        const reference = "1: // specrail: verifies specs/a.spec.md § 1.2 Google sign-in\n";
        try testing.expectEqualStrings(reference, t);
        const spec_b = try changesFor(arena, e, try se.uri("specs/b.spec.md"));
        const entry = "2: dependencies = [\"specs/a.spec.md § 1.2 Google sign-in\"]\n";
        try testing.expectEqualStrings(entry, spec_b);
    }
    try testing.expectEqual(@as(?i64, request_failed), integer(field(r.result(6), "code")));
}

fn formatDocument(se: *Session, id: i64, path: []const u8) !void {
    const method = "textDocument/formatting";
    try se.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = .{
        .textDocument = .{ .uri = try se.uri(path) },
        .options = .{ .tabSize = 4, .insertSpaces = true },
    } });
}

// specrail: verifies specs/lsp.spec.md § 3.3 Formatting
test "formatting a spec file makes fmt's edits, except renumbering" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const arena = se.arena();
    const replace = std.mem.replaceOwned;
    var untidy = try replace(u8, arena, a_spec, "## § 1.1 Password", "##  § 1.1   Password");
    untidy = try replace(u8, arena, untidy, "x-owner = \"auth\"", "x-owner   =   \"auth\"");
    untidy = try replace(u8, arena, untidy, "## § 1.2 Google", "## % 1.5 Google");
    try opened(&se, "specs/a.spec.md", untidy);
    try formatDocument(&se, 2, "specs/a.spec.md");
    try opened(&se, "specs/b.spec.md", "## § 1 Deep\n\nIt MUST be deep.\n");
    try formatDocument(&se, 3, "specs/b.spec.md");
    try se.finish();
    const r = try se.run();
    var made: std.ArrayList(u8) = .empty;
    for (r.result(2).?.array.items) |e| {
        const line = integer(field(field(field(e, "range"), "start"), "line")).?;
        try made.print(arena, "{d}: {s}", .{ line, string(field(e, "newText")).? });
    }
    const expected = "2: ## § 1.1 Password\n4: x-owner = \"auth\"\n9: ## § 1.5 Google\n";
    try testing.expectEqualStrings(expected, made.items);
    try testing.expectEqual(@as(?i64, request_failed), integer(field(r.result(3), "code")));
}

// specrail: verifies specs/lsp.spec.md § 3.4 Renumber action
test "a spec file numbered out of order offers to renumber it and what names it" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const apple = "## § 1.2 Apple\n\nIt MUST accept Apple.\n\n## § 1.2 Google";
    const inserted = try std.mem.replaceOwned(u8, se.arena(), a_spec, "## § 1.2 Google", apple);
    try opened(&se, "specs/a.spec.md", inserted);
    for ([_][]const u8{ "specs/a.spec.md", "specs/b.spec.md" }, 2..) |path, id| {
        try se.send(.{ .jsonrpc = "2.0", .id = id, .method = "textDocument/codeAction", .params = .{
            .textDocument = .{ .uri = try se.uri(path) },
            .range = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = 0, .character = 0 },
            },
            .context = .{ .diagnostics = .{} },
        } });
    }
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    const action = element(r.result(2), 0);
    const title = string(field(action, "title")).?;
    try testing.expectEqualStrings("Renumber sections by position", title);
    const e = field(action, "edit");
    const spec_a = try changesFor(arena, e, try se.uri("specs/a.spec.md"));
    try testing.expectEqualStrings("13: ## § 1.3 Google\n", spec_a);
    const t = try changesFor(arena, e, try se.uri("src/t.zig"));
    try testing.expectEqualStrings("1: // specrail: verifies specs/a.spec.md § 1.3 Google\n", t);
    const entry = "2: dependencies = [\"specs/a.spec.md § 1.3 Google\"]\n";
    try testing.expectEqualStrings(entry, try changesFor(arena, e, try se.uri("specs/b.spec.md")));
    try testing.expectEqual(@as(usize, 0), r.result(3).?.array.items.len);
}

/// `content`, the text of the document at `uri`, with the edits that
/// `workspace_edit` makes to it, each of which replaces one whole line.
fn withEdits(
    arena: Allocator,
    workspace_edit: ?json.Value,
    uri: []const u8,
    content: []const u8,
) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(arena);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    const edits = field(field(workspace_edit, "changes"), uri) orelse return content;
    for (edits.array.items) |e| {
        const start = field(field(e, "range"), "start");
        const end = field(field(e, "range"), "end");
        const line = integer(field(start, "line")).?;
        try testing.expectEqual(@as(?i64, 0), integer(field(start, "character")));
        try testing.expectEqual(@as(?i64, line + 1), integer(field(end, "line")));
        try testing.expectEqual(@as(?i64, 0), integer(field(end, "character")));
        const inserted = string(field(e, "newText")).?;
        lines.items[@intCast(line)] = std.mem.trimEnd(u8, inserted, "\n");
    }
    return std.mem.join(arena, "\n", lines.items);
}

// specrail: verifies specs/lsp.spec.md § 3.4 Renumber action
test "the renumber action rewrites references, citations and dependency entries as fmt does" {
    var s = try Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const File = struct { after: []const u8, before: []const u8, path: []const u8 };
    const written = [_]File{
        .{
            .path = "specs/a.spec.md",
            // § 2 is gone, so § 3 is out of order.
            .before = "# § 1 Login\n\nIt MUST log in.\n\n# § 3 Logout\n\nIt MUST log out.\n",
            .after = "# § 1 Login\n\nIt MUST log in.\n\n# § 2 Logout\n\nIt MUST log out.\n",
        },
        .{
            .path = "specs/b.spec.md",
            .before = "# § 1 Waits\n```toml\ndependencies = [\"specs/a.spec.md § 3 Logout\"]\n" ++
                "```\n\nIt MUST wait.\n- specrail: see specs/a.spec.md § 3 Logout\n",
            .after = "# § 1 Waits\n```toml\ndependencies = [\"specs/a.spec.md § 2 Logout\"]\n" ++
                "```\n\nIt MUST wait.\n- specrail: see specs/a.spec.md § 2 Logout\n",
        },
        .{
            .path = "src/t.zig",
            .before = "// specrail: verifies specs/a.spec.md § 3 Logout\ntest {}\n" ++
                "// specrail: see specs/a.spec.md § 3 Logout\n" ++
                "// specrail: verifies specs/a.spec.md § 1 Login\ntest {}\n",
            .after = "// specrail: verifies specs/a.spec.md § 2 Logout\ntest {}\n" ++
                "// specrail: see specs/a.spec.md § 2 Logout\n" ++
                "// specrail: verifies specs/a.spec.md § 1 Login\ntest {}\n",
        },
    };
    for (written) |f| try s.write(f.path, f.before);
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const start: nav.Position = .{ .line = 0, .character = 0 };
    try se.send(.{ .jsonrpc = "2.0", .id = 2, .method = "textDocument/codeAction", .params = .{
        .textDocument = .{ .uri = try se.uri("specs/a.spec.md") },
        .range = .{ .start = start, .end = start },
        .context = .{ .diagnostics = .{} },
    } });
    try se.finish();
    const r = try se.run();
    const e = field(element(r.result(2), 0), "edit");
    for (written) |f| {
        const edited_text = try withEdits(se.arena(), e, try se.uri(f.path), f.before);
        try testing.expectEqualStrings(f.after, edited_text);
    }
    // Run on the same files, specrail fmt leaves them the same.
    const by_fmt = try s.runAtRoot(&.{ "fmt", "specs/a.spec.md" });
    try testing.expectEqual(@as(u8, 0), by_fmt.code);
    for (written) |f| try testing.expectEqualStrings(f.after, try s.read(f.path));
}

// specrail: verifies specs/lsp.spec.md § 3.5 File renames
test "moving a spec file or a directory of specs rewrites the paths that name them" {
    var s = try Sandbox.init();
    defer s.deinit();
    try lspProject(&s);
    try s.write("specs/auth/c.spec.md", "# § 1 Sessions\n\nIt MUST keep sessions.\n");
    try s.write("src/u.zig", "// specrail: verifies specs/auth/c.spec.md § 1 Sessions\n");
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    const moves = .{
        .{.{
            .oldUri = try se.uri("specs/a.spec.md"),
            .newUri = try se.uri("specs/login.spec.md"),
        }},
        .{.{ .oldUri = try se.uri("specs/auth"), .newUri = try se.uri("specs/identity") }},
    };
    inline for (moves, 2..) |files_moved, id| {
        const method = "workspace/willRenameFiles";
        try se.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = .{
            .files = files_moved,
        } });
    }
    try se.finish();
    const r = try se.run();
    const arena = se.arena();
    const t = try changesFor(arena, r.result(2), try se.uri("src/t.zig"));
    const renamed_refs = "0: // specrail: verifies specs/login.spec.md § 1.1 Password\n" ++
        "1: // specrail: verifies specs/login.spec.md § 1.2 Google\n";
    try testing.expectEqualStrings(renamed_refs, t);
    const entry = "2: dependencies = [\"specs/login.spec.md § 1.2 Google\"]\n";
    const spec_b = try changesFor(arena, r.result(2), try se.uri("specs/b.spec.md"));
    try testing.expectEqualStrings(entry, spec_b);
    const u = try changesFor(arena, r.result(3), try se.uri("src/u.zig"));
    const moved = "0: // specrail: verifies specs/identity/c.spec.md § 1 Sessions\n";
    try testing.expectEqualStrings(moved, u);
}

// specrail: verifies specs/lsp.spec.md § 3.5 File renames
test "a file rename rewrites references, citations and dependency entries as specrail mv does" {
    const File = struct { content: []const u8, path: []const u8 };
    const before = [_]File{
        .{
            .path = "specs/auth/a.spec.md",
            .content = "# § 1 Login\n\nIt MUST log in.\n" ++
                "- specrail: see specs/auth/c.spec.md § 1 Expire\n",
        },
        .{
            .path = "specs/auth/c.spec.md",
            .content = "# § 1 Expire\n\nIt MUST expire.\n" ++
                "- specrail: see specs/auth/a.spec.md § 1 Login\n",
        },
        .{
            .path = "specs/b.spec.md",
            .content = "# § 1 Waits\n```toml\ndependencies = [\n" ++
                "  \"specs/auth/a.spec.md § 1 Login\",\n" ++
                "  \"specs/auth/c.spec.md § 1 Expire\",\n]\n```\n\nIt MUST wait.\n" ++
                "- specrail: see specs/auth/a.spec.md § 1 Login\n",
        },
        .{
            .path = "src/t.zig",
            .content = "// specrail: verifies specs/auth/a.spec.md § 1 Login\ntest {}\n" ++
                "// specrail: verifies specs/auth/c.spec.md § 1 Expire\ntest {}\n" ++
                "// specrail: see specs/auth/a.spec.md § 1 Login\n" ++
                "// specrail: verifies specs/b.spec.md § 1 Waits\ntest {}\n",
        },
    };
    const Case = struct { new: []const u8, old: []const u8 };
    const cases = [_]Case{
        // Renamed, moved to another directory, and moved with its directory.
        .{ .old = "specs/auth/a.spec.md", .new = "specs/auth/login.spec.md" },
        .{ .old = "specs/auth/a.spec.md", .new = "specs/a.spec.md" },
        .{ .old = "specs/auth", .new = "specs/identity" },
    };
    for (cases) |case| {
        var s = try Sandbox.init();
        defer s.deinit();
        try s.write("specrail.toml", "spec_root = \"specs\"\n");
        for (before) |f| try s.write(f.path, f.content);
        var se: Session = .{ .box = &s };
        try se.start(&.{"utf-16"});
        const method = "workspace/willRenameFiles";
        const pair = .{ .oldUri = try se.uri(case.old), .newUri = try se.uri(case.new) };
        try se.send(.{ .jsonrpc = "2.0", .id = 2, .method = method, .params = .{
            .files = .{pair},
        } });
        try se.finish();
        const e = (try se.run()).result(2);
        // Every path that named what moved names where it went, and no other
        // path changes.
        const arena = se.arena();
        var after: [before.len][]const u8 = undefined;
        for (before, &after) |f, *a| {
            a.* = try std.mem.replaceOwned(u8, arena, f.content, case.old, case.new);
            const edited_text = try withEdits(arena, e, try se.uri(f.path), f.content);
            try testing.expectEqualStrings(a.*, edited_text);
        }
        // Run on the same files, specrail mv leaves them the same.
        const by_mv = try s.runAtRoot(&.{ "mv", case.old, case.new });
        try testing.expectEqual(@as(u8, 0), by_mv.code);
        for (before, after) |f, a| {
            const path = try std.mem.replaceOwned(u8, arena, f.path, case.old, case.new);
            try testing.expectEqualStrings(a, try s.read(path));
        }
    }
}

/// Opens the spec file at `path`, as it is on disk, in the session `se`.
fn openSpec(se: *Session, path: []const u8) !void {
    try se.send(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{
        .textDocument = .{
            .uri = try se.uri(path),
            .languageId = "markdown",
            .version = 1,
            .text = try se.box.read(path),
        },
    } });
}

/// The diagnostic among `found` with the severity `severity`.
fn withSeverity(found: []const json.Value, severity: i64) !json.Value {
    for (found) |d| if (integer(field(d, "severity")) == severity) return d;
    return error.TestUnexpectedResult;
}

// specrail: verifies specs/lsp.spec.md § 3.6 Diagnostic codes
test "the server gives a diagnostic its code in the code field, and leaves it out of the message" {
    var s = try Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // A done leaf without a test, an error, and a planned leaf, a note,
    // which has no code.
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Later\n```toml\n" ++
        "status = \"planned\"\n```\nIt MUST wait.\n");
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try openSpec(&se, "specs/a.spec.md");
    try se.finish();
    const r = try se.run();
    const found = try published(se.arena(), r, try se.uri("specs/a.spec.md"), 0);
    try testing.expectEqual(@as(usize, 2), found.len);
    const uncovered = try withSeverity(found, 1);
    try testing.expectEqualStrings("uncovered-leaf", string(field(uncovered, "code")).?);
    try testing.expectEqualStrings(
        "§ 1 One is not covered: no test references it",
        string(field(uncovered, "message")).?,
    );
    const planned = try withSeverity(found, 3);
    try testing.expectEqual(@as(?json.Value, null), field(planned, "code"));
    try testing.expectEqualStrings("§ 2 Later is planned", string(field(planned, "message")).?);
}

// specrail: verifies specs/lsp.spec.md § 3.1 Diagnostics
test "the server publishes as errors the warnings that warnings_as_errors lists, as check does" {
    var s = try Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n" ++
        "warnings_as_errors = [\"leaf-without-requirement\"]\n");
    // A planned leaf without a requirement: a warning the project makes an
    // error, and a note.
    try s.write("specs/a.spec.md", "# § 1 Later\n```toml\nstatus = \"planned\"\n```\nTBD.\n");
    var se: Session = .{ .box = &s };
    try se.start(&.{"utf-16"});
    try openSpec(&se, "specs/a.spec.md");
    try se.finish();
    const r = try se.run();
    const found = try published(se.arena(), r, try se.uri("specs/a.spec.md"), 0);
    try testing.expectEqual(@as(usize, 2), found.len);
    const promoted = try withSeverity(found, 1);
    try testing.expectEqualStrings("leaf-without-requirement", string(field(promoted, "code")).?);
    // `check` reports it as an error too.
    const checked = try s.runAtRoot(&.{"check"});
    const says = "specs/a.spec.md:1:1: error: {s} [leaf-without-requirement]\n";
    const line = try se.arena().print(says, .{string(field(promoted, "message")).?});
    try sandbox.expectContains(checked.stdout, line);
}
