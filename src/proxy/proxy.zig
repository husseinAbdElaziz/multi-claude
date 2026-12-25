//! Local HTTP proxy between Claude Code and the model providers.
//!
//! Where a request goes:
//!   - the model of the configured provider → that provider
//!     (a provider without a fixed model takes every model that is not `claude-*`)
//!   - every other model → Anthropic, untouched
//!     (or the server in ANTHROPIC_BASE_URL, when the user set one)
//!       anthropic_compat: the same request, sent to another base URL
//!       openai_compat:    translated to Chat Completions, and the answer translated back
//!
//! The launcher starts it as `mcc __proxy__ [profile]` with a secret in the environment.
//! It listens on a free localhost port and prints that port on stdout.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const Context = @import("../shared/context.zig").Context;
const Log = @import("../shared/log.zig").Log;
const httpx = @import("../shared/httpx.zig");
const jsonw = @import("../shared/jsonw.zig");
const proc = @import("../shared/proc.zig");
const provider_mod = @import("../provider/provider.zig");
const providers = @import("../provider/providers.zig");
const translator = @import("translator.zig");

const Request = httpx.Request;

const default_anthropic_url = "https://api.anthropic.com";
/// The launcher gives claude this address plus our port.
pub const local_url = "http://127.0.0.1:";
const anthropic_version = "2023-06-01";

/// The header that carries the per-run secret.
/// Claude Code adds it to every request, so nothing else on this machine can use the proxy.
pub const secret_header = "X-Mcc-Proxy-Secret";
/// The env var the launcher uses to give the secret to the proxy.
pub const secret_env = "MCC_PROXY_SECRET";

/// Anthropic accepts requests up to 32 MB.
const max_request_body = 32 * 1024 * 1024;
const max_response_body = 64 * 1024 * 1024;
const max_error_body = 1024 * 1024;
/// One line of a provider's event stream. A real one is a few KB.
const max_stream_line = 16 * 1024 * 1024;
/// How much we keep of an answer that should have been a stream and is not.
const max_no_stream_text = 64 * 1024;

/// What Claude Code reads from an error to decide when to try again.
const retry_headers = [_][]const u8{ "retry-after", "x-should-retry" };

/// The Claude models we always list.
/// A `claude-*` model is sent to Anthropic, listed here or not,
/// unless it is the model the user set for the provider.
const claude_models = [_][]const u8{
    "claude-opus-4-8",
    "claude-sonnet-4-6",
    "claude-haiku-4-5",
};

/// Request headers we never pass on.
/// They belong to the client's connection, or we set them ourselves.
const dropped_request_headers = [_][]const u8{
    "host",                "content-length", "content-type", "accept-encoding",
    "expect",              "connection",     "keep-alive",   "proxy-connection",
    "proxy-authorization", "te",             "trailer",      "transfer-encoding",
    "upgrade",             secret_header,
};

/// Response headers we never pass on, for the same reason.
const dropped_response_headers = [_][]const u8{
    "content-length",     "content-encoding", "connection",        "keep-alive",
    "proxy-authenticate", "trailer",          "transfer-encoding", "upgrade",
};

fn isOneOf(name: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(name, item)) return true;
    }
    return false;
}

/// Load the profile's provider, listen, print the port, then serve.
/// It ends when the launcher stops it, or when the launcher is gone.
/// `profile == null` is the default profile.
pub fn run(ctx: Context, profile: ?[]const u8) !void {
    const secret = ctx.env.get(secret_env) orelse "";
    if (secret.len == 0) {
        return ctx.fail("the proxy is started by mcc itself ({s} is not set)", .{secret_env});
    }

    const provider = provider_mod.load(ctx.io, ctx.arena, ctx.paths, profile) catch |err|
        return ctx.fail("could not read the provider config: {t}", .{err});
    const routes: providers.Config = if (provider) |p| try .fromProvider(ctx.arena, p) else .{};

    var server = httpx.listenLocal(ctx.io, 0) catch |err|
        return ctx.fail("the proxy could not listen on localhost: {t}", .{err});
    defer server.deinit(ctx.io);

    // One client for all requests, so the root certificates are loaded only once.
    var client = httpx.newClient(ctx.gpa, ctx.io);
    defer client.deinit();

    const anthropic_url = anthropicUrl(ctx.env.get("ANTHROPIC_BASE_URL") orelse "");
    ctx.log.debug("claude models go to {s}", .{anthropic_url});

    const anthropic_api_key = ctx.env.get("ANTHROPIC_API_KEY") orelse "";
    const proxy: Proxy = .{
        .log = ctx.log,
        .client = &client,
        .routes = routes,
        .anthropic_url = anthropic_url,
        .anthropic_api_key = if (anthropic_api_key.len > 0) anthropic_api_key else null,
        .secret = secret,
    };

    // claude can still need us while it shuts down after Ctrl-C or a closed terminal.
    // So those do not stop us. The launcher does, or its end does (see below).
    proc.ignoreTerminalSignals();

    // The launcher waits for this line to learn the port.
    ctx.print("{d}\n", .{httpx.boundPort(&server)});

    var watcher: ?Io.Future(void) = ctx.io.concurrent(exitWhenLauncherIsGone, .{ctx.io}) catch null;
    defer if (watcher) |*w| w.cancel(ctx.io);

    try httpx.serve(Proxy, &proxy, ctx.io, ctx.gpa, ctx.log, &server);
}

