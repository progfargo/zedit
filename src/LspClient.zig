//! A connection to one language server over stdio (JSON-RPC with
//! Content-Length framing).
//!
//! Two background tasks move bytes: the reader splits the server's output
//! into messages and queues them, the writer sends queued messages. The UI
//! thread never blocks on the server: it queues what it sends and collects
//! what arrived with `poll`, which also answers the requests the server
//! makes of the client.

const std = @import("std");
const builtin = @import("builtin");
const syntax = @import("syntax.zig");
const Allocator = std.mem.Allocator;
const File = std.Io.File;
const Child = std.process.Child;
const json = std.json;

const LspClient = @This();

pub const Waker = struct {
    context: ?*anyopaque = null,
    wake: *const fn (?*anyopaque) void = noWake,

    fn noWake(_: ?*anyopaque) void {}
};

pub const State = enum {
    stopped,
    /// `initialize` sent, no answer yet.
    starting,
    ready,
    /// The server could not be started or has exited.
    failed,
};

pub const PositionEncoding = enum { utf8, utf16 };

/// TextDocumentSyncKind.
pub const SyncKind = enum { none, full, incremental };

allocator: Allocator,
io: std.Io,
waker: Waker = .{},
/// The program, as looked up on PATH.
command: []const u8,
state: State = .stopped,
/// Why the server failed, for the output panel; static.
failure: []const u8 = "",

child: Child = undefined,
process_id: Child.Id = undefined,
reader_task: ?std.Io.Future(void) = null,
writer_task: ?std.Io.Future(void) = null,

/// Shared with the tasks; guarded by `mutex`.
mutex: std.Io.Mutex = .init,
/// Signaled when `outgoing` gets bytes or `closing` is set.
wake_writer: std.Io.Condition = .init,
outgoing: std.ArrayList(u8) = .empty,
closing: bool = false,
incoming: std.ArrayList([]u8) = .empty,
/// Set by the reader once the server's output has ended and it exited.
exited: bool = false,

/// UI thread only.
next_id: i64 = 1,
pending: std.AutoHashMapUnmanaged(i64, Pending) = .empty,
encoding: PositionEncoding = .utf16,
sync: SyncKind = .full,
/// The server's semantic token legend, as highlighting categories; null
/// when it has no semantic tokens.
token_categories: ?[]?syntax.Category = null,
/// Token types that are functions; their declarations get `func_decl`.
function_types: std.DynamicBitSetUnmanaged = .{},
/// Bits of the modifiers "declaration" and "definition".
declaration_modifiers: u32 = 0,

/// Serializes as `{}`; an empty tuple would be `[]`.
const EmptyObject = struct {};

/// What a request was for.
pub const Pending = union(enum) {
    initialize,
    shutdown,
    /// Semantic tokens of the document `uri` (owned) at `version`.
    semantic_tokens: struct { uri: []u8, version: i64 },
    /// Completion asked for at the owner's `generation`.
    completion: u64,
    /// The requests below are numbered by the owner as completion is.
    definition: u64,
    document_symbol: u64,
    signature_help: u64,
    /// Anything whose answer is not used.
    ignored,
};

/// What `poll` reports to the owner.
pub const Event = union(enum) {
    /// The server answered `initialize`; documents can be opened.
    ready,
    /// The server stopped or could not start.
    failed,
    /// Owned by the event; free with `deinit`.
    semantic_tokens: struct { uri: []u8, version: i64, data: []u32 },
    completion: Answer,
    definition: Answer,
    document_symbol: Answer,
    signature_help: Answer,
    /// textDocument/publishDiagnostics; owned by the event.
    diagnostics: struct { uri: []u8, items: []Diagnostic },

    pub fn deinit(event: Event, allocator: Allocator) void {
        switch (event) {
            .ready, .failed => {},
            .completion, .definition, .document_symbol, .signature_help => |answer| answer.parsed.deinit(),
            .semantic_tokens => |tokens| {
                allocator.free(tokens.uri);
                allocator.free(tokens.data);
            },
            .diagnostics => |diagnostics| {
                for (diagnostics.items) |item| allocator.free(item.message);
                allocator.free(diagnostics.items);
                allocator.free(diagnostics.uri);
            },
        }
    }
};

