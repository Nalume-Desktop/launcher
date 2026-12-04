const std = @import("std");
const views = @import("views");
const ui = @import("nalume_ui");
const Subscriber = @import("appearance_bus").Subscriber;
const Fonts = @import("nalume_ui").fonts.Fonts;
const Controller = @import("controller.zig");
const Settings = @import("settings.zig");

pub const usage = "Usage: launcher [--help]\n\nOpen the fullscreen application launcher.\nSettings: $XDG_CONFIG_HOME/nalume/launcher/launcher.json\n          (default: $HOME/.config/nalume/launcher/launcher.json)\n";

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h"))) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return;
    }
    if (args.len != 1) return error.InvalidArguments;
    const appearance_path = try ui.config_paths.rootPath(init.gpa, init.environ_map);
    defer if (appearance_path) |path| init.gpa.free(path);
    var appearance: Settings.Appearance = .{};
    if (appearance_path) |path| appearance.load(init.gpa, init.io, path, .startup) catch |err| {
        std.log.warn("Could not load launcher appearance: {s}", .{@errorName(err)});
    };
    const config_dir = try Settings.prepareConfigDirectory(init.gpa, init.io, init.environ_map);
    defer if (config_dir) |path| init.gpa.free(path);
    const controller = try Controller.create(init.gpa, init.io, init.environ_map, config_dir);
    defer controller.destroy();
    const fonts = try Fonts.createInConfigDirectory(init.gpa, init.io, config_dir);
    defer fonts.destroy();
    var manager = try views.Manager.connect(init.gpa, init.io, null);
    defer manager.deinit();
    var waker = manager.waker();
    const subscriber: ?*Subscriber = if (appearance_path != null) Subscriber.create(init.gpa, init.io, .{ .context = &waker, .notify = wakeAppearance }) catch |err| blk: {
        std.log.warn("Could not subscribe to appearance changes: {s}", .{@errorName(err)});
        break :blk null;
    } else null;
    defer if (subscriber) |sub| sub.destroy();
    manager.font_hooks = fonts.hooks();
    const view = try manager.createLayer(.{
        .layer = .overlay,
        .namespace = "launcher",
        .width = 0,
        .height = 0,
        .anchor = .{ .top = true, .bottom = true, .left = true, .right = true },
        .exclusive_zone = -1,
        .keyboard_interactivity = .exclusive,
    });
    view.backend.background_color = .{ 0, 0, 0, 0 };
    controller.opened();
    while (view.isOpen()) {
        try manager.dispatchWithTimeout(@min(if (controller.busy() or fonts.busy()) @as(i32, 16) else 120, view.nextRenderTimeoutMs()));
        if (!view.isOpen()) break;
        if (subscriber) |sub| if (sub.takeChanged()) {
            if (appearance.load(init.gpa, init.io, appearance_path.?, .reload)) |_| {
                view.requestRedraw();
            } else |err| std.log.warn("Could not reload launcher appearance: {s}", .{@errorName(err)});
        };
        if (fonts.poll(view) or fonts.busy()) view.requestRedraw();
        const now = std.Io.Clock.awake.now(init.io).nanoseconds;
        if (controller.poll(@intCast(@divTrunc(now, std.time.ns_per_ms)), true)) view.frame_deadline_ns = 0;
        if (controller.close_requested) break;
        if (!view.renderReady()) continue;
        const size = view.backend.windowSize();
        try view.begin();
        ui.theme.setAppearance(appearance.theme);
        ui.theme.install(appearance.metrics.themeConfig(), !appearance.metrics.animation_enabled);
        fonts.applyTheme();
        controller.state.native = &view.backend;
        const result = controller.render(size.w, size.h);
        try view.end();
        if (result.close) break;
    }
}

fn wakeAppearance(context: *anyopaque) void {
    const waker: *const views.Waker = @ptrCast(@alignCast(context));
    waker.wake();
}
