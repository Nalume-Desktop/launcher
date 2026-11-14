const std = @import("std");

pub fn configDirectory(a: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("XDG_CONFIG_HOME")) |base| {
        if (std.fs.path.isAbsolute(base)) return try std.fs.path.join(a, &.{ base, "launcher" });
    }
    const home = env.get("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return try std.fs.path.join(a, &.{ home, ".config", "launcher" });
}

test "launcher settings use own XDG directory with HOME fallback" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try std.testing.expect(try configDirectory(a, &env) == null);
    try env.put("HOME", "/home/test");
    try env.put("XDG_CONFIG_HOME", "relative");
    const fallback = (try configDirectory(a, &env)).?;
    defer a.free(fallback);
    try std.testing.expectEqualStrings("/home/test/.config/launcher", fallback);
    try env.put("XDG_CONFIG_HOME", "/tmp/config");
    const xdg = (try configDirectory(a, &env)).?;
    defer a.free(xdg);
    try std.testing.expectEqualStrings("/tmp/config/launcher", xdg);
}
