//! Tests that touch the disk. Each one works in its own temp "home" dir.
const std = @import("std");
const Src = @import("src");
const fsx = Src.fsx;
const lock = Src.lock;
const profile = Src.profile;
const composer = Src.composer;
const doctor = Src.doctor;
const provider = Src.provider;
const Manifest = Src.manifest.Manifest;
const Context = Src.context.Context;

const t = std.testing;

/// A fake home dir with a `Context` that points into it.
/// So the tests run the real commands and never touch the real home.
const Sandbox = struct {
    tmp: t.TmpDir,
    /// Absolute path of the fake home.
    home: []const u8,
    arena_state: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: Context,

    /// Call on a variable that stays where it is: `ctx` points into it.
    fn init(self: *Sandbox) !void {
        self.tmp = t.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena_state = .init(t.allocator);
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();

        self.home = try self.tmp.dir.realPathFileAlloc(t.io, ".", arena);
        self.env = .init(arena);
        self.ctx = .{
            .arena = arena,
            .gpa = t.allocator,
            .io = t.io,
            .env = &self.env,
            .log = .{ .io = t.io, .silent = true },
            .paths = try .fromHome(arena, self.home, null),
        };
    }

    fn deinit(self: *Sandbox) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    /// A path inside the fake home.
    fn path(self: *Sandbox, parts: []const []const u8) ![]u8 {
        const arena = self.arena_state.allocator();
        return std.fs.path.join(arena, &.{ self.home, try std.fs.path.join(arena, parts) });
    }

    /// A path inside a profile's config dir.
    fn inProfile(self: *Sandbox, name: []const u8, resource: []const u8) ![]u8 {
        const arena = self.arena_state.allocator();
        return std.fs.path.join(arena, &.{ try self.ctx.paths.profileConfigDir(arena, name), resource });
    }

    /// A path inside the fake `~/.claude`.
    fn inClaude(self: *Sandbox, resource: []const u8) ![]u8 {
        return std.fs.path.join(self.arena_state.allocator(), &.{ self.ctx.paths.claude_dir, resource });
    }

    /// Fill the fake `~/.claude` the way claude does on first run.
    fn setupClaudeDir(self: *Sandbox) !void {
        const io = self.ctx.io;
        try fsx.atomicWrite(io, try self.inClaude("settings.json"), "{}");
        try fsx.atomicWrite(io, try self.inClaude("CLAUDE.md"), "# Test Memory\n");
        try fsx.mkdirAll(io, try self.inClaude("skills"));
        try fsx.mkdirAll(io, try self.inClaude("plugins"));
    }
};

test "integration: a shared profile links the shared resources" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();

    try profile.create(ctx, "testprof", true);

    const manifest = try Manifest.load(ctx.io, ctx.arena, try ctx.paths.manifestPath(ctx.arena, "testprof"));
    try t.expectEqualStrings("testprof", manifest.name);
    try t.expect(manifest.shared);
    try t.expect(manifest.created_at > 0);
    try t.expect(try profile.isShared(ctx, "testprof"));

    for ([_][]const u8{ "settings.json", "CLAUDE.md", "skills", "plugins" }) |shared| {
        try t.expect(fsx.isSymlink(ctx.io, try sandbox.inProfile("testprof", shared)));
    }
    // The link really leads to the file in ~/.claude.
    const settings = try fsx.readFile(ctx.io, ctx.arena, try sandbox.inProfile("testprof", "settings.json"));
    try t.expectEqualStrings("{}", settings);

    // Private things are real dirs. Private files are left for claude to create.
    const sessions = try sandbox.inProfile("testprof", "sessions");
    try t.expect(fsx.exists(ctx.io, sessions));
    try t.expect(!fsx.isSymlink(ctx.io, sessions));
    try t.expect(!fsx.exists(ctx.io, try sandbox.inProfile("testprof", ".credentials.json")));
}

test "integration: an isolated profile links nothing" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();

    try profile.create(ctx, "isolated", false);
    try t.expect(!try profile.isShared(ctx, "isolated"));

    for ([_][]const u8{ "sessions", "skills", "plugins" }) |dir| {
        const dir_path = try sandbox.inProfile("isolated", dir);
        try t.expect(fsx.exists(ctx.io, dir_path));
        try t.expect(!fsx.isSymlink(ctx.io, dir_path));
    }
    try t.expect(!fsx.exists(ctx.io, try sandbox.inProfile("isolated", "settings.json")));
}

test "integration: no link is made to something ~/.claude does not have" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    // A fresh machine: claude never ran, so ~/.claude is empty.

    try profile.create(ctx, "fresh", true);
    const settings = try sandbox.inProfile("fresh", "settings.json");
    try t.expect(!fsx.isSymlink(ctx.io, settings));

    // Once claude made the file, the next run links it.
    try sandbox.setupClaudeDir();
    try composer.compose(ctx, "fresh", true);
    try t.expect(fsx.isSymlink(ctx.io, settings));
}

