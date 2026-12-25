//! "Did you mean ...?" for mistyped names.
const std = @import("std");

/// Longest name we compare. Profile names are at most 64 chars.
const max_len = 64;

/// How many single-char edits turn `a` into `b`.
/// Returns null when a name is longer than `max_len`.
pub fn levenshtein(a: []const u8, b: []const u8) ?usize {
    if (a.len > max_len or b.len > max_len) return null;

    var prev: [max_len + 1]usize = undefined;
    var curr: [max_len + 1]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;

    for (a, 1..) |ca, i| {
        curr[0] = i;
        for (b, 1..) |cb, j| {
            const cost: usize = if (ca == cb) 0 else 1;
            curr[j] = @min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost);
        }
        @memcpy(prev[0 .. b.len + 1], curr[0 .. b.len + 1]);
    }
    return prev[b.len];
}

/// The name in `candidates` closest to `target`, if one is close enough.
pub fn closest(target: []const u8, candidates: []const []const u8) ?[]const u8 {
    // Up to 2 typos still counts as "close".
    var best_distance: usize = 3;
    var best: ?[]const u8 = null;
    for (candidates) |name| {
        const distance = levenshtein(target, name) orelse continue;
        if (distance > 0 and distance < best_distance) {
            best_distance = distance;
            best = name;
        }
    }
    return best;
}
