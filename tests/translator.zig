//! Tests for the Anthropic <-> OpenAI translation.
const std = @import("std");
const translator = @import("src").translator;

const t = std.testing;
const Value = std.json.Value;

/// Parse JSON for a test. The arena owns the result.
fn parse(arena: std.mem.Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{});
}

/// Translate an Anthropic request and parse the OpenAI request that comes out.
fn toOpenAI(arena: std.mem.Allocator, request: []const u8) !Value {
    return parse(arena, try translator.anthropicToOpenAI(arena, request, .{}));
}

/// Translate an OpenAI answer and parse the Anthropic answer that comes out.
fn toAnthropic(arena: std.mem.Allocator, response: []const u8) !Value {
    return parse(arena, try translator.openAIToAnthropic(arena, response, "claude-test", unique));
}

/// Stands for the random text the proxy makes for every request.
const unique = "u1";

fn str(value: Value, key: []const u8) []const u8 {
    return value.object.get(key).?.string;
}

fn items(value: Value, key: []const u8) []Value {
    return value.object.get(key).?.array.items;
}

// ─── Request ─────────────────────────────────────────────────────────────────

test "request: system prompt becomes the first message" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toOpenAI(arena,
        \\{"model":"qwen","max_tokens":256,"temperature":0.5,"stream":false,
        \\ "system":"be brief",
        \\ "messages":[{"role":"user","content":"hi"}]}
    );
    try t.expectEqualStrings("qwen", str(out, "model"));
    try t.expectEqual(@as(i64, 256), out.object.get("max_tokens").?.integer);
    try t.expectEqual(@as(f64, 0.5), out.object.get("temperature").?.float);
    try t.expect(!out.object.get("stream").?.bool);
    try t.expect(out.object.get("stream_options") == null);
    try t.expect(out.object.get("tools") == null);

    const messages = items(out, "messages");
    try t.expectEqual(@as(usize, 2), messages.len);
    try t.expectEqualStrings("system", str(messages[0], "role"));
    try t.expectEqualStrings("be brief", str(messages[0], "content"));
    try t.expectEqualStrings("user", str(messages[1], "role"));
    try t.expectEqualStrings("hi", str(messages[1], "content"));
}

test "request: every text block is kept, not only the first" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Claude Code puts reminders in the first blocks and the real prompt in the last.
    const out = try toOpenAI(arena,
        \\{"model":"m","max_tokens":1,
        \\ "system":[{"type":"text","text":"part one"},{"type":"text","text":"part two"}],
        \\ "messages":[{"role":"user","content":[
        \\   {"type":"text","text":"<reminder>"},
        \\   {"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAAA"}},
        \\   {"type":"text","text":"the real question"}]}]}
    );
    const messages = items(out, "messages");
    try t.expectEqual(@as(usize, 2), messages.len);
    try t.expectEqualStrings("part one\n\npart two", str(messages[0], "content"));
    // The image cannot be sent. A note takes its place.
    try t.expectEqualStrings(
        "<reminder>\n\n" ++ translator.image_note ++ "\n\nthe real question",
        str(messages[1], "content"),
    );
}

test "request: a turn with only an image does not vanish" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toOpenAI(arena,
        \\{"model":"m","max_tokens":1,"messages":[
        \\ {"role":"user","content":"look at this"},
        \\ {"role":"assistant","content":[{"type":"text","text":"Send it."}]},
        \\ {"role":"user","content":[
        \\   {"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAAA"}}]},
        \\ {"role":"assistant","content":[
        \\   {"type":"tool_use","id":"toolu_1","name":"read","input":{"path":"a.pdf"}}]},
        \\ {"role":"user","content":[
        \\   {"type":"tool_result","tool_use_id":"toolu_1","content":[
        \\     {"type":"document","source":{"type":"base64","media_type":"application/pdf","data":"AAAA"}}]}]},
        \\ {"role":"user","content":[]}]}
    );
    const messages = items(out, "messages");
    try t.expectEqual(@as(usize, 6), messages.len);

    // Without this message two assistant turns would follow each other.
    try t.expectEqualStrings("user", str(messages[2], "role"));
    try t.expectEqualStrings(translator.image_note, str(messages[2], "content"));

    // A tool result that is only a file says so too. And no empty user message is added after it.
    try t.expectEqualStrings("tool", str(messages[4], "role"));
    try t.expectEqualStrings(translator.document_note, str(messages[4], "content"));

    // An empty turn stays a turn.
    try t.expectEqualStrings("user", str(messages[5], "role"));
    try t.expectEqualStrings("", str(messages[5], "content"));
}