/// Our stdin is a pipe from the launcher, and the launcher never writes to it.
/// So it ends only when the launcher is gone: closed, crashed or killed.
/// Then nobody is left to stop us, and we stop ourselves.
fn exitWhenLauncherIsGone(io: Io) void {
    const stdin = Io.File.stdin();
    // Started by hand, stdin is a terminal or a file. Then there is nothing to watch.
    const stat = stdin.stat(io) catch return;
    if (stat.kind != .named_pipe) return;

    var buffer: [64]u8 = undefined;
    var reader = stdin.readerStreaming(io, &buffer);
    _ = reader.interface.discardRemaining() catch return;
    // Not a normal return: a request that hangs could keep us alive for ever.
    std.process.exit(0);
}

/// Where Claude models go. No slash at the end.
/// That is where Claude Code would send them without us:
/// the user's own ANTHROPIC_BASE_URL (like a company gateway), else Anthropic.
fn anthropicUrl(own_base_url: []const u8) []const u8 {
    const url = std.mem.trimEnd(u8, std.mem.trim(u8, own_base_url, " "), "/");
    return if (url.len > 0) url else default_anthropic_url;
}

/// A new random secret for one run.
pub fn generateSecret(allocator: Allocator, io: Io) ![]u8 {
    var raw: [24]u8 = undefined;
    try io.randomSecure(&raw);
    return allocator.print("mcc-proxy-{x}", .{&raw});
}

/// The two fields of a Messages request that decide where it goes.
pub const RequestInfo = struct {
    model: ?[]const u8 = null,
    stream: bool = false,

    /// Null for a body that is not a JSON object. Then we cannot know where it should go.
    /// A field of the wrong kind counts as not set.
    pub fn parse(arena: Allocator, body: []const u8) ?RequestInfo {
        const Fields = struct { model: std.json.Value = .null, stream: std.json.Value = .null };
        // Only these two fields are kept. The rest of the body is skipped, not stored.
        const fields = std.json.parseFromSliceLeaky(Fields, arena, body, .{
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .use_last,
        }) catch return null;
        return .{
            .model = if (fields.model == .string) fields.model.string else null,
            .stream = fields.stream == .bool and fields.stream.bool,
        };
    }
};

const unreadable_request = "mcc could not read the request: the body is not a JSON object, or is nested too deep";

/// The same request body, with another `model`. The caller frees the result.
pub fn bodyWithModel(allocator: Allocator, body: []const u8, new_model: []const u8) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var root = try jsonw.parse(arena, body);
    if (root != .object) return error.InvalidRequest;
    try root.object.put(arena, "model", .{ .string = new_model });
    return std.json.Stringify.valueAlloc(allocator, root, .{});
}

/// A rough token count for providers that cannot count: about 4 bytes per token.
pub fn estimateTokens(body: []const u8) usize {
    return (body.len + 3) / 4;
}

/// How the upstream answer goes back to Claude Code.
const Reply = union(enum) {
    /// Untouched: same status, same headers, same body.
    as_is,
    /// The provider answered in OpenAI's format. Translate it back.
    translate: struct {
        /// The model id Claude Code asked for.
        model: []const u8,
        stream: bool,
    },
};

