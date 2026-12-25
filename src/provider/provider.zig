//! A custom model endpoint, stored as `provider.json`.
//! There is one global file, and each profile can have its own.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fsx = @import("../shared/fsx.zig");
const jsonw = @import("../shared/jsonw.zig");
const Paths = @import("../shared/config.zig").Paths;

/// Which API the endpoint speaks.
pub const Api = enum {
    /// Anthropic Messages API. Requests are forwarded as they are.
    anthropic_compat,
    /// OpenAI Chat Completions API (Ollama, LM Studio, OpenAI, ...).
    /// The proxy translates requests and answers.
    openai_compat,
};

pub const Provider = struct {
    /// Base URL, like "https://openrouter.ai/api" or "http://localhost:1234/v1".
    api_url: ?[]const u8 = null,
    /// Null for local servers that need no key.
    api_key: ?[]const u8 = null,
    /// The model to use. Given to claude as `--model`.
    model: ?[]const u8 = null,
    api: Api = .anthropic_compat,

    /// Frees the strings. Not needed when they came from an arena.
    pub fn deinit(self: Provider, allocator: Allocator) void {
        if (self.api_url) |s| allocator.free(s);
        if (self.api_key) |s| allocator.free(s);
        if (self.model) |s| allocator.free(s);
    }

    /// True when nothing is set. Such a provider means "use the default".
    pub fn isEmpty(self: Provider) bool {
        return self.api_url == null and self.api_key == null and self.model == null;
    }

    /// What is wrong with the values, in words for the user. Null when they are fine.
    pub fn problem(self: Provider) ?[]const u8 {
        // The URL and the key end up in an HTTP request. A line break there would break it.
        for ([_]?[]const u8{ self.api_url, self.api_key, self.model }) |value| {
            if (hasControlChar(value orelse "")) return "a value holds a line break or another control character";
        }

        const url = self.api_url orelse return null;
        // "localhost:1234/v1" parses too: with "localhost" as the scheme.
        const uri = std.Uri.parse(url) catch return "the API URL is not a valid URL";
        // Small letters only: the HTTP client does not know "HTTP://".
        const is_http = std.mem.eql(u8, uri.scheme, "http") or std.mem.eql(u8, uri.scheme, "https");
        if (!is_http) return "the API URL must start with http:// or https://";
        const host = switch (uri.host orelse return "the API URL has no host") {
            .raw, .percent_encoded => |text| text,
        };
        if (host.len == 0) return "the API URL has no host";
        return null;
    }

    pub fn toJson(self: Provider, allocator: Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(allocator, .{
            .api_url = self.api_url,
            .api_key = self.api_key,
            .model = self.model,
            .type = @tagName(self.api),
        }, .{ .whitespace = .indent_2 });
    }

    /// Missing fields keep their defaults and unknown fields are ignored.
    /// An empty string counts as "not set".
    /// A value that is not text is an error: dropping it quietly would lose what the user wrote.
    /// A `type` we do not know is an error: guessing would send requests in the wrong format.
    pub fn fromJson(allocator: Allocator, data: []const u8) !Provider {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, data, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidProviderConfig;
        const obj = &parsed.value.object;

        var provider: Provider = .{};
        errdefer provider.deinit(allocator);

        provider.api_url = try dupeField(allocator, obj, "api_url");
        provider.api_key = try dupeField(allocator, obj, "api_key");
        provider.model = try dupeField(allocator, obj, "model");
        if (try textField(obj, "type")) |name| {
            provider.api = std.meta.stringToEnum(Api, name) orelse return error.UnknownProviderType;
        }
        return provider;
    }

    fn dupeField(allocator: Allocator, obj: *const std.json.ObjectMap, key: []const u8) !?[]const u8 {
        const value = try textField(obj, key) orelse return null;
        return try allocator.dupe(u8, value);
    }

    /// The trimmed text of a field. Null when it is missing, null or empty.
    fn textField(obj: *const std.json.ObjectMap, key: []const u8) !?[]const u8 {
        const raw = switch (obj.get(key) orelse return null) {
            .null => return null,
            .string => |text| text,
            else => return error.InvalidProviderConfig,
        };
        const value = std.mem.trim(u8, raw, " \t\r\n");
        return if (value.len > 0) value else null;
    }
};

fn hasControlChar(text: []const u8) bool {
    for (text) |byte| {
        if (std.ascii.isControl(byte)) return true;
    }
    return false;
}

/// Where a provider lists its models: the result plus "/models".
/// An OpenAI-style URL already ends with the version, like ".../v1".
/// An Anthropic-style URL does not.
pub fn modelsBaseUrl(arena: Allocator, api_url: []const u8, api: Api) ![]const u8 {
    const base = std.mem.trimEnd(u8, api_url, "/");
    return switch (api) {
        .anthropic_compat => arena.print("{s}/v1", .{base}),
        .openai_compat => arena.dupe(u8, base),
    };
}

/// The provider a profile really uses: its own file, or else the global one.
/// `profile == null` is the default profile. It only has the global file.
pub fn load(io: Io, allocator: Allocator, paths: Paths, profile: ?[]const u8) !?Provider {
    if (profile) |name| {
        if (try loadDirect(io, allocator, paths, name)) |own| return own;
    }
    return loadDirect(io, allocator, paths, null);
}

