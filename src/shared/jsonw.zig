//! Small helpers to read JSON.
//! Each `get...` returns null when the key is missing or has another type.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// The deepest nesting `parse` accepts.
/// The JSON writer of std crashes past 256 levels. Real requests stay far below this.
pub const max_depth = 200;

/// Parse JSON that came from outside and that we may write out again.
/// The value lives in `arena`.
/// A key that comes twice keeps its last value, like most JSON readers do.
pub fn parse(arena: Allocator, text: []const u8) !Value {
    const value = try std.json.parseFromSliceLeaky(Value, arena, text, .{ .duplicate_field_behavior = .use_last });
    if (!fitsDepth(value, max_depth)) return error.TooDeep;
    return value;
}

/// True when `value` has at most `levels` lists and objects inside each other.
fn fitsDepth(value: Value, levels: usize) bool {
    const children: []const Value = switch (value) {
        .array => |list| list.items,
        .object => |map| map.values(),
        else => return true,
    };
    if (levels == 0) return false;
    for (children) |child| {
        if (!fitsDepth(child, levels - 1)) return false;
    }
    return true;
}

pub fn getStr(obj: *const ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// Whole numbers only. A float like 1.5 gives null.
pub fn getInt(obj: *const ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn getBool(obj: *const ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn getObject(obj: *const ObjectMap, key: []const u8) ?*const ObjectMap {
    const v = obj.getPtr(key) orelse return null;
    return if (v.* == .object) &v.object else null;
}

pub fn getArray(obj: *const ObjectMap, key: []const u8) ?[]const Value {
    const v = obj.get(key) orelse return null;
    return if (v == .array) v.array.items else null;
}

test parse {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The last value of a repeated key wins.
    const twice = try parse(arena, "{\"path\":\"/a\",\"path\":\"/b\"}");
    try std.testing.expectEqualStrings("/b", getStr(&twice.object, "path").?);

    try std.testing.expectError(error.SyntaxError, parse(arena, "{ nope"));

    // Nesting up to the limit is fine. One level more is refused.
    const open: [max_depth]u8 = @splat('[');
    const close: [max_depth]u8 = @splat(']');
    const at_limit = open ++ close;
    _ = try parse(arena, &at_limit);
    try std.testing.expectError(error.TooDeep, parse(arena, "[" ++ at_limit ++ "]"));

    // Far too deep must not crash either.
    var deep: std.ArrayList(u8) = .empty;
    for (0..5000) |_| try deep.appendSlice(arena, "{\"a\":");
    try deep.append(arena, '1');
    for (0..5000) |_| try deep.append(arena, '}');
    try std.testing.expectError(error.TooDeep, parse(arena, deep.items));
}
