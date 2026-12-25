const std = @import("std");
const cli = @import("src").cli;
const profile = @import("src").profile;

const t = std.testing;

fn parse(args: []const []const u8) !cli.Parsed {
    var problem: cli.Problem = .{};
    return cli.parse(args, &problem);
}

/// Expect `args` to be rejected, and the complaint to be about `arg`.
fn expectInvalid(args: []const []const u8, arg: []const u8) !void {
    var problem: cli.Problem = .{};
    try t.expectError(error.InvalidUsage, cli.parse(args, &problem));
    try t.expectEqualStrings(arg, problem.arg);
    try t.expect(problem.message.len > 0);
}

test "cli: no args runs the default profile" {
    const parsed = try parse(&.{});
    try t.expect(parsed.command.run.profile == null);
    try t.expectEqual(@as(usize, 0), parsed.command.run.claude_args.len);
    try t.expect(!parsed.verbose);
}

test "cli: help" {
    try t.expect((try parse(&.{"--help"})).command == .help);
    try t.expect((try parse(&.{"-h"})).command == .help);
    try t.expect((try parse(&.{"help"})).command == .help);
    // Help wins wherever it stands.
    try t.expect((try parse(&.{ "new", "--help" })).command == .help);
}

test "cli: version" {
    try t.expect((try parse(&.{"--version"})).command == .version);
    try t.expect((try parse(&.{"-v"})).command == .version);
    // "mcc -v work" is a typo for "-vv". It must not print the version and drop the rest.
    try expectInvalid(&.{ "-v", "work" }, "work");
    try expectInvalid(&.{ "--version", "--nope" }, "--nope");
    try expectInvalid(&.{ "help", "extra" }, "extra");
}

test "cli: commands without arguments" {
    try t.expect((try parse(&.{"doctor"})).command == .doctor);
    try t.expect((try parse(&.{"ls"})).command == .ls);
    try expectInvalid(&.{ "ls", "extra" }, "extra");
    try expectInvalid(&.{ "doctor", "--nope" }, "--nope");
}

test "cli: update and uninstall take a confirm flag" {
    try t.expect(!(try parse(&.{"update"})).command.update.force);
    try t.expect((try parse(&.{ "update", "--force" })).command.update.force);
    try t.expect((try parse(&.{ "update", "-f" })).command.update.force);

    try t.expect(!(try parse(&.{"uninstall"})).command.uninstall.yes);
    try t.expect((try parse(&.{ "uninstall", "--yes" })).command.uninstall.yes);
    try t.expect((try parse(&.{ "uninstall", "-y" })).command.uninstall.yes);

    try expectInvalid(&.{ "uninstall", "--yess" }, "--yess");
}

test "cli: new <profile>" {
    const shared = (try parse(&.{ "new", "work" })).command.new;
    try t.expectEqualStrings("work", shared.profile);
    try t.expect(shared.shared);

    const isolated = (try parse(&.{ "new", "personal", "--no-share" })).command.new;
    try t.expectEqualStrings("personal", isolated.profile);
    try t.expect(!isolated.shared);

    // The flag can come first.
    const flag_first = (try parse(&.{ "new", "--no-share", "personal" })).command.new;
    try t.expectEqualStrings("personal", flag_first.profile);
    try t.expect(!flag_first.shared);
}

test "cli: new rejects what it does not know" {
    try expectInvalid(&.{"new"}, "");
    try expectInvalid(&.{ "new", "--no-share" }, "");
    // A typo must not quietly create a shared profile.
    try expectInvalid(&.{ "new", "work", "--no-shre" }, "--no-shre");
    try expectInvalid(&.{ "new", "work", "other" }, "other");
}

test "cli: delete and which need exactly one profile" {
    try t.expectEqualStrings("old", (try parse(&.{ "delete", "old" })).command.delete);
    try t.expectEqualStrings("work", (try parse(&.{ "which", "work" })).command.which);
    try expectInvalid(&.{"delete"}, "");
    try expectInvalid(&.{"which"}, "");
    try expectInvalid(&.{ "delete", "a", "b" }, "b");
    try expectInvalid(&.{ "which", "--all" }, "--all");
}

test "cli: run a profile" {
    const run = (try parse(&.{"myprofile"})).command.run;
    try t.expectEqualStrings("myprofile", run.profile.?);
    try t.expectEqual(@as(usize, 0), run.claude_args.len);
}

