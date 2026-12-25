//! Translates between the Anthropic Messages API and the OpenAI Chat Completions API.
//!
//! Claude Code speaks Anthropic. An `openai_compat` provider speaks OpenAI.
//! This file is the bridge, in both directions, streaming included.
//!
//! Known limits: images, documents and thinking blocks are not sent.
//! OpenAI-style providers handle them too differently to translate safely.
//! An image or a document leaves a short note, so the model knows it is missing.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Stringify = std.json.Stringify;
const jsonw = @import("../shared/jsonw.zig");

const getStr = jsonw.getStr;
const getInt = jsonw.getInt;
const getArray = jsonw.getArray;
const getObject = jsonw.getObject;

/// Serializes as `{}`.
const EmptyObject = struct {};

fn field(json: *Stringify, name: []const u8, value: anytype) !void {
    try json.objectField(name);
    try json.write(value);
}

/// `text` when it holds something, else null. Some providers send "" where others send nothing.
fn nonEmpty(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len > 0) value else null;
}

/// True when `value` is a content block of the given type.
fn isBlock(value: Value, block_type: []const u8) bool {
    if (value != .object) return false;
    return std.mem.eql(u8, getStr(&value.object, "type") orelse "", block_type);
}

/// The text of all "text" blocks, joined with `separator`.
fn joinText(arena: Allocator, blocks: []const Value, separator: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (blocks) |block| {
        if (!isBlock(block, "text")) continue;
        const text = getStr(&block.object, "text") orelse continue;
        if (text.len > 0) try parts.append(arena, text);
    }
    return std.mem.join(arena, separator, parts.items);
}

/// What we put where an image or a document was.
pub const image_note = "[image left out: this provider only gets text]";
pub const document_note = "[document left out: this provider only gets text]";

/// Like `joinText`, for what the user or a tool sent.
/// An image or a document leaves a note: without it the model would
/// answer as if nothing had been attached.
fn joinTextAndNotes(arena: Allocator, blocks: []const Value, separator: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (blocks) |block| {
        if (isBlock(block, "text")) {
            const text = getStr(&block.object, "text") orelse continue;
            if (text.len > 0) try parts.append(arena, text);
        } else if (isBlock(block, "image")) {
            try parts.append(arena, image_note);
        } else if (isBlock(block, "document")) {
            try parts.append(arena, document_note);
        }
    }
    return std.mem.join(arena, separator, parts.items);
}

// ─── Request: Anthropic → OpenAI ─────────────────────────────────────────────

/// What differs between the servers that speak OpenAI's format.
pub const Dialect = struct {
    /// OpenAI's own API calls the output limit `max_completion_tokens`,
    /// and its newer models refuse the old name.
    /// Most other servers only know the old name, `max_tokens`.
    max_completion_tokens: bool = false,
};

/// Turn an Anthropic Messages request into an OpenAI Chat Completions request.
/// The caller frees the result.
pub fn anthropicToOpenAI(allocator: Allocator, body: []const u8, dialect: Dialect) ![]u8 {
    // Everything except the result lives here.
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try jsonw.parse(arena, body);
    if (root != .object) return error.InvalidRequest;
    const src = &root.object;

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    if (getStr(src, "model")) |model| try field(&json, "model", model);

    try json.objectField("messages");
    try json.beginArray();
    try writeSystemText(arena, &json, "system", src.get("system"));
    for (getArray(src, "messages") orelse &.{}) |message| {
        if (message != .object) continue;
        const role = getStr(&message.object, "role") orelse continue;
        const content = message.object.get("content") orelse Value.null;
        if (std.mem.eql(u8, role, "user")) {
            try writeUserMessages(arena, &json, content);
        } else if (std.mem.eql(u8, role, "assistant")) {
            try writeAssistantMessage(arena, &json, content);
        } else if (std.mem.eql(u8, role, "system")) {
            // A note from Claude Code in the middle of the talk.
            // Many models take "system" only as the first message, so it goes in as user text.
            try writeSystemText(arena, &json, "user", content);
        }
    }
    try json.endArray();

    if (src.get("max_tokens")) |v| if (v == .integer) {
        try field(&json, if (dialect.max_completion_tokens) "max_completion_tokens" else "max_tokens", v);
    };
    for ([_][]const u8{ "temperature", "top_p" }) |name| {
        if (src.get(name)) |v| if (v == .integer or v == .float) try field(&json, name, v);
    }
    if (getArray(src, "stop_sequences")) |stops| if (stops.len > 0) try field(&json, "stop", stops);

    if (jsonw.getBool(src, "stream")) |stream| {
        try field(&json, "stream", stream);
        // Ask for token counts at the end of the stream.
        // Claude Code needs them to know how full the context is.
        if (stream) try field(&json, "stream_options", .{ .include_usage = true });
    }

    if (try writeTools(arena, &json, src)) try writeToolChoice(&json, src);

    try json.endObject();
    return out.toOwnedSlice();
}

