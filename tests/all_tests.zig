const std = @import("std");
const Src = @import("src");

// Compile every public declaration of every source module,
// so a type error anywhere shows up in `zig build test`.
test "source modules compile" {
    std.testing.refAllDecls(Src);
    inline for (comptime std.meta.declarations(Src)) |name| {
        const value = @field(Src, name);
        if (@TypeOf(value) == type and @typeInfo(value) == .@"struct") {
            std.testing.refAllDecls(value);
        }
    }
}

// Import the test suites, so the test runner finds their `test` blocks.
comptime {
    _ = @import("cli.zig");
    _ = @import("manifest.zig");
    _ = @import("resources.zig");
    _ = @import("levenshtein.zig");
    _ = @import("integration.zig");
    _ = @import("update.zig");
    _ = @import("routing.zig");
    _ = @import("proxy_parsing.zig");
    _ = @import("translator.zig");
}
