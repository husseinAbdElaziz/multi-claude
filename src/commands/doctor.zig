//! `mcc doctor`: check that mcc can do its job on this machine.
const std = @import("std");
const Context = @import("../shared/context.zig").Context;
const fsx = @import("../shared/fsx.zig");
const profile = @import("../profile/profile.zig");
const resources = @import("../profile/resources.zig");

/// Run all checks and print one line for each.
/// Fails with `error.Reported` when a check found a real problem.
pub fn check(ctx: Context) !void {
    var ok = true;

    if (try findExecutable(ctx, "claude")) |path| {
        ctx.log.info("✓ claude found at {s}", .{path});
    } else {
        ctx.log.err("✗ claude not found on PATH", .{});
        ok = false;
    }

    // Only for information. mcc sets this variable itself when it runs a profile.
    if (ctx.env.get("CLAUDE_CONFIG_DIR")) |value| {
        ctx.log.info("ℹ CLAUDE_CONFIG_DIR is set in this shell: {s}", .{value});
    } else {
        ctx.log.info("ℹ CLAUDE_CONFIG_DIR not set (default profile uses ~/.claude)", .{});
    }

    if (fsx.exists(ctx.io, ctx.paths.claude_dir)) {
        ctx.log.info("✓ claude config found at {s}", .{ctx.paths.claude_dir});
    } else {
        ctx.log.warn("⚠ claude config not found at {s} (run 'claude' first to initialize)", .{ctx.paths.claude_dir});
    }

    // mcc's own dirs can be links, to another disk for example.
    if (fsx.brokenLinkTarget(ctx.io, ctx.arena, ctx.paths.mcc_dir)) |target| {
        ctx.log.err("✗ ~/.multi-claude is a link to {s}, and that is not there", .{target});
        ok = false;
    } else if (fsx.exists(ctx.io, ctx.paths.mcc_dir)) {
        ctx.log.info("✓ ~/.multi-claude exists", .{});
    } else {
        ctx.log.info("ℹ ~/.multi-claude not found (will be created on first 'mcc new')", .{});
    }
    if (fsx.brokenLinkTarget(ctx.io, ctx.arena, ctx.paths.profiles_dir)) |target| {
        ctx.log.err("✗ {s} is a link to {s}, and that is not there", .{ ctx.paths.profiles_dir, target });
        ok = false;
    }

    if (checkProfiles(ctx)) |fine| {
        if (!fine) ok = false;
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        // One more finding, not the end of the checkup.
        else => {
            ctx.log.err("✗ cannot read {s} ({t})", .{ ctx.paths.profiles_dir, err });
            ok = false;
        },
    }

    if (!ok) return ctx.fail("doctor: some checks failed", .{});
    ctx.log.info("doctor: all checks passed", .{});
}

/// Look at every profile and say what is wrong. True when nothing is.
fn checkProfiles(ctx: Context) !bool {
    var fine = true;

    var broken: usize = 0;
    for (try profile.names(ctx, ctx.arena)) |name| {
        const shared = profile.isShared(ctx, name) catch |err| {
            ctx.log.err("✗ profile '{s}': its manifest.zon cannot be read ({t}), so mcc will not start it", .{ name, err });
            fine = false;
            continue;
        };
        broken += try reportBrokenLinks(ctx, name, shared);
    }
    if (broken == 0) {
        ctx.log.info("✓ no broken symlinks in profiles", .{});
    } else {
        ctx.log.err("✗ {d} broken symlink(s) in profiles (running the profile once repairs the ones mcc made)", .{broken});
        fine = false;
    }

    for (try profile.brokenLinks(ctx, ctx.arena)) |name| {
        ctx.log.err("✗ profile '{s}' is a link to a place that is not there (plug the disk in, or run: mcc delete {s})", .{ name, name });
        fine = false;
    }
    // The files of such a profile are still on disk, where `mcc ls` does not show them.
    for (try profile.unfinishedDeletes(ctx, ctx.arena)) |name| {
        ctx.log.err("✗ the delete of profile '{s}' did not finish, some of its files are still there (run: mcc delete {s})", .{ name, name });
        fine = false;
    }
    for (try profile.unfinishedCreates(ctx, ctx.arena)) |dir| {
        ctx.log.err("✗ a 'mcc new' did not finish and left files behind. Remove {s}/{s}", .{ ctx.paths.profiles_dir, dir });
        fine = false;
    }
    return fine;
}

/// Print every link in the profile that points at nothing. Returns how many.
fn reportBrokenLinks(ctx: Context, name: []const u8, shared: bool) !usize {
    var broken: usize = 0;
    const config_dir = try ctx.paths.profileConfigDir(ctx.arena, name);
    for (resources.resources) |resource| {
        const link = try std.fs.path.join(ctx.arena, &.{ config_dir, resource.path });
        // A link that is there, but leads nowhere.
        if (!fsx.isSymlink(ctx.io, link) or fsx.exists(ctx.io, link)) continue;
        broken += 1;
        if (resources.policy(resource, shared)) {
            ctx.log.warn("  broken link: {s}", .{link});
        } else {
            // mcc makes no link here, so it does not repair this one either.
            ctx.log.warn("  broken link (your own, fix or remove it): {s}", .{link});
        }
    }
    return broken;
}

/// The first runnable file called `name` on PATH.
fn findExecutable(ctx: Context, name: []const u8) !?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, ctx.env.get("PATH") orelse "", ':');
    while (dirs.next()) |dir| {
        const candidate = try std.fs.path.join(ctx.arena, &.{ dir, name });
        if (fsx.isExecutable(ctx.io, candidate)) return candidate;
    }
    return null;
}
