//! Starts `claude` for a profile.
//! When the profile has a provider with a URL, the proxy runs next to it.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Context = @import("../shared/context.zig").Context;
const fsx = @import("../shared/fsx.zig");
const install = @import("../shared/install.zig");
const jsonw = @import("../shared/jsonw.zig");
const proc = @import("../shared/proc.zig");
const composer = @import("../profile/composer.zig");
const lock = @import("../profile/lock.zig");
const profile = @import("../profile/profile.zig");
const provider_mod = @import("../provider/provider.zig");
const proxy_mod = @import("../proxy/proxy.zig");
const update = @import("../commands/update.zig");

/// The variables we change in claude's environment.
const changed_variables = [_][]const u8{
    "CLAUDE_CONFIG_DIR",
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_CUSTOM_HEADERS",
};
/// Before we change one of them, the user's own value is kept under this prefix.
/// An mcc that is started inside the session begins from that value again.
const user_value_prefix = "MCC_USER_";

/// Undo what an mcc session around us did to the environment.
/// Call it before anything reads the environment.
///
/// Without it, an mcc inside a session would take the session's profile dir
/// for the user's claude dir, and the session's proxy for the user's own gateway.
pub fn restoreUserEnv(env: *Environ.Map) !void {
    inline for (changed_variables) |name| {
        if (env.get(user_value_prefix ++ name)) |saved| {
            // Empty means the user had not set it.
            if (saved.len > 0) try env.put(name, saved) else _ = env.swapRemove(name);
            _ = env.swapRemove(user_value_prefix ++ name);
        }
    }
}

/// Set a variable for claude, or remove it with null. The user's own value is kept aside first.
fn setForClaude(env: *Environ.Map, comptime name: []const u8, value: ?[]const u8) !void {
    comptime std.debug.assert(isChangedVariable(name));
    if (env.get(user_value_prefix ++ name) == null) {
        try env.put(user_value_prefix ++ name, env.get(name) orelse "");
    }
    if (value) |v| try env.put(name, v) else _ = env.swapRemove(name);
}

fn isChangedVariable(name: []const u8) bool {
    for (changed_variables) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

/// Run claude and wait for it. Returns the exit code mcc should end with.
///
/// `profile_name == null` is the default profile: the user's real claude dir.
/// mcc changes nothing there. It only adds the provider, if one is set.
pub fn run(ctx: Context, profile_name: ?[]const u8, claude_args: []const []const u8) !u8 {
    // An update replaces this binary. Stop, so the user starts the new one.
    if (update.offerUpdate(ctx)) |exit_code| return exit_code;

    const term = try runClaude(ctx, profile_name, claude_args);
    // The proxy is stopped and the lock is free. Now end the way claude ended.
    return proc.endLike(term);
}

/// Start claude, with the proxy if needed, and wait until it ends.
/// The lock and the proxy live only as long as this call.
fn runClaude(ctx: Context, profile_name: ?[]const u8, claude_args: []const []const u8) !std.process.Child.Term {
    // claude's environment: ours, plus what we set below.
    var env = try ctx.env.clone(ctx.arena);

    var lock_file: ?Io.File = null;
    defer if (lock_file) |file| lock.release(ctx.io, file);

    if (profile_name) |name| {
        try profile.requireExisting(ctx, name);
        lock_file = try lockForRun(ctx, name);
        try setForClaude(&env, "CLAUDE_CONFIG_DIR", try ctx.paths.profileConfigDir(ctx.arena, name));
    } else if (env.get("CLAUDE_CONFIG_DIR")) |inherited| {
        // Still a profile dir: we are inside a session of an older mcc, which did not
        // keep the user's own value. "Default" must still mean the default profile.
        if (ctx.paths.isProfilePath(inherited)) _ = env.swapRemove("CLAUDE_CONFIG_DIR");
    }

    const provider = provider_mod.load(ctx.io, ctx.arena, ctx.paths, profile_name) catch |err|
        return ctx.fail("could not read the provider config ({t}). Fix it with: mcc ui", .{err});
    if (provider) |p| if (p.problem()) |problem| {
        return ctx.fail("provider config: {s}. Fix it with: mcc ui", .{problem});
    };

    var proxy: ?std.process.Child = null;
    defer if (proxy) |*child| child.kill(ctx.io);
    if (provider) |p| if (p.api_url != null) {
        proxy = try startProxy(ctx, profile_name, &env);

        const config_dir = env.get("CLAUDE_CONFIG_DIR") orelse ctx.paths.claude_dir;
        if (settingsSetEnv(ctx, config_dir, "ANTHROPIC_BASE_URL")) {
            ctx.log.warn("settings.json sets ANTHROPIC_BASE_URL in its \"env\" block. " ++
                "Claude Code prefers that value, so it can skip this profile's provider", .{});
        }
    };

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, "claude");
    if (provider) |p| if (p.model) |model| try argv.appendSlice(ctx.arena, &.{ "--model", model });
    try argv.appendSlice(ctx.arena, claude_args);

    // From here on we must outlive claude, to stop the proxy and free the lock.
    proc.forwardSignalsToChild(ctx.io);
    var claude = std.process.spawn(ctx.io, .{ .argv = argv.items, .environ_map = &env }) catch |err|
        return ctx.fail("could not start claude ({t}). Is it installed and on your PATH?", .{err});
    proc.setForegroundChild(claude.id);
    defer proc.setForegroundChild(null);
    return proc.waitForeground(&claude);
}

