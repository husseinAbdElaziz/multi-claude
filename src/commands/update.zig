//! `mcc update`, and the "update available" notice shown before a launch.
const std = @import("std");
const build_options = @import("build_options");
const Io = std.Io;
const Context = @import("../shared/context.zig").Context;
const fsx = @import("../shared/fsx.zig");
const install = @import("../shared/install.zig");
const proc = @import("../shared/proc.zig");
const prompt = @import("../shared/prompt.zig");

/// The version of this binary. Set at build time.
pub const current_version = build_options.version;

const install_url = "https://raw.githubusercontent.com/husseinAbdElaziz/multi-claude/main/install.sh";
const latest_api = "https://api.github.com/repos/husseinAbdElaziz/multi-claude/releases/latest";

const one_day = 24 * 60 * 60;

/// Find the release tag in GitHub's "latest release" JSON.
/// A small scan is enough here, and it works on a cut-off answer too.
pub fn extractTag(body: []const u8) ?[]const u8 {
    const key = "\"tag_name\"";
    const key_at = std.mem.find(u8, body, key) orelse return null;
    const after_key = std.mem.trimStart(u8, body[key_at + key.len ..], " :");
    if (!std.mem.startsWith(u8, after_key, "\"")) return null;
    const value = after_key[1..];
    const end = std.mem.findScalar(u8, value, '"') orelse return null;
    return value[0..end];
}

/// True when version `latest` is higher than `current`. Both look like "1.2.3".
/// A part that is not a number counts as 0.
pub fn isNewer(latest: []const u8, current: []const u8) bool {
    var latest_parts = std.mem.splitScalar(u8, latest, '.');
    var current_parts = std.mem.splitScalar(u8, current, '.');
    while (true) {
        const l = latest_parts.next();
        const c = current_parts.next();
        if (l == null and c == null) return false;
        const lv = std.fmt.parseInt(u32, l orelse "0", 10) catch 0;
        const cv = std.fmt.parseInt(u32, c orelse "0", 10) catch 0;
        if (lv != cv) return lv > cv;
    }
}

/// Ask GitHub for the newest release, like "0.6.1".
/// Null when offline, or on any other problem. Waits a few seconds at most.
fn fetchLatestVersion(ctx: Context) ?[]const u8 {
    // One tool, not one after the other: when curl finds no network, wget finds none either.
    const cmd = "if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 3 -A mcc-update " ++ latest_api ++
        "; else wget -qO- --timeout=3 --tries=1 " ++ latest_api ++ "; fi 2>/dev/null";
    const result = std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ "bash", "-c", cmd },
        .environ_map = ctx.env,
        .stdout_limit = .limited(1 << 20),
        // The tools have their own time limit. This one is for a tool that hangs anyway.
        .timeout = .{ .duration = .{ .raw = .fromSeconds(6), .clock = .awake } },
    }) catch return null;

    const tag = extractTag(result.stdout) orelse return null;
    const version = std.mem.trimStart(u8, tag, "v");
    return if (version.len > 0) version else null;
}

/// What we remember between runs, in `~/.multi-claude/.update_check`.
/// One value per line.
const Cache = struct {
    /// When we last asked GitHub (unix seconds).
    checked_at: i64 = 0,
    /// The newest version GitHub told us about.
    latest: []const u8 = "",
    /// When the user last said no to an update.
    declined_at: i64 = 0,

    fn load(ctx: Context, path: []const u8) Cache {
        const raw = fsx.readFile(ctx.io, ctx.arena, path) catch return .{};
        var lines = std.mem.splitScalar(u8, raw, '\n');
        return .{
            .checked_at = parseTime(lines.next()),
            .latest = std.mem.trim(u8, lines.next() orelse "", " \r"),
            .declined_at = parseTime(lines.next()),
        };
    }

    fn parseTime(line: ?[]const u8) i64 {
        return std.fmt.parseInt(i64, std.mem.trim(u8, line orelse "", " \r"), 10) catch 0;
    }

    /// Best effort. A cache we cannot write only means we ask GitHub again next time.
    fn save(self: Cache, ctx: Context, path: []const u8) void {
        const text = ctx.arena.print("{d}\n{s}\n{d}\n", .{ self.checked_at, self.latest, self.declined_at }) catch return;
        fsx.atomicWrite(ctx.io, path, text) catch {};
    }
};

/// True when `time` is at most a day before `now`.
/// A time in the future does not count: the clock was wrong when we stored it.
fn isWithinLastDay(time: i64, now: i64) bool {
    // `-|` cannot overflow. A damaged cache file can hold any number.
    return time <= now and now -| time < one_day;
}

