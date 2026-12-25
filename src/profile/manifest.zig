//! A profile's `manifest.zon`: its name, sharing mode, and creation time.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fsx = @import("../shared/fsx.zig");

pub const Manifest = struct {
    /// Owned. Free it with `deinit`.
    name: []u8,
    /// True: settings, skills and plugins are links to the default profile.
    /// False: the profile is fully on its own.
    shared: bool,
    /// Unix time in seconds.
    created_at: u64,

    pub fn deinit(self: Manifest, allocator: Allocator) void {
        allocator.free(self.name);
    }

    pub fn toZon(self: Manifest, allocator: Allocator) ![]u8 {
        return allocator.print(
            \\.{{
            \\    .name = "{s}",
            \\    .shared = {},
            \\    .created_at = 0x{x},
            \\}}
            \\
        , .{ self.name, self.shared, self.created_at });
    }

    /// Reads the three fields we know and ignores the rest.
    /// A missing name or time keeps its default, so a slightly damaged file still loads.
    /// But `.shared` must be there: a wrong guess would link an isolated profile
    /// to the user's real settings.
    ///
    /// This is not a full ZON parser on purpose.
    /// Files written by mcc 0.6 and older are not valid ZON:
    /// they start with `{` and store the name as ".name".
    pub fn fromZon(allocator: Allocator, data: []const u8) !Manifest {
        var name: []const u8 = "";
        if (fieldValue(data, ".name")) |raw| {
            name = std.mem.trim(u8, raw, "\"");
            // Old files have a stray dot in front of the name.
            if (std.mem.startsWith(u8, name, ".")) name = name[1..];
        }

        const shared_text = fieldValue(data, ".shared") orelse return error.InvalidManifest;
        const shared = if (std.mem.eql(u8, shared_text, "true"))
            true
        else if (std.mem.eql(u8, shared_text, "false"))
            false
        else
            return error.InvalidManifest;

        // Base 0 reads the "0x" prefix.
        const created_at = if (fieldValue(data, ".created_at")) |raw|
            std.fmt.parseUnsigned(u64, raw, 0) catch 0
        else
            0;

        return .{ .name = try allocator.dupe(u8, name), .shared = shared, .created_at = created_at };
    }

    /// The text after `<key> =`, up to the end of that field.
    fn fieldValue(data: []const u8, key: []const u8) ?[]const u8 {
        const key_at = std.mem.find(u8, data, key) orelse return null;
        const rest = data[key_at + key.len ..];
        const eq_at = std.mem.findScalar(u8, rest, '=') orelse return null;
        const value = rest[eq_at + 1 ..];
        const end = std.mem.findAny(u8, value, ",\n}") orelse value.len;
        return std.mem.trim(u8, value[0..end], " \t\r");
    }

    pub fn save(self: Manifest, io: Io, allocator: Allocator, path: []const u8) !void {
        const content = try self.toZon(allocator);
        defer allocator.free(content);
        try fsx.atomicWrite(io, path, content);
    }

    pub fn load(io: Io, allocator: Allocator, path: []const u8) !Manifest {
        const data = try fsx.readFile(io, allocator, path);
        defer allocator.free(data);
        return fromZon(allocator, data);
    }
};
