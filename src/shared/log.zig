//! Small logger that writes to stderr.
//! stdout stays free for output the user pipes, like `mcc which`.
const std = @import("std");
const Io = std.Io;

pub const Level = enum(u2) { debug, info, warn, err };

pub const Log = struct {
    io: Io,
    min_level: Level = .info,
    /// Use colours. Off when stderr is a file or a pipe.
    color: bool = false,
    /// Print nothing at all. Tests use this to keep their output clean.
    silent: bool = false,

    /// `verbose` turns on debug lines (`--verbose` / `-vv`).
    pub fn init(io: Io, env: *const std.process.Environ.Map, verbose: bool) Log {
        const is_terminal = Io.File.stderr().supportsAnsiEscapeCodes(io) catch false;
        return .{
            .io = io,
            .min_level = if (verbose) .debug else .info,
            .color = is_terminal and !env.contains("NO_COLOR"),
        };
    }

    pub fn log(self: Log, level: Level, comptime fmt: []const u8, args: anytype) void {
        if (self.silent or @backingInt(level) < @backingInt(self.min_level)) return;

        // A normal line fits the buffer and goes out in one write.
        // So lines from parallel requests do not mix.
        var buf: [1024]u8 = undefined;
        var file_writer = Io.File.stderr().writerStreaming(self.io, &buf);
        const w = &file_writer.interface;

        w.writeAll(self.prefix(level)) catch return;
        w.print(fmt, args) catch return;
        w.writeByte('\n') catch return;
        w.flush() catch return;
    }

    fn prefix(self: Log, level: Level) []const u8 {
        return if (self.color) switch (level) {
            .err => "\x1b[31m[ERROR]\x1b[0m ",
            .warn => "\x1b[33m[WARN]\x1b[0m ",
            .info => "\x1b[34m[INFO]\x1b[0m ",
            .debug => "\x1b[2m[DEBUG]\x1b[0m ",
        } else switch (level) {
            .err => "[ERROR] ",
            .warn => "[WARN] ",
            .info => "[INFO] ",
            .debug => "[DEBUG] ",
        };
    }

    pub fn err(self: Log, comptime fmt: []const u8, args: anytype) void {
        self.log(.err, fmt, args);
    }

    pub fn warn(self: Log, comptime fmt: []const u8, args: anytype) void {
        self.log(.warn, fmt, args);
    }

    pub fn info(self: Log, comptime fmt: []const u8, args: anytype) void {
        self.log(.info, fmt, args);
    }

    /// Only shown with `--verbose`.
    pub fn debug(self: Log, comptime fmt: []const u8, args: anytype) void {
        self.log(.debug, fmt, args);
    }
};