test "request: tool calls and their results" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toOpenAI(arena,
        \\{"model":"m","max_tokens":1,"messages":[
        \\ {"role":"user","content":"list the files"},
        \\ {"role":"assistant","content":[
        \\   {"type":"text","text":"Let me look."},
        \\   {"type":"tool_use","id":"toolu_1","name":"ls","input":{"path":"/tmp"}},
        \\   {"type":"tool_use","id":"toolu_2","name":"pwd","input":{}}]},
        \\ {"role":"user","content":[
        \\   {"type":"text","text":"and then stop"},
        \\   {"type":"tool_result","tool_use_id":"toolu_1","content":"a.txt"},
        \\   {"type":"tool_result","tool_use_id":"toolu_2","content":[{"type":"text","text":"/home"},{"type":"text","text":"ok"}]}]}]}
    );
    const messages = items(out, "messages");
    try t.expectEqual(@as(usize, 5), messages.len);

    const assistant = messages[1];
    try t.expectEqualStrings("assistant", str(assistant, "role"));
    try t.expectEqualStrings("Let me look.", str(assistant, "content"));
    const calls = items(assistant, "tool_calls");
    try t.expectEqual(@as(usize, 2), calls.len);
    try t.expectEqualStrings("toolu_1", str(calls[0], "id"));
    try t.expectEqualStrings("function", str(calls[0], "type"));
    const function = calls[0].object.get("function").?;
    try t.expectEqualStrings("ls", str(function, "name"));
    // OpenAI wants the arguments as text that holds JSON.
    try t.expectEqualStrings("{\"path\":\"/tmp\"}", str(function, "arguments"));
    try t.expectEqualStrings("{}", str(calls[1].object.get("function").?, "arguments"));

    // Both results come right after the calls, before the user's text.
    try t.expectEqualStrings("tool", str(messages[2], "role"));
    try t.expectEqualStrings("toolu_1", str(messages[2], "tool_call_id"));
    try t.expectEqualStrings("a.txt", str(messages[2], "content"));
    try t.expectEqualStrings("tool", str(messages[3], "role"));
    try t.expectEqualStrings("toolu_2", str(messages[3], "tool_call_id"));
    try t.expectEqualStrings("/home\nok", str(messages[3], "content"));
    try t.expectEqualStrings("user", str(messages[4], "role"));
    try t.expectEqualStrings("and then stop", str(messages[4], "content"));
}

test "request: an assistant turn without text" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toOpenAI(arena,
        \\{"model":"m","max_tokens":1,"messages":[
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"ls","input":{}}]},
        \\ {"role":"assistant","content":[{"type":"thinking","thinking":"hm","signature":"x"}]},
        \\ {"role":"assistant","content":"plain text"}]}
    );
    const messages = items(out, "messages");
    try t.expectEqual(@as(usize, 3), messages.len);
    // Only tool calls: no text is allowed.
    try t.expect(messages[0].object.get("content").? == .null);
    try t.expectEqual(@as(usize, 1), items(messages[0], "tool_calls").len);
    // Nothing we can send: an empty text keeps the message valid.
    try t.expectEqualStrings("", str(messages[1], "content"));
    try t.expect(messages[1].object.get("tool_calls") == null);
    try t.expectEqualStrings("plain text", str(messages[2], "content"));
}

