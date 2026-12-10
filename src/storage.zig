//! Bounded launcher snapshots. A failed load must disable saves until recovery.
const std = @import("std");
const Model = @import("model.zig");
const Allocator = std.mem.Allocator;
pub const max_file_size = 512 * 1024;
pub const Loaded = struct { config: Model.Config, hash: ?u64 };
var sequence: std.atomic.Value(u64) = .init(0);

/// The caller supplies this application's configuration directory.
pub fn configPath(a: Allocator, config_dir: ?[]const u8) !?[]u8 {
    const path = config_dir orelse return null;
    return try std.fs.path.join(a, &.{ path, "launcher.json" });
}
const WireGroup = struct { id: u64, name: []const u8 };
const WireTile = struct { id: u64, app: []const u8 = "", title: []const u8 = "", folder: bool = false, parent: u64 = 0, group: u64 = 1, size: Model.Size = .medium, position: ?Model.Position = null };
const Document = struct { schema: u64, next_id: u64, sidebar: bool = true, groups: []const WireGroup, tiles: []const WireTile };

pub fn parseInto(a: Allocator, bytes: []const u8, out: *Model.Config) !void {
    if (bytes.len > max_file_size) return error.LauncherDocumentTooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    const parsed = try std.json.parseFromSlice(Document, a, bytes, .{ .max_value_len = max_file_size });
    defer parsed.deinit();
    const doc = parsed.value;
    if (doc.schema != 2) return error.UnsupportedLauncherSchema;
    if (doc.groups.len == 0 or doc.groups.len > 32 or doc.tiles.len > Model.capacity) return error.InvalidLayout;
    out.* = .{ .next_id = doc.next_id, .sidebar = doc.sidebar };
    for (doc.groups) |group| {
        out.groups[out.group_len] = .{ .id = group.id, .name = try Model.Text.init(group.name) };
        out.group_len += 1;
    }
    for (doc.tiles) |tile| {
        out.tiles[out.len] = .{ .id = tile.id, .app = try Model.Text.init(tile.app), .title = try Model.Text.init(tile.title), .folder = tile.folder, .parent = tile.parent, .group = tile.group, .size = tile.size, .position = tile.position };
        out.len += 1;
    }
    try out.validate();
}

pub fn parse(a: Allocator, bytes: []const u8) !Model.Config {
    var config: Model.Config = undefined;
    try parseInto(a, bytes, &config);
    return config;
}

fn validateText(text: *const Model.Text) !void {
    if (text.len >= text.bytes.len) return error.InvalidText;
    const value = text.slice();
    if (!std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidText;
}
pub fn encode(a: Allocator, config: *const Model.Config) ![]u8 {
    if (config.len > Model.capacity or config.group_len == 0 or config.group_len > 32) return error.InvalidLayout;
    for (config.groups[0..config.group_len]) |*g| try validateText(&g.name);
    for (config.tiles[0..config.len]) |*t| {
        try validateText(&t.app);
        try validateText(&t.title);
    }
    try config.validate();
    var groups: [32]WireGroup = undefined;
    var tiles: [Model.capacity]WireTile = undefined;
    for (config.groups[0..config.group_len], 0..) |*g, i| groups[i] = .{ .id = g.id, .name = g.name.slice() };
    for (config.tiles[0..config.len], 0..) |*t, i| tiles[i] = .{ .id = t.id, .app = t.app.slice(), .title = t.title.slice(), .folder = t.folder, .parent = t.parent, .group = t.group, .size = t.size, .position = t.position };
    const bytes = try std.json.Stringify.valueAlloc(a, Document{ .schema = 2, .next_id = config.next_id, .sidebar = config.sidebar, .groups = groups[0..config.group_len], .tiles = tiles[0..config.len] }, .{ .whitespace = .indent_2 });
    errdefer a.free(bytes);
    if (bytes.len > max_file_size) return error.LauncherDocumentTooLarge;
    return bytes;
}

pub fn loadInto(a: Allocator, io: std.Io, path: ?[]const u8, out: *Model.Config) !?u64 {
    const destination = path orelse {
        out.* = Model.Config.init();
        return null;
    };
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, destination, a, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => {
            out.* = Model.Config.init();
            return null;
        },
        else => return err,
    };
    defer a.free(bytes);
    try parseInto(a, bytes, out);
    return std.hash.Wyhash.hash(0, bytes);
}

pub fn load(a: Allocator, io: std.Io, path: ?[]const u8) !Loaded {
    var config: Model.Config = undefined;
    const hash = try loadInto(a, io, path, &config);
    return .{ .config = config, .hash = hash };
}
fn checkSource(a: Allocator, io: std.Io, destination: []const u8, expected: ?u64) !void {
    const current = std.Io.Dir.cwd().readFileAlloc(io, destination, a, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (current) |bytes| a.free(bytes);
    const hash: ?u64 = if (current) |bytes| std.hash.Wyhash.hash(0, bytes) else null;
    if (hash != expected) return error.LauncherFileConflict;
}
/// Receipt is the expected hash for the next save. Cooperating writers serialize
/// via the lock; arbitrary external writers can still race the final rename.
pub fn save(a: Allocator, io: std.Io, path: ?[]const u8, config: *const Model.Config, expected: ?u64) !?u64 {
    const destination = path orelse return error.LauncherPathUnavailable;
    const bytes = try encode(a, config);
    defer a.free(bytes);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(destination) orelse ".");
    const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{destination});
    defer a.free(lock_path);
    const lock_file = try std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    defer lock_file.close(io);
    try lock_file.lock(io, .exclusive);
    defer lock_file.unlock(io);
    try checkSource(a, io, destination, expected);
    for (0..16) |_| {
        const temporary = try std.fmt.allocPrint(a, "{s}.tmp-{d}-{d}", .{ destination, std.os.linux.getpid(), sequence.fetchAdd(1, .monotonic) });
        defer a.free(temporary);
        var file = std.Io.Dir.cwd().createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        var open = true;
        defer if (open) file.close(io);
        errdefer std.Io.Dir.cwd().deleteFile(io, temporary) catch {};
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
        file.close(io);
        open = false;
        try checkSource(a, io, destination, expected);
        try std.Io.Dir.rename(.cwd(), temporary, .cwd(), destination, io);
        return std.hash.Wyhash.hash(0, bytes);
    }
    return error.LauncherTemporaryCollision;
}

