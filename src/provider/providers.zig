//! The proxy's routing table: which provider serves which model.
//! It is built in memory from `provider.json` and never written to disk.
const std = @import("std");
const Allocator = std.mem.Allocator;
const provider_mod = @import("provider.zig");

pub const ProviderType = provider_mod.Api;

/// What one model pattern says about a model id.
const Match = enum {
    no,
    /// It matches, and the id can go upstream as it is.
    as_is,
    /// It matches after a routing prefix, like "anthropic/lmstudio/<pattern>".
    /// Upstream wants the bare pattern.
    strip_prefix,
};

fn matchPattern(pattern: []const u8, model: []const u8) Match {
    if (std.mem.eql(u8, pattern, "*") or std.mem.eql(u8, pattern, model)) return .as_is;

    // "llama*" matches "llama3.2:latest".
    if (std.mem.endsWith(u8, pattern, "*") and
        std.mem.startsWith(u8, model, pattern[0 .. pattern.len - 1])) return .as_is;

    // "qwen" matches "lmstudio/qwen", but not "myqwen": the '/' must be there.
    if (pattern.len < model.len and std.mem.endsWith(u8, model, pattern) and
        model[model.len - pattern.len - 1] == '/') return .strip_prefix;

    return .no;
}

/// One provider and the models it serves.
pub const ProviderEntry = struct {
    /// Shown as the owner in the model list.
    name: []const u8,
    provider_type: ProviderType,
    api_url: []const u8,
    api_key: ?[]const u8,
    /// Model patterns. "*" means any model.
    models: []const []const u8,

    pub fn matchesModel(self: *const ProviderEntry, model: []const u8) bool {
        for (self.models) |pattern| {
            if (matchPattern(pattern, model) != .no) return true;
        }
        return false;
    }

    /// The model id to send upstream for `requested`.
    pub fn resolveModel(self: *const ProviderEntry, requested: []const u8) []const u8 {
        for (self.models) |pattern| {
            // "*" tells us nothing about the name upstream wants. Keep looking.
            if (std.mem.eql(u8, pattern, "*")) continue;
            switch (matchPattern(pattern, requested)) {
                .no => {},
                .as_is => return requested,
                .strip_prefix => return pattern,
            }
        }
        return requested;
    }

    /// True when we should ask the provider itself for its model list.
    pub fn servesAnyModel(self: *const ProviderEntry) bool {
        return self.models.len == 0 or
            (self.models.len == 1 and std.mem.eql(u8, self.models[0], "*"));
    }
};

pub const Config = struct {
    entries: []const ProviderEntry = &.{},

    /// The first provider that serves `model`. Null means the model belongs to Anthropic.
    pub fn findProvider(self: *const Config, model: []const u8) ?*const ProviderEntry {
        for (self.entries) |*entry| {
            // "Any model" does not include Claude's own models. Those stay with Anthropic,
            // unless the user named one as the model of this provider.
            if (entry.servesAnyModel() and std.mem.startsWith(u8, model, "claude-")) continue;
            if (entry.matchesModel(model)) return entry;
        }
        return null;
    }

    /// Build the table for one configured provider.
    /// Without an `api_url` there is nowhere to route to, so the table is empty.
    /// The table borrows the provider's strings. Use an arena for both.
    pub fn fromProvider(arena: Allocator, provider: provider_mod.Provider) !Config {
        const api_url = provider.api_url orelse return .{};

        // No model set: this provider takes every model that is not a Claude model (see `findProvider`).
        const models = try arena.alloc([]const u8, 1);
        models[0] = provider.model orelse "*";

        const entries = try arena.alloc(ProviderEntry, 1);
        entries[0] = .{
            .name = "provider",
            .provider_type = provider.api,
            .api_url = api_url,
            .api_key = provider.api_key,
            .models = models,
        };
        return .{ .entries = entries };
    }
};

fn testEntry(models: []const []const u8) ProviderEntry {
    return .{ .name = "p", .provider_type = .openai_compat, .api_url = "http://x/v1", .api_key = null, .models = models };
}

test "matchesModel: exact, wildcard, glob, prefix boundary, no match" {
    const t = std.testing;

    const exact = testEntry(&.{"cyankiwi/Qwen3.6-27B-AWQ-INT4"});
    try t.expect(exact.matchesModel("cyankiwi/Qwen3.6-27B-AWQ-INT4"));
    try t.expect(exact.matchesModel("anthropic/lmstudio/cyankiwi/Qwen3.6-27B-AWQ-INT4"));
    try t.expect(!exact.matchesModel("claude-sonnet-4-6"));

    try t.expect(testEntry(&.{"*"}).matchesModel("anything"));
    try t.expect(testEntry(&.{"llama*"}).matchesModel("llama3.2:latest"));

    // A plain substring without the '/' must not match.
    try t.expect(!testEntry(&.{"bar"}).matchesModel("foobar"));
    try t.expect(!testEntry(&.{}).matchesModel("anything"));
}

test "resolveModel: strips the prefix, keeps exact, glob and wildcard" {
    const t = std.testing;

    const exact = testEntry(&.{"cyankiwi/Qwen3.6-27B-AWQ-INT4"});
    try t.expectEqualStrings("cyankiwi/Qwen3.6-27B-AWQ-INT4", exact.resolveModel("anthropic/lmstudio/cyankiwi/Qwen3.6-27B-AWQ-INT4"));
    try t.expectEqualStrings("cyankiwi/Qwen3.6-27B-AWQ-INT4", exact.resolveModel("cyankiwi/Qwen3.6-27B-AWQ-INT4"));

    try t.expectEqualStrings("anthropic/foo", testEntry(&.{"*"}).resolveModel("anthropic/foo"));
    try t.expectEqualStrings("llama3.2:latest", testEntry(&.{"llama*"}).resolveModel("llama3.2:latest"));

    // "*" first must not hide the more exact pattern after it.
    try t.expectEqualStrings("qwen", testEntry(&.{ "*", "qwen" }).resolveModel("lmstudio/qwen"));
}

test "fromProvider: no url means no routes, no model means any model" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const none = try Config.fromProvider(arena, .{ .model = "x" });
    try std.testing.expectEqual(@as(usize, 0), none.entries.len);

    const any = try Config.fromProvider(arena, .{ .api_url = "http://x/v1", .api = .openai_compat });
    try std.testing.expect(any.entries[0].servesAnyModel());
    try std.testing.expect(any.findProvider("gpt-4o") != null);
    // "Any model" leaves Claude's own models with Anthropic.
    try std.testing.expect(any.findProvider("claude-sonnet-4-6") == null);

    const one = try Config.fromProvider(arena, .{ .api_url = "http://x/v1", .model = "qwen" });
    try std.testing.expect(one.findProvider("qwen") != null);
    try std.testing.expect(one.findProvider("other") == null);
    try std.testing.expectEqual(ProviderType.anthropic_compat, one.entries[0].provider_type);

    // A gateway that serves a Claude model: the user named it, so it goes there.
    const gateway = try Config.fromProvider(arena, .{ .api_url = "http://x", .model = "claude-sonnet-4-6" });
    try std.testing.expect(gateway.findProvider("claude-sonnet-4-6") != null);
    try std.testing.expect(gateway.findProvider("claude-haiku-4-5") == null);
}
