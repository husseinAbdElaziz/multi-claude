//! mcc: run Claude Code with separate profiles.
//!
//! This file turns the command line into a `Command` and hands it to the
//! module that does the work. It also re-exports the modules for the tests.
const std = @import("std");

pub const cli = @import("cli/cli.zig");
pub const config = @import("shared/config.zig");
pub const context = @import("shared/context.zig");
pub const fsx = @import("shared/fsx.zig");
pub const httpx = @import("shared/httpx.zig");
pub const install = @import("shared/install.zig");
pub const jsonw = @import("shared/jsonw.zig");
pub const log = @import("shared/log.zig");
pub const proc = @import("shared/proc.zig");
pub const prompt = @import("shared/prompt.zig");
pub const suggest = @import("shared/suggest.zig");
pub const profile = @import("profile/profile.zig");
pub const manifest = @import("profile/manifest.zig");
pub const resources = @import("profile/resources.zig");
pub const composer = @import("profile/composer.zig");
pub const lock = @import("profile/lock.zig");
pub const provider = @import("provider/provider.zig");
pub const providers = @import("provider/providers.zig");
pub const proxy = @import("proxy/proxy.zig");
pub const translator = @import("proxy/translator.zig");
pub const launcher = @import("launcher/launcher.zig");
pub const web = @import("web/web.zig");
pub const doctor = @import("commands/doctor.zig");
pub const update = @import("commands/update.zig");
pub const uninstall = @import("commands/uninstall.zig");

const Context = context.Context;

/// Returns the exit code of the process.
pub fn main(init: std.process.Init) !u8 {
    // First of all: it repairs what we print to.
    proc.init();
    const arena = init.arena.allocator();

    // Skip the program name.
    const raw_args = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, raw_args.len -| 1);
    for (args, raw_args[@min(1, raw_args.len)..]) |*arg, raw| arg.* = raw;

    var problem: cli.Problem = .{};
    const parsed = cli.parse(args, &problem) catch {
        const logger: log.Log = .init(init.io, init.environ_map, false);
        if (problem.arg.len > 0) {
            logger.err("{s}: '{s}'", .{ problem.message, problem.arg });
        } else {
            logger.err("{s}", .{problem.message});
        }
        logger.info("run 'mcc --help' to see how to use mcc", .{});
        return 2;
    };
    const logger: log.Log = .init(init.io, init.environ_map, parsed.verbose);

    // These two need nothing from the machine, not even a home dir.
    switch (parsed.command) {
        .help => return printStdout(init.io, cli.usage),
        .version => return printStdout(init.io, "mcc " ++ update.current_version ++ "\n"),
        else => {},
    }

    // Inside an mcc session, start from what the user had before that session.
    try launcher.restoreUserEnv(init.environ_map);

    const ctx: Context = .{
        .arena = arena,
        .gpa = init.gpa,
        .io = init.io,
        .env = init.environ_map,
        .log = logger,
        .paths = config.Paths.init(arena, init.io, init.environ_map) catch |err| {
            logger.err("cannot find your home directory ({t}). Is HOME set?", .{err});
            return 1;
        },
    };

    return run(ctx, parsed.command) catch |err| switch (err) {
        // The user already got the message.
        error.Reported => 1,
        else => {
            // Something we did not plan for. `--verbose` lets Zig print where it came from.
            if (parsed.verbose) return err;
            logger.err("unexpected error: {t} (run with --verbose for details)", .{err});
            return 1;
        },
    };
}

fn run(ctx: Context, command: cli.Command) !u8 {
    switch (command) {
        // `doctor` reports such a link, and `uninstall` removes it.
        .doctor, .uninstall => {},
        else => try requireDataDirs(ctx),
    }
    switch (command) {
        .run => |r| {
            // "default" is the name of the profile that is the real claude dir.
            const name = if (r.profile) |p| (if (profile.isDefault(p)) null else p) else null;
            return launcher.run(ctx, name, r.claude_args);
        },
        .new => |n| try profile.create(ctx, n.profile, n.shared),
        .delete => |name| try profile.delete(ctx, name),
        .ls => try profile.list(ctx),
        .which => |name| try profile.which(ctx, name),
        .doctor => try doctor.check(ctx),
        .update => |u| return update.run(ctx, u.force),
        .uninstall => |u| try uninstall.run(ctx, u.yes),
        .ui => |u| try web.serve(ctx, u.port),
        .proxy => |name| try proxy.run(ctx, name),
        .help, .version => unreachable, // handled in `main`
    }
    return 0;
}

/// mcc's own dirs can be links, to another disk for example. Stop when such a link leads nowhere.
/// Going on would look like "no profiles and no provider", and claude would start without them.
fn requireDataDirs(ctx: Context) !void {
    for ([_][]const u8{ ctx.paths.mcc_dir, ctx.paths.profiles_dir }) |dir| {
        if (fsx.brokenLinkTarget(ctx.io, ctx.arena, dir)) |target|
            return ctx.fail("{s} is a link to {s}, and that is not there. Is a disk not plugged in?", .{ dir, target });
    }
}

test {
    // Run the tests of every module listed at the top.
    std.testing.refAllDecls(@This());
}

fn printStdout(io: std.Io, text: []const u8) u8 {
    std.Io.File.stdout().writeStreamingAll(io, text) catch return 1;
    return 0;
}