/// How often we try to get the lock of a profile, and the wait between two tries.
/// A run that starts, or a delete, holds the lock alone for a moment only.
const lock_tries = 20;
const lock_wait_ms = 25;

/// Take the lock of a profile for this run, and make its config dir ready.
/// Many runs of one profile share the lock. Returns null when we run without it.
fn lockForRun(ctx: Context, name: []const u8) !?Io.File {
    for (0..lock_tries) |_| {
        if (try profile.tryLock(ctx, name, .exclusive)) |file| {
            // Nobody runs this profile. Prepare its config dir, then let other runs in.
            errdefer lock.release(ctx.io, file);
            try prepare(ctx, name, .compose);
            if (try lock.share(ctx.io, file)) return file;
            // Another mcc took the lock in between. Start over.
            lock.release(ctx.io, file);
            continue;
        }
        if (try profile.tryLock(ctx, name, .shared)) |file| {
            // The profile runs already. A claude uses its config dir, so we leave the links alone.
            errdefer lock.release(ctx.io, file);
            try prepare(ctx, name, .keep);
            return file;
        }
        try ctx.io.sleep(.fromMilliseconds(lock_wait_ms), .awake);
    }
    // Still held alone. Only mcc 0.7.0 and older do that for a whole run.
    try prepare(ctx, name, .keep);
    ctx.log.warn("profile '{s}' is open in an older mcc, which keeps the lock for itself. " ++
        "Starting anyway, without the lock. Close that session to stop this warning", .{name});
    return null;
}

/// Check the profile's manifest. With `.compose`, also make the links in its config dir.
fn prepare(ctx: Context, name: []const u8, links: enum { compose, keep }) !void {
    const shared = profile.isShared(ctx, name) catch |err|
        return ctx.fail("could not read the manifest of profile '{s}' ({t})", .{ name, err });
    if (links == .keep) return;
    composer.compose(ctx, name, shared) catch |err|
        return ctx.fail("could not prepare the config dir of profile '{s}' ({t})", .{ name, err });
}

/// True when the `settings.json` in `config_dir` sets `name` in its "env" block.
/// Claude Code prefers such a value over the one we put in its environment.
fn settingsSetEnv(ctx: Context, config_dir: []const u8, name: []const u8) bool {
    const path = std.fs.path.join(ctx.arena, &.{ config_dir, "settings.json" }) catch return false;
    const text = fsx.readFile(ctx.io, ctx.arena, path) catch return false;
    const root = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}) catch return false;
    if (root != .object) return false;
    const settings_env = jsonw.getObject(&root.object, "env") orelse return false;
    return settings_env.contains(name);
}

/// Start the proxy for this run and point claude's environment at it.
/// The caller kills the returned child when claude is done.
fn startProxy(ctx: Context, profile_name: ?[]const u8, env: *Environ.Map) !std.process.Child {
    const exe = install.exePath(ctx.io, ctx.arena) orelse
        return ctx.fail("could not find the mcc binary to start the provider proxy", .{});

    // A new secret for every run, so only this claude can use this proxy.
    const secret = try proxy_mod.generateSecret(ctx.arena, ctx.io);

    // The proxy gets our own environment. It still has the user's ANTHROPIC_API_KEY.
    var proxy_env = try ctx.env.clone(ctx.arena);
    try proxy_env.put(proxy_mod.secret_env, secret);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ exe, "__proxy__" });
    if (profile_name) |name| try argv.append(ctx.arena, name);
    if (ctx.log.min_level == .debug) try argv.append(ctx.arena, "--verbose");

    var child = std.process.spawn(ctx.io, .{
        .argv = argv.items,
        .environ_map = &proxy_env,
        // We never write to this pipe. It closes when we are gone, also when
        // we are killed. That is how the proxy knows it must stop.
        .stdin = .pipe,
        .stdout = .pipe,
    }) catch |err| return ctx.fail("could not start the provider proxy: {t}", .{err});
    errdefer child.kill(ctx.io);

    // The proxy picks a free port and tells us. It printed the reason if it could not start.
    const port = readPort(ctx.io, &child) orelse
        return ctx.fail("the provider proxy did not start", .{});
    ctx.log.debug("provider proxy listens on port {d}", .{port});

    try setForClaude(env, "ANTHROPIC_BASE_URL", try ctx.arena.print(proxy_mod.local_url ++ "{d}", .{port}));
    // Without the key, Claude Code uses its own login for Claude models
    // and does not ask about a "custom API key". The proxy has the key.
    try setForClaude(env, "ANTHROPIC_API_KEY", null);
    try setForClaude(env, "ANTHROPIC_CUSTOM_HEADERS", try withSecretHeader(
        ctx.arena,
        env.get("ANTHROPIC_CUSTOM_HEADERS") orelse "",
        secret,
    ));
    return child;
}