/// The result of a request; `result` belongs to `parsed`.
pub const Answer = struct { generation: u64, parsed: json.Parsed(json.Value), result: json.Value };

pub const Severity = enum(u8) { err = 1, warning = 2, information = 3, hint = 4 };

pub const Diagnostic = struct {
    /// Where the range starts: 0-based line, character in the server's
    /// encoding.
    line: usize,
    character: usize,
    severity: Severity,
    /// Owned.
    message: []u8,
};

pub fn init(allocator: Allocator, io: std.Io, command: []const u8) LspClient {
    return .{ .allocator = allocator, .io = io, .command = command };
}

pub fn deinit(self: *LspClient) void {
    self.stop();
    self.outgoing.deinit(self.allocator);
    for (self.incoming.items) |message| self.allocator.free(message);
    self.incoming.deinit(self.allocator);
    var it = self.pending.valueIterator();
    while (it.next()) |pending| freePending(self.allocator, pending.*);
    self.pending.deinit(self.allocator);
    if (self.token_categories) |categories| self.allocator.free(categories);
    self.function_types.deinit(self.allocator);
    self.* = undefined;
}

fn freePending(allocator: Allocator, pending: Pending) void {
    switch (pending) {
        .semantic_tokens => |tokens| allocator.free(tokens.uri),
        else => {},
    }
}

/// Starts the server in `root` and sends `initialize`. A server that cannot
/// be started leaves the client `failed`.
pub fn start(self: *LspClient, root: []const u8) !void {
    std.debug.assert(self.state == .stopped);
    const io = self.io;
    self.child = std.process.spawn(io, .{
        .argv = &.{self.command},
        .cwd = .{ .path = root },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| {
        self.state = .failed;
        self.failure = if (err == error.FileNotFound) "not installed" else @errorName(err);
        return;
    };
    self.process_id = self.child.id.?;
    const stdin = self.child.stdin.?;
    const stdout = self.child.stdout.?;
    self.child.stdin = null;
    self.child.stdout = null;
    self.exited = false;
    self.closing = false;

    self.reader_task = io.concurrent(readTask, .{ self, stdout }) catch |err| {
        stdin.close(io);
        stdout.close(io);
        self.child.kill(io);
        return err;
    };
    self.writer_task = io.concurrent(writeTask, .{ self, stdin }) catch |err| {
        stdin.close(io);
        self.killProcess();
        if (self.reader_task) |*task| task.await(io);
        self.reader_task = null;
        return err;
    };
    self.state = .starting;

    const root_uri = try pathToUri(self.allocator, root);
    defer self.allocator.free(root_uri);
    try self.request("initialize", .{
        .processId = null,
        .clientInfo = .{ .name = "zedit" },
        .rootUri = root_uri,
        .workspaceFolders = &[_]struct { uri: []const u8, name: []const u8 }{.{ .uri = root_uri, .name = std.fs.path.basename(root) }},
        .capabilities = .{
            .general = .{ .positionEncodings = &[_][]const u8{ "utf-8", "utf-16" } },
            // clangd's name for the same negotiation.
            .offsetEncoding = &[_][]const u8{ "utf-8", "utf-16" },
            .textDocument = .{
                .synchronization = .{ .didSave = true, .dynamicRegistration = false },
                .publishDiagnostics = .{ .relatedInformation = false },
                .definition = .{ .dynamicRegistration = false, .linkSupport = true },
                .documentSymbol = .{ .dynamicRegistration = false, .hierarchicalDocumentSymbolSupport = true },
                .signatureHelp = .{
                    .dynamicRegistration = false,
                    .signatureInformation = .{
                        .documentationFormat = &[_][]const u8{ "plaintext", "markdown" },
                        .parameterInformation = .{ .labelOffsetSupport = true },
                    },
                    .contextSupport = true,
                },
                .completion = .{
                    .dynamicRegistration = false,
                    .completionItem = .{ .snippetSupport = true },
                    .contextSupport = true,
                },
                .semanticTokens = .{
                    .dynamicRegistration = false,
                    .requests = .{ .full = true },
                    .tokenTypes = &token_type_names,
                    .tokenModifiers = &token_modifier_names,
                    .formats = &[_][]const u8{"relative"},
                    .overlappingTokenSupport = false,
                    .multilineTokenSupport = false,
                },
            },
            .window = .{ .workDoneProgress = false },
        },
    }, .initialize);
}

/// The token types and modifiers zedit understands (all of LSP's, and the
/// ones ZLS adds).
const token_type_names = [_][]const u8{
    "namespace", "type",      "class",    "enum",           "interface", "struct",   "typeParameter",
    "parameter", "variable",  "property", "enumMember",     "event",     "function", "method",
    "macro",     "keyword",   "modifier", "comment",        "string",    "number",   "regexp",
    "operator",  "decorator", "builtin",  "keywordLiteral", "label",     "errorTag",
};

const token_modifier_names = [_][]const u8{
    "declaration", "definition", "readonly",     "static",        "deprecated",
    "abstract",    "async",      "modification", "documentation", "defaultLibrary",
};

/// The highlighting category of an LSP token type.
fn categoryOf(name: []const u8) ?syntax.Category {
    const table = [_]struct { []const u8, syntax.Category }{
        .{ "namespace", .data_type },        .{ "type", .data_type },      .{ "class", .data_type },
        .{ "enum", .data_type },             .{ "interface", .data_type }, .{ "struct", .data_type },
        .{ "typeParameter", .data_type },    .{ "keyword", .keyword },     .{ "modifier", .keyword },
        .{ "keywordLiteral", .predeclared }, .{ "macro", .predeclared },   .{ "builtin", .builtin_func },
        .{ "comment", .comment },            .{ "string", .string },       .{ "regexp", .string },
        .{ "number", .decimal },             .{ "operator", .symbol },     .{ "function", .function },
        .{ "method", .function },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], name)) return entry[1];
    }
    return null;
}