test "integration: composing again repairs links and keeps real files" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();
    try profile.create(ctx, "work", true);

    // A link that points at the wrong place is replaced.
    const settings = try sandbox.inProfile("work", "settings.json");
    try fsx.remove(ctx.io, settings);
    try fsx.symlink(ctx.io, "/nonexistent/settings.json", settings);
    try t.expect(!fsx.exists(ctx.io, settings));

    // A real file the user put in the profile is kept.
    const memory = try sandbox.inProfile("work", "CLAUDE.md");
    try fsx.remove(ctx.io, memory);
    try fsx.atomicWrite(ctx.io, memory, "my own notes");

    // Session data survives.
    const session = try sandbox.inProfile("work", "sessions/one.json");
    try fsx.atomicWrite(ctx.io, session, "data");

    try composer.compose(ctx, "work", true);

    try t.expectEqualStrings("{}", try fsx.readFile(ctx.io, ctx.arena, settings));
    try t.expect(!fsx.isSymlink(ctx.io, memory));
    try t.expectEqualStrings("my own notes", try fsx.readFile(ctx.io, ctx.arena, memory));
    try t.expectEqualStrings("data", try fsx.readFile(ctx.io, ctx.arena, session));
}

test "integration: a link the user made in a private place is kept" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();
    try profile.create(ctx, "work", true);

    // The user shares the session history and the login with the default profile, by hand.
    const real_projects = try sandbox.inClaude("projects");
    try fsx.atomicWrite(ctx.io, try sandbox.inClaude("projects/one.jsonl"), "history");
    try fsx.atomicWrite(ctx.io, try sandbox.inClaude(".credentials.json"), "login");

    const projects = try sandbox.inProfile("work", "projects");
    try fsx.removeAll(ctx.io, projects);
    try fsx.symlink(ctx.io, real_projects, projects);
    const credentials = try sandbox.inProfile("work", ".credentials.json");
    try fsx.symlink(ctx.io, try sandbox.inClaude(".credentials.json"), credentials);

    // Every launch composes again. The links must still be there afterwards.
    try composer.compose(ctx, "work", true);

    try t.expect(fsx.isSymlink(ctx.io, projects));
    try t.expectEqualStrings("history", try fsx.readFile(ctx.io, ctx.arena, try sandbox.inProfile("work", "projects/one.jsonl")));
    try t.expect(fsx.isSymlink(ctx.io, credentials));
    try t.expectEqualStrings("login", try fsx.readFile(ctx.io, ctx.arena, credentials));
}

test "integration: a working link is not removed when there is nothing to link to" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    // This ~/.claude has no CLAUDE.md.
    try fsx.atomicWrite(ctx.io, try sandbox.inClaude("settings.json"), "{}");
    try profile.create(ctx, "work", true);

    const own_notes = try sandbox.path(&.{"my-notes.md"});
    try fsx.atomicWrite(ctx.io, own_notes, "my own notes");
    const memory = try sandbox.inProfile("work", "CLAUDE.md");
    try fsx.symlink(ctx.io, own_notes, memory);

    try composer.compose(ctx, "work", true);
    // Before, the link was removed and nothing came in its place.
    try t.expectEqualStrings("my own notes", try fsx.readFile(ctx.io, ctx.arena, memory));

    // Once ~/.claude has the file, the shared place is linked to it again.
    try fsx.atomicWrite(ctx.io, try sandbox.inClaude("CLAUDE.md"), "shared notes");
    try composer.compose(ctx, "work", true);
    try t.expectEqualStrings("shared notes", try fsx.readFile(ctx.io, ctx.arena, memory));
}

test "integration: an isolated profile keeps every link the user made" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();
    try profile.create(ctx, "alone", false);

    // mcc links nothing in an isolated profile. So this link can only be the user's.
    const own_skills = try sandbox.path(&.{ "my-skills", "one" });
    try fsx.mkdirAll(ctx.io, own_skills);
    const skills = try sandbox.inProfile("alone", "skills");
    try fsx.removeAll(ctx.io, skills);
    try fsx.symlink(ctx.io, try sandbox.path(&.{"my-skills"}), skills);

    try composer.compose(ctx, "alone", false);

    try t.expect(fsx.isSymlink(ctx.io, skills));
    try t.expect(fsx.exists(ctx.io, try sandbox.inProfile("alone", "skills/one")));
}

test "integration: create refuses bad, reserved and taken names" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;

    try profile.create(ctx, "work", true);
    try t.expectError(error.Reported, profile.create(ctx, "work", true));
    try t.expectError(error.Reported, profile.create(ctx, "default", true));
    try t.expectError(error.Reported, profile.create(ctx, "ls", true));
    try t.expectError(error.Reported, profile.create(ctx, "../escape", true));
    try t.expectError(error.Reported, profile.create(ctx, "", true));

    const names = try fsx.listSubdirs(ctx.io, ctx.arena, ctx.paths.profiles_dir);
    try t.expectEqual(@as(usize, 1), names.len);
    try t.expectEqualStrings("work", names[0]);
    // Nothing was written outside the profiles dir.
    try t.expect(!fsx.exists(ctx.io, try sandbox.path(&.{ ".multi-claude", "escape" })));
    // The profile that was there first is still whole.
    try t.expect(fsx.exists(ctx.io, try ctx.paths.manifestPath(ctx.arena, "work")));
}

