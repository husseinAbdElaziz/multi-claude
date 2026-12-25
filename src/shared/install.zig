//! Facts about how this mcc binary is installed.
const std = @import("std");

/// Full path of the running mcc binary, or null if we cannot tell.
/// The caller frees the result.
pub fn exePath(io: std.Io, allocator: std.mem.Allocator) ?[]u8 {
    return std.process.executablePathAlloc(io, allocator) catch null;
}

/// True when Homebrew owns the binary.
/// Then `brew` must update or remove it, not us.
pub fn isBrewManaged(exe_path: []const u8) bool {
    return std.mem.find(u8, exe_path, "/Cellar/") != null or
        std.mem.find(u8, exe_path, "/.linuxbrew/") != null;
}

/// True when our installer can put a new version in place of this binary.
/// It cannot when Homebrew owns the binary. It also cannot when the binary has
/// another name than "mcc": the installer would only put a second copy next to it.
pub fn installerCanReplace(exe_path: []const u8) bool {
    return !isBrewManaged(exe_path) and std.mem.eql(u8, std.fs.path.basename(exe_path), "mcc");
}

test installerCanReplace {
    try std.testing.expect(installerCanReplace("/usr/local/bin/mcc"));
    try std.testing.expect(!installerCanReplace("/usr/local/bin/mcc-dev"));
    try std.testing.expect(!installerCanReplace("/opt/homebrew/Cellar/mcc/0.6.1/bin/mcc"));
}

test isBrewManaged {
    try std.testing.expect(isBrewManaged("/opt/homebrew/Cellar/mcc/0.6.1/bin/mcc"));
    try std.testing.expect(isBrewManaged("/home/linuxbrew/.linuxbrew/bin/mcc"));
    try std.testing.expect(!isBrewManaged("/usr/local/bin/mcc"));
}
