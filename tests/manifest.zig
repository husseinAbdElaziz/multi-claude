const std = @import("std");
const Manifest = @import("src").manifest.Manifest;

const t = std.testing;

test "manifest: toZon writes real ZON that std can parse" {
    const gpa = t.allocator;
    const m: Manifest = .{ .name = @constCast("test-profile"), .shared = true, .created_at = 12345 };

    const zon = try m.toZon(gpa);
    defer gpa.free(zon);

    try t.expect(std.mem.find(u8, zon, ".name = \"test-profile\"") != null);
    try t.expect(std.mem.find(u8, zon, ".shared = true") != null);
    try t.expect(std.mem.find(u8, zon, ".created_at = 0x3039") != null);

    // The proof that it is valid: Zig's own ZON parser reads it.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Fields = struct { name: []const u8, shared: bool, created_at: u64 };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try std.zon.parse.fromSlice(Fields, .{
        .gpa = gpa,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, zon, 0),
        .diagnostics = &diagnostics,
    });
    try t.expectEqualStrings("test-profile", parsed.name);
    try t.expect(parsed.shared);
    try t.expectEqual(@as(u64, 12345), parsed.created_at);
}

test "manifest: toZon with shared=false" {
    const gpa = t.allocator;
    const m: Manifest = .{ .name = @constCast("isolated"), .shared = false, .created_at = 0 };

    const zon = try m.toZon(gpa);
    defer gpa.free(zon);

    try t.expect(std.mem.find(u8, zon, ".shared = false") != null);
}

test "manifest: fromZon reads the format of mcc 0.6 and older" {
    const gpa = t.allocator;
    // Old files start with "{" and have a dot in front of the name.
    const data =
        \\{
        \\    .name = ".test-profile",
        \\    .shared = true,
        \\    .created_at = 0x3039,
        \\}
    ;

    const m = try Manifest.fromZon(gpa, data);
    defer m.deinit(gpa);

    try t.expectEqualStrings("test-profile", m.name);
    try t.expect(m.shared);
    try t.expectEqual(@as(u64, 12345), m.created_at);
}

test "manifest: fromZon reads an old isolated manifest" {
    const gpa = t.allocator;
    const data =
        \\{
        \\    .name = ".work",
        \\    .shared = false,
        \\    .created_at = 0x0,
        \\}
    ;

    const m = try Manifest.fromZon(gpa, data);
    defer m.deinit(gpa);

    try t.expectEqualStrings("work", m.name);
    try t.expect(!m.shared);
    try t.expectEqual(@as(u64, 0), m.created_at);
}

test "manifest: a damaged file still loads when it says shared or not" {
    const gpa = t.allocator;

    const partial = try Manifest.fromZon(gpa, ".{ .shared = false, .created_at = not-a-number }");
    defer partial.deinit(gpa);
    try t.expectEqualStrings("", partial.name);
    try t.expect(!partial.shared);
    try t.expectEqual(@as(u64, 0), partial.created_at);
}

test "manifest: a file that does not say shared or not is refused" {
    // Before, such a file counted as shared. An isolated profile with an emptied
    // manifest then got links to the user's real settings.
    try t.expectError(error.InvalidManifest, Manifest.fromZon(t.allocator, ""));
    try t.expectError(error.InvalidManifest, Manifest.fromZon(t.allocator, ".{ .name = \"work\", .created_at = 0x1 }"));
    try t.expectError(error.InvalidManifest, Manifest.fromZon(t.allocator, ".{ .name = \"work\", .shared = maybe }"));
}

test "manifest: round-trip" {
    const gpa = t.allocator;
    const original: Manifest = .{ .name = @constCast("roundtrip"), .shared = true, .created_at = 99999 };

    const zon = try original.toZon(gpa);
    defer gpa.free(zon);
    const parsed = try Manifest.fromZon(gpa, zon);
    defer parsed.deinit(gpa);

    try t.expectEqualStrings(original.name, parsed.name);
    try t.expectEqual(original.shared, parsed.shared);
    try t.expectEqual(original.created_at, parsed.created_at);
}

test "manifest: round-trip with no-share" {
    const gpa = t.allocator;
    const original: Manifest = .{ .name = @constCast("isolated-trip"), .shared = false, .created_at = 0xdeadbeef };

    const zon = try original.toZon(gpa);
    defer gpa.free(zon);
    const parsed = try Manifest.fromZon(gpa, zon);
    defer parsed.deinit(gpa);

    try t.expectEqualStrings(original.name, parsed.name);
    try t.expectEqual(original.shared, parsed.shared);
    try t.expectEqual(original.created_at, parsed.created_at);
}