test "integration: create never touches what already has the name" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try fsx.mkdirAll(ctx.io, ctx.paths.profiles_dir);

    // A link whose target is gone for now, like a disk that is not plugged in.
    const link = try ctx.paths.profileDir(ctx.arena, "away");
    try fsx.symlink(ctx.io, "/nonexistent/profile-data", link);
    try t.expectError(error.Reported, profile.create(ctx, "away", true));
    // Before, the failed create cleaned up "its" dir, and that was the user's link.
    try t.expect(fsx.isSymlink(ctx.io, link));

    // A plain file with the name is left alone too.
    const file = try ctx.paths.profileDir(ctx.arena, "notes");
    try fsx.atomicWrite(ctx.io, file, "keep me");
    try t.expectError(error.Reported, profile.create(ctx, "notes", true));
    try t.expectEqualStrings("keep me", try fsx.readFile(ctx.io, ctx.arena, file));
}

test "integration: create shows the profile only when it is whole, and leaves no other dir behind" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();

    try profile.create(ctx, "work", true);
    try profile.create(ctx, "iso", false);
    // A taken name: what was built for it must be gone again.
    try t.expectError(error.Reported, profile.create(ctx, "work", false));

    const dirs = try fsx.listSubdirs(ctx.io, ctx.arena, ctx.paths.profiles_dir);
    try t.expectEqual(@as(usize, 2), dirs.len);
    try t.expectEqualStrings("iso", dirs[0]);
    try t.expectEqualStrings("work", dirs[1]);
    try t.expectEqual(@as(usize, 0), (try profile.unfinishedCreates(ctx, ctx.arena)).len);

    // The profile was built under another name. Its links must still work under the real one.
    try t.expect(fsx.isSymlink(ctx.io, try sandbox.inProfile("work", "settings.json")));
    try t.expectEqualStrings("{}", try fsx.readFile(ctx.io, ctx.arena, try sandbox.inProfile("work", "settings.json")));
    try t.expect(try profile.isShared(ctx, "work"));
    try t.expect(!try profile.isShared(ctx, "iso"));
    try t.expect(!fsx.exists(ctx.io, try sandbox.inProfile("iso", "settings.json")));
}

test "integration: what a stopped 'mcc new' left behind is found" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;

    try fsx.mkdirAll(ctx.io, try ctx.paths.profileDir(ctx.arena, ".new-work.0011223344556677"));
    const left = try profile.unfinishedCreates(ctx, ctx.arena);
    try t.expectEqual(@as(usize, 1), left.len);
    // It is no profile, and it does not block the name.
    try t.expectEqual(@as(usize, 0), (try profile.names(ctx, ctx.arena)).len);
    try profile.create(ctx, "work", true);
}

test "integration: a name whose delete did not finish is not given to a new profile" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;

    try profile.create(ctx, "half", true);
    // What a delete that was cut short leaves: the profile, under its trash name.
    try fsx.rename(ctx.io, try ctx.paths.profileDir(ctx.arena, "half"), try ctx.paths.trashPath(ctx.arena, "half"));

    // With a new profile next to the old files, `mcc delete half` would remove the new one.
    try t.expectError(error.Reported, profile.create(ctx, "half", true));
    try t.expect(!fsx.exists(ctx.io, try ctx.paths.profileDir(ctx.arena, "half")));

    try profile.delete(ctx, "half");
    try profile.create(ctx, "half", true);
    try t.expect(fsx.exists(ctx.io, try ctx.paths.manifestPath(ctx.arena, "half")));
}

test "integration: a rename that never replaces" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const io = sandbox.ctx.io;
    const arena = sandbox.ctx.arena;

    // The one-step way, and the two-step way for file systems that cannot do it in one.
    inline for (.{ fsx.renameNoReplace, fsx.renameIfFree }, .{ "one", "two" }) |rename, which| {
        const from = try sandbox.path(&.{ which, "from" });
        try fsx.atomicWrite(io, try std.fs.path.join(arena, &.{ from, "data" }), "mine");

        const empty_dir = try sandbox.path(&.{ which, "empty-dir" });
        try fsx.mkdirAll(io, empty_dir);
        const full_dir = try sandbox.path(&.{ which, "full-dir" });
        try fsx.atomicWrite(io, try std.fs.path.join(arena, &.{ full_dir, "data" }), "theirs");
        const file = try sandbox.path(&.{ which, "file" });
        try fsx.atomicWrite(io, file, "theirs");
        const broken_link = try sandbox.path(&.{ which, "broken-link" });
        try fsx.symlink(io, "/nonexistent/target", broken_link);

        for ([_][]const u8{ empty_dir, full_dir, file, broken_link }) |taken| {
            try t.expectError(error.PathAlreadyExists, rename(io, from, taken));
        }
        try t.expectEqualStrings("mine", try fsx.readFile(io, arena, try std.fs.path.join(arena, &.{ from, "data" })));
        try t.expectEqualStrings("theirs", try fsx.readFile(io, arena, try std.fs.path.join(arena, &.{ full_dir, "data" })));
        try t.expectEqualStrings("theirs", try fsx.readFile(io, arena, file));
        try t.expect(fsx.isSymlink(io, broken_link));

        const free = try sandbox.path(&.{ which, "free" });
        try rename(io, from, free);
        try t.expect(!fsx.exists(io, from));
        try t.expectEqualStrings("mine", try fsx.readFile(io, arena, try std.fs.path.join(arena, &.{ free, "data" })));
    }
}