/// Write system text as one message of the given role. Nothing is written when there is no text.
/// Anthropic keeps the system prompt outside the messages. OpenAI wants it as the first message.
fn writeSystemText(arena: Allocator, json: *Stringify, role: []const u8, system: ?Value) !void {
    const text = switch (system orelse return) {
        .string => |s| s,
        .array => |blocks| try joinText(arena, blocks.items, "\n\n"),
        else => return,
    };
    if (text.len > 0) try writeTextMessage(json, role, text);
}

fn writeTextMessage(json: *Stringify, role: []const u8, text: []const u8) !void {
    try json.beginObject();
    try field(json, "role", role);
    try field(json, "content", text);
    try json.endObject();
}

/// One Anthropic user message can become several OpenAI messages:
/// one "tool" message per tool result, then one "user" message with the text.
fn writeUserMessages(arena: Allocator, json: *Stringify, content: Value) !void {
    const blocks = switch (content) {
        .string => |text| return writeTextMessage(json, "user", text),
        .array => |list| list.items,
        else => return writeTextMessage(json, "user", ""),
    };

    // Tool results go first. OpenAI wants them right after the tool calls.
    var wrote_tool_result = false;
    for (blocks) |block| {
        if (!isBlock(block, "tool_result")) continue;
        wrote_tool_result = true;
        try json.beginObject();
        try field(json, "role", "tool");
        try field(json, "tool_call_id", getStr(&block.object, "tool_use_id") orelse "");
        try field(json, "content", try toolResultText(arena, block.object.get("content")));
        try json.endObject();
    }

    const text = try joinTextAndNotes(arena, blocks, "\n\n");
    // A turn must not vanish: many models need user and assistant to take turns.
    if (text.len > 0 or !wrote_tool_result) try writeTextMessage(json, "user", text);
}

fn toolResultText(arena: Allocator, content: ?Value) ![]const u8 {
    return switch (content orelse return "") {
        .string => |s| s,
        .array => |parts| joinTextAndNotes(arena, parts.items, "\n"),
        else => "",
    };
}

fn writeAssistantMessage(arena: Allocator, json: *Stringify, content: Value) !void {
    const blocks: []const Value = switch (content) {
        .array => |list| list.items,
        else => &.{},
    };
    const text = switch (content) {
        .string => |s| s,
        else => try joinText(arena, blocks, ""),
    };

    try json.beginObject();
    try field(json, "role", "assistant");

    var wrote_tool_calls = false;
    for (blocks) |block| {
        if (!isBlock(block, "tool_use")) continue;
        if (!wrote_tool_calls) {
            wrote_tool_calls = true;
            try json.objectField("tool_calls");
            try json.beginArray();
        }
        // OpenAI wants the arguments as a string that holds JSON.
        const input = block.object.get("input") orelse Value{ .object = .empty };
        const arguments = try Stringify.valueAlloc(arena, input, .{});

        try json.beginObject();
        try field(json, "id", getStr(&block.object, "id") orelse "call_0");
        try field(json, "type", "function");
        try field(json, "function", .{
            .name = getStr(&block.object, "name") orelse "",
            .arguments = arguments,
        });
        try json.endObject();
    }
    if (wrote_tool_calls) try json.endArray();

    // OpenAI accepts "no text" only next to tool calls.
    const no_text: ?[]const u8 = if (wrote_tool_calls) null else "";
    try field(json, "content", if (text.len > 0) text else no_text);
    try json.endObject();
}

