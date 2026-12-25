//! Turns the command line into a `Command`.
//! Nothing is copied: the result points into `args`.
const std = @import("std");

pub const default_ui_port: u16 = 8989;

/// Shown by `mcc --help`.
pub const usage =
    \\Usage: mcc [command] [profile] [options]
    \\
    \\Commands:
    \\  <profile>              Run claude with the specified profile
    \\  <profile> -- <args>    Pass extra args through to claude
    \\  new <profile>          Create a new profile (shared by default)
    \\  new <profile> --no-share  Create an isolated profile
    \\  delete <profile>       Delete a profile
    \\  ls                     List all profiles
    \\  which <profile>        Show config directory for a profile
    \\  doctor                 Check environment configuration
    \\  ui [--port <n>]        Open provider config UI (default port 8989)
    \\  update [--force]       Update mcc to the latest release
    \\  uninstall [--yes|-y]   Remove mcc data (~/.multi-claude) and the binary
    \\
    \\Options:
    \\  --help, -h             Show this help message
    \\  --version, -v          Show version
    \\  --verbose, -vv         Enable debug logging
    \\
    \\Running with no arguments runs claude with the default profile.
    \\
;

pub const Command = union(enum) {
    /// `mcc`, `mcc <profile>`, `mcc <profile> -- <claude args>`.
    run: Run,
    new: New,
    delete: []const u8,
    ls,
    which: []const u8,
    doctor,
    update: struct { force: bool = false },
    uninstall: struct { yes: bool = false },
    ui: struct { port: u16 = default_ui_port },
    /// Internal: `mcc __proxy__ [profile]`. The launcher starts the proxy this way.
    /// Null is the default profile.
    proxy: ?[]const u8,
    help,
    version,

    pub const Run = struct {
        /// Null when no profile was named.
        profile: ?[]const u8 = null,
        /// Everything after `--`. Given to claude as it is.
        claude_args: []const []const u8 = &.{},
    };

    pub const New = struct {
        profile: []const u8,
        shared: bool = true,
    };
};

pub const Parsed = struct {
    command: Command,
    /// `--verbose` or `-vv`. Works with every command.
    verbose: bool = false,
};

/// What is wrong with the command line. Filled in when `parse` fails.
pub const Problem = struct {
    message: []const u8 = "",
    /// The argument the message is about. Empty when there is none.
    arg: []const u8 = "",
};

pub const Error = error{InvalidUsage};

const Keyword = enum { new, delete, ls, which, doctor, update, uninstall, ui, proxy, help, version };

const keywords: std.StaticStringMap(Keyword) = .initComptime(.{
    .{ "new", .new },
    .{ "delete", .delete },
    .{ "ls", .ls },
    .{ "which", .which },
    .{ "doctor", .doctor },
    .{ "update", .update },
    .{ "uninstall", .uninstall },
    .{ "ui", .ui },
    .{ "__proxy__", .proxy },
    // `--help` and `-h` are handled in `parse`, before any command.
    .{ "help", .help },
    .{ "--version", .version },
    .{ "-v", .version },
});

/// `args` is the command line without the program name.
/// On `error.InvalidUsage`, `problem` says what is wrong.
pub fn parse(args: []const []const u8, problem: *Problem) Error!Parsed {
    // Everything after "--" belongs to claude. We do not look at it.
    var own_args = args;
    var claude_args: ?[]const []const u8 = null;
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            own_args = args[0..i];
            claude_args = args[i + 1 ..];
            break;
        }
    }

    // Asking for help always works, also after a command: `mcc new --help`.
    for (own_args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return .{ .command = .help };
    }

    var parser: Parser = .{ .args = own_args, .problem = problem };
    const command = try parser.command(claude_args orelse &.{});

    // Only the run command hands arguments to claude.
    if (claude_args != null and command != .run) return parser.fail("'--' only works when running a profile", "");
    return .{ .command = command, .verbose = parser.verbose };
}