test "request: tools and tool choice" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toOpenAI(arena,
        \\{"model":"m","max_tokens":1,"messages":[],
        \\ "tools":[
        \\   {"name":"ls","description":"List files","input_schema":{"type":"object","properties":{"path":{"type":"string"}}}},
        \\   {"type":"web_search_20250305","name":"web_search","max_uses":5},
        \\   {"type":"custom","name":"pwd","input_schema":{"type":"object"}}],
        \\ "tool_choice":{"type":"tool","name":"ls"}}
    );
    const tools = items(out, "tools");
    // The web search tool runs at Anthropic. Another provider cannot run it.
    try t.expectEqual(@as(usize, 2), tools.len);
    try t.expectEqualStrings("function", str(tools[0], "type"));
    const function = tools[0].object.get("function").?;
    try t.expectEqualStrings("ls", str(function, "name"));
    try t.expectEqualStrings("List files", str(function, "description"));
    try t.expectEqualStrings("object", str(function.object.get("parameters").?, "type"));
    try t.expectEqualStrings("pwd", str(tools[1].object.get("function").?, "name"));

    const choice = out.object.get("tool_choice").?;
    try t.expectEqualStrings("function", str(choice, "type"));
    try t.expectEqualStrings("ls", str(choice.object.get("function").?, "name"));
}

test "request: tool choice words" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_][2][]const u8{ .{ "auto", "auto" }, .{ "any", "required" }, .{ "none", "none" } };
    for (cases) |case| {
        const request = try arena.print(
            \\{{"model":"m","messages":[],"tools":[{{"name":"ls","input_schema":{{}}}}],"tool_choice":{{"type":"{s}"}}}}
        , .{case[0]});
        const out = try toOpenAI(arena, request);
        try t.expectEqualStrings(case[1], str(out, "tool_choice"));
    }
}

test "request: no usable tool means no tools field at all" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // OpenAI rejects an empty tools list, and a tool choice without tools.
    const out = try toOpenAI(arena,
        \\{"model":"m","messages":[],
        \\ "tools":[{"type":"web_search_20250305","name":"web_search"}],
        \\ "tool_choice":{"type":"auto"}}
    );
    try t.expect(out.object.get("tools") == null);
    try t.expect(out.object.get("tool_choice") == null);
}

test "request: streaming asks the provider for token counts" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toOpenAI(arena,
        \\{"model":"m","messages":[],"stream":true,"stop_sequences":["END"],"top_p":1}
    );
    try t.expect(out.object.get("stream").?.bool);
    try t.expect(out.object.get("stream_options").?.object.get("include_usage").?.bool);
    try t.expectEqualStrings("END", items(out, "stop")[0].string);
    try t.expectEqual(@as(i64, 1), out.object.get("top_p").?.integer);
}

test "request: a body that is not a JSON object is refused" {
    try t.expectError(error.InvalidRequest, translator.anthropicToOpenAI(t.allocator, "[]", .{}));
    try t.expect(std.meta.isError(translator.anthropicToOpenAI(t.allocator, "{ nope", .{})));
}

test "request: a system note between the messages is kept as user text" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Claude Code can put such notes in the middle of the talk.
    const out = try toOpenAI(arena,
        \\{"model":"m","system":"be brief","messages":[
        \\  {"role":"user","content":"hi"},
        \\  {"role":"system","content":"the user changed the folder"},
        \\  {"role":"system","content":[{"type":"text","text":"part one"},{"type":"text","text":"part two"}]},
        \\  {"role":"system","content":""},
        \\  {"role":"assistant","content":"ok"}]}
    );
    const messages = items(out, "messages");
    try t.expectEqual(@as(usize, 5), messages.len);
    try t.expectEqualStrings("system", str(messages[0], "role"));
    try t.expectEqualStrings("user", str(messages[1], "role"));
    // Only the first message may be "system" for many models.
    try t.expectEqualStrings("user", str(messages[2], "role"));
    try t.expectEqualStrings("the user changed the folder", str(messages[2], "content"));
    try t.expectEqualStrings("user", str(messages[3], "role"));
    try t.expectEqualStrings("part one\n\npart two", str(messages[3], "content"));
    try t.expectEqualStrings("assistant", str(messages[4], "role"));
}

