//! HTTP helpers shared by the proxy and the web UI.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const jsonw = @import("jsonw.zig");
const Log = @import("log.zig").Log;

pub const Request = std.http.Server.Request;
pub const Header = std.http.Header;

/// Room for the request line and all the headers of one request.
const head_buffer_size = 32 * 1024;

/// Biggest model list we read from a provider.
const max_models_response = 4 * 1024 * 1024;

/// How many redirects `send` follows before it gives up.
const max_redirects = 3;

/// std reads the headers of a request or response a second time, and there it
/// trusts that the head ends with an empty line. A head that ends another way
/// crashes it. So we check before we look at any header.
fn endsWithEmptyLine(head: []const u8) bool {
    return std.mem.endsWith(u8, head, "\r\n\r\n");
}

/// Listen on this machine only (127.0.0.1).
/// Port 0 lets the OS pick a free port. Read it back with `boundPort`.
pub fn listenLocal(io: Io, port: u16) !net.Server {
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    // A fixed port must work again right after a restart. That needs this option.
    // It also lets a second program share the port, so a port the OS picks stays without it.
    return address.listen(io, .{ .reuse_address = port != 0 });
}

/// True when something on this machine already accepts connections on `port`.
pub fn isListening(io: Io, port: u16) bool {
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = address.connect(io, .{ .mode = .stream }) catch return false;
    stream.close(io);
    return true;
}

pub fn boundPort(server: *const net.Server) u16 {
    return server.socket.address.getPort();
}

/// Accept connections until the task is canceled.
/// Each connection runs on its own task, so a slow request does not block the others.
///
/// `Handler` must have this method:
///     pub fn handle(self: *const Handler, arena: Allocator, request: *Request) !void
/// `arena` is freed when the connection closes. We serve one request per connection.
pub fn serve(
    comptime Handler: type,
    handler: *const Handler,
    io: Io,
    gpa: Allocator,
    log: Log,
    server: *net.Server,
) Io.Cancelable!void {
    const Connection = struct {
        fn run(h: *const Handler, conn_io: Io, conn_gpa: Allocator, conn_log: Log, stream: net.Stream) Io.Cancelable!void {
            defer stream.close(conn_io);

            var arena: std.heap.ArenaAllocator = .init(conn_gpa);
            defer arena.deinit();

            var read_buffer: [head_buffer_size]u8 = undefined;
            var write_buffer: [8 * 1024]u8 = undefined;
            var reader = net.Stream.Reader.init(stream, conn_io, &read_buffer);
            var writer = net.Stream.Writer.init(stream, conn_io, &write_buffer);
            var http_server = std.http.Server.init(&reader.interface, &writer.interface);

            // A client that connects and sends nothing useful is not worth a log line.
            var request = http_server.receiveHead() catch return;
            if (!endsWithEmptyLine(request.head_buffer)) return;

            h.handle(arena.allocator(), &request) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                // Often just a client that closed the connection early.
                conn_log.debug("request failed: {t}", .{err});
            };
        }
    };

    var group: Io.Group = .init;
    defer group.cancel(io);

    while (true) {
        const stream = server.accept(io) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            log.warn("accept failed: {t}", .{err});
            // Do not spin if the error keeps coming (for example: too many open files).
            try io.sleep(.fromMilliseconds(50), .awake);
            continue;
        };
        group.concurrent(io, Connection.run, .{ handler, io, gpa, log, stream }) catch {
            // No extra thread to give. Handle this one here, in line.
            try Connection.run(handler, io, gpa, log, stream);
        };
    }
}

/// Read the whole request body into `arena`.
/// Returns null when the body is bigger than `limit`.
///
/// Copy what you need from `request.head` first.
/// Reading the body reuses the memory behind the head's strings.
pub fn readBody(request: *Request, arena: Allocator, limit: usize) !?[]u8 {
    const buffer = try arena.alloc(u8, 4096);
    const reader = try request.readerExpectContinue(buffer);
    return reader.allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => null,
        else => err,
    };
}

/// The path of a request target, without the query string.
pub fn pathOf(target: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    return target[0..end];
}

/// The query string of a request target, without the '?'. Empty when there is none.
pub fn queryOf(target: []const u8) []const u8 {
    const start = std.mem.findScalar(u8, target, '?') orelse return "";
    return target[start + 1 ..];
}

/// The value of the first request header called `name`, if any.
pub fn header(request: *const Request, name: []const u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

/// Compares without stopping at the first difference,
/// so the time it takes says nothing about a secret.
pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

const json_headers = [_]Header{
    .{ .name = "content-type", .value = "application/json" },
    // An answer can hold an API key. No browser or proxy should keep a copy.
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
};

/// Send a JSON body and close the connection.
pub fn respondJson(request: *Request, status: std.http.Status, body: []const u8) !void {
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &json_headers,
    });
}