/// Returns true when at least one tool was written.
/// OpenAI rejects an empty `tools` list, so we write the field only then.
fn writeTools(arena: Allocator, json: *Stringify, src: *const ObjectMap) !bool {
    var usable: std.ArrayList(*const ObjectMap) = .empty;
    for (getArray(src, "tools") orelse &.{}) |*tool| {
        if (tool.* != .object) continue;
        if (getStr(&tool.object, "name") == null) continue;
        // Tools that Anthropic runs itself (web search, ...) have a special type.
        // An OpenAI provider cannot run them.
        const tool_type = getStr(&tool.object, "type") orelse "custom";
        if (!std.mem.eql(u8, tool_type, "custom")) continue;
        try usable.append(arena, &tool.object);
    }
    if (usable.items.len == 0) return false;

    try json.objectField("tools");
    try json.beginArray();
    for (usable.items) |tool| {
        try json.beginObject();
        try field(json, "type", "function");
        try json.objectField("function");
        try json.beginObject();
        try field(json, "name", getStr(tool, "name").?);
        if (getStr(tool, "description")) |description| try field(json, "description", description);
        if (tool.get("input_schema")) |schema| try field(json, "parameters", schema);
        try json.endObject();
        try json.endObject();
    }
    try json.endArray();
    return true;
}

fn writeToolChoice(json: *Stringify, src: *const ObjectMap) !void {
    const choice = getObject(src, "tool_choice") orelse return;
    const kind = getStr(choice, "type") orelse return;

    if (std.mem.eql(u8, kind, "auto")) return field(json, "tool_choice", "auto");
    if (std.mem.eql(u8, kind, "none")) return field(json, "tool_choice", "none");
    if (std.mem.eql(u8, kind, "any")) return field(json, "tool_choice", "required");
    if (std.mem.eql(u8, kind, "tool")) {
        const name = getStr(choice, "name") orelse return;
        try field(json, "tool_choice", .{ .type = "function", .function = .{ .name = name } });
    }
}

// ─── Response: OpenAI → Anthropic ────────────────────────────────────────────

/// Why the model stopped, in Anthropic's words.
/// Some providers say "stop" even when they ask for a tool, so we also look at `has_tool_calls`.
fn stopReason(finish_reason: []const u8, has_tool_calls: bool) []const u8 {
    if (std.mem.eql(u8, finish_reason, "length")) return "max_tokens";
    if (has_tool_calls or std.mem.eql(u8, finish_reason, "tool_calls")) return "tool_use";
    return "end_turn";
}

/// The input of a tool call, as the JSON object Anthropic wants.
/// OpenAI sends a string that holds JSON. A few providers send the object itself.
/// Anything else becomes `{}`.
fn toolInput(arena: Allocator, arguments: ?Value) Value {
    const empty: Value = .{ .object = .empty };
    const given = arguments orelse return empty;
    switch (given) {
        .object => return given,
        .string => |text| {
            const parsed = jsonw.parse(arena, text) catch return empty;
            return if (parsed == .object) parsed else empty;
        },
        else => return empty,
    }
}

/// The text of an answer. Most providers send a string.
/// Some send a list of parts. Then the text parts are joined.
fn answerText(arena: Allocator, content: ?Value) ![]const u8 {
    return switch (content orelse return "") {
        .string => |s| s,
        .array => |parts| joinText(arena, parts.items, ""),
        else => "",
    };
}

/// Turn an OpenAI Chat Completions answer into an Anthropic Messages answer.
/// `model` is the id Claude Code asked for. It expects the same id back.
/// `unique` is a text that differs for every request. It goes into the ids the provider did not send.
/// The caller frees the result.
pub fn openAIToAnthropic(allocator: Allocator, body: []const u8, model: []const u8, unique: []const u8) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try jsonw.parse(arena, body);
    if (root != .object) return error.InvalidResponse;
    const src = &root.object;

    // Claude Code only uses one answer, so we take the first choice.
    const choices = getArray(src, "choices") orelse return error.NoChoices;
    if (choices.len == 0 or choices[0] != .object) return error.NoChoices;
    const choice = &choices[0].object;
    const message = getObject(choice, "message") orelse return error.NoMessage;

    const tool_calls = getArray(message, "tool_calls") orelse &.{};
    const usage = getObject(src, "usage");

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    try field(&json, "id", nonEmpty(getStr(src, "id")) orelse try arena.print("msg_{s}", .{unique}));
    try field(&json, "type", "message");
    try field(&json, "role", "assistant");
    try field(&json, "model", model);

    try json.objectField("content");
    try json.beginArray();
    const text = try answerText(arena, message.get("content"));
    if (text.len > 0) try json.write(.{ .type = "text", .text = text });

    var tool_count: usize = 0;
    for (tool_calls) |call| {
        if (call != .object) continue;
        const function = getObject(&call.object, "function") orelse continue;
        const id = nonEmpty(getStr(&call.object, "id")) orelse
            try arena.print("call_{s}_{d}", .{ unique, tool_count });
        try json.beginObject();
        try field(&json, "type", "tool_use");
        try field(&json, "id", id);
        try field(&json, "name", getStr(function, "name") orelse "");
        try field(&json, "input", toolInput(arena, function.get("arguments")));
        try json.endObject();
        tool_count += 1;
    }
    try json.endArray();

    try field(&json, "stop_reason", stopReason(getStr(choice, "finish_reason") orelse "stop", tool_count > 0));
    try field(&json, "stop_sequence", null);
    try field(&json, "usage", .{
        .input_tokens = if (usage) |u| getInt(u, "prompt_tokens") orelse 0 else 0,
        .output_tokens = if (usage) |u| getInt(u, "completion_tokens") orelse 0 else 0,
    });
    try json.endObject();
    return out.toOwnedSlice();
}

