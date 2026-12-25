//! Helpers for child processes.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;

// Two libc calls that std has no wrapper for.
extern "c" fn getpgrp() posix.pid_t;
extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;

/// The child that owns the terminal right now, like claude. 0 when there is none.
/// A signal handler reads it, so it has to be a global.
var foreground_pid: std.atomic.Value(posix.pid_t) = .init(0);
/// A signal that waits for the child to exist. 0 when there is none.
var waiting_signal: std.atomic.Value(u32) = .init(0);
/// Our terminal, kept open for `ownsTerminal`. -1 when we have none.
var terminal: std.atomic.Value(posix.fd_t) = .init(-1);

/// Call this once at the start of the program.
///
/// A program that starts us can make us ignore the end of our children (SIGCHLD).
/// Then we could not wait for claude, and its exit code would be lost. Undo that.
pub fn init() void {
    reopenClosedStdio();
    const default: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.CHLD, &default, null);
}

/// A program can start us with stdin, stdout or stderr closed (`mcc <&-`).
/// The next file we open would take that number. Our own messages would be written
/// into it, and claude would get it as its stdin or stdout.
/// Put /dev/null there, as if it had been redirected.
fn reopenClosedStdio() void {
    for ([_]posix.fd_t{ 0, 1, 2 }) |fd| {
        if (posix.errno(posix.system.fcntl(fd, posix.F.GETFD)) != .BADF) continue;
        // A new file gets the lowest free number, and that is this one.
        _ = posix.system.open("/dev/null", .{ .ACCMODE = .RDWR });
    }
}

/// For a program that starts a helper and never waits for it, like `mcc ui` and the browser.
/// A child that ended stays in the process list until somebody collects it. This does that.
/// Do not use it in a program that waits for a child itself: the two would race.
pub fn collectChildrenInBackground() void {
    const thread = std.Thread.spawn(.{}, collectChildren, .{}) catch return;
    thread.detach();
}

fn collectChildren() void {
    while (true) {
        var status: c_int = undefined;
        switch (posix.errno(posix.system.wait4(-1, &status, 0, null))) {
            .SUCCESS, .INTR => {},
            // No child is left.
            else => return,
        }
    }
}

/// Call this before starting a child that owns the terminal.
///
/// From then on, a signal that asks mcc to stop (`kill`, a closed terminal)
/// goes to that child instead. mcc lives on, waits for it, and cleans up.
///
/// Ctrl-C, Ctrl-\ and Ctrl-Z are different. The terminal sends them to the child too,
/// so mcc only has to stay alive. Passing them on would be a second Ctrl-C,
/// and claude quits on the second one.
pub fn forwardSignalsToChild(io: Io) void {
    if (Io.Dir.openFileAbsolute(io, "/dev/tty", .{})) |file| {
        terminal.store(file.handle, .seq_cst);
    } else |_| {}

    const action: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        // A call that waits, like the wait for the child, just goes on after the signal.
        .flags = posix.SA.RESTART,
    };
    for ([_]posix.SIG{ .TERM, .HUP, .INT, .QUIT, .TSTP }) |sig| {
        var current: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &current);
        // Ignored on purpose, like HUP under `nohup`. Keep that, so the child ignores it too.
        if (current.handler.handler == posix.SIG.IGN) continue;
        posix.sigaction(sig, &action, null);
    }
}

/// True when we are the job that the terminal talks to.
/// Then its Ctrl-C goes to us and to the child at the same time.
/// False without a terminal, and for a job in the background.
/// Runs inside the signal handler too.
fn ownsTerminal() bool {
    const fd = terminal.load(.seq_cst);
    return fd != -1 and tcgetpgrp(fd) == getpgrp();
}

/// Wait until the child that owns the terminal has ended.
///
/// The child can also stop itself, like claude does on Ctrl-Z.
/// The shell waits for mcc, not for claude. So mcc stops too,
/// or the shell would never take the terminal back.
pub fn waitForeground(child: *std.process.Child) std.process.Child.Term {
    const pid = child.id.?;
    // The child is collected here. Nothing is left for `wait` or `kill`.
    defer child.id = null;
    while (true) {
        var status: c_int = undefined;
        switch (posix.errno(posix.system.wait4(pid, &status, posix.W.UNTRACED, null))) {
            .SUCCESS => {},
            .INTR => continue,
            // Somebody else collected it. How it ended is unknown.
            else => return .{ .unknown = 1 },
        }
        const term = Io.Threaded.statusToTerm(@bitCast(status));
        if (term != .stopped) return term;
        // Without a terminal nobody waits for it. The one who stopped claude also wakes it.
        if (!ownsTerminal()) continue;
        posix.raise(.STOP) catch {};
        // We are awake again (`fg`). Wake the child too.
        _ = posix.system.kill(pid, .CONT);
    }
}