test "integration: emptying a dir keeps the dir, and never follows a link" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const io = sandbox.ctx.io;
    const arena = sandbox.ctx.arena;

    // Data somewhere else, reached through links only.
    const outside = try sandbox.path(&.{"outside"});
    const kept = try std.fs.path.join(arena, &.{ outside, "kept" });
    try fsx.atomicWrite(io, kept, "mine");

    const dir = try sandbox.path(&.{"full"});
    try fsx.atomicWrite(io, try std.fs.path.join(arena, &.{ dir, "file" }), "x");
    try fsx.atomicWrite(io, try std.fs.path.join(arena, &.{ dir, "sub", "deep", "file" }), "x");
    try fsx.symlink(io, outside, try std.fs.path.join(arena, &.{ dir, "link-out" }));
    try fsx.symlink(io, "/nonexistent/target", try std.fs.path.join(arena, &.{ dir, "broken-link" }));

    try fsx.removeContents(io, dir);
    try t.expect(fsx.isDir(io, dir));
    try t.expectEqual(0, (try fsx.listSubdirs(io, arena, dir)).len);
    try t.expect(!fsx.exists(io, try std.fs.path.join(arena, &.{ dir, "file" })));
    try t.expect(!fsx.isSymlink(io, try std.fs.path.join(arena, &.{ dir, "link-out" })));
    try t.expect(!fsx.isSymlink(io, try std.fs.path.join(arena, &.{ dir, "broken-link" })));
    try t.expectEqualStrings("mine", try fsx.readFile(io, arena, kept));

    // The path itself is a link: nothing behind it is touched.
    const link = try sandbox.path(&.{"link"});
    try fsx.symlink(io, outside, link);
    try fsx.removeContents(io, link);
    try t.expectEqualStrings("mine", try fsx.readFile(io, arena, kept));
    try t.expect(fsx.isSymlink(io, link));

    // Nothing there, or a plain file: fine.
    try fsx.removeContents(io, try sandbox.path(&.{"missing"}));
    try fsx.removeContents(io, kept);
    try t.expectEqualStrings("mine", try fsx.readFile(io, arena, kept));
}

test "integration: a profile that is a link to a place that is not there" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;

    try profile.create(ctx, "work", true);
    // Like a profile on a disk that is not plugged in.
    const link = try ctx.paths.profileDir(ctx.arena, "away");
    try fsx.symlink(ctx.io, "/nonexistent/profile-data", link);

    // Nothing can run in it, but mcc must know it is there.
    const usable = try profile.names(ctx, ctx.arena);
    try t.expectEqual(@as(usize, 1), usable.len);
    const broken = try profile.brokenLinks(ctx, ctx.arena);
    try t.expectEqual(@as(usize, 1), broken.len);
    try t.expectEqualStrings("away", broken[0]);
    try t.expectEqualStrings("/nonexistent/profile-data", fsx.brokenLinkTarget(ctx.io, ctx.arena, link).?);
    try t.expect(fsx.brokenLinkTarget(ctx.io, ctx.arena, try ctx.paths.profileDir(ctx.arena, "work")) == null);
    try t.expectError(error.Reported, profile.requireExisting(ctx, "away"));

    // Before, delete said "does not exist" and new said "already exists". Nothing got rid of it.
    try profile.delete(ctx, "away");
    try t.expect(!fsx.isSymlink(ctx.io, link));
    try profile.create(ctx, "away", true);
    try profile.requireExisting(ctx, "away");
}

test "integration: a manifest that cannot be read is an error, a missing one is an old shared profile" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();

    try profile.create(ctx, "iso", false);
    try t.expect(!try profile.isShared(ctx, "iso"));

    // Emptied by accident. Taking it for "shared" would link the profile to the real settings.
    const manifest_path = try ctx.paths.manifestPath(ctx.arena, "iso");
    try fsx.atomicWrite(ctx.io, manifest_path, "");
    try t.expectError(error.InvalidManifest, profile.isShared(ctx, "iso"));

    // No manifest at all: a profile from an old mcc.
    try fsx.remove(ctx.io, manifest_path);
    try t.expect(try profile.isShared(ctx, "iso"));
}

test "integration: a profile name must be spelled as it is on disk" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "work", true);

    try profile.requireExisting(ctx, "work");
    // On a Mac the dir "work" also opens as "Work". claude would see two profiles.
    try t.expectError(error.Reported, profile.requireExisting(ctx, "Work"));
    try t.expectError(error.Reported, profile.requireExisting(ctx, "WORK"));
    // A file is not a profile.
    try fsx.atomicWrite(ctx.io, try ctx.paths.profileDir(ctx.arena, "notes"), "x");
    try t.expectError(error.Reported, profile.requireExisting(ctx, "notes"));
}

