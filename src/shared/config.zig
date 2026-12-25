//! Where mcc keeps things on disk.
//! Every path in the project is built here.
const std = @import("std");
const Allocator = std.mem.Allocator;
const join = std.fs.path.join;

/// A dir in `profiles` with this in front of its name is a deleted profile, not a profile.
pub const trash_prefix = ".deleted-";
/// And with this it is a profile that `mcc new` is still making.
pub const staging_prefix = ".new-";

pub const Paths = struct {
    /// The user's real claude dir. This is the "default" profile.
    /// mcc never changes it.
    claude_dir: []const u8,
    /// mcc's own dir: `~/.multi-claude`.
    mcc_dir: []const u8,
    /// `~/.multi-claude/profiles`.
    profiles_dir: []const u8,

    pub fn init(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map) !Paths {
        const home = try fullPath(arena, io, env.get("HOME") orelse "");
        if (home.len == 0) return error.HomeDirectoryNotFound;
        return fromHome(arena, home, try fullPath(arena, io, env.get("CLAUDE_CONFIG_DIR") orelse ""));
    }

    /// Same as `init`, but with the inputs passed in. Tests use a fake home.
    pub fn fromHome(arena: Allocator, home: []const u8, claude_config_dir: ?[]const u8) !Paths {
        const mcc_dir = try join(arena, &.{ home, ".multi-claude" });
        const profiles_dir = try join(arena, &.{ mcc_dir, "profiles" });

        // $CLAUDE_CONFIG_DIR wins over ~/.claude.
        // But inside an mcc session it points at a profile.
        // That is not the user's real dir, so we skip it.
        const custom = claude_config_dir orelse "";
        const claude_dir = if (custom.len > 0 and !isInside(custom, profiles_dir))
            try arena.dupe(u8, custom)
        else
            try join(arena, &.{ home, ".claude" });

        return .{ .claude_dir = claude_dir, .mcc_dir = mcc_dir, .profiles_dir = profiles_dir };
    }

    /// True when `path` is inside one of mcc's profiles.
    pub fn isProfilePath(self: Paths, path: []const u8) bool {
        return isInside(path, self.profiles_dir);
    }

    /// `~/.multi-claude/profiles/<name>`
    pub fn profileDir(self: Paths, allocator: Allocator, name: []const u8) ![]u8 {
        return join(allocator, &.{ self.profiles_dir, name });
    }

    /// The dir claude uses for this profile (`CLAUDE_CONFIG_DIR`).
    pub fn profileConfigDir(self: Paths, allocator: Allocator, name: []const u8) ![]u8 {
        return join(allocator, &.{ self.profiles_dir, name, "config" });
    }

    pub fn manifestPath(self: Paths, allocator: Allocator, name: []const u8) ![]u8 {
        return join(allocator, &.{ self.profiles_dir, name, "manifest.zon" });
    }

    /// Where a profile is moved before its files are removed.
    /// It is next to the profile, so the move never has to cross to another disk.
    /// The dot makes it a name that no profile can have.
    pub fn trashPath(self: Paths, allocator: Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/" ++ trash_prefix ++ "{s}", .{ self.profiles_dir, name });
    }

    /// Held while claude runs, so a profile runs only once at a time.
    pub fn lockPath(self: Paths, allocator: Allocator, name: []const u8) ![]u8 {
        return join(allocator, &.{ self.profiles_dir, name, "run.lock" });
    }

    /// `profile == null` is the global file used by every profile without its own.
    pub fn providerPath(self: Paths, allocator: Allocator, profile: ?[]const u8) ![]u8 {
        if (profile) |name| return join(allocator, &.{ self.profiles_dir, name, "provider.json" });
        return join(allocator, &.{ self.mcc_dir, "provider.json" });
    }

    /// Remembers when we last asked GitHub for a new version.
    pub fn updateCachePath(self: Paths, allocator: Allocator) ![]u8 {
        return join(allocator, &.{ self.mcc_dir, ".update_check" });
    }
};

/// A relative path counts from where mcc was started.
/// Our links live somewhere else, so they need the full path.
fn fullPath(arena: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return path;
    const cwd = std.process.currentPathAlloc(io, arena) catch return path;
    return std.fs.path.resolveAlloc(arena, &.{ cwd, path });
}

fn isInside(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or path[dir.len] == '/';
}

test "init: a relative HOME becomes a full path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", "rel/home");
    const paths = try Paths.init(arena, std.testing.io, &env);
    try std.testing.expect(std.fs.path.isAbsolute(paths.claude_dir));
    try std.testing.expect(std.mem.endsWith(u8, paths.claude_dir, "/rel/home/.claude"));
    try std.testing.expect(std.fs.path.isAbsolute(paths.profiles_dir));
}

test "init: a relative CLAUDE_CONFIG_DIR becomes a full path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", "/home/me");
    try env.put("CLAUDE_CONFIG_DIR", "rel/claude");
    const paths = try Paths.init(arena, std.testing.io, &env);
    try std.testing.expect(std.fs.path.isAbsolute(paths.claude_dir));
    try std.testing.expect(std.mem.endsWith(u8, paths.claude_dir, "/rel/claude"));

    // A full path stays as it is. No HOME is an error.
    try env.put("CLAUDE_CONFIG_DIR", "/etc/claude");
    try std.testing.expectEqualStrings("/etc/claude", (try Paths.init(arena, std.testing.io, &env)).claude_dir);
    _ = env.swapRemove("HOME");
    try std.testing.expectError(error.HomeDirectoryNotFound, Paths.init(arena, std.testing.io, &env));
}