/// The category of a token from the server's encoding of type and
/// modifiers; null for text drawn as normal.
pub fn tokenCategory(self: LspClient, token_type: u32, modifiers: u32) ?syntax.Category {
    const categories = self.token_categories orelse return null;
    if (token_type >= categories.len) return null;
    if (self.function_types.isSet(token_type) and modifiers & self.declaration_modifiers != 0) return .func_decl;
    const category = categories[token_type] orelse return null;
    return if (category == .normal) null else category;
}

/// Asks the server to shut down and exit, and waits for it up to one
/// second before killing it. Idempotent.
pub fn stop(self: *LspClient) void {
    if (self.state == .stopped or (self.state == .failed and self.reader_task == null)) return;
    const io = self.io;
    if (self.state == .ready) {
        self.request("shutdown", null, .shutdown) catch {};
        self.notify("exit", null) catch {};
    }
    self.mutex.lockUncancelable(io);
    self.closing = true;
    self.wake_writer.broadcast(io);
    self.mutex.unlock(io);

    var waited: usize = 0;
    while (waited < 100 and !self.hasExited()) : (waited += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    if (!self.hasExited()) self.killProcess();
    if (self.writer_task) |*task| task.await(io);
    self.writer_task = null;
    if (self.reader_task) |*task| task.await(io);
    self.reader_task = null;
    if (self.state != .failed) self.state = .stopped;
}

fn hasExited(self: *LspClient) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.exited;
}

fn killProcess(self: *LspClient) void {
    switch (builtin.os.tag) {
        .windows => _ = std.os.windows.ntdll.NtTerminateProcess(self.process_id, @fromBackingInt(1)),
        // The whole process group, so helpers the server started go too.
        else => std.posix.kill(-self.process_id, .KILL) catch {},
    }
}

// ---------------------------------------------------------------------------
// Sending
// ---------------------------------------------------------------------------