test "integration: delete removes the profile, not what it links to" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();
    try profile.create(ctx, "to_delete", true);
    try fsx.atomicWrite(ctx.io, try sandbox.inClaude("skills/mine.md"), "a skill");

    try profile.delete(ctx, "to_delete");

    try t.expect(!fsx.exists(ctx.io, try ctx.paths.profileDir(ctx.arena, "to_delete")));
    // `skills` was a link into ~/.claude. The files behind it must survive.
    try t.expect(fsx.exists(ctx.io, try sandbox.inClaude("settings.json")));
    try t.expect(fsx.exists(ctx.io, try sandbox.inClaude("skills/mine.md")));

    try t.expectError(error.Reported, profile.delete(ctx, "to_delete"));
    try t.expectError(error.Reported, profile.delete(ctx, "default"));
    try t.expectError(error.Reported, profile.delete(ctx, "../.claude"));
    try t.expect(fsx.exists(ctx.io, ctx.paths.claude_dir));
}

test "integration: deleting a profile that is a link keeps the data it points at" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "big", true);

    // The user moved the profile to another disk and left a link behind.
    const dir = try ctx.paths.profileDir(ctx.arena, "big");
    const elsewhere = try sandbox.path(&.{"other-disk"});
    try fsx.rename(ctx.io, dir, elsewhere);
    try fsx.symlink(ctx.io, elsewhere, dir);
    try fsx.atomicWrite(ctx.io, try sandbox.path(&.{ "other-disk", "config", "history.jsonl" }), "history");

    try profile.delete(ctx, "big");

    try t.expect(!fsx.isSymlink(ctx.io, dir));
    try t.expectError(error.Reported, profile.requireExisting(ctx, "big"));
    try t.expectEqualStrings("history", try fsx.readFile(ctx.io, ctx.arena, try sandbox.path(&.{ "other-disk", "config", "history.jsonl" })));
}

test "integration: deleting a profile whose config dir is a link keeps that data" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "work", true);

    // The user moved the config dir to another disk and left a link behind.
    const config_dir = try ctx.paths.profileConfigDir(ctx.arena, "work");
    const elsewhere = try sandbox.path(&.{"other-disk"});
    try fsx.rename(ctx.io, config_dir, elsewhere);
    try fsx.symlink(ctx.io, elsewhere, config_dir);
    const login = try sandbox.path(&.{ "other-disk", ".credentials.json" });
    try fsx.atomicWrite(ctx.io, login, "secret");

    try profile.delete(ctx, "work");

    try t.expect(!fsx.exists(ctx.io, try ctx.paths.profileDir(ctx.arena, "work")));
    try t.expectEqualStrings("secret", try fsx.readFile(ctx.io, ctx.arena, login));
}

test "integration: delete leaves nothing behind, also after an earlier delete was cut short" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "work", true);

    // What a delete leaves when mcc is killed half way.
    const trash = try ctx.paths.trashPath(ctx.arena, "work");
    try fsx.atomicWrite(ctx.io, try std.fs.path.join(ctx.arena, &.{ trash, "config", "old.json" }), "old");

    try profile.delete(ctx, "work");
    try t.expect(!fsx.exists(ctx.io, trash));
    try t.expect(!fsx.exists(ctx.io, try ctx.paths.profileDir(ctx.arena, "work")));
    try t.expectEqual(@as(usize, 0), (try fsx.listSubdirs(ctx.io, ctx.arena, ctx.paths.profiles_dir)).len);
}

test "integration: a delete that was cut short can be finished" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "work", true);
    try profile.create(ctx, "other", true);

    // mcc was killed right after it moved the profile away.
    const trash = try ctx.paths.trashPath(ctx.arena, "work");
    try fsx.rename(ctx.io, try ctx.paths.profileDir(ctx.arena, "work"), trash);

    // It is no profile any more, but its files are still there. mcc must know both.
    const known = try profile.names(ctx, ctx.arena);
    try t.expectEqual(@as(usize, 1), known.len);
    try t.expectEqualStrings("other", known[0]);
    try t.expectError(error.Reported, profile.requireExisting(ctx, "work"));
    const unfinished = try profile.unfinishedDeletes(ctx, ctx.arena);
    try t.expectEqual(@as(usize, 1), unfinished.len);
    try t.expectEqualStrings("work", unfinished[0]);

    try profile.delete(ctx, "work");
    try t.expect(!fsx.exists(ctx.io, trash));
    try t.expectEqual(@as(usize, 0), (try profile.unfinishedDeletes(ctx, ctx.arena)).len);
    // Now there is really nothing left to delete.
    try t.expectError(error.Reported, profile.delete(ctx, "work"));
    try profile.requireExisting(ctx, "other");
}

test "integration: the trash is next to the profile, so a delete never has to cross to another disk" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;

    const dir = try ctx.paths.profileDir(ctx.arena, "work");
    const trash = try ctx.paths.trashPath(ctx.arena, "work");
    try t.expectEqualStrings(std.fs.path.dirname(dir).?, std.fs.path.dirname(trash).?);
    // And it can never be taken for a profile.
    try t.expect(!profile.validateName(std.fs.path.basename(trash)));
}

