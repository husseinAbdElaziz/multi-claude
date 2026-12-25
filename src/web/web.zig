//! `mcc ui`: a small local web page to edit provider settings.
//!
//! The page is built into the binary. The server listens on 127.0.0.1 only.
//! It reads and writes API keys, so every request is checked:
//!   - it must be addressed to localhost (see `isLocalHost`)
//!   - API calls must carry the token of this run (see `token_header`).
//!     Only the link we print has it. Another web page does not know it.
//!     (Another user of this machine can see the link in the process list
//!     for as long as the program that opens the browser runs.)
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Context = @import("../shared/context.zig").Context;
const httpx = @import("../shared/httpx.zig");
const proc = @import("../shared/proc.zig");
const profile_mod = @import("../profile/profile.zig");
const provider_mod = @import("../provider/provider.zig");

const Request = httpx.Request;

/// The single page of the UI.
const page = @embedFile("resources/ui.html");

const page_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
    // The page edits API keys. No other site may show it inside a frame
    // and trick the user into clicking in it.
    .{ .name = "x-frame-options", .value = "DENY" },
    .{ .name = "content-security-policy", .value = "frame-ancestors 'none'" },
};

/// The page sends the token of this run in this header.
const token_header = "X-Mcc-Token";

/// A provider config is a few short strings. This is plenty.
const max_body_size = 64 * 1024;

/// What the page gets when no provider is saved: an empty form.
const empty_provider = "{\"api_url\":null,\"api_key\":null,\"model\":null}";
/// The same for a file that cannot be read. The page says so.
const broken_provider = "{\"api_url\":null,\"api_key\":null,\"model\":null,\"broken\":true}";

/// Serve the UI on `port` until the user stops mcc.
pub fn serve(ctx: Context, port: u16) !void {
    const in_use = "port {d} is already in use. Try: mcc ui --port <n>";
    // The OS lets a second server share our port. So ask first if one is there.
    if (httpx.isListening(ctx.io, port)) return ctx.fail(in_use, .{port});
    var server = httpx.listenLocal(ctx.io, port) catch |err| switch (err) {
        error.AddressInUse => return ctx.fail(in_use, .{port}),
        else => return ctx.fail("could not listen on port {d}: {t}", .{ port, err }),
    };
    defer server.deinit(ctx.io);

    // Used for the "Fetch models" button.
    var client = httpx.newClient(ctx.gpa, ctx.io);
    defer client.deinit();

    var raw_token: [16]u8 = undefined;
    ctx.io.randomSecure(&raw_token) catch |err|
        return ctx.fail("could not make a token for the UI ({t})", .{err});
    const token = try ctx.arena.print("{x}", .{&raw_token});

    // The number, not "localhost": that name can also mean another server, on IPv6.
    // The part after "#" stays in the browser. The page sends it back in a header.
    const url = try ctx.arena.print("http://127.0.0.1:{d}/#token={s}", .{ httpx.boundPort(&server), token });
    ctx.log.info("UI server at {s} (Ctrl+C to stop)", .{url});
    openBrowser(ctx, url);

    const web: Web = .{ .ctx = ctx, .client = &client, .token = token };
    try httpx.serve(Web, &web, ctx.io, ctx.gpa, ctx.log, &server);
}