/// The Anthropic error type that goes with an HTTP status.
pub fn errorTypeForStatus(status: std.http.Status) []const u8 {
    return switch (@backingInt(status)) {
        400 => "invalid_request_error",
        401 => "authentication_error",
        402 => "billing_error",
        403 => "permission_error",
        404 => "not_found_error",
        409 => "conflict_error",
        413 => "request_too_large",
        429 => "rate_limit_error",
        504 => "timeout_error",
        529 => "overloaded_error",
        else => "api_error",
    };
}

/// Build an Anthropic error body: `{"type":"error","error":{"type":...,"message":...}}`.
/// The caller frees the result.
pub fn errorBody(allocator: Allocator, status: std.http.Status, message: []const u8) ![]u8 {
    return Stringify.valueAlloc(allocator, .{
        .type = "error",
        .@"error" = .{ .type = errorTypeForStatus(status), .message = message },
    }, .{});
}

/// Turn a provider's error answer into an Anthropic error body,
/// so Claude Code can show the real reason.
/// The caller frees the result.
pub fn errorToAnthropic(allocator: Allocator, status: std.http.Status, body: []const u8) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();

    const reason = try providerErrorText(arena_state.allocator(), body);
    return errorBody(allocator, status, if (reason.len > 0) reason else "the provider returned an error");
}

/// What a provider says went wrong, for showing to the user. Empty for an empty body.
/// Finds the message in `{"error":{"message":"..."}}`, `{"error":"..."}` or `{"message":"..."}`.
/// A body of another shape gives its first part. The result lives in `arena`.
pub fn providerErrorText(arena: Allocator, body: []const u8) ![]const u8 {
    if (jsonw.parse(arena, body)) |root| {
        if (root == .object) if (errorMessageOf(&root.object)) |message| return message;
    } else |_| {}

    const text = std.mem.trim(u8, body, " \t\r\n");
    // The body can be anything, even not text. Keep it short and readable.
    return arena.print("{f}", .{std.unicode.fmtUtf8(text[0..@min(text.len, 500)])});
}

fn errorMessageOf(obj: *const ObjectMap) ?[]const u8 {
    if (getObject(obj, "error")) |details| {
        if (getStr(details, "message")) |message| return message;
    }
    return getStr(obj, "error") orelse getStr(obj, "message");
}

// ─── Streaming: OpenAI SSE → Anthropic SSE ───────────────────────────────────

/// Write one SSE event: `event: <name>`, then the payload as JSON.
fn emit(w: *Io.Writer, comptime event: []const u8, payload: anytype) !void {
    try w.writeAll("event: " ++ event ++ "\ndata: ");
    try Stringify.value(payload, .{}, w);
    try w.writeAll("\n\n");
}