/// Before a launch: tell the user when a newer mcc exists, and offer to install it.
///
/// Returns an exit code when an update was installed. mcc should then stop,
/// so the user starts the new version.
/// It never fails: an update check must not block a launch.
pub fn offerUpdate(ctx: Context) ?u8 {
    const path = ctx.paths.updateCachePath(ctx.arena) catch return null;
    const now = Io.Timestamp.now(ctx.io, .real).toSeconds();

    var cache = Cache.load(ctx, path);
    if (cache.latest.len == 0 or !isWithinLastDay(cache.checked_at, now)) {
        // Ask GitHub once a day at most.
        // If that fails, store our own version, so we stay quiet until tomorrow.
        cache.latest = fetchLatestVersion(ctx) orelse current_version;
        cache.checked_at = now;
        cache.save(ctx, path);
    }
    if (!isNewer(cache.latest, current_version)) return null;

    // Do not ask when our installer cannot do the update anyway,
    // when nobody can answer or see the question (pipes, CI),
    // and not again on the day the user said no.
    const exe_path = install.exePath(ctx.io, ctx.arena);
    const brew = if (exe_path) |exe| install.isBrewManaged(exe) else false;
    const can_install = if (exe_path) |exe| install.installerCanReplace(exe) else true;
    const interactive = (Io.File.stdin().isTty(ctx.io) catch false) and
        (Io.File.stderr().isTty(ctx.io) catch false);
    if (!can_install or !interactive or isWithinLastDay(cache.declined_at, now)) {
        const how = if (brew) "  (run: brew upgrade mcc)" else if (can_install) "  (run: mcc update)" else "";
        ctx.log.warn("update available: v{s} -> v{s}{s}", .{ current_version, cache.latest, how });
        return null;
    }

    const question = ctx.arena.print("Update mcc v{s} -> v{s} now?", .{ current_version, cache.latest }) catch return null;
    if (!prompt.confirm(ctx.io, question)) {
        cache.declined_at = now;
        cache.save(ctx, path);
        ctx.log.info("skipping update, run `mcc update` later to upgrade", .{});
        return null;
    }

    // If the update fails, launch the version we have.
    const exit_code = installLatest(ctx, false) catch |err| {
        if (err != error.Reported) ctx.log.warn("update failed: {t}", .{err});
        return null;
    } orelse return null;
    if (exit_code != 0) {
        ctx.log.warn("update failed, starting the current version", .{});
        return null;
    }
    ctx.log.info("mcc was updated. Run the command again to use the new version", .{});
    return 0;
}

/// `mcc update [--force]`. Returns the exit code.
pub fn run(ctx: Context, force: bool) !u8 {
    return try installLatest(ctx, force) orelse 0;
}

/// Install the newest release over this binary.
/// Returns the installer's exit code, or null when there was nothing to install.
/// `force` installs even when we are already up to date.
fn installLatest(ctx: Context, force: bool) !?u8 {
    const exe_path = install.exePath(ctx.io, ctx.arena);
    if (exe_path) |path| {
        if (install.isBrewManaged(path)) {
            ctx.log.info("mcc is managed by Homebrew. Update with:", .{});
            ctx.log.info("  brew update && brew upgrade mcc", .{});
            return null;
        }
        if (!install.installerCanReplace(path)) {
            return ctx.fail("this binary is called '{s}'. The installer only replaces a binary called 'mcc', " ++
                "so it cannot update this one. Install the new version yourself", .{std.fs.path.basename(path)});
        }
    }

    var env = try ctx.env.clone(ctx.arena);
    if (fetchLatestVersion(ctx)) |latest| {
        if (!force and !isNewer(latest, current_version)) {
            ctx.log.info("mcc is already up to date (v{s})", .{current_version});
            return null;
        }
        ctx.log.info("Updating mcc v{s} -> v{s}...", .{ current_version, latest });
        // Install exactly the version we just checked.
        try env.put("MCC_VERSION", latest);
    } else {
        ctx.log.warn("could not determine the latest version; installing latest release", .{});
        ctx.log.info("Updating mcc (current: v{s})...", .{current_version});
        // A version left in the shell from an earlier install must not pick an old release now.
        _ = env.swapRemove("MCC_VERSION");
    }

    // Replace the copy that is running, wherever it is on PATH.
    if (exe_path) |path| {
        if (std.fs.path.dirname(path)) |dir| try env.put("MCC_INSTALL_DIR", dir);
    }

    // curl, or wget when there is no curl. The installer goes straight into bash.
    // `pipefail` makes a failed download count as a failed update.
    // What the installer prints are messages, like ours. They go to stderr:
    // stdout can be a pipe that waits for claude's answer.
    const cmd = "exec 1>&2; set -o pipefail; " ++
        "if command -v curl >/dev/null 2>&1; then curl -fsSL --connect-timeout 10 --max-time 300 " ++ install_url ++
        "; else wget -qO- --timeout=10 --tries=2 " ++ install_url ++ "; fi | bash";
    var child = std.process.spawn(ctx.io, .{
        .argv = &.{ "bash", "-c", cmd },
        .environ_map = &env,
    }) catch |err| return ctx.fail("could not start the installer: {t}", .{err});
    const term = child.wait(ctx.io) catch |err| return ctx.fail("update failed: {t}", .{err});
    return proc.exitCode(term);
}

test isWithinLastDay {
    const now = 1_000_000;
    try std.testing.expect(isWithinLastDay(now, now));
    try std.testing.expect(isWithinLastDay(now - one_day + 1, now));
    try std.testing.expect(!isWithinLastDay(now - one_day, now));
    try std.testing.expect(!isWithinLastDay(0, now));
    // Stored while the clock was ahead. Must not silence us until that day comes.
    try std.testing.expect(!isWithinLastDay(now + 5 * one_day, now));
    // A damaged cache file. This used to stop mcc with an overflow.
    try std.testing.expect(!isWithinLastDay(std.math.minInt(i64), now));
    try std.testing.expect(!isWithinLastDay(std.math.maxInt(i64), now));
}

test isNewer {
    try std.testing.expect(isNewer("0.7.0", "0.6.1"));
    try std.testing.expect(isNewer("1.0", "0.9.9"));
    try std.testing.expect(isNewer("0.6.1.1", "0.6.1"));
    try std.testing.expect(!isNewer("0.6.1", "0.6.1"));
    try std.testing.expect(!isNewer("0.6.0", "0.6.1"));
    try std.testing.expect(!isNewer("", "0.6.1"));
}