test "integration: only a dir with a profile name is a profile" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "work", true);
    try fsx.mkdirAll(ctx.io, try ctx.paths.profileDir(ctx.arena, "not a profile"));
    try fsx.mkdirAll(ctx.io, try ctx.paths.profileDir(ctx.arena, ".hidden"));

    const known = try profile.names(ctx, ctx.arena);
    try t.expectEqual(@as(usize, 1), known.len);
    try t.expectEqualStrings("work", known[0]);
    try t.expectEqual(@as(usize, 0), (try profile.unfinishedDeletes(ctx, ctx.arena)).len);
}

test "integration: a running profile cannot be deleted" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "busy", true);

    // The launcher holds this lock while claude runs.
    const held = (try profile.tryLock(ctx, "busy", .shared)).?;
    try t.expectError(error.Reported, profile.delete(ctx, "busy"));
    try t.expect(fsx.exists(ctx.io, try ctx.paths.profileDir(ctx.arena, "busy")));

    lock.release(ctx.io, held);
    try profile.delete(ctx, "busy");
    try t.expect(!fsx.exists(ctx.io, try ctx.paths.profileDir(ctx.arena, "busy")));
}

test "integration: lock acquisition and release" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const io = sandbox.ctx.io;
    const lock_path = try sandbox.path(&.{"test.lock"});

    const first = (try lock.tryAcquire(io, lock_path, .exclusive)).?;
    // Held alone: a second try gets nothing, shared or not, and does not wait.
    try t.expect(try lock.tryAcquire(io, lock_path, .exclusive) == null);
    try t.expect(try lock.tryAcquire(io, lock_path, .shared) == null);

    // Made shared: a second run can join, a delete still cannot.
    try t.expect(try lock.share(io, first));
    const second = (try lock.tryAcquire(io, lock_path, .shared)).?;
    try t.expect(try lock.tryAcquire(io, lock_path, .exclusive) == null);

    // The lock is free when the last run is gone, not before.
    lock.release(io, first);
    try t.expect(try lock.tryAcquire(io, lock_path, .exclusive) == null);
    lock.release(io, second);
    const again = (try lock.tryAcquire(io, lock_path, .exclusive)).?;
    lock.release(io, again);

    // No dir, no lock: a profile that was deleted cannot be locked back to life.
    const gone = try sandbox.path(&.{ "gone", "run.lock" });
    try t.expectError(error.FileNotFound, lock.tryAcquire(io, gone, .exclusive));
    try t.expect(!fsx.exists(io, try sandbox.path(&.{"gone"})));
}

test "integration: atomicWrite makes private files and replaces old content" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const io = sandbox.ctx.io;
    const arena = sandbox.ctx.arena;
    // The parent dirs do not exist yet.
    const file_path = try sandbox.path(&.{ "deep", "er", "data.txt" });

    try fsx.atomicWrite(io, file_path, "Hello, integration tests!");
    try t.expectEqualStrings("Hello, integration tests!", try fsx.readFile(io, arena, file_path));

    try fsx.atomicWrite(io, file_path, "short");
    try t.expectEqualStrings("short", try fsx.readFile(io, arena, file_path));

    // These files hold API keys. Only the owner may read them.
    const stat = try std.Io.Dir.cwd().statFile(io, file_path, .{});
    try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));

    // No temp file is left behind.
    const dir = std.fs.path.dirname(file_path).?;
    var opened = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer opened.close(io);
    var entries = opened.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try t.expectEqual(@as(usize, 1), count);
}

test "integration: listSubdirs is sorted, skips files, and is empty for a missing dir" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const io = sandbox.ctx.io;
    const arena = sandbox.ctx.arena;

    try t.expectEqual(@as(usize, 0), (try fsx.listSubdirs(io, arena, try sandbox.path(&.{"nope"}))).len);

    try fsx.mkdirAll(io, try sandbox.path(&.{ "list", "zeta" }));
    try fsx.mkdirAll(io, try sandbox.path(&.{ "list", "alpha" }));
    try fsx.mkdirAll(io, try sandbox.path(&.{ "list", "mid" }));
    try fsx.atomicWrite(io, try sandbox.path(&.{ "list", "a-file" }), "x");

    const names = try fsx.listSubdirs(io, arena, try sandbox.path(&.{"list"}));
    try t.expectEqual(@as(usize, 3), names.len);
    try t.expectEqualStrings("alpha", names[0]);
    try t.expectEqualStrings("mid", names[1]);
    try t.expectEqualStrings("zeta", names[2]);
}

