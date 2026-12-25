//! `mcc uninstall`: remove mcc's data and its binary. `~/.claude` is never touched.
const std = @import("std");
const Io = std.Io;
const Context = @import("../shared/context.zig").Context;
const fsx = @import("../shared/fsx.zig");
const install = @import("../shared/install.zig");
const prompt = @import("../shared/prompt.zig");
const lock = @import("../profile/lock.zig");
const profile = @import("../profile/profile.zig");

/// The data dir gets this name while its files are being removed.
const removing_suffix = ".removing";

/// `assume_yes` skips the question (`--yes`).
pub fn run(ctx: Context, assume_yes: bool) !void {
    const data_dir = ctx.paths.mcc_dir;
    const data_exists = fsx.exists(ctx.io, data_dir);
    // The data dir can be a link to a dir somewhere else. Then only the link goes.
    const data_link = fsx.readLink(ctx.io, ctx.arena, data_dir);
    // An uninstall that was stopped half way left the rest of the data under this name.
    const leftover = try ctx.arena.print("{s}" ++ removing_suffix, .{data_dir});
    const leftover_exists = fsx.exists(ctx.io, leftover) or fsx.isSymlink(ctx.io, leftover);

    // A running claude still writes into its profile. Do not delete the dir under it.
    var locks: Locks = .{};
    defer locks.release(ctx.io);
    try locks.takeNew(ctx);

    // Under a link at the top everything stays anyway.
    const kept: []const Link = if (data_link == null) try linksToOtherDirs(ctx) else &.{};

    // If we cannot find our own binary, we still remove the data.
    const exe_path = install.exePath(ctx.io, ctx.arena);
    // Homebrew owns its binaries. Deleting one by hand would confuse brew.
    const brew_managed = if (exe_path) |path| install.isBrewManaged(path) else false;

    // Say exactly what goes away before asking. Nobody should have to guess.
    ctx.log.info("The following will be removed:", .{});
    if (data_link) |target| {
        ctx.log.info("  - data:   {s}  (a link: only the link is removed, {s} is kept)", .{ data_dir, target });
    } else if (data_exists) {
        ctx.log.info("  - data:   {s}  (all profiles; ~/.claude is untouched)", .{data_dir});
    } else {
        ctx.log.info("  - data:   none ({s} does not exist)", .{data_dir});
    }
    if (leftover_exists) {
        ctx.log.info("  - data:   {s}  (left by an uninstall that did not finish)", .{leftover});
    }
    for (kept) |link| {
        ctx.log.info("  - kept:   {s}  ({s} is only a link to it)", .{ link.target, link.path });
    }
    if (exe_path) |path| {
        if (brew_managed) {
            ctx.log.info("  - binary: {s}  (Homebrew-managed, will NOT be deleted)", .{path});
            ctx.log.warn("mcc was installed via Homebrew; run 'brew uninstall mcc' to remove the binary.", .{});
        } else {
            ctx.log.info("  - binary: {s}", .{path});
        }
    }

    if (!assume_yes) {
        // The question can stay open for a long time. Do not hold the profiles that long:
        // a run that finds its profile held for so long takes us for an old mcc, and starts.
        locks.release(ctx.io);
        if (!prompt.confirm(ctx.io, "Continue?")) {
            ctx.log.info("uninstall cancelled", .{});
            return;
        }
    }
    // Lock the profiles for the removal. Also the ones that were made meanwhile.
    try locks.takeNew(ctx);

    var failed = false;

    if (data_exists or data_link != null or leftover_exists) {
        if (removeData(ctx.io, data_dir, leftover, &locks)) |left| {
            if (data_link) |target| {
                // It can hold API keys. Do not let the user think it is gone.
                ctx.log.warn("removed the link {s}. Your profiles are still in {s}: remove that dir yourself", .{ data_dir, target });
            } else if (left == .empty_dir) {
                const stays = if (fsx.exists(ctx.io, data_dir)) data_dir else leftover;
                ctx.log.warn("removed everything in {s}. The dir itself stays: a disk is mounted there", .{stays});
            } else {
                ctx.log.info("removed {s}", .{data_dir});
            }
            for (kept) |link| {
                ctx.log.warn("{s} is still there, {s} was only a link to it: remove that dir yourself", .{ link.target, link.path });
            }
        } else |err| {
            // After the move the rest is under the other name.
            const rest = if (fsx.exists(ctx.io, leftover) or fsx.isSymlink(ctx.io, leftover)) leftover else data_dir;
            ctx.log.err("failed to remove {s}: {t}", .{ rest, err });
            failed = true;
        }
    }

    if (exe_path) |path| {
        if (brew_managed) {
            ctx.log.info("left binary in place (use 'brew uninstall mcc')", .{});
        } else if (failed) {
            // The user needs it to finish the job.
            ctx.log.info("left the binary in place. Fix the problem above, then run 'mcc uninstall' again", .{});
        } else if (fsx.remove(ctx.io, path)) {
            // Deleting a running program is fine: it stays alive until we exit.
            ctx.log.info("removed {s}", .{path});
        } else |err| {
            ctx.log.err("could not remove binary {s}: {t}. Remove it manually (you may need sudo)", .{ path, err });
            failed = true;
        }
    }

    if (failed) return error.Reported;
    ctx.log.info("mcc uninstalled.", .{});
}