test "cli: everything after -- goes to claude" {
    const run = (try parse(&.{ "work", "--", "--resume", "--model", "x" })).command.run;
    try t.expectEqualStrings("work", run.profile.?);
    try t.expectEqual(@as(usize, 3), run.claude_args.len);
    try t.expectEqualStrings("--resume", run.claude_args[0]);
    try t.expectEqualStrings("x", run.claude_args[2]);

    // Also without a profile name.
    const default_run = (try parse(&.{ "--", "--resume" })).command.run;
    try t.expect(default_run.profile == null);
    try t.expectEqualStrings("--resume", default_run.claude_args[0]);

    // mcc's own flags are not read after the separator.
    const passthrough = try parse(&.{ "work", "--", "--verbose", "--help" });
    try t.expect(!passthrough.verbose);
    try t.expectEqual(@as(usize, 2), passthrough.command.run.claude_args.len);
}

test "cli: claude args without -- are an error, not silently dropped" {
    try expectInvalid(&.{ "work", "--resume" }, "--resume");
    try expectInvalid(&.{ "work", "extra" }, "extra");
    try expectInvalid(&.{"--nope"}, "--nope");
    // Only the run command passes arguments on.
    try expectInvalid(&.{ "ls", "--", "x" }, "");
}

test "cli: --verbose works with every command and in any position" {
    try t.expect((try parse(&.{ "doctor", "--verbose" })).verbose);
    try t.expect((try parse(&.{ "ls", "-vv" })).verbose);
    try t.expect((try parse(&.{ "-vv", "ls" })).command == .ls);

    const run = try parse(&.{ "--verbose", "work" });
    try t.expect(run.verbose);
    try t.expectEqualStrings("work", run.command.run.profile.?);

    const default_run = try parse(&.{"--verbose"});
    try t.expect(default_run.verbose);
    try t.expect(default_run.command.run.profile == null);
}

test "cli: ui port" {
    try t.expectEqual(cli.default_ui_port, (try parse(&.{"ui"})).command.ui.port);
    try t.expectEqual(@as(u16, 9000), (try parse(&.{ "ui", "--port", "9000" })).command.ui.port);
    try t.expectEqual(@as(u16, 9001), (try parse(&.{ "ui", "--port=9001" })).command.ui.port);

    try expectInvalid(&.{ "ui", "--port", "abc" }, "abc");
    try expectInvalid(&.{ "ui", "--port", "0" }, "0");
    // Digits only. Not what a number parser would also take.
    try expectInvalid(&.{ "ui", "--port", "+8989" }, "+8989");
    try expectInvalid(&.{ "ui", "--port", "8_989" }, "8_989");
    try expectInvalid(&.{ "ui", "--port=" }, "");
    try expectInvalid(&.{ "ui", "--port=70000" }, "70000");
    try expectInvalid(&.{ "ui", "--port" }, "--port");
    try expectInvalid(&.{ "ui", "--prot", "9000" }, "--prot");
}

test "cli: internal proxy command" {
    try t.expect((try parse(&.{"__proxy__"})).command.proxy == null);
    try t.expectEqualStrings("work", (try parse(&.{ "__proxy__", "work" })).command.proxy.?);

    const verbose = try parse(&.{ "__proxy__", "work", "--verbose" });
    try t.expect(verbose.verbose);
    try t.expectEqualStrings("work", verbose.command.proxy.?);
}

test "profile: validateName accepts simple names" {
    try t.expect(profile.validateName("work"));
    try t.expect(profile.validateName("my-profile_2"));
    try t.expect(profile.validateName("A"));
}

test "profile: validateName rejects traversal and unsafe names" {
    try t.expect(!profile.validateName(""));
    try t.expect(!profile.validateName(".."));
    try t.expect(!profile.validateName("../etc"));
    try t.expect(!profile.validateName("a/b"));
    try t.expect(!profile.validateName("a b"));
    try t.expect(!profile.validateName("--verbose"));
    try t.expect(!profile.validateName("a%2Fb"));
    try t.expect(!profile.validateName("-x"));
    try t.expect(profile.validateName("x-"));

    const max_length: [64]u8 = @splat('a');
    try t.expect(profile.validateName(&max_length));
    const too_long: [65]u8 = @splat('a');
    try t.expect(!profile.validateName(&too_long));
}

test "profile: command words cannot be profile names" {
    try t.expect(profile.isReserved("default"));
    try t.expect(profile.isReserved("new"));
    try t.expect(profile.isReserved("help"));
    // The launcher's own command word. A profile with this name could never be run.
    try t.expect(profile.isReserved("__proxy__"));
    try t.expect(!profile.isReserved("work"));
    try t.expect(profile.isDefault("default"));
    try t.expect(!profile.isDefault("Default"));
}