/// The parts of the client's headers we use.
const Inbound = struct {
    /// The client's own credentials (`authorization`, `x-api-key`), as sent.
    auth: []const Header,
    /// Headers that are safe to pass on, like `anthropic-version` and `anthropic-beta`.
    passthrough: []const Header,
    user_agent: ?[]const u8,

    /// Copies the headers. Call it before reading the body.
    fn collect(arena: Allocator, request: *const Request) !Inbound {
        var auth: std.ArrayList(Header) = .empty;
        var passthrough: std.ArrayList(Header) = .empty;
        var user_agent: ?[]const u8 = null;

        var it = request.iterateHeaders();
        while (it.next()) |h| {
            if (h.name.len == 0 or isOneOf(h.name, &dropped_request_headers)) continue;
            const copy: Header = .{
                .name = try arena.dupe(u8, h.name),
                .value = try arena.dupe(u8, h.value),
            };
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                user_agent = copy.value;
            } else if (isOneOf(h.name, &.{ "authorization", "x-api-key" })) {
                try auth.append(arena, copy);
            } else {
                try passthrough.append(arena, copy);
            }
        }
        return .{ .auth = auth.items, .passthrough = passthrough.items, .user_agent = user_agent };
    }
};

pub const Proxy = struct {
    log: Log,
    /// Shared by all requests. Opening connections on it is thread-safe.
    client: *std.http.Client,
    routes: providers.Config,
    /// Where Claude models go. No slash at the end.
    anthropic_url: []const u8 = default_anthropic_url,
    /// The user's own Anthropic key, if set. Only ever sent to `anthropic_url`.
    anthropic_api_key: ?[]const u8,
    secret: []const u8,

    /// Handle one request. Called by `httpx.serve`, possibly from many tasks at once.
    pub fn handle(self: *const Proxy, arena: Allocator, request: *Request) !void {
        const method = request.head.method;
        // Reading the body later reuses this memory, so keep our own copy.
        const target = try arena.dupe(u8, request.head.target);
        const path = httpx.pathOf(target);

        if (!self.authorized(request)) {
            return respondError(request, arena, .unauthorized, "missing or wrong proxy secret");
        }

        if (method == .GET and std.mem.eql(u8, path, "/v1/models")) {
            return self.handleModels(arena, request);
        }
        if (method == .POST and (std.mem.eql(u8, path, "/v1/messages") or
            std.mem.eql(u8, path, "/v1/messages/count_tokens")))
        {
            return self.handleMessages(arena, request, target);
        }
        return respondError(request, arena, .not_found, "not found");
    }

    fn authorized(self: *const Proxy, request: *const Request) bool {
        const given = httpx.header(request, secret_header) orelse return false;
        return httpx.constantTimeEql(given, self.secret);
    }

    /// GET /v1/models: the Claude models, plus what the provider serves.
    fn handleModels(self: *const Proxy, arena: Allocator, request: *Request) !void {
        var out: Io.Writer.Allocating = .init(arena);
        var json: std.json.Stringify = .{ .writer = &out.writer };

        try json.beginObject();
        try json.objectField("object");
        try json.write("list");
        try json.objectField("data");
        try json.beginArray();
        for (claude_models) |id| {
            // Not twice, when the provider serves this one.
            if (self.routes.findProvider(id) == null) try writeModel(&json, id, "anthropic");
        }
        for (self.routes.entries) |*entry| {
            if (entry.servesAnyModel()) {
                // No fixed list: ask the provider what it has. An empty list is fine.
                const ids = self.discoverModels(arena, entry) catch continue;
                for (ids) |id| {
                    // Only what we would send there. Its Claude models go to Anthropic.
                    if (self.routes.findProvider(id) == entry) try writeModel(&json, id, entry.name);
                }
            } else {
                for (entry.models) |id| try writeModel(&json, id, entry.name);
            }
        }
        try json.endArray();
        try json.endObject();

        try httpx.respondJson(request, .ok, out.written());
    }

    fn writeModel(json: *std.json.Stringify, id: []const u8, owner: []const u8) !void {
        try json.write(.{ .id = id, .object = "model", .owned_by = owner });
    }

    fn discoverModels(self: *const Proxy, arena: Allocator, entry: *const providers.ProviderEntry) ![]const []const u8 {
        const base = try provider_mod.modelsBaseUrl(arena, entry.api_url, entry.provider_type);
        return httpx.fetchModelIds(self.client, arena, base, entry.api_key);
    }

    /// POST /v1/messages and /v1/messages/count_tokens. Every model request lands here.
    fn handleMessages(self: *const Proxy, arena: Allocator, request: *Request, target: []const u8) !void {
        const path = httpx.pathOf(target);
        const inbound = try Inbound.collect(arena, request);

        const body = try httpx.readBody(request, arena, max_request_body) orelse
            return respondError(request, arena, .payload_too_large, "the request body is too large");
        if (body.len == 0) return respondError(request, arena, .bad_request, "the request body is empty");

        // Do not guess where a request we cannot read should go.
        // Anthropic refuses such a body the same way.
        const info = RequestInfo.parse(arena, body) orelse
            return respondError(request, arena, .bad_request, unreadable_request);
        const entry = self.providerFor(info.model) orelse {
            // Anthropic. Use the user's API key if they have one,
            // else the login Claude Code sent.
            const auth: []const Header = if (self.anthropic_api_key) |key|
                try arena.dupe(Header, &.{.{ .name = "x-api-key", .value = key }})
            else
                inbound.auth;

            return self.forward(arena, request, .{
                // `target` keeps the query string, like "?beta=true".
                .url = try arena.print("{s}{s}", .{ self.anthropic_url, target }),
                .body = body,
                .auth = auth,
                .headers = inbound.passthrough,
                .user_agent = inbound.user_agent,
            }, .as_is);
        };

        const model = info.model.?;
        const base = std.mem.trimEnd(u8, entry.api_url, "/");
        const is_count_tokens = std.mem.endsWith(u8, path, "/count_tokens");

        // Claude Code can put a routing prefix on the model id.
        // The provider wants its own bare id.
        const upstream_model = entry.resolveModel(model);
        const provider_body = if (std.mem.eql(u8, upstream_model, model))
            body
        else
            bodyWithModel(arena, body, upstream_model) catch |err| switch (err) {
                error.OutOfMemory => return err,
                // Sending it on with the wrong model id would only give a confusing error.
                else => return respondError(request, arena, .bad_request, unreadable_request),
            };

        // Only the provider's own key goes to the provider.
        // The user's Anthropic login never does.
        const key = entry.api_key orelse "";
        const auth: []const Header = if (key.len > 0)
            try arena.dupe(Header, &.{.{ .name = "authorization", .value = try arena.print("Bearer {s}", .{key}) }})
        else
            &.{};

        switch (entry.provider_type) {
            .anthropic_compat => return self.forward(arena, request, .{
                // `target` keeps the query string, like "?beta=true".
                .url = try arena.print("{s}{s}", .{ base, target }),
                .body = provider_body,
                .auth = auth,
                .headers = try anthropicHeaders(arena, inbound.passthrough),
            }, .as_is),
            .openai_compat => {
                // OpenAI has no endpoint to count tokens. Answer with an estimate.
                if (is_count_tokens) {
                    return httpx.respondJsonValue(request, arena, .ok, .{ .input_tokens = estimateTokens(body) });
                }
                const dialect: translator.Dialect = .{ .max_completion_tokens = isOpenAI(base) };
                const openai_body = translator.anthropicToOpenAI(arena, provider_body, dialect) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return respondError(request, arena, .bad_request, unreadable_request),
                };
                return self.forward(arena, request, .{
                    .url = try arena.print("{s}/chat/completions", .{base}),
                    .body = openai_body,
                    .auth = auth,
                }, .{ .translate = .{ .model = model, .stream = info.stream } });
            },
        }
    }

    /// The provider for `model`. Null means Anthropic.
    fn providerFor(self: *const Proxy, model: ?[]const u8) ?*const providers.ProviderEntry {
        const id = model orelse return null;
        return self.routes.findProvider(id);
    }

    /// Send the request upstream and hand the answer back to the client.
    fn forward(self: *const Proxy, arena: Allocator, request: *Request, upstream: httpx.Outgoing, reply: Reply) !void {
        var upstream_request: std.http.Client.Request = undefined;
        var response = httpx.send(self.client, arena, &upstream_request, upstream) catch |err| {
            self.log.debug("request to {s} failed: {t}", .{ upstream.url, err });
            const message = try arena.print("mcc could not reach {s}: {t}", .{ upstream.url, err });
            return respondError(request, arena, .bad_gateway, message);
        };
        defer upstream_request.deinit();

        const status = response.head.status;
        // Copy what we need from the head first. Reading the body reuses its memory.
        const headers = try copyResponseHeaders(arena, &response);
        // How long the body is, when the provider said so and did not pack it.
        const announced_length = if (response.head.content_encoding == .identity) response.head.content_length else null;
        const reader = try bodyReader(arena, &response);

        const t = switch (reply) {
            .as_is => {
                var body_writer = try request.respondStreaming(try arena.alloc(u8, 4096), .{
                    .respond_options = .{ .status = status, .keep_alive = false, .extra_headers = headers },
                });
                return pipe(reader, &body_writer, announced_length);
            },
            .translate => |t| t,
        };

        if (status.class() != .success) {
            const raw = reader.allocRemaining(arena, .limited(max_error_body)) catch "";
            const body = try translator.errorToAnthropic(arena, status, raw);
            var kept: std.ArrayList(Header) = .empty;
            for (headers) |h| {
                if (isOneOf(h.name, &retry_headers)) try kept.append(arena, h);
            }
            return httpx.respondJsonWith(request, arena, status, body, kept.items);
        }

        // For the ids the provider does not send.
        var random: [8]u8 = undefined;
        self.client.io.random(&random);
        const unique = try arena.print("{x}", .{&random});

        if (t.stream) return translateStream(arena, request, reader, t.model, unique);

        const raw = reader.allocRemaining(arena, .limited(max_response_body)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.StreamTooLong => return respondError(request, arena, .bad_gateway, "the provider's answer is too large"),
            error.ReadFailed => return respondError(request, arena, .bad_gateway, "the connection to the provider was lost"),
        };
        const body = translator.openAIToAnthropic(arena, raw, t.model, unique) catch {
            // Not an answer. Often an error that came with status 200.
            const reason = try translator.providerErrorText(arena, raw);
            const message = if (reason.len > 0)
                try arena.print("the provider sent an answer mcc could not read: {s}", .{reason})
            else
                "the provider sent an empty answer";
            return respondError(request, arena, .bad_gateway, message);
        };
        return httpx.respondJson(request, .ok, body);
    }
};