test "launcher roundtrip preserves order folder membership size groups and UTF8 strings" {
    const a = std.testing.allocator;
    var config = Model.Config.init();
    const group = try config.addGroup("工作");
    const app = try config.pin("org.editor.desktop");
    const folder = try config.newFolder("工具", group);
    try config.move(app, folder, group);
    config.get(app).?.size = .wide;
    config.sidebar = false;
    const bytes = try encode(a, &config);
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"bytes\"") == null);
    var restored = try parse(a, bytes);
    try std.testing.expectEqual(config.next_id, restored.next_id);
    try std.testing.expect(!restored.sidebar);
    try std.testing.expectEqual(folder, restored.get(app).?.parent);
    try std.testing.expectEqual(group, restored.get(app).?.group);
    try std.testing.expectEqual(Model.Size.wide, restored.get(app).?.size);
    try std.testing.expectEqualStrings("工具", restored.get(folder).?.title.slice());
    try std.testing.expectEqual(config.tiles[0].id, restored.tiles[0].id);
    restored.get(app).?.parent = 999;
    try std.testing.expectError(error.InvalidLayout, encode(a, &restored));
    restored = config;
    restored.get(app).?.app.len = 999;
    try std.testing.expectError(error.InvalidText, encode(a, &restored));
    try std.testing.expectError(error.UnsupportedLauncherSchema, parse(a, "{\"schema\":1,\"next_id\":2,\"groups\":[{\"id\":1,\"name\":\"日常\"}],\"tiles\":[]}"));
}
test "launcher corrupt load remains intact and stale saves conflict" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_path);
    const path = try std.fs.path.join(a, &.{ dir_path, "launcher.json" });
    defer a.free(path);
    var initial = try load(a, io, path);
    const first = try save(a, io, path, &initial.config, initial.hash);
    try std.testing.expect(first != null);
    try std.testing.expectEqual(first, (try load(a, io, path)).hash);
    try std.testing.expectError(error.LauncherFileConflict, save(a, io, path, &initial.config, null));
    initial.config.sidebar = false;
    _ = try save(a, io, path, &initial.config, first);
    try std.testing.expectError(error.LauncherFileConflict, save(a, io, path, &initial.config, first));
    const corrupt = "{broken";
    try tmp.dir.writeFile(io, .{ .sub_path = "launcher.json", .data = corrupt });
    if (load(a, io, path)) |_| return error.ExpectedCorruptError else |_| {}
    try std.testing.expectError(error.LauncherFileConflict, save(a, io, path, &initial.config, first));
    const retained = try tmp.dir.readFileAlloc(io, "launcher.json", a, .limited(max_file_size));
    defer a.free(retained);
    try std.testing.expectEqualStrings(corrupt, retained);
    const oversized = try a.alloc(u8, max_file_size + 1);
    defer a.free(oversized);
    try std.testing.expectError(error.LauncherDocumentTooLarge, parse(a, oversized));
    try std.testing.expectError(error.InvalidUtf8, parse(a, "\xff"));
    const derived = (try configPath(a, "/tmp/config/nalume/launcher")).?;
    defer a.free(derived);
    try std.testing.expectEqualStrings("/tmp/config/nalume/launcher/launcher.json", derived);
}

test "free positions survive save reload and removal without gravity" {
    const a = std.testing.allocator;
    var config = Model.Config.init();
    const first = try config.pin("a.desktop");
    const second = try config.pin("b.desktop");
    config.get(first).?.position = .{ .x = 0, .y = 0 };
    config.get(second).?.position = .{ .x = 3, .y = 4 };
    config.remove(first);
    const bytes = try encode(a, &config);
    defer a.free(bytes);
    var loaded = try parse(a, bytes);
    var placements: [Model.capacity]Model.Placement = undefined;
    try std.testing.expectEqual(@as(usize, 1), Model.pack(&loaded, 1, 2, &placements));
    try std.testing.expectEqual(@as(usize, 3), placements[0].x);
    try std.testing.expectEqual(@as(usize, 4), placements[0].y);
    _ = try loaded.pin("c.desktop");
    _ = Model.pack(&loaded, 1, 6, &placements);
    try std.testing.expectEqual(@as(usize, 4), placements[0].y);
    loaded.get(second).?.position = .{ .x = 4097, .y = 0 };
    try std.testing.expectError(error.InvalidLayout, encode(a, &loaded));
}
