//! The files and dirs of a claude config dir that mcc knows about.
//! To share or unshare something, change one line in `resources`.

/// One file or dir inside the claude config dir.
pub const Resource = struct {
    /// Path inside the config dir, like "settings.json" or "sessions".
    path: []const u8,
    /// Private dirs are created for the profile.
    /// Private files are left for claude to create.
    is_dir: bool,
    /// Shared: a link to the one in `~/.claude`. Private: the profile's own.
    /// A profile made with `--no-share` keeps everything private.
    default_shared: bool,
};

pub const resources: []const Resource = &.{
    // Shared by default: linked to ~/.claude.
    .{ .path = "settings.json", .is_dir = false, .default_shared = true },
    .{ .path = "CLAUDE.md", .is_dir = false, .default_shared = true },
    .{ .path = "skills", .is_dir = true, .default_shared = true },
    .{ .path = "plugins", .is_dir = true, .default_shared = true },

    // Private: every profile has its own.
    .{ .path = "sessions", .is_dir = true, .default_shared = false },
    .{ .path = "history.jsonl", .is_dir = false, .default_shared = false },
    .{ .path = "shell-snapshots", .is_dir = true, .default_shared = false },
    .{ .path = "todos", .is_dir = true, .default_shared = false },
    .{ .path = "projects", .is_dir = true, .default_shared = false },
    .{ .path = "file-history", .is_dir = true, .default_shared = false },
    .{ .path = "paste-cache", .is_dir = true, .default_shared = false },
    .{ .path = "telemetry", .is_dir = true, .default_shared = false },
    .{ .path = "statsig", .is_dir = true, .default_shared = false },
    .{ .path = ".credentials.json", .is_dir = false, .default_shared = false },
};

/// Is this resource shared in a profile with this sharing mode?
pub fn policy(resource: Resource, profile_shared: bool) bool {
    return profile_shared and resource.default_shared;
}
