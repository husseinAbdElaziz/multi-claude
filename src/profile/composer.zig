//! Builds the config dir that claude uses for a profile.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fsx = @import("../shared/fsx.zig");
const resources = @import("resources.zig");
const Context = @import("../shared/context.zig").Context;
const Log = @import("../shared/log.zig").Log;

/// Build or refresh the config dir of profile `name`. Safe to run again.
pub fn compose(ctx: Context, name: []const u8, shared: bool) !void {
    const config_dir = try ctx.paths.profileConfigDir(ctx.arena, name);
    try composeInto(ctx.io, ctx.arena, ctx.log, ctx.paths.claude_dir, config_dir, shared);
    ctx.log.debug("composed config for profile '{s}' ({s})", .{ name, modeName(shared) });
}

pub fn modeName(shared: bool) []const u8 {
    return if (shared) "shared" else "isolated";
}

/// The real work, with the dirs passed in so tests can use fake ones.
///
/// For each known resource:
///   - shared:  a symlink into `claude_dir`, if the source is there
///   - private: an empty dir (files are left for claude to create)
pub fn composeInto(
    io: Io,
    allocator: Allocator,
    log: Log,
    claude_dir: []const u8,
    config_dir: []const u8,
    shared: bool,
) !void {
    try fsx.mkdirAll(io, config_dir);

    for (resources.resources) |resource| {
        const target = try std.fs.path.join(allocator, &.{ config_dir, resource.path });
        defer allocator.free(target);
        const source = try std.fs.path.join(allocator, &.{ claude_dir, resource.path });
        defer allocator.free(source);

        if (fsx.isSymlink(io, target)) {
            // We make no link here, so this one is the user's own. Keep it.
            if (!resources.policy(resource, shared)) continue;
            // Nothing to link to, and this link works. Removing it would only lose something.
            if (!fsx.exists(io, source) and fsx.exists(io, target)) continue;
            // A link in a shared place is ours. Remake it below.
            // That picks up a moved source and drops a broken link.
            try fsx.remove(io, target);
        } else if (fsx.exists(io, target)) {
            // A real file or dir. It is the profile's own data. Keep it.
            continue;
        }

        if (resources.policy(resource, shared)) {
            // No source yet means no link. We never leave a broken one.
            if (fsx.exists(io, source)) {
                try fsx.symlink(io, source, target);
                log.debug("linked {s} -> {s}", .{ target, source });
            }
        } else if (resource.is_dir) {
            try fsx.mkdirAll(io, target);
        }
    }
}