/// Reply with an error in Anthropic's format, so Claude Code can show the message.
fn respondError(request: *Request, arena: Allocator, status: std.http.Status, message: []const u8) !void {
    const body = try translator.errorBody(arena, status, message);
    try httpx.respondJson(request, status, body);
}

/// The headers an Anthropic-style provider needs to read the request the way
/// Claude Code meant it. Nothing else of the client goes to a provider.
fn anthropicHeaders(arena: Allocator, client_headers: []const Header) ![]const Header {
    var headers: std.ArrayList(Header) = .empty;
    var has_version = false;
    for (client_headers) |h| {
        if (!isOneOf(h.name, &.{ "anthropic-version", "anthropic-beta" })) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-version")) has_version = true;
        try headers.append(arena, h);
    }
    if (!has_version) try headers.append(arena, .{ .name = "anthropic-version", .value = anthropic_version });
    return headers.items;
}

/// True for OpenAI's own API. Other servers that speak its format are not meant.
fn isOpenAI(api_url: []const u8) bool {
    const uri = std.Uri.parse(api_url) catch return false;
    const host = httpx.hostText(uri) orelse return false;
    return std.ascii.eqlIgnoreCase(host, "api.openai.com");
}

fn copyResponseHeaders(arena: Allocator, response: *const std.http.Client.Response) ![]const Header {
    var headers: std.ArrayList(Header) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        if (h.name.len == 0 or isOneOf(h.name, &dropped_response_headers)) continue;
        try headers.append(arena, .{
            .name = try arena.dupe(u8, h.name),
            .value = try arena.dupe(u8, h.value),
        });
    }
    return headers.items;
}

