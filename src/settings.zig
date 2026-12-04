const std = @import("std");
const ui = @import("nalume_ui");
const ConfigPaths = ui.config_paths;
const store = ui.theme_store;
const app_name = "launcher";
const migration_marker = ".legacy-imported-v1";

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

/// Return the owned configuration directory and attempt to import older settings.
pub fn prepareConfigDirectory(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !?[]u8 {
    const current_path = (try ConfigPaths.appPath(a, env, app_name)) orelse return null;
    errdefer a.free(current_path);
    const base = (try ConfigPaths.basePath(a, env)).?;
    defer a.free(base);
    migrate(io, base, current_path) catch |err| {
        std.log.warn("Could not import legacy launcher settings: {s}", .{@errorName(err)});
    };
    return current_path;
}

fn migrate(io: std.Io, base: []const u8, current_path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const existing: ?std.Io.Dir = cwd.openDir(io, current_path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing) |dir| dir.close(io);
    if (existing) |dir| {
        if (dir.access(io, migration_marker, .{})) |_| return else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    const config = cwd.openDir(io, base, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer config.close(io);
    const legacy = config.openDir(io, app_name, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer legacy.close(io);

    const current = existing orelse try cwd.createDirPathOpen(io, current_path, .{});
    defer if (existing == null) current.close(io);

    for ([_][]const u8{ "launcher.json", "fonts.json" }) |name| {
        legacy.copyFile(name, current, name, io, .{ .replace = false, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
            error.FileNotFound, error.PathAlreadyExists => {},
            else => return err,
        };
    }
    const marker = try current.createFile(io, migration_marker, .{ .truncate = false, .permissions = .fromMode(0o600) });
    marker.close(io);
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

test "launcher migrates its config to the shared namespace once" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try std.testing.expect(try prepareConfigDirectory(a, io, &env) == null);

    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try env.put("XDG_CONFIG_HOME", base);
    try tmp.dir.createDirPath(io, "launcher");
    try tmp.dir.createDirPath(io, "nalume/launcher");
    try tmp.dir.writeFile(io, .{ .sub_path = "launcher/launcher.json", .data = "old layout" });
    try tmp.dir.writeFile(io, .{ .sub_path = "launcher/fonts.json", .data = "old fonts" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nalume/launcher/launcher.json", .data = "current layout" });

    const path = (try prepareConfigDirectory(a, io, &env)).?;
    defer a.free(path);
    const expected = try std.fs.path.join(a, &.{ base, "nalume", "launcher" });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, path);
    const cases = .{
        .{ "launcher/launcher.json", "old layout" },
        .{ "launcher/fonts.json", "old fonts" },
        .{ "nalume/launcher/launcher.json", "current layout" },
        .{ "nalume/launcher/fonts.json", "old fonts" },
    };
    inline for (cases) |case| {
        const bytes = try tmp.dir.readFileAlloc(io, case[0], a, .limited(128));
        defer a.free(bytes);
        try std.testing.expectEqualStrings(case[1], bytes);
    }

    try tmp.dir.deleteFile(io, "nalume/launcher/fonts.json");
    const reopened = (try prepareConfigDirectory(a, io, &env)).?;
    defer a.free(reopened);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "nalume/launcher/fonts.json", .{}));

    // An already-migrated install can start even if the old directory is gone.
    try tmp.dir.rename("launcher", tmp.dir, "old-launcher", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "launcher", .data = "no longer a directory" });
    try migrate(io, base, path);
}