test "request: OpenAI itself gets the new name of the token limit" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request =
        \\{"model":"gpt","max_tokens":64,"messages":[]}
    ;
    const out = try parse(arena, try translator.anthropicToOpenAI(arena, request, .{ .max_completion_tokens = true }));
    try t.expectEqual(@as(i64, 64), out.object.get("max_completion_tokens").?.integer);
    try t.expect(out.object.get("max_tokens") == null);

    // Everyone else keeps the old name.
    const other = try toOpenAI(arena, request);
    try t.expectEqual(@as(i64, 64), other.object.get("max_tokens").?.integer);
    try t.expect(other.object.get("max_completion_tokens") == null);
}

test "request: when a key comes twice, the last one counts" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();

    const out = try toOpenAI(arena_state.allocator(),
        \\{"model":"first","model":"second","messages":[]}
    );
    try t.expectEqualStrings("second", str(out, "model"));
}

test "request: JSON that is nested too deep is refused, not crashed on" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena, "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":");
    try body.appendNTimes(arena, '[', 3000);
    try body.appendNTimes(arena, ']', 3000);
    try body.appendSlice(arena, "}]}");
    try t.expectError(error.TooDeep, translator.anthropicToOpenAI(arena, body.items, .{}));
}

// ─── Response ────────────────────────────────────────────────────────────────

test "response: a text answer" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toAnthropic(arena,
        \\{"id":"chatcmpl-1","model":"qwen","choices":[{"index":0,"finish_reason":"stop",
        \\  "message":{"role":"assistant","content":"Hello!"}}],
        \\ "usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}}
    );
    try t.expectEqualStrings("chatcmpl-1", str(out, "id"));
    try t.expectEqualStrings("message", str(out, "type"));
    try t.expectEqualStrings("assistant", str(out, "role"));
    // Claude Code expects the model it asked for, not the provider's name.
    try t.expectEqualStrings("claude-test", str(out, "model"));
    try t.expectEqualStrings("end_turn", str(out, "stop_reason"));
    try t.expect(out.object.get("stop_sequence").? == .null);

    const content = items(out, "content");
    try t.expectEqual(@as(usize, 1), content.len);
    try t.expectEqualStrings("text", str(content[0], "type"));
    try t.expectEqualStrings("Hello!", str(content[0], "text"));

    const usage = out.object.get("usage").?;
    try t.expectEqual(@as(i64, 12), usage.object.get("input_tokens").?.integer);
    try t.expectEqual(@as(i64, 3), usage.object.get("output_tokens").?.integer);
}

test "response: tool calls" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Some providers say "stop" even when they ask for a tool.
    const out = try toAnthropic(arena,
        \\{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":null,
        \\  "tool_calls":[
        \\   {"id":"call_a","type":"function","function":{"name":"ls","arguments":"{\"path\":\"/tmp\"}"}},
        \\   {"id":"call_b","type":"function","function":{"name":"pwd","arguments":"not json"}},
        \\   {"type":"function","function":{"name":"date","arguments":"[1]"}}]}}]}
    );
    try t.expectEqualStrings("tool_use", str(out, "stop_reason"));
    // The provider gave no id, so we make one.
    try t.expectEqualStrings("msg_u1", str(out, "id"));

    const content = items(out, "content");
    try t.expectEqual(@as(usize, 3), content.len);
    try t.expectEqualStrings("tool_use", str(content[0], "type"));
    try t.expectEqualStrings("call_a", str(content[0], "id"));
    try t.expectEqualStrings("ls", str(content[0], "name"));
    try t.expectEqualStrings("/tmp", str(content[0].object.get("input").?, "path"));
    // Arguments that are not a JSON object become an empty input.
    try t.expectEqual(@as(usize, 0), content[1].object.get("input").?.object.count());
    try t.expectEqual(@as(usize, 0), content[2].object.get("input").?.object.count());
    // A call without an id still gets one.
    try t.expectEqualStrings("call_u1_2", str(content[2], "id"));

    const usage = out.object.get("usage").?;
    try t.expectEqual(@as(i64, 0), usage.object.get("input_tokens").?.integer);
}