/// Turns an OpenAI stream into an Anthropic stream, one chunk at a time.
///
/// Use: `feed` each `data:` payload as it arrives, then call `finish` once
/// when the upstream stream ends. Calling `finish` twice is safe.
pub const StreamTranslator = struct {
    allocator: Allocator,
    /// Memory for one chunk. Emptied after every `feed`.
    scratch: std.heap.ArenaAllocator,
    /// The model id Claude Code asked for.
    model: []const u8,
    /// A text that differs for every request. It goes into the ids the provider did not send.
    unique: []const u8,

    started: bool = false,
    /// The provider told us the answer is whole: it gave a finish reason or sent "[DONE]".
    complete: bool = false,
    /// The last event went out. Nothing more is sent.
    finished: bool = false,
    /// Anthropic numbers content blocks 0, 1, 2, ... in the order they start.
    next_block: usize = 0,
    /// The text block that is open now, if any.
    text_block: ?usize = null,
    tools: std.ArrayList(ToolBlock) = .empty,
    stop_reason: []const u8 = "end_turn",
    input_tokens: i64 = 0,
    /// From the provider when it tells us. Otherwise we count text chunks.
    output_tokens: i64 = 0,
    provider_sent_usage: bool = false,

    const ToolBlock = struct {
        /// The tool call's position in OpenAI's `tool_calls` list.
        call_index: i64,
        /// The id the provider gave the call. Empty when it gave none. We own the memory.
        id: []const u8,
        /// Our Anthropic content block for it.
        block: usize,
    };

    pub fn init(allocator: Allocator, model: []const u8, unique: []const u8) StreamTranslator {
        return .{ .allocator = allocator, .scratch = .init(allocator), .model = model, .unique = unique };
    }

    pub fn deinit(self: *StreamTranslator) void {
        for (self.tools.items) |tool| self.allocator.free(tool.id);
        self.tools.deinit(self.allocator);
        self.scratch.deinit();
    }

    /// Handle one `data:` payload. Writes zero or more Anthropic events to `w`.
    pub fn feed(self: *StreamTranslator, data: []const u8, w: *Io.Writer) !void {
        if (self.finished) return;
        const payload = std.mem.trim(u8, data, " \t\r\n");
        if (payload.len == 0) return;
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.complete = true;
            return self.finish(w);
        }

        defer _ = self.scratch.reset(.retain_capacity);
        const arena = self.scratch.allocator();

        // Skip what we cannot read. One odd line must not kill the stream.
        const root = jsonw.parse(arena, payload) catch return;
        if (root != .object) return;
        const chunk = &root.object;

        if (chunk.get("error")) |details| if (details != .null) {
            return self.fail(w, errorMessageOf(chunk) orelse "the provider reported an error");
        };

        try self.start(w, nonEmpty(getStr(chunk, "id")));

        // The token counts come in their own chunk, often with no choices.
        if (getObject(chunk, "usage")) |usage| {
            self.provider_sent_usage = true;
            self.input_tokens = getInt(usage, "prompt_tokens") orelse self.input_tokens;
            self.output_tokens = getInt(usage, "completion_tokens") orelse self.output_tokens;
        }

        const choices = getArray(chunk, "choices") orelse return;
        if (choices.len == 0 or choices[0] != .object) return;
        const choice = &choices[0].object;

        if (getObject(choice, "delta")) |delta| {
            const text = try answerText(arena, delta.get("content"));
            if (text.len > 0) try self.textDelta(w, text);
            for (getArray(delta, "tool_calls") orelse &.{}) |call| {
                if (call == .object) try self.toolDelta(arena, w, &call.object);
            }
        }

        // Only remember it. The end events are sent by `finish`,
        // because the token counts can still arrive after this.
        if (getStr(choice, "finish_reason")) |reason| {
            self.complete = true;
            self.stop_reason = stopReason(reason, self.tools.items.len > 0);
        }
    }

    /// The upstream stream is over. End the message: close open blocks,
    /// send the stop reason and the token counts.
    ///
    /// A stream that just stops, with no finish reason and no "[DONE]", was cut off
    /// on the way. Then the client gets an error, not half an answer that looks whole.
    pub fn finish(self: *StreamTranslator, w: *Io.Writer) !void {
        if (self.finished) return;
        if (!self.complete) return self.fail(w, "the provider's answer was cut off before its end");
        self.finished = true;

        try self.start(w, null);
        try self.closeTextBlock(w);
        for (self.tools.items) |tool| {
            try emit(w, "content_block_stop", .{ .type = "content_block_stop", .index = tool.block });
        }
        // A provider can forget to say why it stopped.
        if (self.tools.items.len > 0 and std.mem.eql(u8, self.stop_reason, "end_turn")) {
            self.stop_reason = "tool_use";
        }
        try emit(w, "message_delta", .{
            .type = "message_delta",
            .delta = .{ .stop_reason = self.stop_reason, .stop_sequence = null },
            .usage = .{ .input_tokens = self.input_tokens, .output_tokens = self.output_tokens },
        });
        try emit(w, "message_stop", .{ .type = "message_stop" });
    }

    /// End the stream with an error event. Nothing more is sent after it.
    pub fn fail(self: *StreamTranslator, w: *Io.Writer, message: []const u8) !void {
        if (self.finished) return;
        self.finished = true;
        try emit(w, "error", .{
            .type = "error",
            .@"error" = .{ .type = "api_error", .message = message },
        });
    }

    /// Send `message_start` once, before anything else.
    /// `provider_id` is the id the provider gave this answer, if it gave one.
    fn start(self: *StreamTranslator, w: *Io.Writer, provider_id: ?[]const u8) !void {
        if (self.started) return;
        self.started = true;
        var id_buffer: [96]u8 = undefined;
        const own_id = std.fmt.bufPrint(&id_buffer, "msg_{s}", .{self.unique}) catch "msg_mcc";
        try emit(w, "message_start", .{
            .type = "message_start",
            .message = .{
                .id = provider_id orelse own_id,
                .type = "message",
                .role = "assistant",
                .model = self.model,
                .content = @as([]const EmptyObject, &.{}),
                .stop_reason = null,
                .stop_sequence = null,
                .usage = .{ .input_tokens = 0, .output_tokens = 0 },
            },
        });
        try emit(w, "ping", .{ .type = "ping" });
    }

    fn textDelta(self: *StreamTranslator, w: *Io.Writer, text: []const u8) !void {
        const block = self.text_block orelse blk: {
            const new_block = self.takeBlock();
            self.text_block = new_block;
            try emit(w, "content_block_start", .{
                .type = "content_block_start",
                .index = new_block,
                .content_block = .{ .type = "text", .text = "" },
            });
            break :blk new_block;
        };
        try emit(w, "content_block_delta", .{
            .type = "content_block_delta",
            .index = block,
            .delta = .{ .type = "text_delta", .text = text },
        });
        // A rough count, used only when the provider sends no token counts.
        if (!self.provider_sent_usage) self.output_tokens += 1;
    }

    fn toolDelta(self: *StreamTranslator, arena: Allocator, w: *Io.Writer, call: *const ObjectMap) !void {
        const function = getObject(call, "function");
        const id = nonEmpty(getStr(call, "id"));
        const block = self.findTool(call, id) orelse blk: {
            // A new tool call. The text before it is complete.
            try self.closeTextBlock(w);
            const new_block = self.takeBlock();
            {
                const own_id = try self.allocator.dupe(u8, id orelse "");
                errdefer self.allocator.free(own_id);
                try self.tools.append(self.allocator, .{
                    .call_index = getInt(call, "index") orelse @intCast(self.tools.items.len),
                    .id = own_id,
                    .block = new_block,
                });
            }
            try emit(w, "content_block_start", .{
                .type = "content_block_start",
                .index = new_block,
                .content_block = .{
                    .type = "tool_use",
                    .id = id orelse try arena.print("call_{s}_{d}", .{ self.unique, new_block }),
                    .name = if (function) |f| getStr(f, "name") orelse "" else "",
                    .input = EmptyObject{},
                },
            });
            break :blk new_block;
        };

        // Normally a piece of JSON text. A few providers send the whole object at once.
        const arguments: []const u8 = if (function) |f| switch (f.get("arguments") orelse Value.null) {
            .string => |text| text,
            .object => try Stringify.valueAlloc(arena, f.get("arguments").?, .{}),
            else => "",
        } else "";
        if (arguments.len == 0) return;
        try emit(w, "content_block_delta", .{
            .type = "content_block_delta",
            .index = block,
            .delta = .{ .type = "input_json_delta", .partial_json = arguments },
        });
    }

    /// The block of the tool call this chunk continues. Null when it is a new call.
    /// `id` is the id in this chunk, if it has one.
    fn findTool(self: *StreamTranslator, call: *const ObjectMap, id: ?[]const u8) ?usize {
        const tools = self.tools.items;
        if (tools.len == 0) return null;

        const call_index = getInt(call, "index") orelse {
            // No index. A chunk with an id starts a new call.
            // A chunk without one continues the last call.
            return if (id == null) tools[tools.len - 1].block else null;
        };

        // Newest first. Some providers give every call of one answer the same index.
        // There, only a new id shows that another call starts.
        var i = tools.len;
        while (i > 0) {
            i -= 1;
            const tool = tools[i];
            if (tool.call_index != call_index) continue;
            const is_other_call = id != null and tool.id.len > 0 and !std.mem.eql(u8, tool.id, id.?);
            if (!is_other_call) return tool.block;
        }
        return null;
    }

    fn closeTextBlock(self: *StreamTranslator, w: *Io.Writer) !void {
        const block = self.text_block orelse return;
        self.text_block = null;
        try emit(w, "content_block_stop", .{ .type = "content_block_stop", .index = block });
    }

    fn takeBlock(self: *StreamTranslator) usize {
        defer self.next_block += 1;
        return self.next_block;
    }
};