/// Name the child that gets the signals. Null when it is gone.
pub fn setForegroundChild(pid: ?posix.pid_t) void {
    foreground_pid.store(pid orelse 0, .seq_cst);
    // A signal that arrived while the child was starting is passed on now.
    passOnWaitingSignal();
}

fn onSignal(sig: posix.SIG) callconv(.c) void {
    switch (sig) {
        // From the terminal: the child got it too.
        // From `kill`, with no terminal that could have sent it: only we got it.
        .INT, .QUIT => if (ownsTerminal()) return,
        // Only the child decides when to stop. `waitForeground` follows it.
        // We catch the signal so that mcc does not stop alone. Ignoring it
        // would not do: the child would start with it ignored too.
        .TSTP => return,
        else => {},
    }
    waiting_signal.store(@intCast(@backingInt(sig)), .seq_cst);
    passOnWaitingSignal();
}

/// Runs inside the signal handler too. So it only does what is safe there.
fn passOnWaitingSignal() void {
    const pid = foreground_pid.load(.seq_cst);
    if (pid <= 0) return;
    const sig = waiting_signal.swap(0, .seq_cst);
    if (sig != 0) _ = posix.system.kill(pid, @fromBackingInt(@intCast(sig)));
}

/// For a helper that must outlive the signals of the terminal, like the proxy.
/// Ctrl-C, Ctrl-\ and a closed terminal go to every process of the job, not only to claude.
/// Only for a process that starts no other program: that one would ignore them too.
pub fn ignoreTerminalSignals() void {
    const ignore: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    for ([_]posix.SIG{ .INT, .QUIT, .HUP }) |sig| posix.sigaction(sig, &ignore, null);
}

/// End the way the child ended. Returns the exit code to end with.
///
/// A child that was ended by a signal makes mcc die by the same signal.
/// So a shell loop around mcc stops on Ctrl-C, like it does around claude itself.
/// Call it last: after such a signal nothing else runs.
pub fn endLike(term: std.process.Child.Term) u8 {
    switch (term) {
        .signal => |sig| if (onlyEnds(sig)) dieBy(sig),
        else => {},
    }
    return exitCode(term);
}

/// True for a signal that ends a program and does nothing else.
/// The other ones are crashes: the system writes a crash report or a core dump for them.
/// A crash of claude must not look like a crash of mcc. For those we use the exit code.
fn onlyEnds(sig: posix.SIG) bool {
    return switch (sig) {
        .INT, .TERM, .HUP, .PIPE, .KILL, .ALRM, .USR1, .USR2 => true,
        else => false,
    };
}

fn dieBy(sig: posix.SIG) void {
    // KILL always does its thing. There is nothing to reset for it.
    if (sig != .KILL) {
        const default: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(sig, &default, null);
    }
    posix.raise(sig) catch {};
    // Still alive: the signal is blocked. The caller ends with an exit code instead.
}

/// The exit code mcc should end with, so callers see what the child did.
/// A child killed by a signal gives 128 + signal, like a shell does.
pub fn exitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal, .stopped => |sig| @truncate(128 +% @as(u32, @intCast(@backingInt(sig)))),
        .unknown => |code| @truncate(code),
    };
}

test endLike {
    // A child that ended on its own: only the code is passed on.
    try std.testing.expectEqual(@as(u8, 0), endLike(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(u8, 7), endLike(.{ .exited = 7 }));
}

test onlyEnds {
    try std.testing.expect(onlyEnds(.INT));
    try std.testing.expect(onlyEnds(.TERM));
    try std.testing.expect(onlyEnds(.PIPE));
    // Crashes. mcc must not die of them, only report them.
    try std.testing.expect(!onlyEnds(.SEGV));
    try std.testing.expect(!onlyEnds(.ABRT));
    try std.testing.expect(!onlyEnds(.QUIT));
    try std.testing.expectEqual(@as(u8, 128 + 11), endLike(.{ .signal = .SEGV }));
}

test exitCode {
    try std.testing.expectEqual(@as(u8, 0), exitCode(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(u8, 3), exitCode(.{ .exited = 3 }));
    try std.testing.expectEqual(@as(u8, 130), exitCode(.{ .signal = .INT }));
    // Too big for a u8. Must not crash.
    try std.testing.expectEqual(@as(u8, 0x34), exitCode(.{ .unknown = 0x1234 }));
}