test "response: cut off by the token limit" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toAnthropic(arena,
        \\{"choices":[{"finish_reason":"length","message":{"content":"and then"}}]}
    );
    try t.expectEqualStrings("max_tokens", str(out, "stop_reason"));
}

test "response: an answer without choices is an error" {
    try t.expectError(error.NoChoices, translator.openAIToAnthropic(t.allocator, "{}", "m", unique));
    try t.expectError(error.NoChoices, translator.openAIToAnthropic(t.allocator, "{\"choices\":[]}", "m", unique));
    try t.expectError(error.NoMessage, translator.openAIToAnthropic(t.allocator, "{\"choices\":[{}]}", "m", unique));
    try t.expectError(error.InvalidResponse, translator.openAIToAnthropic(t.allocator, "\"text\"", "m", unique));
}

test "response: text sent as a list of parts, and arguments sent as an object" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try toAnthropic(arena,
        \\{"id":"","choices":[{"finish_reason":"tool_calls","message":{"role":"assistant",
        \\  "content":[{"type":"text","text":"Look"},{"type":"refusal","refusal":"no"},{"type":"text","text":"ing."}],
        \\  "tool_calls":[
        \\   {"id":"","type":"function","function":{"name":"ls","arguments":{"path":"/tmp"}}}]}}]}
    );
    // An empty id is no id.
    try t.expectEqualStrings("msg_u1", str(out, "id"));

    const content = items(out, "content");
    try t.expectEqual(@as(usize, 2), content.len);
    try t.expectEqualStrings("Looking.", str(content[0], "text"));
    try t.expectEqualStrings("call_u1_0", str(content[1], "id"));
    try t.expectEqualStrings("/tmp", str(content[1].object.get("input").?, "path"));
}

test "response: the ids we make differ from one request to the next" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const answer =
        \\{"choices":[{"message":{"content":null,"tool_calls":[{"function":{"name":"ls","arguments":"{}"}}]}}]}
    ;
    // Claude Code matches a tool result to its call by the id.
    // The same id in two turns would mix them up.
    const first = try parse(arena, try translator.openAIToAnthropic(arena, answer, "m", "aaaa"));
    const second = try parse(arena, try translator.openAIToAnthropic(arena, answer, "m", "bbbb"));
    try t.expectEqualStrings("call_aaaa_0", str(items(first, "content")[0], "id"));
    try t.expectEqualStrings("call_bbbb_0", str(items(second, "content")[0], "id"));
    try t.expect(!std.mem.eql(u8, str(first, "id"), str(second, "id")));
}

// ─── Errors ──────────────────────────────────────────────────────────────────

test "errors: the body has Anthropic's shape and the right type" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try parse(arena, try translator.errorBody(arena, .too_many_requests, "slow \"down\""));
    try t.expectEqualStrings("error", str(out, "type"));
    const details = out.object.get("error").?;
    try t.expectEqualStrings("rate_limit_error", str(details, "type"));
    try t.expectEqualStrings("slow \"down\"", str(details, "message"));

    try t.expectEqualStrings("invalid_request_error", translator.errorTypeForStatus(.bad_request));
    try t.expectEqualStrings("authentication_error", translator.errorTypeForStatus(.unauthorized));
    try t.expectEqualStrings("not_found_error", translator.errorTypeForStatus(.not_found));
    try t.expectEqualStrings("api_error", translator.errorTypeForStatus(.internal_server_error));
    try t.expectEqualStrings("api_error", translator.errorTypeForStatus(.bad_gateway));
}

test "errors: the provider's own message is passed on" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_][2][]const u8{
        .{ "{\"error\":{\"message\":\"model not found\",\"type\":\"x\"}}", "model not found" },
        .{ "{\"error\":\"no such model\"}", "no such model" },
        .{ "{\"message\":\"bad key\"}", "bad key" },
        .{ "  upstream exploded \n", "upstream exploded" },
        .{ "", "the provider returned an error" },
        .{ "{\"detail\":1}", "{\"detail\":1}" },
    };
    for (cases) |case| {
        const out = try parse(arena, try translator.errorToAnthropic(arena, .not_found, case[0]));
        const details = out.object.get("error").?;
        try t.expectEqualStrings("not_found_error", str(details, "type"));
        try t.expectEqualStrings(case[1], str(details, "message"));
    }
}