/// A reader for the response body. It unpacks the body if the upstream
/// compressed it anyway, because we promise the client a plain one.
fn bodyReader(arena: Allocator, response: *std.http.Client.Response) !*Io.Reader {
    const transfer_buffer = try arena.alloc(u8, 16 * 1024);
    const window_size = response.head.content_encoding.minBufferCapacity();
    if (window_size == 0) return response.reader(transfer_buffer);

    const decompress = try arena.create(std.http.Decompress);
    return response.readerDecompressing(transfer_buffer, decompress, try arena.alloc(u8, window_size));
}

/// Copy the body to the client as it arrives.
/// A stream must not wait for a full buffer, or the text shows up in bursts.
/// `announced_length` is how long the provider said the body is, if it said so.
fn pipe(reader: *Io.Reader, body_writer: *std.http.BodyWriter, announced_length: ?u64) !void {
    var copied: u64 = 0;
    while (true) {
        const bytes = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            // Do not end the body cleanly: the client must see that it was cut short.
            error.ReadFailed => return error.UpstreamReadFailed,
        };
        try body_writer.writer.writeAll(bytes);
        reader.toss(bytes.len);
        copied += bytes.len;
        try flushNow(body_writer);
    }
    // A connection that closed early looks like a normal end. The length tells them apart.
    if (announced_length) |length| if (copied != length) return error.UpstreamReadFailed;
    try body_writer.end();
}

