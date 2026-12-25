//! Create, delete, list and look up profiles.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("../shared/config.zig");
const fsx = @import("../shared/fsx.zig");
const suggest = @import("../shared/suggest.zig");
const Context = @import("../shared/context.zig").Context;
const Manifest = @import("manifest.zig").Manifest;
const composer = @import("composer.zig");
const lock = @import("lock.zig");

/// The name of the profile that is the user's real claude dir.
pub const default_name = "default";

/// Words mcc uses as commands. A profile with such a name could never be run.
const reserved_names = [_][]const u8{
    default_name, "new",       "delete", "ls",   "which",     "doctor",
    "update",     "uninstall", "ui",     "help", "__proxy__",
};

/// Only letters, digits, '-' and '_', at most 64 chars.
/// So a name is always one safe path part: no "..", no "/".
/// It cannot start with '-': on the command line that would be an option.
pub fn validateName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-') return false;
    for (name) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

pub fn isDefault(name: []const u8) bool {
    return std.mem.eql(u8, name, default_name);
}

pub fn isReserved(name: []const u8) bool {
    for (reserved_names) |reserved| {
        if (std.mem.eql(u8, name, reserved)) return true;
    }
    return false;
}

fn checkName(ctx: Context, name: []const u8) !void {
    if (validateName(name)) return;
    return ctx.fail("invalid profile name '{s}': use letters, digits, '-' or '_' (max 64), not starting with '-'", .{name});
}

/// The names of all profiles on disk, sorted. They live in `arena`.
/// A dir with another kind of name is not a profile: no command could use it.
pub fn names(ctx: Context, arena: Allocator) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (try fsx.listSubdirs(ctx.io, arena, ctx.paths.profiles_dir)) |name| {
        if (validateName(name)) try found.append(arena, name);
    }
    return found.items;
}

/// Profiles whose delete was cut short. Their files are still on disk, in the trash.
pub fn unfinishedDeletes(ctx: Context, arena: Allocator) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (try fsx.listSubdirs(ctx.io, arena, ctx.paths.profiles_dir)) |dir| {
        if (!std.mem.startsWith(u8, dir, config.trash_prefix)) continue;
        const name = dir[config.trash_prefix.len..];
        if (validateName(name)) try found.append(arena, name);
    }
    return found.items;
}

/// What a `mcc new` that was stopped half way left behind: the names of its dirs in `profiles`.
pub fn unfinishedCreates(ctx: Context, arena: Allocator) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (try fsx.listSubdirs(ctx.io, arena, ctx.paths.profiles_dir)) |dir| {
        if (std.mem.startsWith(u8, dir, config.staging_prefix)) try found.append(arena, dir);
    }
    return found.items;
}

/// Profiles that are a link to a place that is not there, like a disk that is not plugged in.
/// They are not in `names`: nothing can run in them.
pub fn brokenLinks(ctx: Context, arena: Allocator) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (try fsx.listBrokenLinks(ctx.io, arena, ctx.paths.profiles_dir)) |name| {
        if (validateName(name)) try found.append(arena, name);
    }
    return found.items;
}

/// Where profile `name` points, when it is such a link.
fn brokenLinkTarget(ctx: Context, name: []const u8) !?[]const u8 {
    if (!isIn(try brokenLinks(ctx, ctx.arena), name)) return null;
    return fsx.readLink(ctx.io, ctx.arena, try ctx.paths.profileDir(ctx.arena, name));
}

/// Like `names`, but with a message for the user when the dir cannot be read.
fn namesOrFail(ctx: Context) ![]const []const u8 {
    return names(ctx, ctx.arena) catch |err|
        return ctx.fail("could not read {s} ({t})", .{ ctx.paths.profiles_dir, err });
}

fn isIn(known: []const []const u8, name: []const u8) bool {
    for (known) |one| {
        if (std.mem.eql(u8, one, name)) return true;
    }
    return false;
}

/// Fail with a clear message unless profile `name` exists.
pub fn requireExisting(ctx: Context, name: []const u8) !void {
    try checkName(ctx, name);
    // Compare with the names on disk. Asking "is there a dir Work?" is not enough:
    // on a Mac that is also true for "work", and claude would take the two
    // spellings for two profiles.
    const known = try namesOrFail(ctx);
    if (isIn(known, name)) return;
    if (try brokenLinkTarget(ctx, name)) |target|
        return ctx.fail("profile '{s}' is a link to {s}, and that is not there. Is a disk not plugged in?", .{ name, target });
    return failMissing(ctx, name, known);
}