test "errors: a long or unreadable body is cut short and stays valid text" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // An HTML error page of a gateway, far too long to show.
    const page: [5000]u8 = @splat('x');
    const short = try translator.providerErrorText(arena, &page);
    try t.expectEqual(@as(usize, 500), short.len);

    // Bytes that are not text must not end up in our JSON as they are.
    const repaired = try translator.providerErrorText(arena, "bad \xff\xfe bytes");
    try t.expect(std.unicode.utf8ValidateSlice(repaired));
    try t.expect(std.mem.startsWith(u8, repaired, "bad "));
    try t.expect(std.mem.endsWith(u8, repaired, " bytes"));

    try t.expectEqualStrings("", try translator.providerErrorText(arena, "  \n"));
}

// ─── Streaming ───────────────────────────────────────────────────────────────

const Event = struct {
    name: []const u8,
    data: Value,
};

/// Feed the chunks to a translator and return the events it wrote.
/// `finish` is always called at the end, like the proxy does when the stream ends.
fn translateStream(arena: std.mem.Allocator, chunks: []const []const u8) ![]Event {
    var out: std.Io.Writer.Allocating = .init(arena);
    var stream: translator.StreamTranslator = .init(t.allocator, "claude-test", unique);
    defer stream.deinit();

    for (chunks) |chunk| try stream.feed(chunk, &out.writer);
    try stream.finish(&out.writer);

    var events: std.ArrayList(Event) = .empty;
    var blocks = std.mem.tokenizeSequence(u8, out.written(), "\n\n");
    while (blocks.next()) |block| {
        const newline = std.mem.findScalar(u8, block, '\n').?;
        try t.expect(std.mem.startsWith(u8, block, "event: "));
        try t.expect(std.mem.startsWith(u8, block[newline + 1 ..], "data: "));
        const event: Event = .{
            .name = block["event: ".len..newline],
            .data = try parse(arena, block[newline + 1 + "data: ".len ..]),
        };
        // Every event repeats its name in the payload.
        try t.expectEqualStrings(event.name, str(event.data, "type"));
        try events.append(arena, event);
    }
    return events.items;
}

fn expectNames(events: []const Event, names: []const []const u8) !void {
    try t.expectEqual(names.len, events.len);
    for (events, names) |event, name| try t.expectEqualStrings(name, event.name);
}

fn index(event: Event) i64 {
    return event.data.object.get("index").?.integer;
}

test "stream: a text answer" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const events = try translateStream(arena, &.{
        \\{"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}],"usage":null}
        ,
        \\{"choices":[{"index":0,"delta":{"content":"Hel"},"finish_reason":null}],"usage":null}
        ,
        \\{"choices":[{"index":0,"delta":{"content":"lo"},"finish_reason":null}],"usage":null}
        ,
        \\{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":null}
        ,
        \\{"choices":[],"usage":{"prompt_tokens":40,"completion_tokens":2,"total_tokens":42}}
        ,
        "[DONE]",
    });
    try expectNames(events, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "content_block_delta", "content_block_stop",
        "message_delta",       "message_stop",
    });

    const message = events[0].data.object.get("message").?;
    try t.expectEqualStrings("claude-test", str(message, "model"));
    try t.expectEqualStrings("assistant", str(message, "role"));
    try t.expectEqual(@as(usize, 0), items(message, "content").len);

    try t.expectEqual(@as(i64, 0), index(events[2]));
    try t.expectEqualStrings("text", str(events[2].data.object.get("content_block").?, "type"));
    try t.expectEqualStrings("text_delta", str(events[3].data.object.get("delta").?, "type"));
    try t.expectEqualStrings("Hel", str(events[3].data.object.get("delta").?, "text"));
    try t.expectEqualStrings("lo", str(events[4].data.object.get("delta").?, "text"));
    try t.expectEqual(@as(i64, 0), index(events[5]));

    // The token counts arrive after the finish reason. They must still make it.
    const end = events[6].data;
    try t.expectEqualStrings("end_turn", str(end.object.get("delta").?, "stop_reason"));
    try t.expectEqual(@as(i64, 40), end.object.get("usage").?.object.get("input_tokens").?.integer);
    try t.expectEqual(@as(i64, 2), end.object.get("usage").?.object.get("output_tokens").?.integer);
}