pub fn request(self: *LspClient, method: []const u8, params: anytype, pending: Pending) !void {
    const id = self.next_id;
    self.next_id += 1;
    try self.pending.ensureUnusedCapacity(self.allocator, 1);
    // Without params the member is left out: null is not allowed there.
    if (@TypeOf(params) == @TypeOf(null)) {
        try self.send(.{ .jsonrpc = "2.0", .id = id, .method = method });
    } else {
        try self.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
    }
    self.pending.putAssumeCapacity(id, pending);
}

pub fn notify(self: *LspClient, method: []const u8, params: anytype) !void {
    if (@TypeOf(params) == @TypeOf(null)) {
        try self.send(.{ .jsonrpc = "2.0", .method = method });
    } else {
        try self.send(.{ .jsonrpc = "2.0", .method = method, .params = params });
    }
}

fn respond(self: *LspClient, id: json.Value, result: anytype) !void {
    try self.send(.{ .jsonrpc = "2.0", .id = id, .result = result });
}

fn respondError(self: *LspClient, id: json.Value, code: i64, message: []const u8) !void {
    try self.send(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
}

fn send(self: *LspClient, message: anytype) !void {
    var body: std.Io.Writer.Allocating = .init(self.allocator);
    defer body.deinit();
    json.Stringify.value(message, .{ .emit_null_optional_fields = false }, &body.writer) catch return error.OutOfMemory;
    const bytes = body.written();

    const io = self.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.closing) return;
    try self.outgoing.print(self.allocator, "Content-Length: {d}\r\n\r\n", .{bytes.len});
    try self.outgoing.appendSlice(self.allocator, bytes);
    self.wake_writer.signal(io);
}

fn writeTask(self: *LspClient, stdin: File) void {
    const io = self.io;
    var batch: std.ArrayList(u8) = .empty;
    defer batch.deinit(self.allocator);
    defer stdin.close(io);
    while (true) {
        self.mutex.lockUncancelable(io);
        while (self.outgoing.items.len == 0 and !self.closing) {
            self.wake_writer.waitUncancelable(io, &self.mutex);
        }
        const closing = self.closing;
        std.mem.swap(std.ArrayList(u8), &batch, &self.outgoing);
        self.mutex.unlock(io);

        if (batch.items.len > 0) {
            stdin.writeStreamingAll(io, batch.items) catch return;
            batch.clearRetainingCapacity();
        }
        if (closing) {
            // Whatever was queued before closing has been written.
            self.mutex.lockUncancelable(io);
            const empty = self.outgoing.items.len == 0;
            self.mutex.unlock(io);
            if (empty) return;
        }
    }
}

// ---------------------------------------------------------------------------
// Receiving
// ---------------------------------------------------------------------------

fn readTask(self: *LspClient, stdout: File) void {
    const io = self.io;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(self.allocator);
    var chunk: [64 * 1024]u8 = undefined;
    read: while (true) {
        const n = stdout.readStreaming(io, &.{&chunk}) catch break;
        if (n == 0) continue;
        buffer.appendSlice(self.allocator, chunk[0..n]) catch break;
        while (true) {
            const message = takeMessage(self.allocator, &buffer) catch break :read orelse break;
            self.mutex.lockUncancelable(io);
            self.incoming.append(self.allocator, message) catch self.allocator.free(message);
            self.mutex.unlock(io);
            self.waker.wake(self.waker.context);
        }
    }
    stdout.close(io);
    _ = self.child.wait(io) catch {};
    self.mutex.lockUncancelable(io);
    self.exited = true;
    self.mutex.unlock(io);
    self.waker.wake(self.waker.context);
}

/// Removes the first complete message from `buffer` and returns its body.
pub fn takeMessage(allocator: Allocator, buffer: *std.ArrayList(u8)) !?[]u8 {
    const header_end = std.mem.indexOf(u8, buffer.items, "\r\n\r\n") orelse return null;
    var length: ?usize = null;
    var lines = std.mem.splitSequence(u8, buffer.items[0..header_end], "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) {
            length = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch return error.BadHeader;
        }
    }
    const body_length = length orelse return error.BadHeader;
    const body_start = header_end + 4;
    if (buffer.items.len < body_start + body_length) return null;
    const body = try allocator.dupe(u8, buffer.items[body_start .. body_start + body_length]);
    const rest = buffer.items.len - (body_start + body_length);
    std.mem.copyForwards(u8, buffer.items[0..rest], buffer.items[body_start + body_length ..]);
    buffer.shrinkRetainingCapacity(rest);
    return body;
}

