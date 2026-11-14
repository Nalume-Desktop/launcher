//! Owner-thread launcher state. Filesystem and process work run on Worker.
const std = @import("std");
const Model = @import("model.zig");
const Catalog = @import("catalog.zig");
const Worker = @import("worker.zig");
const UI = @import("ui.zig");
const Icons = @import("system_icons");
const Files = @import("desktop_launch");
const Self = @This();
gpa: std.mem.Allocator,
io: std.Io,
worker: *Worker.Worker,
icons: *Icons.Service,
config: Model.Config = Model.Config.init(),
state: UI.State = .{},
catalog: ?Catalog.Catalog = null,
source_hash: ?u64 = null,
loaded: bool = false,
load_failed: bool = false,
loading: bool = true,
saving: bool = false,
dirty: bool = false,
launching: bool = false,
queued_launch: ?Worker.Launch = null,
close_requested: bool = false,
error_message: ?[]const u8 = null,
next_refresh_ms: u64 = 0,

fn nonempty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len == 0) null else v;
}
pub fn create(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, settings_path: ?[]const u8) !*Self {
    const self = try gpa.create(Self);
    errdefer gpa.destroy(self);
    const worker = try Worker.Worker.create(io, .{ .home = env.get("HOME"), .data_home = env.get("XDG_DATA_HOME"), .data_dirs = env.get("XDG_DATA_DIRS"), .locale = nonempty(env.get("LC_ALL")) orelse nonempty(env.get("LC_MESSAGES")) orelse env.get("LANG"), .current_desktop = env.get("XDG_CURRENT_DESKTOP"), .path = env.get("PATH"), .terminal = env.get("TERMINAL") }, settings_path);
    errdefer worker.destroy();
    const icons = try Icons.Service.create(gpa, io, .{});
    self.* = .{ .gpa = gpa, .io = io, .worker = worker, .icons = icons };
    return self;
}
pub fn destroy(self: *Self) void {
    // Only shutdown waits: finish receipts before flushing the newest snapshot.
    while (self.worker.busy() or (self.dirty and !self.load_failed)) {
        _ = self.poll(0, false);
        std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch break;
    }
    self.worker.destroy();
    self.icons.destroy();
    self.state.deinit(self.gpa);
    if (self.catalog) |*catalog| catalog.deinit();
    self.gpa.destroy(self);
}
pub fn opened(self: *Self) void {
    self.state.deinit(self.gpa);
    self.state = .{};
    self.state.search.sidebar = self.config.sidebar;
    self.close_requested = false;
    self.next_refresh_ms = 0;
}
pub fn poll(self: *Self, now_ms: u64, visible: bool) bool {
    var changed = self.icons.poll(now_ms);
    while (self.worker.poll()) |value| {
        var completion = value;
        switch (completion) {
            .refresh => |*r| {
                self.loading = false;
                if (r.catalog) |catalog| {
                    if (self.catalog) |*old| old.deinit();
                    self.catalog = catalog;
                    r.catalog = null;
                }
                if (!self.loaded) {
                    if (r.loaded) |loaded| {
                        self.config = loaded.config;
                        self.source_hash = loaded.hash;
                        if (self.state.search.query().len == 0) self.state.search.sidebar = self.config.sidebar;
                    }
                    self.load_failed = r.load_error != null;
                    self.loaded = true;
                }
                if (r.load_error != null and self.load_failed) self.error_message = "启动器配置无法读取，原文件已保留" else if (r.catalog_error != null) self.error_message = "应用列表刷新失败，请重试";
            },
            .save => |r| {
                self.saving = false;
                if (r.err) |err| {
                    self.error_message = @errorName(err);
                    self.load_failed = true;
                } else {
                    self.source_hash = r.hash;
                    self.error_message = null;
                }
            },
            .launch => |r| {
                self.launching = false;
                if (r.err) |err| self.error_message = @errorName(err) else {
                    self.error_message = null;
                    self.close_requested = true;
                }
            },
        }
        completion.deinit();
        changed = true;
    }
    if (self.queued_launch) |path| {
        if (!self.launching and self.worker.submitLaunch(path)) {
            self.launching = true;
            self.queued_launch = null;
        }
    }
    if (self.dirty and !self.saving and self.loaded and !self.load_failed and !self.launching) {
        if (self.worker.submitSave(&self.config, self.source_hash)) {
            self.saving = true;
            self.dirty = false;
        }
    }
    if (visible and !self.loading and !self.saving and !self.dirty and !self.launching and now_ms >= self.next_refresh_ms) {
        if (self.worker.submitRefresh()) {
            self.loading = true;
            self.next_refresh_ms = now_ms + 10_000;
        }
    }
    return changed;
}
pub fn busy(self: *Self) bool {
    return self.loading or self.saving or (self.dirty and !self.load_failed) or self.launching or self.queued_launch != null or self.icons.busy();
}
pub fn render(self: *Self, width: f32, height: f32) UI.Result {
    const result = UI.render(&self.state, &self.config, if (self.catalog) |c| c.apps else &.{}, self.icons, width, height, self.error_message, !self.loaded);
    if (result.changed) {
        self.dirty = true;
    }
    if (result.refresh) self.next_refresh_ms = 0;
    if (result.launch) |path| if (!self.launching) {
        const text = Files.Text.init(path) catch {
            self.error_message = "应用路径过长";
            return result;
        };
        self.queued_launch = .{ .path = text, .action = if (result.launch_action) |id| Files.Text.init(id) catch {
            self.error_message = "应用动作标识过长";
            return result;
        } else null };
    };
    return result;
}