/// Like `respondJson`, with more headers of our choice.
pub fn respondJsonWith(
    request: *Request,
    arena: Allocator,
    status: std.http.Status,
    body: []const u8,
    more_headers: []const Header,
) !void {
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = try std.mem.concat(arena, Header, &.{ &json_headers, more_headers }),
    });
}

/// Serialize `value` to JSON and send it.
pub fn respondJsonValue(request: *Request, arena: Allocator, status: std.http.Status, value: anytype) !void {
    const body = try std.json.Stringify.valueAlloc(arena, value, .{});
    try respondJson(request, status, body);
}

/// An HTTP client for our requests to other servers. End it with `deinit`.
///
/// It opens a new connection for every request. A connection that broke
/// half way must never be picked up again for the next request.
pub fn newClient(gpa: Allocator, io: Io) std.http.Client {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    client.connection_pool.free_size = 0;
    return client;
}

/// A request we make to another server.
pub const Outgoing = struct {
    method: std.http.Method = .POST,
    url: []const u8,
    /// JSON. Null for a request without a body.
    body: ?[]const u8 = null,
    /// Credentials. Dropped when a redirect leads to another site.
    auth: []const Header = &.{},
    /// Other headers to send.
    headers: []const Header = &.{},
    /// Null sends the HTTP client's own.
    user_agent: ?[]const u8 = null,
};

/// Send the request and return the response head.
/// `out` is the request. It must not move while the response is in use,
/// and the caller ends it with `deinit` when this function succeeds.
///
/// We follow redirects ourselves: some gateways answer plain HTTP with a
/// redirect to HTTPS. The HTTP client cannot send a body again, and it would
/// hand our credentials to any site the redirect names.
pub fn send(
    client: *std.http.Client,
    arena: Allocator,
    out: *std.http.Client.Request,
    outgoing: Outgoing,
) !std.http.Client.Response {
    var url = outgoing.url;
    var auth = outgoing.auth;
    const redirect_buffer = try arena.alloc(u8, 8 * 1024);

    for (0..max_redirects + 1) |_| {
        // Not `privileged_headers`: this std version checks them but never sends them.
        const headers = try std.mem.concat(arena, Header, &.{ outgoing.headers, auth });
        out.* = try client.request(outgoing.method, try std.Uri.parse(url), .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                // We pass the body on as it comes. Ask for it uncompressed.
                .accept_encoding = .{ .override = "identity" },
                .content_type = if (outgoing.body != null) .{ .override = "application/json" } else .default,
                .user_agent = if (outgoing.user_agent) |ua| .{ .override = ua } else .default,
            },
            .extra_headers = headers,
        });
        errdefer out.deinit();

        if (outgoing.body) |body| {
            out.transfer_encoding = .{ .content_length = body.len };
            var body_writer = try out.sendBodyUnflushed(&.{});
            try body_writer.writer.writeAll(body);
            try body_writer.end();
            try out.connection.?.flush();
        } else {
            try out.sendBodiless();
        }

        const response = try out.receiveHead(redirect_buffer);
        if (!endsWithEmptyLine(response.head.bytes)) return error.BadResponseHead;
        if (response.head.status.class() != .redirect) return response;
        const location = response.head.location orelse return response;

        const next_url = try resolveLocation(arena, url, location);
        // Never hand credentials to a site the user did not configure.
        if (!sameSite(url, next_url)) auth = &.{};
        url = next_url;
        out.deinit();
    }
    // The client must not get the last redirect: it would follow it with its own headers.
    return error.TooManyRedirects;
}

/// The URL a redirect points to. `location` can be a full URL or a path.
fn resolveLocation(arena: Allocator, base_url: []const u8, location: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, location, "http://") or std.mem.startsWith(u8, location, "https://")) {
        return arena.dupe(u8, location);
    }
    const origin = originOf(base_url) orelse return error.BadRedirect;
    const slash = if (std.mem.startsWith(u8, location, "/")) "" else "/";
    return arena.print("{s}{s}{s}", .{ origin, slash, location });
}

/// "https://host:port" from a URL.
fn originOf(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.find(u8, url, "://") orelse return null;
    const host_start = scheme_end + "://".len;
    const host_end = std.mem.findScalarPos(u8, url, host_start, '/') orelse url.len;
    return url[0..host_end];
}