/// Handles what arrived and appends what the owner needs to know to
/// `events`.
pub fn poll(self: *LspClient, events: *std.ArrayList(Event)) !void {
    if (self.state == .stopped or (self.state == .failed and self.reader_task == null)) return;
    const io = self.io;
    var messages: std.ArrayList([]u8) = .empty;
    defer {
        for (messages.items) |message| self.allocator.free(message);
        messages.deinit(self.allocator);
    }
    self.mutex.lockUncancelable(io);
    std.mem.swap(std.ArrayList([]u8), &messages, &self.incoming);
    const exited = self.exited;
    self.mutex.unlock(io);

    for (messages.items) |message| try self.handleMessage(message, events);

    if (exited and self.state != .failed and self.state != .stopped) {
        self.state = .failed;
        self.failure = "exited";
        self.stop();
        self.state = .failed;
        try events.append(self.allocator, .failed);
    }
}

fn handleMessage(self: *LspClient, body: []const u8, events: *std.ArrayList(Event)) !void {
    var parsed = json.parseFromSlice(json.Value, self.allocator, body, .{}) catch return;
    // A completion answer keeps it; see the event.
    var keep = false;
    defer if (!keep) parsed.deinit();
    if (parsed.value != .object) return;
    const message = parsed.value.object;
    const id = message.get("id");
    if (message.get("method")) |method_value| {
        if (method_value != .string) return;
        const method = method_value.string;
        // A request from the server needs an answer.
        if (id) |request_id| return self.answerServerRequest(request_id, method, message.get("params"));
        if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
            if (message.get("params")) |params| try self.readDiagnostics(params, events);
        }
        return;
    }
    const request_id = id orelse return;
    if (request_id != .integer) return;
    const entry = self.pending.fetchRemove(request_id.integer) orelse return;
    const pending = entry.value;
    defer freePending(self.allocator, pending);
    const result = message.get("result") orelse json.Value.null;
    switch (pending) {
        .initialize => {
            if (message.get("error") != null or result != .object) {
                self.state = .failed;
                self.failure = "initialize failed";
                try events.append(self.allocator, .failed);
                return;
            }
            try self.readCapabilities(result.object);
            try self.notify("initialized", EmptyObject{});
            self.state = .ready;
            try events.append(self.allocator, .ready);
        },
        .semantic_tokens => |tokens| {
            if (result != .object) return;
            const data_value = result.object.get("data") orelse return;
            if (data_value != .array) return;
            const data = try self.allocator.alloc(u32, data_value.array.items.len);
            errdefer self.allocator.free(data);
            for (data_value.array.items, data) |item, *out| {
                out.* = if (item == .integer) std.math.cast(u32, item.integer) orelse 0 else 0;
            }
            const uri = try self.allocator.dupe(u8, tokens.uri);
            errdefer self.allocator.free(uri);
            try events.append(self.allocator, .{ .semantic_tokens = .{ .uri = uri, .version = tokens.version, .data = data } });
        },
        inline .completion, .definition, .document_symbol, .signature_help => |generation, tag| {
            if (message.get("error") != null) return;
            try events.append(self.allocator, @unionInit(Event, @tagName(tag), .{ .generation = generation, .parsed = parsed, .result = result }));
            keep = true;
        },
        .shutdown, .ignored => {},
    }
}

