//! Yes/no questions on the terminal.
const std = @import("std");
const Io = std.Io;

/// Print `question` and wait for an answer.
/// Only "y" or "Y" means yes. Enter, anything else, or no input means no.
///
/// The question goes to stderr, like our other messages.
/// stdout can be a pipe that carries claude's answer.
pub fn confirm(io: Io, question: []const u8) bool {
    const out = Io.File.stderr();
    out.writeStreamingAll(io, question) catch {};
    out.writeStreamingAll(io, " [y/N] ") catch {};

    // Read the whole line, so nothing is left behind for the next reader.
    // Only that line is the answer. A pipe can hand us the next lines in the same read.
    var first: u8 = 0;
    var buf: [64]u8 = undefined;
    while (true) {
        const n = Io.File.stdin().readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        const chunk = buf[0..n];
        const line_end = std.mem.findScalar(u8, chunk, '\n');
        if (first == 0) first = firstVisible(chunk[0 .. line_end orelse chunk.len]);
        if (line_end != null) break;
    }
    return first == 'y' or first == 'Y';
}

/// The first character that is not a space. 0 when there is none.
fn firstVisible(text: []const u8) u8 {
    for (text) |char| {
        if (!std.ascii.isWhitespace(char)) return char;
    }
    return 0;
}
