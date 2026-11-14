//! XDG application discovery. No process creation, libc, or GUI dependencies.
//! Environment is borrowed for scan's duration; Catalog owns every returned byte.
const std = @import("std");
const desktop_entry = @import("desktop_entry");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const Environment = struct {
    home: ?[]const u8 = null,
    data_home: ?[]const u8 = null,
    data_dirs: ?[]const u8 = null,
    locale: ?[]const u8 = null,
    current_desktop: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

pub const Action = struct { id: []const u8, name: []const u8 };
pub const App = struct {
    id: []const u8,
    path: []const u8,
    name: []const u8,
    icon: []const u8 = "",
    generic_name: []const u8 = "",
    keywords: []const u8 = "",
    actions: []const Action = &.{},

    pub fn matches(self: App, query: []const u8) bool {
        return matchesQuery(self, query);
    }
};

pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    apps: []const App,

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// All whitespace-separated query terms must occur in name, generic name,
/// keywords, or desktop ID. ASCII case-insensitive; UTF-8 matches byte-exactly.
pub fn matches(app: App, query: []const u8) bool {
    return matchesQuery(app, query);
}

fn matchesQuery(app: App, query: []const u8) bool {
    var terms = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (terms.next()) |term| {
        var found = false;
        for ([_][]const u8{ app.name, app.generic_name, app.keywords, app.id }) |field| {
            if (std.ascii.findIgnoreCase(field, term) != null) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

/// Missing/inaccessible directories and malformed individual entries are skipped.
/// OOM and cancellation propagate. Relative XDG and PATH components are ignored.
/// Root application directories may be symlinks; descendant directory symlinks
/// are not traversed, avoiding cycles. Recursion is bounded to 64 levels.
pub fn scan(allocator: Allocator, io: std.Io, env: Environment) !Catalog {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var builder: Builder = .{ .a = arena.allocator(), .scratch = allocator, .io = io, .env = env };
    const data_home = nonempty(env.data_home);
    if (data_home) |home| {
        if (absolute(home)) try builder.root(home);
    } else if (env.home) |home| {
        if (absolute(home)) {
            const path = try std.fs.path.join(allocator, &.{ home, ".local/share" });
            defer allocator.free(path);
            try builder.root(path);
        }
    }
    var dirs = std.mem.splitScalar(u8, nonempty(env.data_dirs) orelse "/usr/local/share:/usr/share", ':');
    while (dirs.next()) |dir| if (absolute(dir)) try builder.root(dir);
    std.mem.sort(App, builder.apps.items, {}, struct {
        fn less(_: void, a: App, b: App) bool {
            const order = std.ascii.orderIgnoreCase(a.name, b.name);
            return if (order == .eq) std.mem.lessThan(u8, a.id, b.id) else order == .lt;
        }
    }.less);
    const apps = try builder.apps.toOwnedSlice(builder.a);
    return .{ .arena = arena, .apps = apps };
}

fn nonempty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn absolute(path: []const u8) bool {
    return std.fs.path.isAbsolute(path) and std.mem.indexOfScalar(u8, path, 0) == null;
}

const Builder = struct {
    a: Allocator,
    scratch: Allocator,
    io: std.Io,
    env: Environment,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    apps: std.ArrayList(App) = .empty,

    fn root(self: *Builder, data_dir: []const u8) !void {
        const path = try std.fs.path.join(self.scratch, &.{ data_dir, "applications" });
        defer self.scratch.free(path);
        const dir = Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch |err| {
            if (err == error.Canceled) return err;
            return;
        };
        defer dir.close(self.io);
        try self.walk(dir, path, "", 0);
    }

    fn walk(self: *Builder, dir: Dir, root_path: []const u8, relative: []const u8, depth: usize) anyerror!void {
        // Sorting also makes ambiguous foo/bar.desktop vs foo-bar.desktop IDs
        // deterministic within one search root (the spec leaves this undefined).
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |name| self.scratch.free(name);
            names.deinit(self.scratch);
        }
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch |err| exhausted: {
            if (err == error.Canceled) return err;
            break :exhausted null;
        }) |item| {
            const name = try self.scratch.dupe(u8, item.name);
            errdefer self.scratch.free(name);
            try names.append(self.scratch, name);
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (names.items) |name| {
            const stat = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err| {
                if (err == error.Canceled) return err;
                continue;
            };
            const rel = try std.fs.path.join(self.scratch, &.{ relative, name });
            defer self.scratch.free(rel);
            if (stat.kind == .directory) {
                if (depth >= 64) continue;
                const child = dir.openDir(self.io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
                    if (err == error.Canceled) return err;
                    continue;
                };
                defer child.close(self.io);
                try self.walk(child, root_path, rel, depth + 1);
            } else if (std.mem.endsWith(u8, name, ".desktop")) {
                const id = try self.a.dupe(u8, rel);
                for (id) |*ch| if (ch.* == '/') {
                    ch.* = '-';
                };
                const slot = try self.seen.getOrPut(self.a, id);
                if (slot.found_existing) continue;
                // Claim the ID before readability, parsing, and visibility checks.
                const target = dir.statFile(self.io, name, .{}) catch |err| {
                    if (err == error.Canceled) return err;
                    continue;
                };
                if (target.kind != .file) continue;
                const source = dir.readFileAlloc(self.io, name, self.scratch, .limited(desktop_entry.max_bytes)) catch |err| {
                    if (err == error.OutOfMemory or err == error.Canceled) return err;
                    continue;
                };
                defer self.scratch.free(source);
                var document = desktop_entry.Document.parse(self.scratch, source) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    continue;
                };
                defer document.deinit();
                if (!try self.visible(&document)) continue;
                const entry = document.entry(self.env.locale orelse "") catch continue;
                var actions: std.ArrayList(Action) = .empty;
                for (try document.list("Desktop Entry", "Actions")) |action_id| {
                    _ = document.action(action_id, self.env.locale orelse "") catch continue;
                    const section = try std.fmt.allocPrint(self.scratch, "Desktop Action {s}", .{action_id});
                    defer self.scratch.free(section);
                    try actions.append(self.a, .{ .id = try self.a.dupe(u8, action_id), .name = try self.a.dupe(u8, document.localized(section, "Name", self.env.locale orelse "").?) });
                }
                try self.apps.append(self.a, .{
                    .id = id,
                    .path = try std.fs.path.join(self.a, &.{ root_path, rel }),
                    .name = try self.a.dupe(u8, entry.name),
                    .icon = try self.a.dupe(u8, entry.icon orelse ""),
                    .generic_name = try self.a.dupe(u8, document.localized("Desktop Entry", "GenericName", self.env.locale orelse "") orelse ""),
                    .keywords = try self.a.dupe(u8, document.localized("Desktop Entry", "Keywords", self.env.locale orelse "") orelse ""),
                    .actions = try actions.toOwnedSlice(self.a),
                });
            }
        }
    }

    fn visible(self: *Builder, document: *desktop_entry.Document) !bool {
        // Minimal tombstones deliberately need neither Type nor Name.
        if (document.boolean("Desktop Entry", "Hidden") catch return false) return false;
        const entry = document.entry(self.env.locale orelse "") catch return false;
        if (entry.kind != .application or entry.no_display) return false;
        if (document.get("Desktop Entry", "OnlyShowIn") != null) {
            if (!desktopMatches(try document.list("Desktop Entry", "OnlyShowIn"), self.env.current_desktop orelse "")) return false;
        }
        if (desktopMatches(try document.list("Desktop Entry", "NotShowIn"), self.env.current_desktop orelse "")) return false;
        if (entry.try_exec) |program| if (!try self.executable(program)) return false;
        return true;
    }

    fn executable(self: *Builder, program: []const u8) !bool {
        if (std.mem.indexOfScalar(u8, program, '/') != null) return self.executablePath(program);
        var paths = std.mem.splitScalar(u8, self.env.path orelse "", ':');
        while (paths.next()) |directory| {
            if (!absolute(directory)) continue;
            const path = try std.fs.path.join(self.scratch, &.{ directory, program });
            defer self.scratch.free(path);
            if (try self.executablePath(path)) return true;
        }
        return false;
    }

    fn executablePath(self: *Builder, path: []const u8) !bool {
        if (!absolute(path)) return false;
        Dir.cwd().access(self.io, path, .{ .execute = true }) catch |err| {
            if (err == error.Canceled) return err;
            return false;
        };
        const stat = Dir.cwd().statFile(self.io, path, .{}) catch |err| {
            if (err == error.Canceled) return err;
            return false;
        };
        return stat.kind == .file;
    }
};

fn desktopMatches(allowed: []const []const u8, current: []const u8) bool {
    var desktops = std.mem.tokenizeScalar(u8, current, ':');
    while (desktops.next()) |desktop| {
        for (allowed) |name| if (std.mem.eql(u8, name, desktop)) return true;
    }
    return false;
}

fn fixture(dir: Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(std.testing.io, parent);
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

test "catalog priority before visibility including minimal tombstones and recursive IDs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(tmp.dir, "user/applications/deleted.desktop", "[Desktop Entry]\nHidden=true\n");
    try fixture(tmp.dir, "system/applications/deleted.desktop", "[Desktop Entry]\nType=Application\nName=Deleted\n");
    try fixture(tmp.dir, "user/applications/hidden.desktop", "[Desktop Entry]\nType=Application\nName=Hidden\nNoDisplay=true\n");
    try fixture(tmp.dir, "system/applications/hidden.desktop", "[Desktop Entry]\nType=Application\nName=Should not return\n");
    try fixture(tmp.dir, "user/applications/vendor/editor.desktop", "[Desktop Entry]\nType=Application\nName=User editor\n");
    try fixture(tmp.dir, "system/applications/vendor-editor.desktop", "[Desktop Entry]\nType=Application\nName=System editor\n");
    try fixture(tmp.dir, "system/applications/other.desktop", "[Desktop Entry]\nType=Application\nName=Other\n");
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(t.io, &buffer);
    const user = try std.fs.path.join(t.allocator, &.{ buffer[0..n], "user" });
    defer t.allocator.free(user);
    const system = try std.fs.path.join(t.allocator, &.{ buffer[0..n], "system" });
    defer t.allocator.free(system);
    var catalog = try scan(t.allocator, t.io, .{ .data_home = user, .data_dirs = system });
    defer catalog.deinit();
    try t.expectEqual(@as(usize, 2), catalog.apps.len);
    try t.expectEqualStrings("vendor-editor.desktop", catalog.apps[1].id);
    try t.expectEqualStrings("User editor", catalog.apps[1].name);
    try t.expect(std.mem.endsWith(u8, catalog.apps[1].path, "/user/applications/vendor/editor.desktop"));
}

test "catalog visibility localization home fallback and query terms" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const prefix = ".local/share/applications/";
    try fixture(tmp.dir, prefix ++ "editor.desktop", "[Desktop Entry]\nType=Application\nName=Editor\nName[fr]=Éditeur\nGenericName=Text editor\nGenericName[fr]=Texte\nKeywords=edit;write;\nKeywords[fr]=écrire;texte;\nOnlyShowIn=GNOME;KDE;\nIcon=editor\n");
    try fixture(tmp.dir, prefix ++ "excluded.desktop", "[Desktop Entry]\nType=Application\nName=Excluded\nNotShowIn=KDE;\n");
    try fixture(tmp.dir, prefix ++ "other.desktop", "[Desktop Entry]\nType=Application\nName=Other\nOnlyShowIn=XFCE;\n");
    try fixture(tmp.dir, prefix ++ "link.desktop", "[Desktop Entry]\nType=Link\nName=Link\nURL=https://example.org\n");
    try fixture(tmp.dir, prefix ++ "missing.desktop", "[Desktop Entry]\nType=Application\nName=Missing\nTryExec=catalog-no-such-program\n");
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(t.io, &buffer);
    var catalog = try scan(t.allocator, t.io, .{ .home = buffer[0..n], .data_dirs = "relative:also-relative", .locale = "fr_CA.UTF-8", .current_desktop = "Zushell:KDE" });
    defer catalog.deinit();
    try t.expectEqual(@as(usize, 1), catalog.apps.len);
    const app = catalog.apps[0];
    try t.expectEqualStrings("Éditeur", app.name);
    try t.expectEqualStrings("Texte", app.generic_name);
    try t.expectEqualStrings("écrire;texte;", app.keywords);
    try t.expect(matches(app, "TEXTE écrire"));
    try t.expect(app.matches(" editor.desktop "));
    try t.expect(!matches(app, "texte absent"));
    try t.expect(matches(app, " \t"));
}

test "catalog TryExec requires executable regular file and absolute PATH entries" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(tmp.dir, "bin/allowed", "#!/bin/sh\n");
    try fixture(tmp.dir, "bin/denied", "not executable\n");
    const file = try tmp.dir.openFile(t.io, "bin/allowed", .{});
    defer file.close(t.io);
    try file.setPermissions(t.io, .fromMode(0o755));
    try fixture(tmp.dir, "applications/yes.desktop", "[Desktop Entry]\nType=Application\nName=Yes\nTryExec=allowed\n");
    try fixture(tmp.dir, "applications/no.desktop", "[Desktop Entry]\nType=Application\nName=No\nTryExec=denied\n");
    try fixture(tmp.dir, "applications/relative.desktop", "[Desktop Entry]\nType=Application\nName=Relative\nTryExec=bin/allowed\n");
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(t.io, &buffer);
    const path = try std.fs.path.join(t.allocator, &.{ buffer[0..n], "bin" });
    defer t.allocator.free(path);
    var catalog = try scan(t.allocator, t.io, .{ .data_home = buffer[0..n], .data_dirs = "relative", .path = path });
    defer catalog.deinit();
    try t.expectEqual(@as(usize, 1), catalog.apps.len);
    try t.expectEqualStrings("Yes", catalog.apps[0].name);
}

test "catalog allocation failures release partial scan and parser storage" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(tmp.dir, "applications/nested/app.desktop", "[Desktop Entry]\nType=Application\nName=App\nOnlyShowIn=KDE;\nNotShowIn=GNOME;\nTryExec=missing\n");
    try fixture(tmp.dir, "applications/visible.desktop", "[Desktop Entry]\nType=Application\nName=Visible\n");
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(t.io, &buffer);
    try t.checkAllAllocationFailures(t.allocator, allocationScan, .{Environment{ .data_home = buffer[0..n], .data_dirs = "relative", .current_desktop = "KDE", .path = buffer[0..n] }});
}

fn allocationScan(allocator: Allocator, env: Environment) !void {
    var catalog = try scan(allocator, std.testing.io, env);
    defer catalog.deinit();
    try std.testing.expectEqual(@as(usize, 1), catalog.apps.len);
}