fn readDiagnostics(self: *LspClient, params: json.Value, events: *std.ArrayList(Event)) !void {
    if (params != .object) return;
    const uri_value = params.object.get("uri") orelse return;
    const list = params.object.get("diagnostics") orelse return;
    if (uri_value != .string or list != .array) return;
    // In zedit's spelling, so it compares equal to the document's.
    const path = try uriToPath(self.allocator, uri_value.string) orelse return;
    defer self.allocator.free(path);
    const uri = try pathToUri(self.allocator, path);
    errdefer self.allocator.free(uri);

    var items: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (items.items) |item| self.allocator.free(item.message);
        items.deinit(self.allocator);
    }
    for (list.array.items) |value| {
        if (value != .object) continue;
        const from = rangeStart(value.object.get("range")) orelse continue;
        const message = value.object.get("message") orelse continue;
        if (message != .string) continue;
        // A missing severity is up to the client; LiteIDE takes a warning.
        var severity: Severity = .warning;
        if (value.object.get("severity")) |number| if (number == .integer and number.integer >= 1 and number.integer <= 4) {
            severity = @fromBackingInt(@intCast(number.integer));
        };
        try items.ensureUnusedCapacity(self.allocator, 1);
        items.appendAssumeCapacity(.{
            .line = from.line,
            .character = from.character,
            .severity = severity,
            .message = try self.allocator.dupe(u8, message.string),
        });
    }
    const owned = try items.toOwnedSlice(self.allocator);
    events.append(self.allocator, .{ .diagnostics = .{ .uri = uri, .items = owned } }) catch |err| {
        for (owned) |item| self.allocator.free(item.message);
        self.allocator.free(owned);
        return err;
    };
}

pub const Position = struct { line: usize, character: usize };

/// The start of an LSP range.
pub fn rangeStart(range: ?json.Value) ?Position {
    const value = range orelse return null;
    if (value != .object) return null;
    return position(value.object.get("start"));
}

pub fn position(value: ?json.Value) ?Position {
    const object = value orelse return null;
    if (object != .object) return null;
    const line = object.object.get("line") orelse return null;
    const character = object.object.get("character") orelse return null;
    if (line != .integer or character != .integer) return null;
    return .{
        .line = std.math.cast(usize, line.integer) orelse return null,
        .character = std.math.cast(usize, character.integer) orelse return null,
    };
}

fn readCapabilities(self: *LspClient, result: json.ObjectMap) !void {
    // clangd answers the encoding outside the capabilities.
    if (result.get("offsetEncoding")) |encoding| self.setEncoding(encoding);
    const capabilities_value = result.get("capabilities") orelse return;
    if (capabilities_value != .object) return;
    const capabilities = capabilities_value.object;
    if (capabilities.get("positionEncoding")) |encoding| self.setEncoding(encoding);

    if (capabilities.get("textDocumentSync")) |sync| {
        const kind: ?i64 = switch (sync) {
            .integer => |value| value,
            .object => |object| if (object.get("change")) |change| (if (change == .integer) change.integer else null) else null,
            else => null,
        };
        self.sync = switch (kind orelse 0) {
            1 => .full,
            2 => .incremental,
            else => .none,
        };
    }

    const provider = capabilities.get("semanticTokensProvider") orelse return;
    if (provider != .object) return;
    const legend = provider.object.get("legend") orelse return;
    if (legend != .object) return;
    const types = legend.object.get("tokenTypes") orelse return;
    if (types != .array) return;
    const categories = try self.allocator.alloc(?syntax.Category, types.array.items.len);
    errdefer self.allocator.free(categories);
    try self.function_types.resize(self.allocator, types.array.items.len, false);
    for (types.array.items, categories, 0..) |name, *category, i| {
        category.* = if (name == .string) categoryOf(name.string) else null;
        if (name == .string and (std.mem.eql(u8, name.string, "function") or std.mem.eql(u8, name.string, "method"))) {
            self.function_types.set(i);
        }
    }
    self.token_categories = categories;
    if (legend.object.get("tokenModifiers")) |modifiers| if (modifiers == .array) {
        for (modifiers.array.items, 0..) |name, i| {
            if (i >= 32 or name != .string) continue;
            if (std.mem.eql(u8, name.string, "declaration") or std.mem.eql(u8, name.string, "definition")) {
                self.declaration_modifiers |= @as(u32, 1) << @intCast(i);
            }
        }
    };
}