fn failMissing(ctx: Context, name: []const u8, known: []const []const u8) error{Reported} {
    ctx.log.err("profile '{s}' does not exist", .{name});
    if (suggest.closest(name, known)) |near| ctx.log.info("did you mean '{s}'?", .{near});
    return error.Reported;
}

/// Is the profile shared or isolated?
/// Profiles made by old mcc versions can lack a manifest. Those are shared.
pub fn isShared(ctx: Context, name: []const u8) !bool {
    const path = try ctx.paths.manifestPath(ctx.arena, name);
    const manifest = Manifest.load(ctx.io, ctx.arena, path) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    return manifest.shared;
}

/// Take the profile's lock. A run takes it `.shared`, a delete `.exclusive`.
/// Null when another mcc holds it and ours does not fit next to it.
/// Give it back with `lock.release`.
pub fn tryLock(ctx: Context, name: []const u8, mode: Io.File.Lock) !?Io.File {
    const path = try ctx.paths.lockPath(ctx.arena, name);
    return lock.tryAcquire(ctx.io, path, mode) catch |err| switch (err) {
        // It was there a moment ago. Another mcc deleted it just now.
        error.FileNotFound => failMissing(ctx, name, &.{}),
        else => ctx.fail("could not lock profile '{s}': {t}", .{ name, err }),
    };
}

pub fn create(ctx: Context, name: []const u8, shared: bool) !void {
    try checkName(ctx, name);
    if (isReserved(name)) return ctx.fail("'{s}' is a reserved name, pick another one", .{name});

    const dir = try ctx.paths.profileDir(ctx.arena, name);
    fsx.mkdirAll(ctx.io, ctx.paths.profiles_dir) catch |err|
        return ctx.fail("could not create {s} ({t})", .{ ctx.paths.profiles_dir, err });
    // Fail early for a name that is taken. The real check is the rename below.
    if (fsx.exists(ctx.io, dir) or fsx.isSymlink(ctx.io, dir)) return failTaken(ctx, name);
    // Old files in the trash plus a new profile: then "mcc delete <name>" could mean two things.
    const trash = try ctx.paths.trashPath(ctx.arena, name);
    if (fsx.exists(ctx.io, trash) or fsx.isSymlink(ctx.io, trash))
        return ctx.fail("an earlier delete of profile '{s}' did not finish. Run 'mcc delete {s}' first", .{ name, name });

    // Build the profile under a name that no command takes for a profile.
    // It gets its real name in one step, when it is whole. So nobody ever sees half a profile.
    var random: [8]u8 = undefined;
    ctx.io.random(&random);
    const staging = try ctx.arena.print(config.staging_prefix ++ "{s}.{x}", .{ name, &random });
    const staging_dir = try ctx.paths.profileDir(ctx.arena, staging);
    fsx.mkdir(ctx.io, staging_dir) catch |err|
        return ctx.fail("could not create profile '{s}' in {s} ({t})", .{ name, ctx.paths.profiles_dir, err });
    errdefer fsx.removeAll(ctx.io, staging_dir) catch {};

    const manifest: Manifest = .{
        .name = try ctx.arena.dupe(u8, name),
        .shared = shared,
        .created_at = @intCast(@max(0, Io.Timestamp.now(ctx.io, .real).toSeconds())),
    };
    try manifest.save(ctx.io, ctx.arena, try ctx.paths.manifestPath(ctx.arena, staging));
    const config_dir = try ctx.paths.profileConfigDir(ctx.arena, staging);
    try composer.composeInto(ctx.io, ctx.arena, ctx.log, ctx.paths.claude_dir, config_dir, shared);

    // Of two `mcc new` at the same time only one wins, and what already has the name is never touched.
    fsx.renameNoReplace(ctx.io, staging_dir, dir) catch |err| switch (err) {
        error.PathAlreadyExists => return failTaken(ctx, name),
        else => return err,
    };

    ctx.log.info("created profile '{s}' ({s})", .{ name, composer.modeName(shared) });
}

fn failTaken(ctx: Context, name: []const u8) error{Reported} {
    return ctx.fail("profile '{s}' already exists", .{name});
}

