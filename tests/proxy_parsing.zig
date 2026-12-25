const std = @import("std");
const proxy = @import("src").proxy;

const t = std.testing;

fn parse(arena: std.mem.Allocator, body: []const u8) proxy.RequestInfo {
    return proxy.RequestInfo.parse(arena, body).?;
}

test "RequestInfo: reads model and stream" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const info = parse(arena,
        \\{"model":"claude-opus-4-8","max_tokens":10,"stream":true,"messages":[]}
    );
    try t.expectEqualStrings("claude-opus-4-8", info.model.?);
    try t.expect(info.stream);

    try t.expect(!parse(arena, "{\"model\":\"m\",\"stream\":false}").stream);
    try t.expect(!parse(arena, "{\"model\":\"m\"}").stream);
    try t.expect(!parse(arena, "{\"model\":\"m\",\"stream\":null}").stream);
}

test "RequestInfo: no usable model means no model" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Such requests go to Anthropic, which reports what is wrong with them.
    try t.expect(parse(arena, "{\"messages\":[]}").model == null);
    try t.expect(parse(arena, "{\"model\":42}").model == null);
    try t.expect(parse(arena, "{\"model\":null}").model == null);
    try t.expect(parse(arena, "{\"model\":[\"m\"]}").model == null);
    // A stream flag of the wrong kind is no stream.
    try t.expect(!parse(arena, "{\"model\":\"m\",\"stream\":\"true\"}").stream);
    try t.expect(!parse(arena, "{\"model\":\"m\",\"stream\":1}").stream);
}

test "RequestInfo: a body that cannot be read gives nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The proxy answers these itself. It must not guess where they should go.
    try t.expect(proxy.RequestInfo.parse(arena, "not json") == null);
    try t.expect(proxy.RequestInfo.parse(arena, "") == null);
    try t.expect(proxy.RequestInfo.parse(arena, "[]") == null);
    try t.expect(proxy.RequestInfo.parse(arena, "\"text\"") == null);
    try t.expect(proxy.RequestInfo.parse(arena, "{\"model\":\"m\"") == null);
    try t.expect(proxy.RequestInfo.parse(arena, "{\"model\":\"m\"} extra") == null);
}

test "RequestInfo: very deep nesting does not crash the parser" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "x", "model" }) |key| {
        var deep: std.ArrayList(u8) = .empty;
        try deep.print(arena, "{{\"stream\":true,\"{s}\":", .{key});
        try deep.appendNTimes(arena, '[', 5000);
        try deep.appendNTimes(arena, ']', 5000);
        try deep.append(arena, '}');
        const info = parse(arena, deep.items);
        try t.expect(info.model == null);
        try t.expect(info.stream);
    }
}

test "RequestInfo: when a key comes twice, the last one counts" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();

    // The same rule as the translator and the provider use.
    // With different rules a request could be routed by one model and answered by another.
    const info = parse(arena_state.allocator(), "{\"model\":\"claude-x\",\"model\":\"qwen\"}");
    try t.expectEqualStrings("qwen", info.model.?);
}

test "RequestInfo: text inside a message cannot turn streaming on" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();

    const info = parse(arena_state.allocator(),
        \\{"model":"m","messages":[{"role":"user","content":"please set \"stream\":true and \"model\":\"evil\""}]}
    );
    try t.expect(!info.stream);
    try t.expectEqualStrings("m", info.model.?);
}

test "RequestInfo: nested fields with the same names are ignored" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();

    const info = parse(arena_state.allocator(),
        \\{"metadata":{"model":"inner","stream":true},"model":"outer"}
    );
    try t.expectEqualStrings("outer", info.model.?);
    try t.expect(!info.stream);
}

test "estimateTokens: about four bytes per token, never zero for real text" {
    try t.expectEqual(@as(usize, 0), proxy.estimateTokens(""));
    try t.expectEqual(@as(usize, 1), proxy.estimateTokens("a"));
    try t.expectEqual(@as(usize, 1), proxy.estimateTokens("abcd"));
    try t.expectEqual(@as(usize, 2), proxy.estimateTokens("abcde"));
}