fn setEncoding(self: *LspClient, value: json.Value) void {
    if (value == .string) {
        self.encoding = if (std.mem.eql(u8, value.string, "utf-8")) .utf8 else .utf16;
    }
}

fn answerServerRequest(self: *LspClient, id: json.Value, method: []const u8, params: ?json.Value) !void {
    if (std.mem.eql(u8, method, "workspace/configuration")) {
        // No settings: one null per item asked for.
        var count: usize = 0;
        if (params) |p| if (p == .object) if (p.object.get("items")) |items| if (items == .array) {
            count = items.array.items.len;
        };
        const nulls = try self.allocator.alloc(?u8, count);
        defer self.allocator.free(nulls);
        @memset(nulls, null);
        return self.send(.{ .jsonrpc = "2.0", .id = id, .result = nulls });
    }
    if (std.mem.eql(u8, method, "client/registerCapability") or
        std.mem.eql(u8, method, "client/unregisterCapability") or
        std.mem.eql(u8, method, "window/workDoneProgress/create") or
        std.mem.eql(u8, method, "workspace/semanticTokens/refresh"))
    {
        return self.respond(id, null);
    }
    return self.respondError(id, -32601, "Method not found");
}

// ---------------------------------------------------------------------------
// URIs
// ---------------------------------------------------------------------------

/// A `file://` URI for an absolute path, percent-encoding all but
/// unreserved characters and '/'.
pub fn pathToUri(allocator: Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "file://");
    if (builtin.os.tag == .windows) try out.append(allocator, '/');
    for (path) |byte| {
        const c = if (builtin.os.tag == .windows and byte == '\\') '/' else byte;
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~/", c) != null) {
            try out.append(allocator, c);
        } else {
            try out.print(allocator, "%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice(allocator);
}

/// The path of a `file://` URI, percent-decoded; null for another scheme.
pub fn uriToPath(allocator: Allocator, uri: []const u8) !?[]u8 {
    const prefix = "file://";
    if (uri.len < prefix.len or !std.ascii.eqlIgnoreCase(uri[0..prefix.len], prefix)) return null;
    var rest = uri[prefix.len..];
    // An authority ("file://localhost/x") is not a path.
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    rest = rest[slash..];
    if (builtin.os.tag == .windows and rest.len >= 3 and rest[2] == ':') rest = rest[1..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        var c = rest[i];
        if (c == '%' and i + 2 < rest.len and std.ascii.isHex(rest[i + 1]) and std.ascii.isHex(rest[i + 2])) {
            c = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch unreachable;
            i += 2;
        }
        if (builtin.os.tag == .windows and c == '/') c = '\\';
        try out.append(allocator, c);
    }
    return try out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "takeMessage splits framed messages" {
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(testing.allocator);
    try buffer.appendSlice(testing.allocator, "Content-Length: 2\r\n\r\n{}content-length: 7\r\nContent-Type: x\r\n\r\n[1,2");
    const first = (try takeMessage(testing.allocator, &buffer)).?;
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("{}", first);
    try testing.expectEqual(null, try takeMessage(testing.allocator, &buffer));
    try buffer.appendSlice(testing.allocator, ",3]");
    const second = (try takeMessage(testing.allocator, &buffer)).?;
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("[1,2,3]", second);
    try testing.expectEqual(0, buffer.items.len);
}

test "uriToPath decodes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const path = (try uriToPath(testing.allocator, "file:///home/a%20b/%c3%A7.zig")).?;
    defer testing.allocator.free(path);
    try testing.expectEqualStrings("/home/a b/ç.zig", path);
    try testing.expectEqual(null, try uriToPath(testing.allocator, "untitled:1"));
    const odd = (try uriToPath(testing.allocator, "file:///x%2")).?;
    defer testing.allocator.free(odd);
    try testing.expectEqualStrings("/x%2", odd);
}

test "pathToUri percent-encodes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const uri = try pathToUri(testing.allocator, "/home/a b/ç.zig");
    defer testing.allocator.free(uri);
    try testing.expectEqualStrings("file:///home/a%20b/%C3%A7.zig", uri);
}