test "stream: text, then a tool call sent in pieces" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const events = try translateStream(arena, &.{
        \\{"choices":[{"delta":{"content":"Looking."}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"ls","arguments":""}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":"}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"/tmp\"}"}}]}}]}
        ,
        \\{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        ,
        "[DONE]",
    });
    try expectNames(events, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "content_block_stop",  "content_block_start",
        "content_block_delta", "content_block_delta",
        "content_block_stop",  "message_delta",
        "message_stop",
    });

    // The text block is closed before the tool block opens.
    try t.expectEqual(@as(i64, 0), index(events[4]));
    try t.expectEqual(@as(i64, 1), index(events[5]));
    const tool = events[5].data.object.get("content_block").?;
    try t.expectEqualStrings("tool_use", str(tool, "type"));
    try t.expectEqualStrings("call_1", str(tool, "id"));
    try t.expectEqualStrings("ls", str(tool, "name"));
    try t.expectEqual(@as(usize, 0), tool.object.get("input").?.object.count());

    // Claude Code glues the pieces together itself.
    try t.expectEqualStrings("input_json_delta", str(events[6].data.object.get("delta").?, "type"));
    try t.expectEqualStrings("{\"path\":", str(events[6].data.object.get("delta").?, "partial_json"));
    try t.expectEqualStrings("\"/tmp\"}", str(events[7].data.object.get("delta").?, "partial_json"));
    try t.expectEqual(@as(i64, 1), index(events[8]));
    try t.expectEqualStrings("tool_use", str(events[9].data.object.get("delta").?, "stop_reason"));
}

test "stream: two tool calls keep their own blocks" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const events = try translateStream(arena, &.{
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"ls","arguments":"{"}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"pwd","arguments":"{"}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}"}},{"index":1,"function":{"arguments":"}"}}]}}]}
        ,
        // This provider forgets to say that it stopped for tools.
        \\{"choices":[{"delta":{},"finish_reason":"stop"}]}
        ,
    });
    try expectNames(events, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "content_block_start", "content_block_delta",
        "content_block_delta", "content_block_delta",
        "content_block_stop",  "content_block_stop",
        "message_delta",       "message_stop",
    });
    try t.expectEqual(@as(i64, 0), index(events[2]));
    try t.expectEqual(@as(i64, 1), index(events[4]));
    // The last pieces go to the call they belong to.
    try t.expectEqual(@as(i64, 0), index(events[6]));
    try t.expectEqual(@as(i64, 1), index(events[7]));
    try t.expectEqualStrings("tool_use", str(events[10].data.object.get("delta").?, "stop_reason"));
}

test "stream: a stream that just stops is reported as cut off" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // No finish reason and no [DONE]: the connection was lost on the way.
    // Half an answer must not look like a whole one.
    const events = try translateStream(arena, &.{
        \\{"choices":[{"delta":{"content":"one"}}]}
        ,
        \\{"choices":[{"delta":{"content":"two"}}]}
        ,
    });
    try expectNames(events, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "content_block_delta", "error",
    });
    const details = events[5].data.object.get("error").?;
    try t.expectEqualStrings("api_error", str(details, "type"));
    try t.expect(std.mem.find(u8, str(details, "message"), "cut off") != null);
}

test "stream: odd lines are skipped, and text chunks are counted when no counts come" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const events = try translateStream(arena, &.{
        \\{"choices":[{"delta":{"content":"one"}}]}
        ,
        "this line is not JSON",
        "",
        "[1,2]",
        \\{"choices":[{"delta":{"content":"two"}}]}
        ,
        // The end, but without a finish reason.
        "[DONE]",
    });
    try expectNames(events, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "content_block_delta", "content_block_stop",
        "message_delta",       "message_stop",
    });
    const end = events[6].data;
    try t.expectEqualStrings("end_turn", str(end.object.get("delta").?, "stop_reason"));
    // Without counts from the provider we count the text chunks.
    try t.expectEqual(@as(i64, 2), end.object.get("usage").?.object.get("output_tokens").?.integer);
}