/// Delete a profile and all its data.
/// The default profile's files are safe: the profile only holds links to them.
pub fn delete(ctx: Context, name: []const u8) !void {
    if (isDefault(name)) return ctx.fail("cannot delete the 'default' profile", .{});
    try checkName(ctx, name);
    const dir = try ctx.paths.profileDir(ctx.arena, name);
    const trash = try ctx.paths.trashPath(ctx.arena, name);

    const known = try namesOrFail(ctx);
    if (!isIn(known, name)) {
        if (try brokenLinkTarget(ctx, name)) |target| {
            // Nothing of this profile can be reached. Only the link can go.
            fsx.remove(ctx.io, dir) catch |err|
                return ctx.fail("could not delete profile '{s}': {t}", .{ name, err });
            ctx.log.info("deleted profile '{s}'. It was a link to {s}, and that is not there: only the link is removed", .{ name, target });
            return;
        }
        // A delete that was cut short left the profile in the trash. Finish that one.
        if (!fsx.exists(ctx.io, trash) and !fsx.isSymlink(ctx.io, trash)) return failMissing(ctx, name, known);
        try removeTrash(ctx, name, trash);
        ctx.log.info("deleted what was left of profile '{s}'", .{name});
        return;
    }

    // A profile can be a link to a dir somewhere else. Then only the link goes.
    const linked_to = fsx.readLink(ctx.io, ctx.arena, dir);
    // The same for its config dir. That is where the login and the history are.
    const config_linked_to = fsx.readLink(ctx.io, ctx.arena, try ctx.paths.profileConfigDir(ctx.arena, name));

    {
        // A running claude still writes here. Do not delete the dir under it.
        const held = try tryLock(ctx, name, .exclusive) orelse
            return ctx.fail("profile '{s}' is running, close it first", .{name});
        // The lock file is closed before it is removed below: a network disk cannot remove an open file.
        defer lock.release(ctx.io, held);

        // Move it away first, in one step. After that no run can start in it
        // while its files are being removed.
        fsx.removeAll(ctx.io, trash) catch |err|
            return ctx.fail("could not remove {s}, left by an earlier delete ({t})", .{ trash, err });
        fsx.rename(ctx.io, dir, trash) catch |err|
            return ctx.fail("could not delete profile '{s}': {t}", .{ name, err });
    }
    try removeTrash(ctx, name, trash);

    if (linked_to) |target| {
        ctx.log.info("deleted profile '{s}'. It was a link: its data in {s} is kept", .{ name, target });
    } else if (config_linked_to) |target| {
        ctx.log.info("deleted profile '{s}'. Its config dir was a link: the data in {s} is kept", .{ name, target });
    } else {
        ctx.log.info("deleted profile '{s}'", .{name});
    }
}

/// Remove the files of a profile that is already out of the way.
fn removeTrash(ctx: Context, name: []const u8, trash: []const u8) !void {
    fsx.removeAll(ctx.io, trash) catch |err|
        return ctx.fail("profile '{s}' is deleted, but not all of its files could be removed. Remove {s} yourself ({t})", .{ name, trash, err });
}

/// Print one line per profile to stdout: `<name>  (shared|isolated)`.
/// A profile that cannot be used is listed too, with the reason.
pub fn list(ctx: Context) !void {
    const known = try namesOrFail(ctx);
    const broken = try brokenLinks(ctx, ctx.arena);
    if (known.len == 0 and broken.len == 0) {
        ctx.log.info("no profiles yet, create one with: mcc new <name>", .{});
        return;
    }
    for (known) |name| {
        // No guess here: a profile that looks shared but is not would mislead.
        const mode = if (isShared(ctx, name)) |shared| composer.modeName(shared) else |_| "its manifest cannot be read";
        ctx.print("{s}  ({s})\n", .{ name, mode });
    }
    for (broken) |name| {
        const target = fsx.readLink(ctx.io, ctx.arena, try ctx.paths.profileDir(ctx.arena, name)) orelse "?";
        ctx.print("{s}  (a link to {s}, which is not there)\n", .{ name, target });
    }
}

/// Print the config dir claude uses for profile `name`.
pub fn which(ctx: Context, name: []const u8) !void {
    if (isDefault(name)) {
        ctx.print("{s}\n", .{ctx.paths.claude_dir});
        return;
    }
    try requireExisting(ctx, name);
    ctx.print("{s}\n", .{try ctx.paths.profileConfigDir(ctx.arena, name)});
}