const Parser = struct {
    args: []const []const u8,
    index: usize = 0,
    verbose: bool = false,
    problem: *Problem,

    fn command(self: *Parser, claude_args: []const []const u8) Error!Command {
        const first = self.next() orelse return .{ .run = .{ .claude_args = claude_args } };

        const keyword = keywords.get(first) orelse {
            // Not a command, so it is a profile name.
            if (isOption(first)) return self.fail("unknown option", first);
            try self.expectEnd();
            return .{ .run = .{ .profile = first, .claude_args = claude_args } };
        };

        switch (keyword) {
            .help => return self.alone(.help),
            .version => return self.alone(.version),
            .ls => return self.alone(.ls),
            .doctor => return self.alone(.doctor),
            .delete => return .{ .delete = try self.onlyProfile("delete") },
            .which => return .{ .which = try self.onlyProfile("which") },
            .new => {
                var profile: ?[]const u8 = null;
                var shared = true;
                while (self.next()) |arg| {
                    if (std.mem.eql(u8, arg, "--no-share")) {
                        shared = false;
                    } else if (profile == null and !isOption(arg)) {
                        profile = arg;
                    } else return self.unexpected(arg);
                }
                return .{ .new = .{
                    .profile = profile orelse return self.fail("missing profile name: mcc new <profile>", ""),
                    .shared = shared,
                } };
            },
            // For both commands, any of these flags means "do not ask".
            .update => return .{ .update = .{ .force = try self.confirmFlag() } },
            .uninstall => return .{ .uninstall = .{ .yes = try self.confirmFlag() } },
            .ui => {
                var port: u16 = default_ui_port;
                while (self.next()) |arg| {
                    const value = if (std.mem.eql(u8, arg, "--port"))
                        self.next() orelse return self.fail("missing value for", arg)
                    else if (std.mem.startsWith(u8, arg, "--port="))
                        arg["--port=".len..]
                    else
                        return self.unexpected(arg);

                    port = parsePort(value) orelse return self.fail("invalid port (use 1 to 65535)", value);
                }
                return .{ .ui = .{ .port = port } };
            },
            .proxy => {
                const profile = self.next();
                try self.expectEnd();
                return .{ .proxy = profile };
            },
        }
    }

    /// The next argument that is not a global flag.
    fn next(self: *Parser) ?[]const u8 {
        while (self.index < self.args.len) {
            const arg = self.args[self.index];
            self.index += 1;
            if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-vv")) {
                self.verbose = true;
                continue;
            }
            return arg;
        }
        return null;
    }

    /// For commands that take no arguments at all.
    fn alone(self: *Parser, result: Command) Error!Command {
        try self.expectEnd();
        return result;
    }

    /// For commands that take one profile name and nothing else.
    fn onlyProfile(self: *Parser, comptime command_name: []const u8) Error![]const u8 {
        const missing = "missing profile name: mcc " ++ command_name ++ " <profile>";
        const profile = self.next() orelse return self.fail(missing, "");
        if (isOption(profile)) return self.fail("unknown option", profile);
        try self.expectEnd();
        return profile;
    }

    /// True when `--yes`, `-y`, `--force` or `-f` is given. Nothing else is allowed.
    fn confirmFlag(self: *Parser) Error!bool {
        var confirmed = false;
        while (self.next()) |arg| {
            const is_confirm = for ([_][]const u8{ "--yes", "-y", "--force", "-f" }) |flag| {
                if (std.mem.eql(u8, arg, flag)) break true;
            } else false;
            if (!is_confirm) return self.unexpected(arg);
            confirmed = true;
        }
        return confirmed;
    }

    fn expectEnd(self: *Parser) Error!void {
        if (self.next()) |arg| return self.unexpected(arg);
    }

    fn unexpected(self: *Parser, arg: []const u8) Error {
        return self.fail(if (isOption(arg)) "unknown option" else "unexpected argument", arg);
    }

    fn fail(self: *Parser, message: []const u8, arg: []const u8) Error {
        self.problem.* = .{ .message = message, .arg = arg };
        return error.InvalidUsage;
    }
};

fn isOption(arg: []const u8) bool {
    return std.mem.startsWith(u8, arg, "-");
}

/// A port from 1 to 65535, written with digits only.
/// The number parser alone would also take "+80" and "8_0".
fn parsePort(text: []const u8) ?u16 {
    for (text) |char| {
        if (!std.ascii.isDigit(char)) return null;
    }
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (port != 0) port else null;
}