/// The proxy prints its port as the first line on stdout.
/// Null when it stopped without doing that.
fn readPort(io: Io, child: *std.process.Child) ?u16 {
    const stdout = child.stdout orelse return null;
    var buffer: [32]u8 = undefined;
    var reader = stdout.readerStreaming(io, &buffer);
    const line = (reader.interface.takeDelimiter('\n') catch return null) orelse return null;
    return std.fmt.parseInt(u16, std.mem.trim(u8, line, " \r"), 10) catch null;
}

/// The value for ANTHROPIC_CUSTOM_HEADERS: the user's own headers, plus our secret.
/// Claude Code reads one "Name: value" per line.
fn withSecretHeader(arena: Allocator, existing: []const u8, secret: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, existing, '\n');
    while (lines.next()) |line| {
        // A secret of another mcc session must not stay next to ours.
        if (std.ascii.startsWithIgnoreCase(std.mem.trim(u8, line, " \r"), proxy_mod.secret_header ++ ":")) continue;
        try out.print(arena, "{s}\n", .{line});
    }
    try out.print(arena, "{s}: {s}", .{ proxy_mod.secret_header, secret });
    return out.items;
}

test "restoreUserEnv undoes what setForClaude did" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: Environ.Map = .init(arena);
    try env.put("ANTHROPIC_BASE_URL", "https://gateway.example");
    try env.put("ANTHROPIC_API_KEY", "sk-user");
    try env.put("PATH", "/bin");

    // What the launcher does for a session with a profile and a provider.
    try setForClaude(&env, "CLAUDE_CONFIG_DIR", "/home/me/.multi-claude/profiles/work/config");
    try setForClaude(&env, "ANTHROPIC_BASE_URL", "http://127.0.0.1:4000");
    try setForClaude(&env, "ANTHROPIC_API_KEY", null);
    try setForClaude(&env, "ANTHROPIC_CUSTOM_HEADERS", "X-Mcc-Proxy-Secret: s");
    try std.testing.expectEqualStrings("http://127.0.0.1:4000", env.get("ANTHROPIC_BASE_URL").?);
    try std.testing.expect(env.get("ANTHROPIC_API_KEY") == null);

    // A second change must not overwrite what the user had.
    try setForClaude(&env, "ANTHROPIC_BASE_URL", "http://127.0.0.1:5000");

    // An mcc inside that session sees the user's own values again.
    try restoreUserEnv(&env);
    try std.testing.expect(env.get("CLAUDE_CONFIG_DIR") == null);
    try std.testing.expectEqualStrings("https://gateway.example", env.get("ANTHROPIC_BASE_URL").?);
    try std.testing.expectEqualStrings("sk-user", env.get("ANTHROPIC_API_KEY").?);
    try std.testing.expect(env.get("ANTHROPIC_CUSTOM_HEADERS") == null);
    try std.testing.expectEqualStrings("/bin", env.get("PATH").?);
    // Nothing of ours is left behind.
    try std.testing.expectEqual(@as(usize, 3), env.count());

    // Outside a session there is nothing to undo.
    try restoreUserEnv(&env);
    try std.testing.expectEqual(@as(usize, 3), env.count());
}

test withSecretHeader {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "X-Mcc-Proxy-Secret: new",
        try withSecretHeader(arena, "", "new"),
    );
    // The user's own headers stay.
    try std.testing.expectEqualStrings(
        "X-Team: a\nX-Trace: b\nX-Mcc-Proxy-Secret: new",
        try withSecretHeader(arena, "X-Team: a\nX-Trace: b", "new"),
    );
    // A secret from another mcc session is replaced, not kept next to ours.
    try std.testing.expectEqualStrings(
        "X-Team: a\nX-Mcc-Proxy-Secret: new",
        try withSecretHeader(arena, "X-Team: a\nx-mcc-proxy-secret: old", "new"),
    );
}