test "integration: a dir can be a link to a dir somewhere else" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const io = sandbox.ctx.io;
    const arena = sandbox.ctx.arena;

    // The user moved a dir to another disk and linked it back.
    try fsx.mkdirAll(io, try sandbox.path(&.{ "elsewhere", "real" }));
    const link = try sandbox.path(&.{"link"});
    try fsx.symlink(io, try sandbox.path(&.{ "elsewhere", "real" }), link);

    // It is there already. That is no error.
    try fsx.mkdirAll(io, link);
    try fsx.mkdirAll(io, try sandbox.path(&.{ "link", "a", "b" }));
    try t.expect(fsx.isDir(io, try sandbox.path(&.{ "elsewhere", "real", "a", "b" })));

    // A file right inside it. Its parent dir is the link.
    try fsx.atomicWrite(io, try sandbox.path(&.{ "link", "file.json" }), "one");
    try fsx.atomicWrite(io, try sandbox.path(&.{ "link", "file.json" }), "two");
    try t.expectEqualStrings("two", try fsx.readFile(io, arena, try sandbox.path(&.{ "elsewhere", "real", "file.json" })));
    try t.expect(fsx.isSymlink(io, link));

    // A link to nothing, or to a file, is still no dir.
    const broken = try sandbox.path(&.{"broken"});
    try fsx.symlink(io, try sandbox.path(&.{ "elsewhere", "gone" }), broken);
    try t.expectError(error.NotDir, fsx.mkdirAll(io, broken));
    const file_link = try sandbox.path(&.{"file-link"});
    try fsx.symlink(io, try sandbox.path(&.{ "elsewhere", "real", "file.json" }), file_link);
    try t.expectError(error.NotDir, fsx.mkdirAll(io, file_link));
}

test "integration: profiles work when the profiles dir or a config dir is a link" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;

    // All profiles live on another disk.
    const elsewhere = try sandbox.path(&.{"other-disk"});
    try fsx.mkdirAll(ctx.io, elsewhere);
    try fsx.mkdirAll(ctx.io, ctx.paths.mcc_dir);
    try fsx.symlink(ctx.io, elsewhere, ctx.paths.profiles_dir);

    try profile.create(ctx, "far", true);
    try profile.requireExisting(ctx, "far");
    try t.expect(fsx.exists(ctx.io, try sandbox.path(&.{ "other-disk", "far", "manifest.zon" })));

    // Only the config dir of this profile is somewhere else.
    const config_dir = try ctx.paths.profileConfigDir(ctx.arena, "far");
    const moved = try sandbox.path(&.{"moved-config"});
    try fsx.rename(ctx.io, config_dir, moved);
    try fsx.symlink(ctx.io, moved, config_dir);
    try composer.compose(ctx, "far", true);
    try t.expect(fsx.isSymlink(ctx.io, config_dir));

    try profile.delete(ctx, "far");
    try t.expectEqual(@as(usize, 0), (try fsx.listSubdirs(ctx.io, ctx.arena, elsewhere)).len);
    try t.expect(fsx.isSymlink(ctx.io, ctx.paths.profiles_dir));
}

test "integration: listSubdirs counts a link to a dir, not a link to a file or to nothing" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const io = sandbox.ctx.io;
    const arena = sandbox.ctx.arena;

    // A profile dir that the user moved to another disk and linked back.
    try fsx.mkdirAll(io, try sandbox.path(&.{ "elsewhere", "moved" }));
    try fsx.atomicWrite(io, try sandbox.path(&.{ "elsewhere", "a-file" }), "x");
    try fsx.mkdirAll(io, try sandbox.path(&.{"list"}));
    try fsx.symlink(io, try sandbox.path(&.{ "elsewhere", "moved" }), try sandbox.path(&.{ "list", "moved" }));
    try fsx.symlink(io, try sandbox.path(&.{ "elsewhere", "a-file" }), try sandbox.path(&.{ "list", "file-link" }));
    try fsx.symlink(io, try sandbox.path(&.{ "elsewhere", "gone" }), try sandbox.path(&.{ "list", "broken" }));

    const names = try fsx.listSubdirs(io, arena, try sandbox.path(&.{"list"}));
    try t.expectEqual(@as(usize, 1), names.len);
    try t.expectEqualStrings("moved", names[0]);
}

test "integration: a profile's provider wins over the global one" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "work", true);

    try t.expect(try provider.load(ctx.io, ctx.arena, ctx.paths, "work") == null);

    try provider.save(ctx.io, ctx.arena, ctx.paths, null, .{
        .api_url = "http://global/v1",
        .api_key = null,
        .model = "global-model",
        .api = .openai_compat,
    });
    const inherited = (try provider.load(ctx.io, ctx.arena, ctx.paths, "work")).?;
    try t.expectEqualStrings("http://global/v1", inherited.api_url.?);
    try t.expect(try provider.loadDirect(ctx.io, ctx.arena, ctx.paths, "work") == null);

    try provider.save(ctx.io, ctx.arena, ctx.paths, "work", .{
        .api_url = "http://own/v1",
        .api_key = "secret",
        .model = null,
        .api = .anthropic_compat,
    });
    const own = (try provider.load(ctx.io, ctx.arena, ctx.paths, "work")).?;
    try t.expectEqualStrings("http://own/v1", own.api_url.?);
    try t.expectEqualStrings("secret", own.api_key.?);
    try t.expect(own.model == null);
    try t.expectEqual(provider.Api.anthropic_compat, own.api);

    // The default profile still sees the global one.
    const global = (try provider.load(ctx.io, ctx.arena, ctx.paths, null)).?;
    try t.expectEqualStrings("global-model", global.model.?);
}

