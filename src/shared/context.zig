//! What every command needs, in one place.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Log = @import("log.zig").Log;
const Paths = @import("config.zig").Paths;

pub const Context = struct {
    /// Memory that lives until mcc exits. No need to free it.
    arena: Allocator,
    /// Memory for long-running work (the servers). Free what you take.
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    log: Log,
    paths: Paths,

    /// Print to stdout. For output the user may pipe into something else.
    pub fn print(self: Context, comptime fmt: []const u8, args: anytype) void {
        var buf: [1024]u8 = undefined;
        var file_writer = std.Io.File.stdout().writerStreaming(self.io, &buf);
        const w = &file_writer.interface;
        w.print(fmt, args) catch return;
        w.flush() catch return;
    }

    /// Tell the user what went wrong, then return `error.Reported`.
    /// `main` sees that error, prints nothing more, and exits with 1.
    pub fn fail(self: Context, comptime fmt: []const u8, args: anytype) error{Reported} {
        self.log.err(fmt, args);
        return error.Reported;
    }
};