/// Open the UI in the default browser. If that fails, the user can open the URL by hand.
fn openBrowser(ctx: Context, url: []const u8) void {
    const opener = if (builtin.target.os.tag == .macos) "open" else "xdg-open";
    // We do not wait for it. Some openers stay alive as long as the browser does.
    _ = std.process.spawn(ctx.io, .{
        .argv = &.{ opener, url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| {
        ctx.log.warn("could not open a browser ({t}). Open {s} yourself", .{ err, url });
    };
    // The opener is our child. Collect it when it ends.
    // On Linux a start that failed leaves a child behind too.
    proc.collectChildrenInBackground();
}

const Web = struct {
    ctx: Context,
    client: *std.http.Client,
    /// A new random text for every run. See `token_header`.
    token: []const u8,

    /// Handle one request. Called by `httpx.serve`.
    ///
    ///   GET    /                        the page
    ///   GET    /api/profiles            profile names, and whether each has its own provider
    ///   POST   /api/fetch-models        ask a provider for its model list
    ///   GET    /api/provider?name=X     read a provider config
    ///   POST   /api/provider?name=X     save it
    ///   DELETE /api/provider?name=X     remove it
    pub fn handle(self: *const Web, arena: Allocator, request: *Request) !void {
        const method = request.head.method;
        // Reading the body later reuses this memory, so keep our own copy.
        const target = try arena.dupe(u8, request.head.target);
        const path = httpx.pathOf(target);
        const query = httpx.queryOf(target);

        if (!isLocalHost(httpx.header(request, "host"))) {
            return respondError(request, arena, .forbidden, "forbidden");
        }
        if (std.mem.startsWith(u8, path, "/api/") and !self.hasToken(request)) {
            return respondError(request, arena, .forbidden, "this link is not valid any more. Open the link that 'mcc ui' printed");
        }

        if (method == .GET and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html"))) {
            return request.respond(page, .{ .keep_alive = false, .extra_headers = &page_headers });
        }
        if (method == .GET and std.mem.eql(u8, path, "/api/profiles")) {
            return self.getProfiles(arena, request);
        }
        if (method == .POST and std.mem.eql(u8, path, "/api/fetch-models")) {
            return self.fetchModels(arena, request);
        }
        if (std.mem.eql(u8, path, "/api/provider")) {
            const profile = self.profileParam(arena, query) catch |err| switch (err) {
                error.InvalidName => return respondError(request, arena, .bad_request, "invalid profile name"),
                error.UnknownProfile => return respondError(request, arena, .not_found, "unknown profile"),
                else => return err,
            };
            switch (method) {
                .GET => return self.getProvider(arena, request, profile),
                .POST => return self.saveProvider(arena, request, profile),
                .DELETE => return self.deleteProvider(arena, request, profile),
                else => {},
            }
        }

        try request.respond("Not Found", .{
            .status = .not_found,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
    }

    fn hasToken(self: *const Web, request: *const Request) bool {
        const given = httpx.header(request, token_header) orelse return false;
        return httpx.constantTimeEql(given, self.token);
    }

    /// The profile the `name` parameter points at. Null is the global default.
    /// The name ends up in a file path, so it must be a real, valid profile.
    fn profileParam(self: *const Web, arena: Allocator, query: []const u8) !?[]const u8 {
        const name = queryParam(query, "name") orelse return null;
        if (profile_mod.isDefault(name)) return null;
        if (!profile_mod.validateName(name)) return error.InvalidName;

        // The names on disk decide, like for `mcc <name>`. "Work" is not "work", also on a Mac.
        for (try profile_mod.names(self.ctx, arena)) |known| {
            if (std.mem.eql(u8, known, name)) return name;
        }
        return error.UnknownProfile;
    }

    fn getProfiles(self: *const Web, arena: Allocator, request: *Request) !void {
        const Entry = struct { name: []const u8, hasProvider: bool };

        const ctx = self.ctx;
        var entries: std.ArrayList(Entry) = .empty;
        for (try profile_mod.names(ctx, arena)) |name| {
            const own = provider_mod.loadDirect(ctx.io, arena, ctx.paths, name) catch null;
            try entries.append(arena, .{ .name = name, .hasProvider = own != null });
        }
        try httpx.respondJsonValue(request, arena, .ok, entries.items);
    }

    /// The "Fetch models" button: ask the provider in the form which models it has.
    /// The body is a provider config, saved or not.
    fn fetchModels(self: *const Web, arena: Allocator, request: *Request) !void {
        const provider = try readProvider(arena, request) orelse return;
        const url = provider.api_url orelse return respondError(request, arena, .bad_request, "enter the API URL first");

        const base = try provider_mod.modelsBaseUrl(arena, url, provider.api);
        const ids = httpx.fetchModelIds(self.client, arena, base, provider.api_key) catch |err| {
            const message = try arena.print("could not fetch models from the provider ({t})", .{err});
            return respondError(request, arena, .bad_gateway, message);
        };
        try httpx.respondJsonValue(request, arena, .ok, ids);
    }

    fn getProvider(self: *const Web, arena: Allocator, request: *Request, profile: ?[]const u8) !void {
        const ctx = self.ctx;
        const provider = provider_mod.loadDirect(ctx.io, arena, ctx.paths, profile) catch |err| {
            // A broken file: the page shows an empty form and says why.
            // The user can save a good config over it.
            ctx.log.warn("provider config of '{s}' cannot be read ({t})", .{ profile orelse "default", err });
            return httpx.respondJson(request, .ok, broken_provider);
        };
        const body = if (provider) |p| try p.toJson(arena) else empty_provider;
        try httpx.respondJson(request, .ok, body);
    }

    fn saveProvider(self: *const Web, arena: Allocator, request: *Request, profile: ?[]const u8) !void {
        const provider = try readProvider(arena, request) orelse return;
        provider_mod.save(self.ctx.io, arena, self.ctx.paths, profile, provider) catch
            return respondError(request, arena, .internal_server_error, "failed to save");

        try httpx.respondJson(request, .ok, "{\"ok\":true}");
    }

    fn deleteProvider(self: *const Web, arena: Allocator, request: *Request, profile: ?[]const u8) !void {
        provider_mod.delete(self.ctx.io, arena, self.ctx.paths, profile) catch
            return respondError(request, arena, .internal_server_error, "failed to delete");
        try httpx.respondJson(request, .ok, "{\"ok\":true}");
    }
};

/// The provider config in the request body.
/// Null when it is not usable. Then the client already got the reason.
fn readProvider(arena: Allocator, request: *Request) !?provider_mod.Provider {
    const body = try httpx.readBody(request, arena, max_body_size) orelse "";
    if (body.len == 0) {
        try respondError(request, arena, .bad_request, "invalid body");
        return null;
    }
    const provider = provider_mod.Provider.fromJson(arena, body) catch |err| {
        try respondError(request, arena, .bad_request, switch (err) {
            error.UnknownProviderType => "unknown API format",
            error.InvalidProviderConfig => "every value must be text",
            else => "invalid JSON",
        });
        return null;
    };
    if (provider.problem()) |problem| {
        try respondError(request, arena, .bad_request, problem);
        return null;
    }
    return provider;
}

/// Reply with `{"error":"<message>"}`. The page shows the message.
fn respondError(request: *Request, arena: Allocator, status: std.http.Status, message: []const u8) !void {
    try httpx.respondJsonValue(request, arena, status, .{ .@"error" = message });
}

/// True when the request was sent to this machine under a local name.
///
/// A web page elsewhere can point its own domain at 127.0.0.1 and then
/// talk to us as if it were our page (DNS rebinding). Such a request
/// carries that domain in `Host`, so we refuse it.
fn isLocalHost(host_header: ?[]const u8) bool {
    const host = host_header orelse return false;
    // Drop the port: "localhost:8989", "[::1]:8989".
    const name = if (std.mem.startsWith(u8, host, "[")) blk: {
        const end = std.mem.findScalar(u8, host, ']') orelse return false;
        break :blk host[0 .. end + 1];
    } else host[0 .. std.mem.findScalar(u8, host, ':') orelse host.len];

    return std.ascii.eqlIgnoreCase(name, "localhost") or
        std.mem.eql(u8, name, "127.0.0.1") or
        std.mem.eql(u8, name, "[::1]");
}

/// The raw value of `key` in a query string like "a=1&b=2". Not decoded yet.
fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var params = std.mem.tokenizeScalar(u8, query, '&');
    while (params.next()) |param| {
        const eq = std.mem.findScalar(u8, param, '=') orelse continue;
        if (std.mem.eql(u8, param[0..eq], key)) return param[eq + 1 ..];
    }
    return null;
}

test isLocalHost {
    try std.testing.expect(isLocalHost("localhost:8989"));
    try std.testing.expect(isLocalHost("LOCALHOST"));
    try std.testing.expect(isLocalHost("127.0.0.1:8989"));
    try std.testing.expect(isLocalHost("[::1]:8989"));
    // A rebinding attack arrives with the attacker's own domain.
    try std.testing.expect(!isLocalHost("evil.example:8989"));
    try std.testing.expect(!isLocalHost("localhost.evil.example"));
    try std.testing.expect(!isLocalHost(null));
    try std.testing.expect(!isLocalHost("[::1"));
}

test queryParam {
    try std.testing.expectEqualStrings("work", queryParam("name=work&x=1", "name").?);
    try std.testing.expectEqualStrings("", queryParam("name=", "name").?);
    try std.testing.expect(queryParam("x=1", "name") == null);
    try std.testing.expect(queryParam("", "name") == null);
}