test "integration: an empty provider means 'use the default'" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try profile.create(ctx, "work", true);
    const own_path = try ctx.paths.providerPath(ctx.arena, "work");

    try provider.save(ctx.io, ctx.arena, ctx.paths, null, .{
        .api_url = "http://global/v1",
        .api_key = null,
        .model = null,
        .api = .openai_compat,
    });

    // Saving an empty form removes the file.
    try provider.save(ctx.io, ctx.arena, ctx.paths, "work", .{
        .api_url = "http://own/v1",
        .api_key = null,
        .model = null,
        .api = .openai_compat,
    });
    try t.expect(fsx.exists(ctx.io, own_path));
    try provider.save(ctx.io, ctx.arena, ctx.paths, "work", .{
        .api_url = null,
        .api_key = null,
        .model = null,
        .api = .openai_compat,
    });
    try t.expect(!fsx.exists(ctx.io, own_path));

    // A file with only empty values, as older versions wrote it, also inherits.
    try fsx.atomicWrite(ctx.io, own_path, "{\"api_url\":null,\"api_key\":\"\",\"model\":null}");
    const loaded = (try provider.load(ctx.io, ctx.arena, ctx.paths, "work")).?;
    try t.expectEqualStrings("http://global/v1", loaded.api_url.?);

    // A broken file is an error, not a silent fallback.
    try fsx.atomicWrite(ctx.io, own_path, "{ not json");
    try t.expect(std.meta.isError(provider.load(ctx.io, ctx.arena, ctx.paths, "work")));

    // Deleting twice is fine.
    try provider.delete(ctx.io, ctx.arena, ctx.paths, "work");
    try provider.delete(ctx.io, ctx.arena, ctx.paths, "work");
    try t.expect(!fsx.exists(ctx.io, own_path));
}

test "integration: doctor finds claude on PATH and reports broken links" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();

    // No claude anywhere.
    try sandbox.env.put("PATH", try sandbox.path(&.{"empty-bin"}));
    try t.expectError(error.Reported, doctor.check(ctx));

    // A file called claude that cannot be run does not count.
    const bin = try sandbox.path(&.{"bin"});
    const claude = try sandbox.path(&.{ "bin", "claude" });
    try fsx.atomicWrite(ctx.io, claude, "#!/bin/sh\n");
    try sandbox.env.put("PATH", bin);
    try t.expectError(error.Reported, doctor.check(ctx));

    var file = try std.Io.Dir.cwd().openFile(ctx.io, claude, .{});
    try file.setPermissions(ctx.io, .fromMode(0o755));
    file.close(ctx.io);
    try doctor.check(ctx);

    // A shared link whose source went away is a problem doctor must see.
    try profile.create(ctx, "work", true);
    try doctor.check(ctx);
    try fsx.remove(ctx.io, try sandbox.inClaude("settings.json"));
    try t.expectError(error.Reported, doctor.check(ctx));
}

test "integration: doctor reports what mcc cannot use" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit();
    const ctx = sandbox.ctx;
    try sandbox.setupClaudeDir();
    const claude = try sandbox.path(&.{ "bin", "claude" });
    try fsx.atomicWrite(ctx.io, claude, "#!/bin/sh\n");
    var file = try std.Io.Dir.cwd().openFile(ctx.io, claude, .{});
    try file.setPermissions(ctx.io, .fromMode(0o755));
    file.close(ctx.io);
    try sandbox.env.put("PATH", try sandbox.path(&.{"bin"}));
    try profile.create(ctx, "work", false);
    try doctor.check(ctx);

    // A manifest that does not say shared or not.
    const manifest_path = try ctx.paths.manifestPath(ctx.arena, "work");
    const good = try fsx.readFile(ctx.io, ctx.arena, manifest_path);
    try fsx.atomicWrite(ctx.io, manifest_path, "");
    try t.expectError(error.Reported, doctor.check(ctx));
    try fsx.atomicWrite(ctx.io, manifest_path, good);
    try doctor.check(ctx);

    // A profile that is a link to a place that is not there.
    const away = try ctx.paths.profileDir(ctx.arena, "away");
    try fsx.symlink(ctx.io, "/nonexistent/profile-data", away);
    try t.expectError(error.Reported, doctor.check(ctx));
    try fsx.remove(ctx.io, away);
    try doctor.check(ctx);

    // What a stopped `mcc new` left behind.
    const half_made = try ctx.paths.profileDir(ctx.arena, ".new-x.0011223344556677");
    try fsx.mkdirAll(ctx.io, half_made);
    try t.expectError(error.Reported, doctor.check(ctx));
    try fsx.removeAll(ctx.io, half_made);
    try doctor.check(ctx);

    // The profiles dir is a link to a place that is not there.
    try fsx.rename(ctx.io, ctx.paths.profiles_dir, try sandbox.path(&.{"profiles-moved"}));
    try fsx.symlink(ctx.io, "/nonexistent/profiles", ctx.paths.profiles_dir);
    try t.expectError(error.Reported, doctor.check(ctx));
}