/// True when a redirect stays on the same host and does not drop HTTPS.
fn sameSite(from_url: []const u8, to_url: []const u8) bool {
    const from = std.Uri.parse(from_url) catch return false;
    const to = std.Uri.parse(to_url) catch return false;
    const from_host = hostText(from) orelse return false;
    const to_host = hostText(to) orelse return false;
    if (!std.ascii.eqlIgnoreCase(from_host, to_host)) return false;

    const downgrade = std.ascii.eqlIgnoreCase(from.scheme, "https") and
        !std.ascii.eqlIgnoreCase(to.scheme, "https");
    return !downgrade;
}

/// The host of a parsed URL, as written.
pub fn hostText(uri: std.Uri) ?[]const u8 {
    return switch (uri.host orelse return null) {
        .raw, .percent_encoded => |text| text,
    };
}

/// Ask a provider which models it has: `GET {base_url}/models`.
/// Works with the list shape both OpenAI and Anthropic use: `{"data":[{"id":"..."}]}`.
/// The ids live in `arena`.
pub fn fetchModelIds(
    client: *std.http.Client,
    arena: Allocator,
    base_url: []const u8,
    api_key: ?[]const u8,
) ![]const []const u8 {
    const key = api_key orelse "";
    const auth: []const Header = if (key.len > 0)
        try arena.dupe(Header, &.{.{ .name = "authorization", .value = try arena.print("Bearer {s}", .{key}) }})
    else
        &.{};

    var request: std.http.Client.Request = undefined;
    var response = try send(client, arena, &request, .{
        .method = .GET,
        .url = try arena.print("{s}/models", .{std.mem.trimEnd(u8, base_url, "/")}),
        .auth = auth,
    });
    defer request.deinit();
    if (response.head.status != .ok) return error.ProviderError;

    var transfer_buffer: [4096]u8 = undefined;
    const body = try response.reader(&transfer_buffer).allocRemaining(arena, .limited(max_models_response));

    const parsed = try jsonw.parse(arena, body);
    if (parsed != .object) return error.InvalidResponse;
    const models = jsonw.getArray(&parsed.object, "data") orelse return error.InvalidResponse;

    var ids: std.ArrayList([]const u8) = .empty;
    for (models) |model| {
        if (model != .object) continue;
        if (jsonw.getStr(&model.object, "id")) |id| try ids.append(arena, id);
    }
    return ids.items;
}

test pathOf {
    try std.testing.expectEqualStrings("/v1/messages", pathOf("/v1/messages?beta=true"));
    try std.testing.expectEqualStrings("/v1/messages", pathOf("/v1/messages"));
}

test queryOf {
    try std.testing.expectEqualStrings("beta=true", queryOf("/v1/messages?beta=true"));
    try std.testing.expectEqualStrings("", queryOf("/v1/messages"));
}

test endsWithEmptyLine {
    try std.testing.expect(endsWithEmptyLine("GET / HTTP/1.1\r\nHost: a\r\n\r\n"));
    // std takes these for a complete head too. Its header reader would crash on them.
    try std.testing.expect(!endsWithEmptyLine("GET / HTTP/1.1\r\nA\r\n"));
    try std.testing.expect(!endsWithEmptyLine("GET / HTTP/1.1\n\n"));
}

test resolveLocation {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "https://other.example/v1/x",
        try resolveLocation(arena, "http://a.example/v1/x", "https://other.example/v1/x"),
    );
    try std.testing.expectEqualStrings(
        "http://a.example:8080/new",
        try resolveLocation(arena, "http://a.example:8080/v1/x", "/new"),
    );
    try std.testing.expectEqualStrings(
        "http://a.example/new",
        try resolveLocation(arena, "http://a.example", "new"),
    );
    try std.testing.expectError(error.BadRedirect, resolveLocation(arena, "not a url", "/new"));
}

test sameSite {
    // The usual case: plain HTTP is upgraded to HTTPS on the same host.
    try std.testing.expect(sameSite("http://gw.example/v1", "https://gw.example/v1"));
    try std.testing.expect(sameSite("https://gw.example/v1", "https://GW.example:8443/v2"));
    // Another host must not get the credentials.
    try std.testing.expect(!sameSite("https://gw.example/v1", "https://evil.example/v1"));
    // Nor a downgrade to plain HTTP.
    try std.testing.expect(!sameSite("https://gw.example/v1", "http://gw.example/v1"));
}

test constantTimeEql {
    try std.testing.expect(constantTimeEql("secret", "secret"));
    try std.testing.expect(!constantTimeEql("secret", "secreT"));
    try std.testing.expect(!constantTimeEql("secret", "secret1"));
}
