//! Value-owned launcher layout and input state. No GUI or filesystem access.
const std = @import("std");
pub const capacity = 256;
pub const Text = struct {
    bytes: [512]u8 = @splat(0),
    len: usize = 0,
    pub fn init(value: []const u8) !Text {
        var t: Text = .{};
        try t.set(value);
        return t;
    }
    pub fn set(self: *Text, value: []const u8) !void {
        if (value.len >= self.bytes.len or !std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidText;
        @memset(&self.bytes, 0);
        @memcpy(self.bytes[0..value.len], value);
        self.len = value.len;
    }
    pub fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};
pub const Size = enum { small, medium, wide };
pub const Position = struct { x: usize, y: usize };
pub const Tile = struct { id: u64, app: Text = .{}, title: Text = .{}, folder: bool = false, parent: u64 = 0, group: u64 = 1, size: Size = .medium, position: ?Position = null };
pub const Group = struct { id: u64, name: Text };
pub const Config = struct {
    tiles: [capacity]Tile = undefined,
    len: usize = 0,
    groups: [32]Group = undefined,
    group_len: usize = 0,
    next_id: u64 = 2,
    sidebar: bool = true,
    pub fn init() Config {
        var c: Config = .{};
        c.groups[0] = .{ .id = 1, .name = Text.init("日常") catch unreachable };
        c.group_len = 1;
        return c;
    }
    pub fn get(self: *Config, id: u64) ?*Tile {
        for (self.tiles[0..self.len]) |*t| {
            if (t.id == id) return t;
        }
        return null;
    }
    pub fn getConst(self: *const Config, id: u64) ?*const Tile {
        for (self.tiles[0..self.len]) |*t| {
            if (t.id == id) return t;
        }
        return null;
    }
    pub fn findApp(self: *const Config, app: []const u8) ?u64 {
        for (self.tiles[0..self.len]) |*t| {
            if (!t.folder and std.mem.eql(u8, t.app.slice(), app)) return t.id;
        }
        return null;
    }
    pub fn pin(self: *Config, app: []const u8) !u64 {
        if (self.findApp(app)) |id| return id;
        if (self.len == capacity or self.next_id == std.math.maxInt(u64)) return error.LayoutFull;
        const t: Tile = .{ .id = self.next_id, .app = try Text.init(app), .group = self.groups[0].id };
        self.tiles[self.len] = t;
        self.len += 1;
        self.next_id += 1;
        return t.id;
    }
    pub fn addGroup(self: *Config, name: []const u8) !u64 {
        if (self.group_len == self.groups.len or self.next_id == std.math.maxInt(u64)) return error.LayoutFull;
        const g: Group = .{ .id = self.next_id, .name = try Text.init(name) };
        self.groups[self.group_len] = g;
        self.group_len += 1;
        self.next_id += 1;
        return g.id;
    }
    pub fn newFolder(self: *Config, name: []const u8, group: u64) !u64 {
        if (self.len == capacity or self.next_id == std.math.maxInt(u64)) return error.LayoutFull;
        if (name.len == 0) return error.InvalidText;
        var found = false;
        for (self.groups[0..self.group_len]) |g| {
            if (g.id == group) found = true;
        }
        if (!found) return error.UnknownGroup;
        const t: Tile = .{ .id = self.next_id, .folder = true, .title = try Text.init(name), .group = group };
        self.tiles[self.len] = t;
        self.len += 1;
        self.next_id += 1;
        return t.id;
    }
    pub fn remove(self: *Config, id: u64) void {
        // Dissolving a folder keeps its applications in the same group.
        for (self.tiles[0..self.len]) |*t| {
            if (t.parent == id) t.parent = 0;
        }
        for (self.tiles[0..self.len], 0..) |t, i| {
            if (t.id == id) {
                std.mem.copyForwards(Tile, self.tiles[i .. self.len - 1], self.tiles[i + 1 .. self.len]);
                self.len -= 1;
                if (t.parent != 0) {
                    for (self.tiles[0..self.len]) |child| {
                        if (child.parent == t.parent) return;
                    }
                    self.remove(t.parent);
                }
                return;
            }
        }
    }
    pub fn move(self: *Config, id: u64, parent: u64, group: u64) !void {
        const t = self.get(id) orelse return error.UnknownTile;
        const previous_group = t.group;
        if (parent != 0) {
            const f = self.get(parent) orelse return error.UnknownFolder;
            if (!f.folder or t.folder or id == parent) return error.InvalidFolder;
            t.group = f.group;
        } else {
            var found = false;
            for (self.groups[0..self.group_len]) |g| {
                if (g.id == group) found = true;
            }
            if (!found) return error.UnknownGroup;
            t.group = group;
        }
        const old = t.parent;
        if (old != parent or previous_group != t.group) t.position = null;
        t.parent = parent;
        if (t.folder) {
            for (self.tiles[0..self.len]) |*child| {
                if (child.parent == id) child.group = group;
            }
        }
        if (old != 0) {
            for (self.tiles[0..self.len]) |child| {
                if (child.parent == old) return;
            }
            self.remove(old);
        }
    }
    pub fn reorder(self: *Config, id: u64, before: u64) void {
        var from: ?usize = null;
        var to: ?usize = null;
        for (self.tiles[0..self.len], 0..) |t, i| {
            if (t.id == id) from = i;
            if (t.id == before) to = i;
        }
        const f = from orelse return;
        const dest = to orelse return;
        const tile = self.tiles[f];
        if (f < dest) std.mem.copyForwards(Tile, self.tiles[f..dest], self.tiles[f + 1 .. dest + 1]) else if (f > dest) std.mem.copyBackwards(Tile, self.tiles[dest + 1 .. f + 1], self.tiles[dest..f]);
        self.tiles[dest] = tile;
    }
    pub fn validate(self: *const Config) !void {
        if (self.len > capacity or self.group_len == 0 or self.group_len > 32 or self.next_id < 2) return error.InvalidLayout;
        for (self.groups[0..self.group_len], 0..) |g, i| {
            if (g.id == 0 or g.id >= self.next_id or g.name.len == 0) return error.InvalidLayout;
            for (self.groups[0..i]) |other| {
                if (other.id == g.id) return error.InvalidLayout;
            }
        }
        for (self.tiles[0..self.len], 0..) |t, i| {
            if (t.id == 0 or t.id >= self.next_id or (t.folder and t.title.len == 0) or (!t.folder and t.app.len == 0)) return error.InvalidLayout;
            if (t.position) |p| if (p.x > 4096 or p.y > 4096) return error.InvalidLayout;
            var found = false;
            for (self.groups[0..self.group_len]) |g| {
                if (g.id == t.id) return error.InvalidLayout;
                if (g.id == t.group) found = true;
            }
            if (!found) return error.InvalidLayout;
            for (self.tiles[0..i]) |other| {
                if (other.id == t.id or (!t.folder and !other.folder and std.mem.eql(u8, t.app.slice(), other.app.slice()))) return error.InvalidLayout;
            }
            if (t.parent != 0) {
                const p = self.getConst(t.parent) orelse return error.InvalidLayout;
                if (!p.folder or t.folder or p.parent != 0 or p.group != t.group) return error.InvalidLayout;
            }
        }
    }
};
pub const Search = struct {
    buffer: [1024]u8 = @splat(0),
    sidebar: bool = true,
    had_query: bool = false,
    focus_requested: bool = false,
    pub fn query(self: *const Search) []const u8 {
        return std.mem.sliceTo(&self.buffer, 0);
    }
    pub fn printable(value: []const u8) bool {
        if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return false;
        for (value) |ch| {
            if (ch < 32 or ch == 127) return false;
        }
        return true;
    }
    pub fn append(self: *Search, value: []const u8) bool {
        if (!printable(value)) return false;
        const len = self.query().len;
        if (len + value.len >= self.buffer.len) return false;
        @memcpy(self.buffer[len..][0..value.len], value);
        self.buffer[len + value.len] = 0;
        self.sidebar = true;
        self.focus_requested = true;
        self.had_query = true;
        return true;
    }
    pub fn changed(self: *Search) void {
        const nonempty = self.query().len != 0;
        if (nonempty) self.sidebar = true else if (self.had_query) self.sidebar = false;
        self.had_query = nonempty;
    }
    pub fn clear(self: *Search) void {
        @memset(&self.buffer, 0);
        self.changed();
    }
};
// Stable row-major packing within fixed-width group columns; overflow extends right.
pub const Placement = struct { id: u64, x: usize, y: usize, w: usize, h: usize };
pub fn pack(config: *const Config, group: u64, rows_arg: usize, out: *[capacity]Placement) usize {
    const rows = std.math.clamp(rows_arg, 2, 16);
    // Three-row columns waste one row per wide tile, the worst packing ratio.
    var occupied: [capacity * 12]bool = @splat(false);
    var count: usize = 0;
    for (config.tiles[0..config.len]) |t| {
        if (t.group != group or t.parent != 0) continue;
        const w: usize = switch (t.size) {
            .small => 1,
            .medium => 2,
            .wide => 4,
        };
        const h: usize = if (t.size == .small) 1 else 2;
        if (t.position) |p| {
            out[count] = .{ .id = t.id, .x = p.x, .y = p.y, .w = w, .h = h };
            count += 1;
            continue;
        }
        var cell: usize = 0;
        while (cell < occupied.len) : (cell += 1) {
            const col = cell / (4 * rows);
            const local = cell % (4 * rows);
            const x = local % 4;
            const y = local / 4;
            if (x + w > 4 or y + h > rows or cell + (h - 1) * 4 + w > occupied.len) continue;
            var available = true;
            for (0..h) |dy| {
                for (0..w) |dx| {
                    if (occupied[cell + dy * 4 + dx]) available = false;
                }
            }
            // Existing positions are obstacles only for newly inserted tiles.
            for (config.tiles[0..config.len]) |other| {
                if (other.group != group or other.parent != 0) continue;
                const p = other.position orelse continue;
                const ow: usize = switch (other.size) {
                    .small => 1,
                    .medium => 2,
                    .wide => 4,
                };
                const oh: usize = if (other.size == .small) 1 else 2;
                const px = col * 4 + x;
                if (px < p.x + ow and px + w > p.x and y < p.y + oh and y + h > p.y) available = false;
            }
            if (!available) continue;
            for (0..h) |dy| {
                for (0..w) |dx| {
                    occupied[cell + dy * 4 + dx] = true;
                }
            }
            out[count] = .{ .id = t.id, .x = col * 4 + x, .y = y, .w = w, .h = h };
            count += 1;
            break;
        }
    }
    return count;
}

pub fn backfillPositions(config: *Config, rows_arg: usize) bool {
    var changed = false;
    var placements: [capacity]Placement = undefined;
    for (config.groups[0..config.group_len]) |group| {
        const count = pack(config, group.id, rows_arg, &placements);
        for (placements[0..count]) |p| {
            if (config.get(p.id)) |tile| {
                if (tile.position == null) {
                    tile.position = .{ .x = p.x, .y = p.y };
                    changed = true;
                }
            }
        }
    }
    return changed;
}

test "typing opens sidebar and clearing closes even an initially open sidebar" {
    var s: Search = .{ .sidebar = false };
    try std.testing.expect(!s.append("\n"));
    try std.testing.expect(!s.sidebar);
    try std.testing.expect(s.append("编"));
    try std.testing.expect(s.sidebar and s.focus_requested);
    try std.testing.expect(s.append("辑器"));
    try std.testing.expectEqualStrings("编辑器", s.query());
    s.clear();
    try std.testing.expect(!s.sidebar);
    try std.testing.expectEqualStrings("", s.query());
    s.sidebar = true;
    s.changed();
    try std.testing.expect(s.sidebar);
    _ = s.append("x");
    s.buffer[0] = 0;
    s.changed();
    try std.testing.expect(!s.sidebar);
}
test "folder membership deduplicates pins and dissolution keeps apps" {
    var c = Config.init();
    const a = try c.pin("a.desktop");
    const b = try c.pin("b.desktop");
    const f = try c.newFolder("工具", 1);
    try c.move(a, f, 1);
    try c.move(b, f, 1);
    try std.testing.expectEqual(a, try c.pin("a.desktop"));
    try c.validate();
    try std.testing.expectError(error.InvalidFolder, c.move(f, f, 1));
    const group = try c.addGroup("工作");
    try c.move(f, 0, group);
    try std.testing.expectEqual(group, c.get(a).?.group);
    try std.testing.expectEqual(group, c.get(b).?.group);
    try c.validate();
    c.remove(f);
    try std.testing.expectEqual(@as(u64, 0), c.get(a).?.parent);
    try c.validate();
}
test "packing respects footprints and extends right without overlap" {
    var c = Config.init();
    for (0..24) |i| {
        var buf: [32]u8 = undefined;
        const id = try c.pin(try std.fmt.bufPrint(&buf, "{d}.desktop", .{i}));
        c.get(id).?.size = if (i % 3 == 0) .wide else .medium;
    }
    var placements: [capacity]Placement = undefined;
    const len = pack(&c, 1, 4, &placements);
    try std.testing.expectEqual(@as(usize, 24), len);
    for (placements[0..len], 0..) |a, i| {
        try std.testing.expect(a.y + a.h <= 4);
        for (placements[0..i]) |b| {
            try std.testing.expect(a.x + a.w <= b.x or b.x + b.w <= a.x or a.y + a.h <= b.y or b.y + b.h <= a.y);
        }
    }
    try std.testing.expect(placements[len - 1].x >= 4);
}

test "packing respects capacity with odd row counts" {
    var config = Config.init();
    for (0..capacity) |i| {
        var buffer: [32]u8 = undefined;
        const id = try config.pin(try std.fmt.bufPrint(&buffer, "{d}.desktop", .{i}));
        config.get(id).?.size = .wide;
    }
    var placements: [capacity]Placement = undefined;
    for (2..17) |rows| {
        try std.testing.expectEqual(capacity, pack(&config, 1, rows, &placements));
        for (placements) |p| try std.testing.expect(p.y + p.h <= rows);
    }
}
