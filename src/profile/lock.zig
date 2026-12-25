//! One lock file per profile.
//! Every run of the profile holds it shared, so many runs at once are fine.
//! `mcc delete` and `mcc uninstall` need it alone. So they never remove a profile that runs.
const std = @import("std");
const Io = std.Io;

/// Try to take the lock without waiting.
/// `.shared` works next to other shared holders. `.exclusive` works only alone.
/// Returns the open file on success. The lock is held as long as it stays open.
/// Returns null when another process holds the lock and ours does not fit next to it.
/// Fails with `error.FileNotFound` when the dir of the lock file is gone.
pub fn tryAcquire(io: Io, lock_path: []const u8, mode: Io.File.Lock) !?Io.File {
    while (true) {
        const file = try Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false });
        errdefer file.close(io);
        if (!try file.tryLock(io, mode)) {
            file.close(io);
            return null;
        }
        // The profile can be deleted between our open and our lock.
        // Then we hold a lock on a file nobody else can see. Look again.
        if (try isStillAt(io, file, lock_path)) return file;
        file.close(io);
    }
}

/// True when `path` still names this open file.
fn isStillAt(io: Io, file: Io.File, path: []const u8) !bool {
    const ours = try file.stat(io);
    const there = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return ours.inode == there.inode;
}

/// Turn a lock we hold alone into a shared one, so others can join.
/// False when another process took the lock in between. We hold nothing then.
pub fn share(io: Io, file: Io.File) !bool {
    return file.tryLock(io, .shared);
}

/// Give the lock back. The OS also drops it when mcc exits or crashes.
pub fn release(io: Io, file: Io.File) void {
    file.unlock(io);
    file.close(io);
}