/// Send what was written so far to the client, now.
/// There are two buffers on the way out: the body's own, then the connection's.
fn flushNow(body_writer: *std.http.BodyWriter) !void {
    try body_writer.writer.flush();
    try body_writer.flush();
}

/// Read the provider's OpenAI event stream and send it on as an Anthropic one.
fn translateStream(arena: Allocator, request: *Request, reader: *Io.Reader, model: []const u8, unique: []const u8) !void {
    var body_writer = try request.respondStreaming(try arena.alloc(u8, 4096), .{
        .respond_options = .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-cache" },
            },
        },
    });
    const out = &body_writer.writer;

    var stream: translator.StreamTranslator = .init(arena, model, unique);
    defer stream.deinit();

    // What came before the first event. A provider that cannot stream
    // answers with plain JSON, often an error. Then this is all we get.
    var no_stream: std.ArrayList(u8) = .empty;
    var saw_event = false;

    // Grows as needed, so a long line is never cut.
    var line: Io.Writer.Allocating = .init(arena);
    while (!stream.finished) {
        _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_stream_line)) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => {
                try stream.fail(out, "the connection to the provider was lost");
                break;
            },
            error.StreamTooLong => {
                try stream.fail(out, "the provider sent a line that is too long");
                break;
            },
        };
        // Nothing buffered means the stream ended. Else the newline is next: skip it.
        const at_end = reader.bufferedLen() == 0;
        if (!at_end) reader.toss(1);

        if (sseData(line.written())) |data| {
            saw_event = true;
            try stream.feed(data, out);
            try flushNow(&body_writer);
        } else if (!saw_event and no_stream.items.len < max_no_stream_text) {
            try no_stream.appendSlice(arena, line.written());
            try no_stream.append(arena, '\n');
        }
        line.clearRetainingCapacity();
        if (at_end) break;
    }

    if (!saw_event) {
        const reason = try translator.providerErrorText(arena, no_stream.items);
        if (reason.len > 0) try stream.fail(out, try arena.print("the provider did not send a stream: {s}", .{reason}));
    }
    // Does nothing after an error. Reports a stream that was cut off.
    try stream.finish(out);
    try body_writer.end();
}

/// The payload of an SSE `data:` line. Null for every other kind of line.
fn sseData(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, line, "\r");
    if (!std.mem.startsWith(u8, trimmed, "data:")) return null;
    const data = trimmed["data:".len..];
    // The space after the colon is optional.
    return if (std.mem.startsWith(u8, data, " ")) data[1..] else data;
}

test anthropicUrl {
    try std.testing.expectEqualStrings(default_anthropic_url, anthropicUrl(""));
    try std.testing.expectEqualStrings(default_anthropic_url, anthropicUrl(" / "));
    try std.testing.expectEqualStrings("https://gateway.example/claude", anthropicUrl("https://gateway.example/claude/"));
    try std.testing.expectEqualStrings("http://127.0.0.1:4000", anthropicUrl("http://127.0.0.1:4000"));
}

test sseData {
    try std.testing.expectEqualStrings("{\"a\":1}", sseData("data: {\"a\":1}").?);
    try std.testing.expectEqualStrings("{\"a\":1}", sseData("data:{\"a\":1}\r").?);
    try std.testing.expectEqualStrings("[DONE]", sseData("data: [DONE]").?);
    try std.testing.expect(sseData("event: ping") == null);
    try std.testing.expect(sseData(": keep-alive") == null);
    try std.testing.expect(sseData("") == null);
}