/// Only the file of this profile (or the global file for null). No fallback.
/// A missing file and an empty provider both give null.
pub fn loadDirect(io: Io, allocator: Allocator, paths: Paths, profile: ?[]const u8) !?Provider {
    const path = try paths.providerPath(allocator, profile);
    defer allocator.free(path);

    const data = fsx.readFile(io, allocator, path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(data);

    const provider = try Provider.fromJson(allocator, data);
    if (provider.isEmpty()) {
        provider.deinit(allocator);
        return null;
    }
    return provider;
}

/// Saving an empty provider removes the file, so the profile uses the default again.
pub fn save(io: Io, allocator: Allocator, paths: Paths, profile: ?[]const u8, provider: Provider) !void {
    if (provider.isEmpty()) return delete(io, allocator, paths, profile);

    const path = try paths.providerPath(allocator, profile);
    defer allocator.free(path);
    const json = try provider.toJson(allocator);
    defer allocator.free(json);
    try fsx.atomicWrite(io, path, json);
}

/// A missing file is fine.
pub fn delete(io: Io, allocator: Allocator, paths: Paths, profile: ?[]const u8) !void {
    const path = try paths.providerPath(allocator, profile);
    defer allocator.free(path);
    try fsx.remove(io, path);
}

test "fromJson: empty strings fall back to defaults" {
    const provider = try Provider.fromJson(std.testing.allocator,
        \\{"api_url": "  ", "api_key": "", "model": null, "type": ""}
    );
    defer provider.deinit(std.testing.allocator);
    try std.testing.expect(provider.isEmpty());
    try std.testing.expectEqual(Api.anthropic_compat, provider.api);
}

test "fromJson: a type we do not know is an error" {
    // A typo here must not quietly send OpenAI traffic in Anthropic's format.
    try std.testing.expectError(error.UnknownProviderType, Provider.fromJson(std.testing.allocator,
        \\{"api_url": "http://localhost:1234/v1", "type": "openai"}
    ));
}

test "fromJson: a value that is not text is an error" {
    const t = std.testing;
    // A key written as a number must not be dropped without a word.
    for ([_][]const u8{
        \\{"api_url": "http://localhost:1234/v1", "api_key": 12345}
        ,
        \\{"api_url": 5}
        ,
        \\{"model": {}}
        ,
        \\{"api_url": "http://localhost:1234/v1", "type": 5}
    }) |json| {
        try t.expectError(error.InvalidProviderConfig, Provider.fromJson(t.allocator, json));
    }
}

test "problem: no control characters in any value" {
    const t = std.testing;
    try t.expect((Provider{ .api_url = "http://localhost:1234/v1", .api_key = "key\r\nX-Evil: 1" }).problem() != null);
    try t.expect((Provider{ .api_url = "http://localhost:1234/v1\nHost: evil" }).problem() != null);
    try t.expect((Provider{ .model = "qwen\x00" }).problem() != null);
    try t.expect((Provider{ .api_url = "http://localhost:1234/v1", .api_key = "key with space" }).problem() == null);
}

test modelsBaseUrl {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "http://localhost:1234/v1",
        try modelsBaseUrl(arena, "http://localhost:1234/v1/", .openai_compat),
    );
    try std.testing.expectEqualStrings(
        "https://openrouter.ai/api/v1",
        try modelsBaseUrl(arena, "https://openrouter.ai/api", .anthropic_compat),
    );
}

test "problem: the API URL needs http or https, and a host" {
    const t = std.testing;
    const ok: Provider = .{ .api_url = "http://localhost:1234/v1" };
    try t.expect(ok.problem() == null);
    try t.expect((Provider{ .api_url = "https://openrouter.ai/api" }).problem() == null);
    try t.expect((Provider{ .model = "only-a-model" }).problem() == null);
    // The HTTP client only knows the scheme in small letters.
    try t.expect((Provider{ .api_url = "HTTPS://openrouter.ai/api" }).problem() != null);

    // The most likely mistake: the scheme is missing.
    try t.expect((Provider{ .api_url = "localhost:1234/v1" }).problem() != null);
    try t.expect((Provider{ .api_url = "ftp://example.com" }).problem() != null);
    try t.expect((Provider{ .api_url = "http://" }).problem() != null);
    try t.expect((Provider{ .api_url = "not a url" }).problem() != null);
}

test "toJson and fromJson round trip" {
    const gpa = std.testing.allocator;
    const original: Provider = .{
        .api_url = "http://localhost:1234/v1",
        .api_key = "key with \"quotes\"",
        .model = "qwen",
        .api = .openai_compat,
    };
    const json = try original.toJson(gpa);
    defer gpa.free(json);

    const loaded = try Provider.fromJson(gpa, json);
    defer loaded.deinit(gpa);
    try std.testing.expectEqualStrings(original.api_url.?, loaded.api_url.?);
    try std.testing.expectEqualStrings(original.api_key.?, loaded.api_key.?);
    try std.testing.expectEqualStrings(original.model.?, loaded.model.?);
    try std.testing.expectEqual(Api.openai_compat, loaded.api);
}

test "fromJson: rejects JSON that is not an object" {
    try std.testing.expectError(error.InvalidProviderConfig, Provider.fromJson(std.testing.allocator, "[]"));
}
