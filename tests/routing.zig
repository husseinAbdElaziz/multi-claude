const std = @import("std");
const Src = @import("src");
const providers = Src.providers;
const proxy = Src.proxy;

const t = std.testing;

test "routing: prefixed model resolves to configured bare id" {
    const entry: providers.ProviderEntry = .{
        .name = "p",
        .provider_type = .openai_compat,
        .api_url = "http://x/v1",
        .api_key = null,
        .models = &.{"cyankiwi/Qwen3.6-27B-AWQ-INT4"},
    };
    try t.expect(entry.matchesModel("anthropic/lmstudio/cyankiwi/Qwen3.6-27B-AWQ-INT4"));
    try t.expectEqualStrings(
        "cyankiwi/Qwen3.6-27B-AWQ-INT4",
        entry.resolveModel("anthropic/lmstudio/cyankiwi/Qwen3.6-27B-AWQ-INT4"),
    );
}

test "routing: the table of one provider serves its model and nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();

    const table = try providers.Config.fromProvider(arena_state.allocator(), .{
        .api_url = "http://localhost:1234/v1",
        .api_key = "lm-studio",
        .model = "qwen",
        .api = .openai_compat,
    });

    const entry = table.findProvider("lmstudio/qwen").?;
    try t.expectEqual(providers.ProviderType.openai_compat, entry.provider_type);
    try t.expectEqualStrings("lm-studio", entry.api_key.?);
    try t.expect(table.findProvider("gpt-4o") == null);
}

test "routing: bodyWithModel rewrites model, preserves messages" {
    const alloc = t.allocator;
    const body =
        \\{"model":"anthropic/lmstudio/cyankiwi/Qwen3.6-27B-AWQ-INT4","messages":[{"role":"user","content":"hi"}],"max_tokens":5}
    ;
    const out = try proxy.bodyWithModel(alloc, body, "cyankiwi/Qwen3.6-27B-AWQ-INT4");
    defer alloc.free(out);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();
    try t.expect(parsed.value == .object);
    try t.expectEqualStrings("cyankiwi/Qwen3.6-27B-AWQ-INT4", parsed.value.object.get("model").?.string);
    const messages = parsed.value.object.get("messages").?;
    try t.expect(messages == .array);
    try t.expectEqual(@as(usize, 1), messages.array.items.len);
}

test "routing: bodyWithModel rejects a body that is not an object" {
    try t.expectError(error.InvalidRequest, proxy.bodyWithModel(t.allocator, "[1,2]", "x"));
}

test "routing: bodyWithModel refuses very deep nesting, and does not crash on it" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(t.allocator);
    try body.appendSlice(t.allocator, "{\"model\":\"a/b\",\"x\":");
    try body.appendNTimes(t.allocator, '[', 400);
    try body.appendNTimes(t.allocator, ']', 400);
    try body.append(t.allocator, '}');
    // Writing such a body out again used to crash the proxy.
    try t.expectError(error.TooDeep, proxy.bodyWithModel(t.allocator, body.items, "b"));
}