/// The locks of the profiles, held alone: no profile can start while we have them.
const Locks = struct {
    files: std.ArrayList(Io.File) = .empty,
    /// The profile dirs we hold, by their real path.
    dirs: std.ArrayList([]const u8) = .empty,

    /// Lock every profile that is not locked yet. Fails when one of them runs.
    fn takeNew(self: *Locks, ctx: Context) !void {
        next: for (profile.names(ctx, ctx.arena) catch &.{}) |name| {
            const dir = try ctx.paths.profileDir(ctx.arena, name);
            // Two names can lead to one dir. Its lock is ours already then.
            const real = fsx.realPath(ctx.io, ctx.arena, dir) orelse dir;
            for (self.dirs.items) |have| {
                if (std.mem.eql(u8, have, real)) continue :next;
            }
            const lock_path = try ctx.paths.lockPath(ctx.arena, name);
            // A dir we cannot lock is one that no claude runs in either.
            const held = lock.tryAcquire(ctx.io, lock_path, .exclusive) catch continue orelse
                return ctx.fail("profile '{s}' is running. Close it first, then run the uninstall again", .{name});
            try self.files.append(ctx.arena, held);
            try self.dirs.append(ctx.arena, real);
        }
    }

    /// Give all of them back. Calling it again does nothing.
    fn release(self: *Locks, io: Io) void {
        for (self.files.items) |file| lock.release(io, file);
        self.files.clearRetainingCapacity();
        self.dirs.clearRetainingCapacity();
    }
};

/// What is left of a dir after we removed it.
const Left = enum { nothing, empty_dir };

/// Remove the data dir, and what an earlier uninstall left behind.
///
/// The dir is moved out of the way first, in one step. Removing its files takes time
/// and deletes the lock files too. After the move no profile can start meanwhile.
fn removeData(io: Io, data_dir: []const u8, leftover: []const u8, locks: *Locks) !Left {
    _ = try removeDir(io, leftover);
    const moved = if (fsx.rename(io, data_dir, leftover)) true else |err| switch (err) {
        // Only the leftover was there.
        error.FileNotFound => return .nothing,
        // It cannot be moved, like a dir in a home we cannot write to. Its files go where they are.
        else => false,
    };
    // Close the lock files before they are removed: a network disk cannot remove an open file.
    locks.release(io);
    if (!moved) return removeDir(io, data_dir);

    const left = try removeDir(io, leftover);
    // A disk is mounted there, and it moved with the name. Give it its name back.
    if (left == .empty_dir) fsx.rename(io, leftover, data_dir) catch {};
    return left;
}

/// Remove a dir and everything in it. A link is removed, never followed.
/// A dir that a disk is mounted on cannot go: it is emptied, and it stays.
fn removeDir(io: Io, path: []const u8) !Left {
    try fsx.removeContents(io, path);
    fsx.removeAll(io, path) catch |err| switch (err) {
        error.FileBusy => return .empty_dir,
        else => return err,
    };
    return .nothing;
}

const Link = struct { path: []const u8, target: []const u8 };

/// The links in the data dir that lead to a dir somewhere else.
/// Removing the data dir removes these links, not the data they point at.
/// That data can hold API keys and logins, so the user must hear about it.
fn linksToOtherDirs(ctx: Context) ![]const Link {
    var found: std.ArrayList(Link) = .empty;
    if (try linkOut(ctx, ctx.paths.profiles_dir)) |link| {
        try found.append(ctx.arena, link);
        // Everything under it stays.
        return found.items;
    }
    for (profile.names(ctx, ctx.arena) catch &.{}) |name| {
        if (try linkOut(ctx, try ctx.paths.profileDir(ctx.arena, name))) |link| {
            try found.append(ctx.arena, link);
            continue;
        }
        if (try linkOut(ctx, try ctx.paths.profileConfigDir(ctx.arena, name))) |link| try found.append(ctx.arena, link);
    }
    // A profile on a disk that is not plugged in. Its data is out of reach, so it stays too.
    for (profile.brokenLinks(ctx, ctx.arena) catch &.{}) |name| {
        if (try linkOut(ctx, try ctx.paths.profileDir(ctx.arena, name))) |link| try found.append(ctx.arena, link);
    }
    return found.items;
}

/// The link at `path` and the full path of where it leads.
/// Null when `path` is no link, or leads to a place inside the data dir: that goes away with it.
fn linkOut(ctx: Context, path: []const u8) !?Link {
    const written = fsx.readLink(ctx.io, ctx.arena, path) orelse return null;
    // A link can be written as "../x". Show the full path, so the user can find the dir.
    const parent = std.fs.path.dirname(path) orelse ".";
    const target = try std.fs.path.resolveAlloc(ctx.arena, &.{ parent, written });
    // Nothing is there now: it cannot be inside the data dir.
    const real = fsx.realPath(ctx.io, ctx.arena, path) orelse return .{ .path = path, .target = target };
    const data_dir = fsx.realPath(ctx.io, ctx.arena, ctx.paths.mcc_dir) orelse ctx.paths.mcc_dir;
    const inside = std.mem.startsWith(u8, real, data_dir) and (real.len == data_dir.len or real[data_dir.len] == '/');
    return if (inside) null else .{ .path = path, .target = real };
}
