const std = @import("std");
const ui = @import("nalume_ui");
const ConfigPaths = ui.config_paths;
const store = ui.theme_store;
const app_name = "launcher";

/// Only value types escape the catalog's arena. A failed reload leaves the last
/// successful frame settings intact.
pub const Appearance = struct {
    theme: ui.theme.Appearance = .{},
    metrics: store.Metrics = .{},

    pub fn load(self: *Appearance, a: std.mem.Allocator, io: std.Io, path: []const u8, mode: enum { startup, reload }) !void {
        const cwd = std.Io.Dir.cwd();
        const root = switch (mode) {
            .startup => try cwd.createDirPathOpen(io, path, .{}),
            .reload => try cwd.openDir(io, path, .{}),
        };
        defer root.close(io);
        if (mode == .startup) try store.initialize(io, root);
        var catalog = try store.load(a, io, root);
        defer catalog.deinit();
        if (try catalog.resolvedAppearance(mode == .startup)) |palette| self.theme = palette;
        self.metrics = catalog.settings.metrics;
    }
};

/// Return the owned configuration directory for the launcher.
pub fn configDirectory(a: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    return try ConfigPaths.appPath(a, env, app_name);
}

test "launcher loads shared settings and preserves the last good frame on invalid reload" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);

    var current: Appearance = .{};
    try store.initialize(io, tmp.dir);
    try store.commit(a, io, path, .{ .theme = "warm-light", .accent = 0x123456, .metrics = .{ .opacity = 77, .animation_enabled = false } });
    try current.load(a, io, path, .startup);
    try std.testing.expectEqual(@as(u8, 0x12), current.theme.palette.accent.r);
    try std.testing.expect(!current.theme.dark);
    try std.testing.expectEqual(@as(u32, 77), current.metrics.opacity);
    try std.testing.expect(!current.metrics.animation_enabled);

    try store.commit(a, io, path, .{ .theme = "pine", .metrics = .{ .surface_corner_radius = 10 } });
    try current.load(a, io, path, .reload);
    try std.testing.expect(current.theme.dark);
    try std.testing.expectEqual(@as(u32, 10), current.metrics.surface_corner_radius);
    try std.testing.expect(current.metrics.animation_enabled);
    try store.commit(a, io, path, .{ .theme = "deleted", .metrics = .{ .opacity = 37 } });
    const before_missing = current.theme;
    try current.load(a, io, path, .reload);
    try std.testing.expectEqualDeep(before_missing, current.theme);
    try std.testing.expectEqual(@as(u32, 37), current.metrics.opacity);
    try current.load(a, io, path, .startup);
    try std.testing.expectEqualDeep(store.fallback.appearance, current.theme);
    try std.testing.expectEqual(@as(u32, 37), current.metrics.opacity);
    const last_good = current;
    try tmp.dir.writeFile(io, .{ .sub_path = "theme.json", .data = "{" });
    try std.testing.expectError(error.InvalidThemeSelection, current.load(a, io, path, .reload));
    try std.testing.expectEqualDeep(last_good, current);
}

test "launcher resolves config directory in nalume namespace" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try std.testing.expect(try configDirectory(a, &env) == null);

    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try env.put("XDG_CONFIG_HOME", base);

    const path = (try configDirectory(a, &env)).?;
    defer a.free(path);
    const expected = try std.fs.path.join(a, &.{ base, "nalume", "launcher" });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, path);
}