test "stream: two calls that share one index are told apart by their ids" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Some providers give every call of one answer the index 0.
    const events = try translateStream(arena, &.{
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"ls","arguments":"{\"p\":1}"}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"b","function":{"name":"pwd","arguments":"{"}}]}}]}
        ,
        // No id: this piece belongs to the newest call with that index.
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}"}}]}}]}
        ,
        \\{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        ,
    });
    try expectNames(events, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "content_block_start", "content_block_delta",
        "content_block_delta", "content_block_stop",
        "content_block_stop",  "message_delta",
        "message_stop",
    });
    try t.expectEqualStrings("a", str(events[2].data.object.get("content_block").?, "id"));
    try t.expectEqualStrings("b", str(events[4].data.object.get("content_block").?, "id"));
    try t.expectEqual(@as(i64, 0), index(events[2]));
    try t.expectEqual(@as(i64, 1), index(events[4]));
    // Before the fix, "pwd" and its input were glued onto the first call.
    try t.expectEqual(@as(i64, 1), index(events[5]));
    try t.expectEqual(@as(i64, 1), index(events[6]));
}

test "stream: ids come from the provider, or are made per request" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const with_ids = try translateStream(arena, &.{
        \\{"id":"chatcmpl-9","choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        ,
    });
    try t.expectEqualStrings("chatcmpl-9", str(with_ids[0].data.object.get("message").?, "id"));

    // No ids at all, and the arguments as an object in one piece.
    const without = try translateStream(arena, &.{
        \\{"id":"","choices":[{"delta":{"tool_calls":[{"index":0,"id":"","function":{"name":"ls","arguments":{"path":"/tmp"}}}]}}]}
        ,
        "[DONE]",
    });
    try expectNames(without, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "content_block_stop",  "message_delta",
        "message_stop",
    });
    try t.expectEqualStrings("msg_u1", str(without[0].data.object.get("message").?, "id"));
    try t.expectEqualStrings("call_u1_0", str(without[2].data.object.get("content_block").?, "id"));
    try t.expectEqualStrings("{\"path\":\"/tmp\"}", str(without[3].data.object.get("delta").?, "partial_json"));
    try t.expectEqualStrings("tool_use", str(without[5].data.object.get("delta").?, "stop_reason"));
}

test "stream: the end is sent once, and nothing comes after it" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const events = try translateStream(arena, &.{
        \\{"choices":[{"delta":{"content":"hi"},"finish_reason":"length"}]}
        ,
        "[DONE]",
        "[DONE]",
        \\{"choices":[{"delta":{"content":"late"}}]}
        ,
    });
    try expectNames(events, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "content_block_stop",  "message_delta",
        "message_stop",
    });
    try t.expectEqualStrings("max_tokens", str(events[5].data.object.get("delta").?, "stop_reason"));
}

test "stream: an empty stream is an error, not an empty answer" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectNames(try translateStream(arena, &.{}), &.{"error"});
    // Only "[DONE]" is a real, if empty, answer.
    try expectNames(
        try translateStream(arena, &.{"[DONE]"}),
        &.{ "message_start", "ping", "message_delta", "message_stop" },
    );
}

test "stream: a provider error becomes an error event" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const events = try translateStream(arena, &.{
        \\{"choices":[{"delta":{"content":"par"}}]}
        ,
        \\{"error":{"message":"context length exceeded","code":400}}
        ,
        \\{"choices":[{"delta":{"content":"tial"}}]}
        ,
        "[DONE]",
    });
    try expectNames(events, &.{
        "message_start",       "ping",
        "content_block_start", "content_block_delta",
        "error",
    });
    const details = events[4].data.object.get("error").?;
    try t.expectEqualStrings("api_error", str(details, "type"));
    try t.expectEqualStrings("context length exceeded", str(details, "message"));
}
