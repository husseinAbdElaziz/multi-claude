//! File system helpers.
//! Paths can be absolute, or relative to the current dir.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

/// Biggest file `readFile` loads. Our config files are tiny.
const max_file_size = 4 * 1024 * 1024;

/// True when `path` can be reached. A broken symlink counts as missing.
pub fn exists(io: Io, path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// True when `path` itself is a symlink, broken or not.
pub fn isSymlink(io: Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

/// True when `path` is a file we are allowed to run.
pub fn isExecutable(io: Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// True when `path` is a dir, or a link to one.
pub fn isDir(io: Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

/// Like `mkdir -p`. A link to a dir counts as a dir.
pub fn mkdirAll(io: Io, path: []const u8) !void {
    Dir.cwd().createDirPath(io, path) catch |err| switch (err) {
        // std looks at a link itself, not at where it leads.
        error.NotDir => if (!isDir(io, path)) return err,
        else => return err,
    };
}

/// Make one new dir. Fails with `error.PathAlreadyExists` when anything has that name,
/// even a broken link. The parent dir must be there.
pub fn mkdir(io: Io, path: []const u8) !void {
    try Dir.cwd().createDir(io, path, .default_dir);
}

/// Give a file or dir another name, in one step. A link is moved itself, not what it points at.
pub fn rename(io: Io, old_path: []const u8, new_path: []const u8) !void {
    try Dir.rename(Dir.cwd(), old_path, Dir.cwd(), new_path, io);
}

/// Like `rename`, but it never replaces anything.
/// Fails with `error.PathAlreadyExists` when the new name is taken, even by a broken link.
pub fn renameNoReplace(io: Io, old_path: []const u8, new_path: []const u8) !void {
    Dir.renamePreserve(Dir.cwd(), old_path, Dir.cwd(), new_path, io) catch |err| switch (err) {
        error.PathAlreadyExists => return err,
        // Not every file system can do this in one step.
        else => return renameIfFree(io, old_path, new_path),
    };
}

/// The same in two steps: look, then rename.
/// Between the steps the rename can replace an empty dir, and nothing else.
pub fn renameIfFree(io: Io, old_path: []const u8, new_path: []const u8) !void {
    if (exists(io, new_path) or isSymlink(io, new_path)) return error.PathAlreadyExists;
    rename(io, old_path, new_path) catch |err| switch (err) {
        // Somebody took the name between the two steps.
        error.DirNotEmpty => return error.PathAlreadyExists,
        else => return err,
    };
}

/// Where the link at `path` points. Null when `path` is not a link.
/// The result lives in `arena`.
pub fn readLink(io: Io, arena: Allocator, path: []const u8) ?[]const u8 {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const len = Dir.cwd().readLink(io, path, &buffer) catch return null;
    return arena.dupe(u8, buffer[0..len]) catch null;
}

/// The full path of `path` with every link followed. Null when nothing is there.
/// The result lives in `arena`.
pub fn realPath(io: Io, arena: Allocator, path: []const u8) ?[]const u8 {
    return Dir.cwd().realPathFileAlloc(io, path, arena) catch null;
}

/// Where the link at `path` points, when nothing is there. Null for everything else.
/// Like a link to a disk that is not plugged in.
pub fn brokenLinkTarget(io: Io, arena: Allocator, path: []const u8) ?[]const u8 {
    if (exists(io, path)) return null;
    return readLink(io, arena, path);
}

/// Make `link_path` point at `target`. Fails if `link_path` already exists.
pub fn symlink(io: Io, target: []const u8, link_path: []const u8) !void {
    try Dir.cwd().symLink(io, target, link_path, .{});
}

/// Delete a file or a symlink. A missing file is fine.
pub fn remove(io: Io, path: []const u8) !void {
    Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Delete a dir and everything in it. A missing dir is fine.
pub fn removeAll(io: Io, path: []const u8) !void {
    try Dir.cwd().deleteTree(io, path);
}

/// Delete everything inside a dir, and keep the dir itself. A missing dir is fine.
/// A link is never followed: for a `path` that is a link, nothing is deleted.
pub fn removeContents(io: Io, path: []const u8) !void {
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
        else => return err,
    };
    defer dir.close(io);

    // Deleting can make the listing skip an entry. Go again until a round finds nothing.
    for (0..16) |_| {
        var found = false;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            found = true;
            try dir.deleteTree(io, entry.name);
        }
        if (!found) return;
    }
    // Somebody keeps putting files there.
    return error.DirNotEmpty;
}

/// Write a file so readers never see half of it.
/// The data goes to a temp file first, then replaces `path` in one step.
/// Missing parent dirs are created.
///
/// The file is owner-only (0600) from the start.
/// Our config files can hold API keys.
pub fn atomicWrite(io: Io, path: []const u8, content: []const u8) !void {
    var atomic = try Dir.cwd().createFileAtomic(io, path, .{
        .permissions = .fromMode(0o600),
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);

    try atomic.file.writeStreamingAll(io, content);
    try atomic.replace(io);
}

/// Read a whole file. The caller frees the result.
pub fn readFile(io: Io, allocator: Allocator, path: []const u8) ![]u8 {
    return Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_size));
}

/// Names of the dirs directly inside `path`, sorted. A link to a dir counts as a dir.
/// A missing `path` gives an empty list. The names live in `arena`.
pub fn listSubdirs(io: Io, arena: Allocator, path: []const u8) ![]const []const u8 {
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const is_dir = switch (entry.kind) {
            .directory => true,
            // A link can lead to a dir, and some file systems do not say what an entry is. Look.
            .sym_link, .unknown => blk: {
                const stat = dir.statFile(io, entry.name, .{}) catch break :blk false;
                break :blk stat.kind == .directory;
            },
            else => false,
        };
        if (is_dir) try names.append(arena, try arena.dupe(u8, entry.name));
    }

    std.mem.sortUnstable([]const u8, names.items, {}, nameLessThan);
    return names.items;
}

/// Names of the links directly inside `path` that lead nowhere, sorted.
/// A missing `path` gives an empty list. The names live in `arena`.
pub fn listBrokenLinks(io: Io, arena: Allocator, path: []const u8) ![]const []const u8 {
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .sym_link and entry.kind != .unknown) continue;
        const itself = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (itself.kind != .sym_link) continue;
        // Following the link fails: nothing is there.
        _ = dir.statFile(io, entry.name, .{}) catch {
            try names.append(arena, try arena.dupe(u8, entry.name));
        };
    }

    std.mem.sortUnstable([]const u8, names.items, {}, nameLessThan);
    return names.items;
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
