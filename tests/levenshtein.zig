const std = @import("std");
const suggest = @import("src").suggest;

const levenshtein = suggest.levenshtein;
const t = std.testing;

test "levenshtein: identical strings" {
    try t.expectEqual(@as(?usize, 0), levenshtein("hello", "hello"));
}

test "levenshtein: one edit" {
    try t.expectEqual(@as(?usize, 1), levenshtein("cat", "bat")); // changed
    try t.expectEqual(@as(?usize, 1), levenshtein("cat", "cats")); // added
    try t.expectEqual(@as(?usize, 1), levenshtein("cats", "cat")); // removed
    try t.expectEqual(@as(?usize, 1), levenshtein("work", "wrk"));
}

test "levenshtein: several edits" {
    try t.expectEqual(@as(?usize, 3), levenshtein("abc", "xyz"));
    try t.expectEqual(@as(?usize, 2), levenshtein("personal", "persnl"));
    try t.expectEqual(@as(?usize, 3), levenshtein("kitten", "sitting"));
}

test "levenshtein: empty strings" {
    try t.expectEqual(@as(?usize, 5), levenshtein("", "hello"));
    try t.expectEqual(@as(?usize, 5), levenshtein("hello", ""));
    try t.expectEqual(@as(?usize, 0), levenshtein("", ""));
}

test "levenshtein: the longest names still work, longer ones give null" {
    const longest: [64]u8 = @splat('a');
    try t.expectEqual(@as(?usize, 0), levenshtein(&longest, &longest));
    try t.expectEqual(@as(?usize, 64), levenshtein(&longest, ""));

    const too_long: [65]u8 = @splat('a');
    try t.expectEqual(@as(?usize, null), levenshtein(&too_long, "a"));
    try t.expectEqual(@as(?usize, null), levenshtein("a", &too_long));
}

test "closest: picks the nearest name within two edits" {
    const names = [_][]const u8{ "personal", "work", "client-a" };
    try t.expectEqualStrings("personal", suggest.closest("peronal", &names).?);
    try t.expectEqualStrings("work", suggest.closest("wrok", &names).?);
    try t.expectEqualStrings("client-a", suggest.closest("client-b", &names).?);
}

test "closest: no hint when nothing is near, or the name is already right" {
    const names = [_][]const u8{ "personal", "work" };
    try t.expect(suggest.closest("zzzzzz", &names) == null);
    try t.expect(suggest.closest("work", &names) == null);
    try t.expect(suggest.closest("work", &.{}) == null);
}
