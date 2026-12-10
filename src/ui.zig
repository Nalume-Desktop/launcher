//! Full-screen launcher presentation. Catalog strings are borrowed for one frame;
//! persistent interaction state owns IDs. Only the controller performs I/O.
const std = @import("std");
const dvui = @import("dvui");
const Model = @import("model.zig");
const Catalog = @import("catalog.zig");
const Controls = @import("nalume_ui").components;
const Theme = @import("nalume_ui").theme;
const DesktopIcons = @import("system_icons");
const Files = DesktopIcons;
const C = &Theme.colors;

pub const Result = struct { close: bool = false, changed: bool = false, launch: ?[]const u8 = null, launch_action: ?[]const u8 = null, refresh: bool = false };
const Target = struct { tile: u64 = 0, app: Model.Text = .{}, group: u64 = 1, parent: u64 = 0 };
const Menu = struct { target: Target, point: dvui.Point, page: enum { main, groups, folders } = .main };
const Rename = struct { kind: enum { folder, group, new_folder, new_group }, id: u64 = 0, group: u64 = 1, buffer: [512]u8 = @splat(0), focus: bool = true };
const Drag = struct { source: Target, start: dvui.Point.Physical, origin: dvui.Rect.Physical = .{}, row: bool = false, active: bool = false, hover: u64 = 0, hover_since: i128 = 0 };
const Drop = struct { target: Target, center: bool = false, bounds: dvui.Rect.Physical = .{}, position: ?Model.Position = null, placement: dvui.Rect.Physical = .{} };
const Landing = struct { source: Target, from: dvui.Rect.Physical, to: dvui.Rect.Physical, started: i128, resolved: bool = false };
const Motion = struct { id: u64 = 0, from: dvui.Rect = .{}, to: dvui.Rect = .{}, shown: dvui.Rect = .{}, started: i128 = 0 };
const Edit = union(enum) {
    none,
    pin: Model.Text,
    remove: u64,
    dissolve: u64,
    remove_folder: u64,
    size: struct { id: u64, value: Model.Size },
    move: struct { id: u64, parent: u64 = 0, group: u64 },
    reorder: struct { id: u64, before: u64 },
    drop: struct { source: Target, target: Target, merge: bool, position: ?Model.Position = null },
    rename: Rename,
};
pub const State = struct {
    search: Model.Search = .{},
    native: ?*@import("views").Native = null,
    ime_allocator: ?std.mem.Allocator = null,
    search_ime: @import("views").ImeEntry.State = .{},
    rename_ime: @import("views").ImeEntry.State = .{},
    initialized: bool = false,
    search_id: ?dvui.Id = null,
    routed_selection_start: ?usize = null,
    keyboard: bool = false,
    selected: Target = .{},
    folder: ?u64 = null,
    folder_started: i128 = 0,
    folder_closing: bool = false,
    folder_rect: dvui.Rect.Physical = .{},
    folder_anchor: ?dvui.Point = null,
    menu: ?Menu = null,
    rename: ?Rename = null,
    drag: ?Drag = null,
    pointer: dvui.Point.Physical = .{},
    landing: ?Landing = null,
    motions: [Model.capacity]Motion = @splat(.{}),
    sidebar_width: f32 = 0,
    frame_time: i128 = 0,
    release: bool = false,
    drop: ?Drop = null,
    tiles_scroll: dvui.ScrollInfo = .{ .horizontal = .auto, .vertical = .auto },
    group_origin: dvui.Point.Physical = .{},
    group_scale: f32 = 1,
    list_scroll: dvui.ScrollInfo = .{},
    folder_scroll: dvui.ScrollInfo = .{},
    edit: Edit = .none,
    undo: ?Model.Config = null,
    message: ?[]const u8 = null,
    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        const allocator = self.ime_allocator orelse gpa;
        self.search_ime.deinit(allocator);
        self.rename_ime.deinit(allocator);
    }
};

pub fn gridRows(height: f32) usize {
    return @intFromFloat(std.math.clamp(@floor((height - 120) / 112), 2, 16));
}

fn appById(apps: []const Catalog.App, id: []const u8) ?Catalog.App {
    for (apps) |app| if (std.mem.eql(u8, app.id, id)) return app;
    return null;
}
fn targetFor(tile: Model.Tile) Target {
    return .{ .tile = tile.id, .app = tile.app, .group = tile.group, .parent = tile.parent };
}
fn activate(state: *State, config: *const Model.Config, apps: []const Catalog.App, target: Target, result: *Result) void {
    if (config.getConst(target.tile)) |tile| if (tile.folder) {
        state.folder = tile.id;
        state.folder_started = 0;
        state.folder_closing = false;
        dvui.refresh(null, @src(), null);
        state.folder_scroll = .{};
        return;
    };
    if (appById(apps, target.app.slice())) |app| result.launch = app.path;
}

/// Called before any widget can consume text. Returning true means the caller
/// must consume the event: the bytes already belong to Search, not TextEntry.
fn routeText(state: *State, target: ?dvui.Id, bytes: []const u8) bool {
    if (state.rename != null) return false;
    if (state.search.sidebar and state.search_id != null and target == state.search_id) return false;
    if (!state.search.append(bytes)) return false;
    state.menu = null;
    state.folder = null;
    state.drag = null;
    return true;
}
fn input(state: *State, config: *Model.Config, root: *dvui.WidgetData, loading: bool, result: *Result) void {
    state.release = false;
    state.drop = null;
    for (dvui.events()) |*event| {
        if (event.handled) continue;
        switch (event.evt) {
            .text => |text| switch (text.action) {
                .value => |value| {
                    const start = state.search.query().len;
                    if (routeText(state, event.target_widgetId, value.txt)) {
                        state.routed_selection_start = if (value.selected) start else null;
                        dvui.captureMouse(null, event.num);
                        event.handle(@src(), root);
                    }
                },
                else => {},
            },
            .mouse => |mouse| {
                state.pointer = mouse.p;
                if (mouse.action == .press) {
                    state.keyboard = false;
                    if (state.folder != null and state.menu == null and !state.folder_rect.contains(mouse.p)) {
                        closeFolder(state);
                        event.handle(@src(), root);
                    }
                }
                if (mouse.action == .release and mouse.button == .left) state.release = true;
                if (state.drag) |*drag| {
                    const dx = mouse.p.x - drag.start.x;
                    const dy = mouse.p.y - drag.start.y;
                    if (dx * dx + dy * dy > 64) drag.active = true;
                }
            },
            .key => |key| {
                if (key.action != .down and key.action != .repeat) continue;
                state.keyboard = true;
                if (key.code == .escape) {
                    if (state.rename != null) state.rename = null else if (state.menu != null) state.menu = null else if (state.drag != null) {
                        state.drag = null;
                        dvui.captureMouse(null, event.num);
                    } else if (state.folder != null) closeFolder(state) else if (state.search.query().len > 0) {
                        state.search.clear();
                        dvui.focusWidget(null, null, event.num);
                    } else result.close = true;
                    event.handle(@src(), root);
                } else if (key.code == .f5) {
                    result.refresh = true;
                    event.handle(@src(), root);
                } else if (key.code == .z and key.mod.control() and !loading and state.rename == null and dvui.focusedWidgetId() != state.search_id) {
                    if (state.undo) |previous| {
                        config.* = previous;
                        state.undo = null;
                        result.changed = true;
                    }
                    event.handle(@src(), root);
                }
            },
            else => {},
        }
    }
}

pub fn render(state: *State, config: *Model.Config, apps: []const Catalog.App, icons: ?*DesktopIcons.Service, width: f32, height: f32, err: ?[]const u8, loading: bool) Result {
    var result: Result = .{};
    if (!state.initialized) {
        state.search.sidebar = config.sidebar and width >= 720;
        state.search.focus_requested = true;
        state.initialized = true;
        state.sidebar_width = if (state.search.sidebar) 360 else 0;
    }
    var root = dvui.box(@src(), .{}, .{ .rect = .{ .w = width, .h = height }, .padding = .{}, .margin = .{}, .background = false });
    defer root.deinit();
    input(state, config, root.data(), loading, &result);
    // Also request text events while tiles own focus (including a collapsed sidebar).
    dvui.wantTextInput(.{ .x = 24, .y = @max(0, height - 84), .w = 312, .h = 52 });
    const now = dvui.frameTimeNS();
    const dt = if (state.frame_time == 0) @as(f32, 1) else @min(1, @as(f32, @floatFromInt(now - state.frame_time)) / (120 * std.time.ns_per_ms));
    state.frame_time = now;
    const desired: f32 = if (state.search.sidebar) 360 else 0;
    state.sidebar_width = if (dvui.reduce_motion or @abs(desired - state.sidebar_width) < 0.5) desired else state.sidebar_width + (desired - state.sidebar_width) * dt;
    if (state.sidebar_width != desired) dvui.refresh(null, @src(), null);
    // Capture only launcher content, before the folder and other floating overlays.
    const folder_blur: ?*dvui.BlurBackdrop = if (state.folder != null) dvui.BlurBackdrop.get(@src()) else null;
    if (folder_blur) |blur| {
        blur.radius_px = 16 * dvui.windowRectScale().s;
        // Icons load asynchronously and the underlying layout may still animate.
        // Refresh the sample on rendered frames without requesting idle redraws.
        blur.init(.{ .w = width, .h = height }, now);
    }
    // Paint adjacent regions, never an opaque backdrop beneath the sidebar.
    var backdrop = dvui.box(@src(), .{}, .{ .rect = .{ .x = state.sidebar_width, .w = @max(0, width - state.sidebar_width), .h = height }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = C.background } });
    backdrop.deinit();
    if (state.sidebar_width > 0) {
        var panel = dvui.box(@src(), .{}, .{ .rect = .{ .w = state.sidebar_width, .h = height }, .background = true, .color_fill = .{ .color = C.sidebar }, .padding = .{}, .margin = .{} });
        panel.deinit();
        var divider = dvui.box(@src(), .{}, .{ .rect = .{ .x = state.sidebar_width - 1, .y = 28, .w = 1, .h = @max(0, height - 60) }, .background = true, .color_fill = .{ .color = C.divider }, .padding = .{}, .margin = .{} });
        divider.deinit();
    }
    if (state.search.sidebar or state.native != null) searchEntry(state, apps, height, &result);
    if (state.search.sidebar) sidebar(state, config, apps, icons, height, &result);
    const left: f32 = state.sidebar_width + 40;
    if (sidebarArrow(state, .{ .x = @max(0, state.sidebar_width - 14), .y = height / 2 - 24, .w = 32, .h = 48 })) {
        state.search.sidebar = !state.search.sidebar;
        if (!state.search.sidebar) {
            state.search.clear();
            state.search.sidebar = false;
        }
    }
    if (state.search.query().len > 0 and state.drag == null) {
        searchDetails(state, config, apps, icons, left, width, height, &result);
    } else tiles(state, config, apps, icons, left, width, height, &result);
    if (err orelse state.message) |message| {
        label(@src(), message, .{ .x = left, .y = @max(0, height - 42), .w = @max(0, width - left - 24), .h = 28 }, C.danger, .body);
    } else if (loading and apps.len == 0) {
        label(@src(), "正在加载…", .{ .x = 40, .y = 32, .w = 260, .h = 28 }, C.muted, .section);
    }
    if (folder_blur) |blur| blur.deinit();
    if (state.folder != null) folderPopup(state, config, apps, icons, width, height, folder_blur, &result);
    if (state.menu != null) showMenu(state, config, apps, width, height, &result);
    if (state.rename != null) renameDialog(state, width, height);
    dragFeedback(state, config, apps, icons);
    if (state.release) {
        if (state.drag) |drag| {
            if (drag.active) {
                const ghost = dragRect(drag, state.pointer);
                state.landing = .{ .source = drag.source, .from = ghost, .to = drag.origin, .started = dvui.frameTimeNS() };
                dvui.refresh(null, @src(), null);
                if (state.drop) |drop| {
                    const is_folder = if (config.getConst(drop.target.tile)) |tile| tile.folder else false;
                    state.edit = .{ .drop = .{ .source = drag.source, .target = drop.target, .position = drop.position, .merge = drop.center and (is_folder or (drag.hover == drop.target.tile and dvui.frameTimeNS() - drag.hover_since >= 450 * std.time.ns_per_ms)) } };
                }
            } else if (state.drop) |drop| {
                if (drop.target.tile == drag.source.tile and std.mem.eql(u8, drop.target.app.slice(), drag.source.app.slice())) {
                    if (drag.row and state.search.query().len > 0) state.selected = drag.source else activate(state, config, apps, drag.source, &result);
                }
            }
        }
        state.drag = null;
        dvui.captureMouse(null, 0);
    }
    if (state.edit != .none) {
        if (!loading) {
            if (commitEdit(state, config)) result.changed = true;
        } else {
            state.edit = .none;
        }
    }
    state.search.changed();
    if (!loading and config.sidebar != state.search.sidebar) {
        config.sidebar = state.search.sidebar;
        result.changed = true;
    }
    return result;
}
fn commitEdit(state: *State, config: *Model.Config) bool {
    const previous = config.*;
    defer state.edit = .none;
    if (applyEdit(state, config)) |_| {
        state.undo = previous;
        return true;
    } else |failure| {
        config.* = previous;
        state.message = @errorName(failure);
        return false;
    }
}
fn sameTarget(a: Target, b: Target) bool {
    return a.tile == b.tile and std.mem.eql(u8, a.app.slice(), b.app.slice());
}
fn progress(started: i128) f32 {
    if (dvui.reduce_motion) return 1;
    const t = std.math.clamp(@as(f32, @floatFromInt(dvui.frameTimeNS() - started)) / (200 * std.time.ns_per_ms), 0, 1);
    if (t < 1) dvui.refresh(null, @src(), null);
    return 1 - (1 - t) * (1 - t) * (1 - t);
}
fn interpolate(a: dvui.Rect, b: dvui.Rect, t: f32) dvui.Rect {
    return .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t, .w = a.w + (b.w - a.w) * t, .h = a.h + (b.h - a.h) * t };
}
fn animatedTileRect(state: *State, id: u64, destination: dvui.Rect) dvui.Rect {
    if (state.landing) |landing| {
        if (landing.source.tile == id or landing.source.tile == 0) {
            for (&state.motions) |*motion| if (motion.id == id) {
                motion.* = .{ .id = id, .from = destination, .to = destination, .shown = destination };
            };
            return destination;
        }
    }
    for (&state.motions) |*motion| {
        if (motion.id != 0 and motion.id != id) continue;
        if (motion.id == 0) {
            motion.* = .{ .id = id, .from = destination, .to = destination, .shown = destination };
            return destination;
        }
        if (!std.meta.eql(motion.to, destination)) {
            motion.from = motion.shown;
            motion.to = destination;
            motion.started = dvui.frameTimeNS();
        }
        motion.shown = interpolate(motion.from, motion.to, progress(motion.started));
        return motion.shown;
    }
    return destination;
}
fn sidebarArrow(state: *State, rect: dvui.Rect) bool {
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{ .draw_focus = state.keyboard }, .{ .rect = rect, .label = .{ .text = if (state.search.sidebar) "收起应用列表" else "展开应用列表" }, .padding = .{}, .margin = .{}, .border = .{}, .background = false });
    defer button.deinit();
    button.processEvents();
    if (button.hover or (state.keyboard and dvui.focusedWidgetId() == button.data().id)) {
        dvui.icon(@src(), "侧栏", if (state.search.sidebar) dvui.entypo.chevron_left else dvui.entypo.chevron_right, .{}, .{ .rect = .{ .x = 4, .y = 12, .w = 24, .h = 24 }, .padding = .{}, .margin = .{}, .color_text = .{ .color = C.muted } });
    }
    button.drawFocus();
    return button.clicked();
}
fn dragRect(drag: Drag, pointer: dvui.Point.Physical) dvui.Rect.Physical {
    var rect = drag.origin;
    if (drag.row) {
        const scale = drag.origin.h / 52;
        rect.w = 216 * scale;
        rect.h = 216 * scale;
        rect.x = pointer.x - rect.w * std.math.clamp((drag.start.x - drag.origin.x) / @max(1, drag.origin.w), 0, 1);
        rect.y = pointer.y - 32 * scale;
    } else {
        rect.x += pointer.x - drag.start.x;
        rect.y += pointer.y - drag.start.y;
    }
    return rect;
}
fn paintTileContent(config: *const Model.Config, apps: []const Catalog.App, icons: ?*DesktopIcons.Service, target: Target, rect: dvui.Rect, row: bool) void {
    const tile = config.getConst(target.tile);
    const folder = if (tile) |item| item.folder else false;
    const app = appById(apps, target.app.slice());
    const name = if (folder) tile.?.title.slice() else if (app) |item| item.name else target.app.slice();
    if (folder) {
        var member: usize = 0;
        for (config.tiles[0..config.len]) |child| {
            if (child.parent != target.tile) continue;
            if (member == 4) break;
            const size: f32 = if (rect.h < 120) 24 else 48;
            paintIcon(icons, appById(apps, child.app.slice()), .{ .x = (rect.w - size * 2 - 10) / 2 + @as(f32, @floatFromInt(member % 2)) * (size + 10), .y = (if (rect.h < 120) @as(f32, 8) else 36) + @as(f32, @floatFromInt(member / 2)) * (size + 10), .w = size, .h = size }, member);
            member += 1;
        }
        if (member == 0) dvui.icon(@src(), "文件夹", dvui.entypo.folder, .{}, .{ .rect = .{ .x = (rect.w - 40) / 2, .y = (rect.h - 40) / 2 - 12, .w = 40, .h = 40 }, .color_text = .{ .color = C.muted } });
    } else {
        const size: f32 = if (row) 36 else 46;
        paintIcon(icons, app, .{ .x = if (row) 16 else (rect.w - size) / 2, .y = if (row) 8 else (rect.h - size) / 2 - 9, .w = size, .h = size }, 0);
    }
    label(@src(), name, .{ .x = if (row) 68 else 14, .y = if (row) 0 else rect.h - 36, .w = rect.w - (if (row) @as(f32, 76) else 28), .h = if (row) rect.h else 21 }, if (app != null or folder) C.text else C.muted, if (row) .section else .body);
}
fn dragFeedback(state: *State, config: *const Model.Config, apps: []const Catalog.App, icons: ?*DesktopIcons.Service) void {
    var rect: dvui.Rect.Physical = undefined;
    var source: Target = undefined;
    if (state.drag) |drag| {
        if (!drag.active) return;
        rect = dragRect(drag, state.pointer);
        source = drag.source;
        if (state.drop) |drop| {
            const folder = if (config.getConst(drop.target.tile)) |tile| tile.folder else false;
            const merge = drop.center and (folder or (drag.hover == drop.target.tile and dvui.frameTimeNS() - drag.hover_since >= 450 * std.time.ns_per_ms));
            var marker: dvui.FloatingWidget = undefined;
            var mark = drop.bounds;
            if (!merge) {
                mark = if (drop.position != null) drop.placement else mark;
                if (drop.position == null) mark.w = 3;
            }
            marker.init(@src(), .{ .mouse_events = false }, .{ .rect = .cast(mark.toNatural()), .padding = .{}, .margin = .{}, .border = .all(if (merge or drop.position != null) 2 else 0), .background = !merge and drop.position == null, .color_fill = .{ .color = C.accent }, .color_border = .{ .color = C.accent }, .corners = .all(if (merge) Theme.radii.control else 1), .role = .none });
            marker.data().borderAndBackground(.{});
            marker.deinit();
        }
        dvui.refresh(null, @src(), null);
    } else if (state.landing) |landing| {
        const t = progress(landing.started);
        if (t >= 1) {
            state.landing = null;
            return;
        }
        rect = .cast(interpolate(.cast(landing.from), .cast(landing.to), t));
        source = landing.source;
    } else return;
    var floating: dvui.FloatingWidget = undefined;
    floating.init(@src(), .{ .mouse_events = false }, .{ .rect = .cast(rect.toNatural()), .padding = .{}, .margin = .{}, .border = .all(1), .color_border = .{ .color = C.accent }, .background = true, .color_fill = .{ .color = tileFill(config, source) }, .corners = .all(Theme.radii.control), .role = .none });
    defer floating.deinit();
    floating.data().borderAndBackground(.{});
    const natural = rect.toNatural();
    paintTileContent(config, apps, icons, source, .{ .w = natural.w, .h = natural.h }, false);
}

fn label(src: std.builtin.SourceLocation, value: []const u8, rect: dvui.Rect, color: dvui.Color, role: Theme.Role) void {
    dvui.labelNoFmt(src, value, .{ .align_y = 0.5, .ellipsize = true }, .{ .rect = rect, .font = Theme.font(role), .color_text = .{ .color = color }, .padding = .{}, .margin = .{} });
}
fn plainButton(src: std.builtin.SourceLocation, state: *State, value: []const u8, rect: dvui.Rect) bool {
    var button: dvui.ButtonWidget = undefined;
    button.init(src, .{ .draw_focus = state.keyboard }, .{ .rect = rect, .label = .{ .text = value }, .padding = .{}, .margin = .{}, .border = .{}, .background = false });
    defer button.deinit();
    button.processEvents();
    label(@src(), value, .{ .w = rect.w, .h = rect.h }, C.muted, .page);
    button.drawFocus();
    return button.clicked();
}
fn searchEntry(state: *State, apps: []const Catalog.App, height: f32, result: *Result) void {
    // Reset retained selection when routing text from outside the entry.
    // textSet clears first, so its source must not alias the backing buffer.
    const routed = state.search.buffer;
    const opts = Controls.inputOptions(.{ .rect = .{ .x = if (state.search.sidebar) 24 else -400, .y = @max(0, height - 84), .w = 312, .h = 52 }, .font = Theme.font(.control), .label = .{ .text = "搜索应用" }, .tag = "launcher-search", .padding = .all(12), .margin = .{} });
    if (state.native) |native| {
        state.ime_allocator = native.gpa;
        const entry = state.search_ime.textEntry(native, @src(), .{ .text = .{ .buffer = &state.search.buffer }, .placeholder = "搜索应用" }, opts, .{});
        if (!state.keyboard and state.rename == null and state.menu == null and state.folder == null) dvui.focusWidget(entry.data().id, null, null);
        state.search_id = entry.data().id;
        if (state.search.focus_requested) {
            entry.textSet(std.mem.sliceTo(&routed, 0), false);
            dvui.focusWidget(entry.data().id, null, null);
            entry.textLayout.selection.moveCursor(state.routed_selection_start orelse entry.getText().len, false);
            if (state.routed_selection_start != null) entry.textLayout.selection.moveCursor(entry.getText().len, true);
            state.routed_selection_start = null;
            state.search.focus_requested = false;
        }
        if (entry.enter_pressed) {
            if (searchApp(state, apps)) |app| result.launch = app.path;
        }
        entry.deinit();
    } else {
        var entry: dvui.TextEntryWidget = undefined;
        entry.init(@src(), .{ .text = .{ .buffer = &state.search.buffer }, .placeholder = "搜索应用" }, opts);
        state.search_id = entry.data().id;
        if (state.search.focus_requested) {
            entry.textSet(std.mem.sliceTo(&routed, 0), false);
            dvui.focusWidget(entry.data().id, null, null);
            entry.textLayout.selection.moveCursor(state.routed_selection_start orelse entry.getText().len, false);
            if (state.routed_selection_start != null) entry.textLayout.selection.moveCursor(entry.getText().len, true);
            state.routed_selection_start = null;
            state.search.focus_requested = false;
        }
        entry.processEvents();
        entry.draw();
        if (entry.enter_pressed) {
            if (searchApp(state, apps)) |app| result.launch = app.path;
        }
        entry.deinit();
    }
    state.search.changed();
}
fn searchApp(state: *State, apps: []const Catalog.App) ?Catalog.App {
    if (appById(apps, state.selected.app.slice())) |app| {
        if (Catalog.matches(app, state.search.query())) return app;
    }
    for (apps) |app| if (Catalog.matches(app, state.search.query())) {
        state.selected = .{ .app = Model.Text.init(app.id) catch return null };
        return app;
    };
    return null;
}

fn searchDetails(state: *State, config: *const Model.Config, apps: []const Catalog.App, icons: ?*DesktopIcons.Service, left: f32, width: f32, height: f32, result: *Result) void {
    const app = searchApp(state, apps) orelse return;
    const panel_width = @max(0, width - left - 24);
    const panel_height = @max(0, height - 76);
    if (panel_width < 240) return;
    var panel = dvui.box(@src(), .{}, .{ .rect = .{ .x = left, .y = 24, .w = panel_width, .h = panel_height }, .padding = .{}, .margin = .{}, .corners = .all(Theme.radii.surface), .background = true, .color_fill = .{ .color = C.surface } });
    defer panel.deinit();
    paintIcon(icons, app, .{ .x = 32, .y = 32, .w = 72, .h = 72 }, 0);
    label(@src(), app.name, .{ .x = 128, .y = 37, .w = @max(0, panel_width - 160), .h = 39 }, C.text, .brand);
    label(@src(), app.generic_name, .{ .x = 128, .y = 84, .w = @max(0, panel_width - 160), .h = 24 }, C.muted, .body);
    if (Controls.button(@src(), "打开", .{ .tone = .primary }, .{ .rect = .{ .x = 32, .y = 148, .w = 128, .h = 40 }, .font = Theme.font(.control) })) result.launch = app.path;
    const pinned = config.findApp(app.id);
    if (Controls.button(@src(), if (pinned != null) "取消固定" else "固定到磁贴", .{}, .{ .rect = .{ .x = if (panel_width >= 352) 176 else 32, .y = if (panel_width >= 352) 148 else 200, .w = 144, .h = 40 }, .font = Theme.font(.control) })) {
        state.edit = if (pinned) |id| .{ .remove = id } else .{ .pin = Model.Text.init(app.id) catch return };
    }
    if (app.actions.len > 0) {
        var divider = dvui.box(@src(), .{}, .{ .rect = .{ .x = 32, .y = 266, .w = panel_width - 64, .h = 1 }, .background = true, .color_fill = .{ .color = C.divider } });
        divider.deinit();
        label(@src(), "应用操作", .{ .x = 32, .y = 284, .w = panel_width - 64, .h = 24 }, C.muted, .body);
        var actions_scroll = dvui.scrollArea(@src(), .{}, .{ .rect = .{ .x = 32, .y = 320, .w = panel_width - 64, .h = @max(0, panel_height - 344) }, .padding = .{}, .background = false });
        defer actions_scroll.deinit();
        for (app.actions, 0..) |action, index| {
            if (Controls.button(@src(), action.name, .{ .align_x = 0 }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .h = 40 }, .margin = .{ .h = 8 }, .font = Theme.font(.control) })) {
                result.launch = app.path;
                result.launch_action = action.id;
            }
        }
    }
}

fn sidebar(state: *State, config: *const Model.Config, apps: []const Catalog.App, icons: ?*DesktopIcons.Service, height: f32, result: *Result) void {
    if (state.search.query().len > 0) {
        if (searchApp(state, apps)) |app| state.selected.tile = config.findApp(app.id) orelse 0;
    }
    // The scrollbar sits beside the divider, independent of the search field width.
    var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &state.list_scroll }, .{ .rect = .{ .x = 24, .y = 24, .w = 330, .h = @max(0, height - 124) }, .padding = .{}, .margin = .{}, .background = false });
    defer scroll.deinit();
    var focus = dvui.focusGroup(@src(), .{ .nav_key_dir = .vertical }, .{});
    defer focus.deinit();
    var count: usize = 0;
    for (apps, 0..) |app, index| {
        if (!Catalog.matches(app, state.search.query())) continue;
        const target: Target = .{ .app = Model.Text.init(app.id) catch continue, .tile = config.findApp(app.id) orelse 0 };
        appButton(state, config, apps, icons, target, .{ .y = @as(f32, @floatFromInt(count)) * 58, .w = 312, .h = 52 }, true, index, result);
        count += 1;
    }
    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = 312, .h = @as(f32, @floatFromInt(count)) * 58 } });
    if (count == 0 and state.search.query().len > 0) label(@src(), "未找到应用", .{ .w = 312, .h = 48 }, C.muted, .section);
}
fn tiles(state: *State, config: *const Model.Config, apps: []const Catalog.App, icons: ?*DesktopIcons.Service, left: f32, width: f32, height: f32, result: *Result) void {
    var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &state.tiles_scroll }, .{ .rect = .{ .x = left, .y = 24, .w = @max(0, width - left - 24), .h = @max(0, height - 76) }, .padding = .{}, .margin = .{}, .background = false });
    defer scroll.deinit();
    var focus = dvui.focusGroup(@src(), .{}, .{});
    defer focus.deinit();
    if (state.drag != null and state.drag.?.active) {
        const bounds = scroll.data().rectScale().r;
        if (state.pointer.x > bounds.x + bounds.w - 32) state.tiles_scroll.viewport.x += 12 else if (state.pointer.x < bounds.x + 32) state.tiles_scroll.viewport.x = @max(0, state.tiles_scroll.viewport.x - 12);
        dvui.refresh(null, @src(), null);
    }
    var x: f32 = 0;
    var content_height = @max(272, height - 104);
    const rows = gridRows(height);
    for (config.groups[0..config.group_len], 0..) |group, index| {
        var placements: [Model.capacity]Model.Placement = undefined;
        const count = Model.pack(config, group.id, rows, &placements);
        var columns: usize = 4;
        for (placements[0..count]) |p| {
            columns = @max(columns, ((p.x + p.w + 3) / 4) * 4);
            content_height = @max(content_height, 48 + @as(f32, @floatFromInt(p.y + p.h)) * 112);
        }
        const group_width = @max(@as(f32, @floatFromInt(columns)) * 112 - 8, if (index + 1 == config.group_len) width - left - 24 - x else 0);
        var group_box = dvui.box(@src(), .{}, .{ .id_extra = index, .rect = .{ .x = x, .w = group_width, .h = content_height }, .padding = .{}, .margin = .{}, .background = false });
        const group_rs = group_box.data().rectScale();
        state.group_origin = .{ .x = group_rs.r.x, .y = group_rs.r.y + 48 * group_rs.s };
        state.group_scale = group_rs.s;
        label(@src(), group.name.slice(), .{ .y = 8, .w = group_width, .h = 28 }, C.muted, .section);
        const group_target: Target = .{ .group = group.id };
        dropZone(state, group_box.data(), group_target, false);
        for (placements[0..count]) |p| {
            const tile = config.getConst(p.id) orelse continue;
            const destination: dvui.Rect = .{ .x = @as(f32, @floatFromInt(p.x)) * 112, .y = 48 + @as(f32, @floatFromInt(p.y)) * 112, .w = @as(f32, @floatFromInt(p.w)) * 112 - 8, .h = @as(f32, @floatFromInt(p.h)) * 112 - 8 };
            appButton(state, config, apps, icons, targetFor(tile.*), animatedTileRect(state, p.id, destination), false, @intCast(p.id), result);
        }
        contextEvents(state, group_box.data(), group_target);
        group_box.deinit();
        x += group_width + 32;
    }
    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = @max(0, x - 32), .h = content_height } });
}
fn contextEvents(state: *State, wd: *dvui.WidgetData, target: Target) void {
    if (state.rename != null or state.menu != null) return;
    for (dvui.events()) |*event| {
        if (!dvui.eventMatchSimple(event, wd)) continue;
        if ((event.evt == .mouse and event.evt.mouse.action == .press and event.evt.mouse.button == .right) or (event.evt == .key and event.evt.key.code == .menu and event.evt.key.action == .down)) {
            const rect = wd.rectScale();
            const point = if (event.evt == .mouse) event.evt.mouse.p else rect.r.topLeft();
            const natural = point.toNatural();
            state.menu = .{ .target = target, .point = .{ .x = natural.x, .y = natural.y } };
            state.selected = target;
            event.handle(@src(), wd);
        }
    }
}
fn dropZone(state: *State, wd: *dvui.WidgetData, target: Target, center: bool) void {
    if (state.drag == null or state.menu != null or state.rename != null) return;
    const bounds = wd.rectScale().r.intersect(dvui.clipGet());
    if (!bounds.contains(state.pointer)) return;
    if (state.drag.?.active and target.tile != 0 and target.tile == state.drag.?.source.tile) return;
    state.drop = .{ .target = target, .center = center, .bounds = bounds };
    if (state.drag.?.active and target.parent == 0) {
        var ghost = dragRect(state.drag.?, state.pointer);
        const p: Model.Position = .{ .x = @intFromFloat(std.math.clamp(@round((ghost.x - state.group_origin.x) / (112 * state.group_scale)), 0, 4096)), .y = @intFromFloat(std.math.clamp(@round((ghost.y - state.group_origin.y) / (112 * state.group_scale)), 0, 4096)) };
        ghost.x = state.group_origin.x + @as(f32, @floatFromInt(p.x)) * 112 * state.group_scale;
        ghost.y = state.group_origin.y + @as(f32, @floatFromInt(p.y)) * 112 * state.group_scale;
        state.drop.?.position = p;
        state.drop.?.placement = ghost;
    }
}
// Keep tile shades stable across moves while drawing from the active theme.
fn tileFill(config: *const Model.Config, target: Target) dvui.Color {
    if (config.getConst(target.tile)) |tile| if (tile.folder or tile.parent != 0) return C.raised;
    const shade: f32 = @floatFromInt(std.hash.Wyhash.hash(0, target.app.slice()) % 5);
    return C.surface.lerp(C.raised, 0.25 + shade * 0.15);
}

fn appButton(state: *State, config: *const Model.Config, apps: []const Catalog.App, icons: ?*DesktopIcons.Service, target: Target, rect: dvui.Rect, row: bool, id: usize, result: *Result) void {
    const tile = config.getConst(target.tile);
    const folder = if (tile) |t| t.folder else false;
    const app = appById(apps, target.app.slice());
    const name = if (folder) tile.?.title.slice() else if (app) |a| a.name else target.app.slice();
    var members: usize = 0;
    if (folder) for (config.tiles[0..config.len]) |child| {
        if (child.parent == target.tile) {
            members += 1;
        }
    };
    const accessible_name = if (folder) std.fmt.allocPrint(dvui.currentWindow().arena(), "{s}，{d} 个应用", .{ name, members }) catch name else name;
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{ .draw_focus = state.keyboard }, .{ .id_extra = id, .rect = rect, .label = .{ .text = accessible_name }, .padding = .{}, .margin = .{}, .border = .{}, .corners = .all(Theme.radii.control), .background = !row, .color_fill = .{ .color = if (row) C.selected else tileFill(config, target) }, .color_fill_hover = .{ .color = if (row) C.raised else tileFill(config, target).lerp(C.selected, 0.2) }, .color_fill_press = .{ .color = C.selected } });
    if (folder) if (button.data().accesskit_node()) |node| {
        dvui.AccessKit.nodeSetExpanded(node, state.folder == target.tile);
    };
    defer button.deinit();
    const wd = button.data();
    if (dvui.captureMouseGet()) |capture| if (capture.id == wd.id) {
        dvui.captureMouseMaintain(capture);
    };
    contextEvents(state, wd, target);
    const bounds = wd.rectScale().r;
    const center = !row and state.pointer.x > bounds.x + bounds.w * 0.25 and state.pointer.x < bounds.x + bounds.w * 0.75 and state.pointer.y > bounds.y + bounds.h * 0.25 and state.pointer.y < bounds.y + bounds.h * 0.75;
    if (!row or state.drag == null or !state.drag.?.active) dropZone(state, wd, target, center);
    if (state.drag) |*drag| {
        if (state.drop != null and state.drop.?.target.tile == target.tile and center and target.tile != drag.source.tile) {
            if (drag.hover != target.tile) {
                drag.hover = target.tile;
                drag.hover_since = dvui.frameTimeNS();
            }
        } else if (!row and drag.hover == target.tile) {
            drag.hover = 0;
            drag.hover_since = 0;
        }
    }
    for (dvui.events()) |*event| {
        if (!dvui.eventMatchSimple(event, wd)) continue;
        if (event.evt == .mouse and event.evt.mouse.button == .left) {
            if (event.evt.mouse.action == .press) {
                state.landing = null;
                state.drag = .{ .source = target, .start = event.evt.mouse.p, .origin = bounds, .row = row };
                state.selected = target;
                if (folder) state.folder_anchor = .{ .x = bounds.toNatural().x, .y = bounds.toNatural().y };
                dvui.captureMouse(wd, event.num);
                dvui.focusWidget(wd.id, null, event.num);
                event.handle(@src(), wd);
                dropZone(state, wd, target, center);
            } else if (event.evt.mouse.action == .release) event.handle(@src(), wd);
        }
    }
    button.processEvents();
    const source_drag = if (state.drag) |drag| drag.active and drag.row == row and sameTarget(drag.source, target) else false;
    if (!row) if (state.landing) |*landing| {
        const landed_id = if (landing.source.tile != 0) landing.source.tile else config.findApp(landing.source.app.slice()) orelse 0;
        const landed = config.getConst(landed_id);
        const visible_id = if (landed) |item| (if (item.parent != 0 and state.folder != item.parent) item.parent else item.id) else landed_id;
        if (target.tile == visible_id and !landing.resolved) {
            landing.to = bounds;
            landing.resolved = true;
        }
    };
    const previous_alpha = dvui.alpha(1);
    defer dvui.alphaSet(previous_alpha);
    if (source_drag and !row) dvui.alphaSet(0);
    if (!row) if (state.landing) |landing| {
        const landed_id = if (landing.source.tile != 0) landing.source.tile else config.findApp(landing.source.app.slice()) orelse 0;
        if (target.tile == landed_id) dvui.alphaSet(0);
    };
    button.drawBackground();
    if (row and (sameTarget(state.selected, target) or button.hover)) {
        var stripe = dvui.box(@src(), .{}, .{ .rect = .{ .x = 0, .y = 9, .w = 2, .h = 34 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = C.accent }, .role = .none });
        stripe.deinit();
    }
    if (row and state.keyboard and dvui.focusedWidgetId() == wd.id) state.selected = target;
    if (button.clicked()) {
        if (folder) state.folder_anchor = .{ .x = bounds.toNatural().x, .y = bounds.toNatural().y };
        if (row and state.search.query().len > 0) state.selected = target else activate(state, config, apps, target, result);
    }
    paintTileContent(config, apps, icons, target, rect, row);
    button.drawFocus();
}
fn paintIcon(icons: ?*DesktopIcons.Service, app: ?Catalog.App, rect: dvui.Rect, id: usize) void {
    var slot = dvui.box(@src(), .{}, .{ .id_extra = id, .rect = rect, .padding = .{}, .margin = .{}, .background = false });
    defer slot.deinit();
    if (icons) |service| if (app) |value| {
        const key: DesktopIcons.Key = .{ .path = Files.Text.init(value.path) catch .{}, .desktop_icon = Files.Text.init(value.icon) catch .{}, .desktop_launcher = true, .kind = .file, .logical_size = @intFromFloat(@min(64, rect.w)), .scale = @intFromFloat(@max(1, @ceil(slot.data().rectScale().s))) };
        if (service.get(key)) |image| {
            const previous_alpha = dvui.alpha(Theme.foreground_opacity);
            defer dvui.alphaSet(previous_alpha);
            dvui.renderImage(.{ .pixels = .{ .rgba = image.rgba, .width = image.width, .height = image.height, .invalidation = .bytes } }, slot.data().contentRectScale(), .{}) catch {};
            return;
        }
    };
    dvui.icon(@src(), "应用图标", dvui.entypo.grid, .{}, .{ .expand = .both, .padding = .all(4), .margin = .{}, .color_text = .{ .color = C.muted } });
}

fn closeFolder(state: *State) void {
    if (state.folder_closing) return;
    state.folder_closing = true;
    state.folder_started = dvui.frameTimeNS();
    dvui.refresh(null, @src(), null);
}
fn folderPopup(state: *State, config: *const Model.Config, apps: []const Catalog.App, icons: ?*DesktopIcons.Service, width: f32, height: f32, backdrop_blur: ?*dvui.BlurBackdrop, result: *Result) void {
    const folder_id = state.folder orelse return;
    const folder = config.getConst(folder_id) orelse {
        state.folder = null;
        return;
    };
    if (state.folder_started == 0) state.folder_started = dvui.frameTimeNS();
    const elapsed = progress(state.folder_started);
    if (state.folder_closing and elapsed >= 1) {
        state.folder = null;
        dvui.refresh(null, @src(), null);
        return;
    }
    const openness = if (state.folder_closing) 1 - elapsed else elapsed;
    var count: usize = 0;
    for (config.tiles[0..config.len]) |tile| {
        if (tile.parent == folder_id) count += 1;
    }
    const columns: usize = @min(@max(1, count), @as(usize, @intFromFloat(@max(1, @min(6, @floor((width - 112) / 160))))));
    const rows = (count + columns - 1) / columns;
    const content_width = @as(f32, @floatFromInt(columns)) * 160 - 16;
    const content_height = @min(@as(f32, @floatFromInt(@max(1, rows))) * 160, @max(144, height - 208));
    const panel_width = @min(width - 48, @max(360, content_width + 64));
    const panel_height = @min(height - 48, content_height + 112);
    const target: dvui.Rect = .{ .x = (width - panel_width) / 2, .y = (height - panel_height) / 2, .w = panel_width, .h = panel_height };
    const collapsed: dvui.Rect = .{ .x = target.x + 32, .y = target.y + 40, .w = @max(0, target.w - 64), .h = @max(0, target.h - 48) };
    var rect = interpolate(collapsed, target, openness);
    const old_alpha = dvui.alpha(openness);
    defer dvui.alphaSet(old_alpha);
    // FloatingWindow uses its text color for the modal scrim; keep it explicitly black.
    var popup = dvui.floatingWindow(@src(), .{ .rect = &rect, .modal = true, .modal_alpha = @intFromFloat(100 * openness), .resize = .none, .window_avoid = .none }, Controls.menuSurfaceOptions(.{ .padding = .{}, .background = false, .border = .{}, .color_text = .{ .color = .{ .r = 0, .g = 0, .b = 0 } }, .tag = "launcher-folder" }));
    defer popup.deinit();
    state.folder_rect = popup.data().rectScale().r;
    if (backdrop_blur) |blur| if (blur.small) |texture| {
        const bounds = state.folder_rect;
        if (bounds.w > 0 and bounds.h > 0 and blur.rect.w > 0 and blur.rect.h > 0) {
            dvui.renderTexture(texture, popup.data().rectScale(), .{
                .corners = .round(Theme.radii.popup),
                .fade = 1,
                .uv = .{ .x = (bounds.x - blur.rect.x) / blur.rect.w, .y = (bounds.y - blur.rect.y) / blur.rect.h, .w = bounds.w / blur.rect.w, .h = bounds.h / blur.rect.h },
            }) catch {};
        }
    };
    // Tint and border sit over the blurred sample; foreground content stays sharp.
    var surface = dvui.box(@src(), .{}, Controls.menuSurfaceOptions(.{ .rect = .{ .w = rect.w, .h = rect.h }, .padding = .{} }));
    surface.deinit();
    label(@src(), folder.title.slice(), .{ .x = 32, .y = 24, .w = @max(0, rect.w - 64), .h = 40 }, C.text, .page);
    var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &state.folder_scroll }, .{ .rect = .{ .x = (rect.w - content_width) / 2, .y = 88, .w = content_width + 12, .h = @max(0, rect.h - 112) }, .padding = .{}, .margin = .{}, .background = false });
    defer scroll.deinit();
    var focus = dvui.focusGroup(@src(), .{}, .{});
    defer focus.deinit();
    dropZone(state, scroll.data(), .{ .tile = folder_id, .group = folder.group }, true);
    var index: usize = 0;
    for (config.tiles[0..config.len]) |tile| {
        if (tile.parent != folder_id) continue;
        appButton(state, config, apps, icons, targetFor(tile), .{ .x = @as(f32, @floatFromInt(index % columns)) * 160, .y = @as(f32, @floatFromInt(index / columns)) * 160, .w = 144, .h = 144 }, false, @intCast(tile.id), result);
        index += 1;
    }
    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = content_width, .h = @as(f32, @floatFromInt(rows)) * 160 } });
}
fn closeMenu(ptr: *anyopaque, _: dvui.MenuWidget.CloseReason) void {
    const state: *State = @ptrCast(@alignCast(ptr));
    state.menu = null;
}
fn menuItem(src: std.builtin.SourceLocation, name: []const u8, id: usize) bool {
    return Controls.menuRow(src, name, .{}, .{ .id_extra = id, .font = Theme.font(.control) });
}
fn beginRename(state: *State, kind: @FieldType(Rename, "kind"), id: u64, group: u64, name: []const u8) void {
    if (state.ime_allocator orelse if (state.native) |native| native.gpa else null) |allocator| {
        state.rename_ime.deinit(allocator);
    }
    var rename: Rename = .{ .kind = kind, .id = id, .group = group };
    const len = @min(name.len, rename.buffer.len - 1);
    @memcpy(rename.buffer[0..len], name[0..len]);
    state.rename = rename;
    state.menu = null;
}
fn menuHeading(text: []const u8, role: Theme.Role, color: dvui.Color, space: f32) void {
    dvui.labelNoFmt(@src(), text, .{}, .{ .id_extra = @truncate(std.hash.Wyhash.hash(0, text)), .expand = .horizontal, .font = Theme.font(role), .color_text = .{ .color = color }, .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 }, .margin = .{ .h = space } });
}
fn showMenu(state: *State, config: *const Model.Config, apps: []const Catalog.App, width: f32, height: f32, result: *Result) void {
    const menu = state.menu orelse return;
    const previous = dvui.MenuWidget.Root.set(.{ .ptr = state, .close = closeMenu });
    defer _ = dvui.MenuWidget.Root.set(previous);
    var floating = dvui.floatingMenu(@src(), .{ .from = .{ .x = menu.point.x, .y = menu.point.y }, .avoid = .none, .style = .popup }, Controls.menuSurfaceOptions(.{ .min_size_content = .{ .w = @min(240, width - 16) }, .max_size_content = .{ .w = @min(240, width - 16), .h = @max(0, height - 32) } }));
    defer floating.deinit();
    const tile = config.getConst(menu.target.tile);
    const app = appById(apps, menu.target.app.slice());
    if (tile != null or app != null) menuHeading(if (tile != null and tile.?.folder) tile.?.title.slice() else if (app) |a| a.name else menu.target.app.slice(), .section, C.text, 12);
    if (menu.page != .main) {
        if (menuItem(@src(), "返回", 0)) {
            state.menu = menu;
            state.menu.?.page = .main;
        }
        if (tile) |value| {
            if (menu.page == .groups) {
                for (config.groups[0..config.group_len], 0..) |group, index| {
                    if (menuItem(@src(), group.name.slice(), index)) state.edit = .{ .move = .{ .id = value.id, .group = group.id } };
                }
            } else {
                var found = false;
                for (config.tiles[0..config.len]) |folder| {
                    if (!folder.folder or folder.id == value.parent) continue;
                    found = true;
                    if (menuItem(@src(), folder.title.slice(), @intCast(folder.id))) state.edit = .{ .move = .{ .id = value.id, .parent = folder.id, .group = folder.group } };
                }
                if (!found) menuHeading("没有可加入的文件夹", .body, C.muted, 0);
            }
        }
    } else {
        if (tile) |value| {
            menuHeading("调整大小", .body, C.muted, 8);
            {
                var sizes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .h = 16 }, .padding = .{} });
                defer sizes.deinit();
                inline for (.{ .{ "小", Model.Size.small }, .{ "中", Model.Size.medium }, .{ "宽", Model.Size.wide } }, 0..) |size, index| {
                    if (Controls.button(@src(), size[0], .{ .tone = if (value.size == size[1]) .primary else .neutral }, .{ .id_extra = index, .min_size_content = .{ .w = 66, .h = 40 }, .padding = .{}, .margin = .{ .w = if (index == 2) 0 else 8 }, .font = Theme.font(.control) })) state.edit = .{ .size = .{ .id = value.id, .value = size[1] } };
                }
            }
            if (menuItem(@src(), "移动到分组…", 0)) {
                state.menu = menu;
                state.menu.?.page = .groups;
            }
            if (!value.folder) {
                if (menuItem(@src(), "加入文件夹…", 0)) {
                    state.menu = menu;
                    state.menu.?.page = .folders;
                }
                if (value.parent != 0 and menuItem(@src(), "移出文件夹", 0)) state.edit = .{ .move = .{ .id = value.id, .group = value.group } };
                if (menuItem(@src(), "取消固定", 0)) state.edit = .{ .remove = value.id };
            } else {
                if (menuItem(@src(), "重命名文件夹…", 0)) beginRename(state, .folder, value.id, value.group, value.title.slice());
                if (menuItem(@src(), "解散文件夹，保留应用", 0)) state.edit = .{ .dissolve = value.id };
                if (menuItem(@src(), "取消固定文件夹及其应用", 0)) state.edit = .{ .remove_folder = value.id };
            }
        } else if (menu.target.app.len > 0) {
            if (menuItem(@src(), "固定到磁贴", 0)) state.edit = .{ .pin = menu.target.app };
        } else {
            if (menuItem(@src(), "新建分组…", 0)) beginRename(state, .new_group, 0, menu.target.group, "");
            if (menuItem(@src(), "新建文件夹…", 0)) beginRename(state, .new_folder, 0, menu.target.group, "");
            for (config.groups[0..config.group_len]) |group| {
                if (group.id == menu.target.group and menuItem(@src(), "重命名分组…", 0)) beginRename(state, .group, group.id, group.id, group.name.slice());
            }
            if (menuItem(@src(), "刷新", 0)) {
                result.refresh = true;
                state.menu = null;
            }
        }
        if (app) |a| if (a.actions.len > 0) {
            menuHeading("应用操作", .caption, C.muted, 0);
            for (a.actions, 0..) |action, index| {
                if (menuItem(@src(), action.name, index)) {
                    result.launch = a.path;
                    result.launch_action = action.id;
                    state.menu = null;
                }
            }
        };
    }
    if (state.edit != .none) state.menu = null;
}
fn renameDialog(state: *State, width: f32, height: f32) void {
    const rename = if (state.rename) |*value| value else return;
    var rect: dvui.Rect = .{ .x = @max(16, (width - 420) / 2), .y = @max(16, (height - 200) / 2), .w = @min(420, width - 32), .h = 200 };
    var popup = dvui.floatingWindow(@src(), .{ .rect = &rect, .modal = true, .resize = .none, .window_avoid = .none }, Controls.menuSurfaceOptions(.{ .padding = .all(24) }));
    defer popup.deinit();
    label(@src(), switch (rename.kind) {
        .folder, .group => "重命名",
        .new_folder => "新建文件夹",
        .new_group => "新建分组",
    }, .{ .w = rect.w - 48, .h = 28 }, C.text, .page);
    const opts = Controls.inputOptions(.{ .rect = .{ .y = 44, .w = rect.w - 48, .h = 44 }, .font = Theme.font(.control), .label = .{ .text = "名称" }, .padding = .all(10) });
    var enter = false;
    if (state.native) |native| {
        state.ime_allocator = native.gpa;
        const entry = state.rename_ime.textEntry(native, @src(), .{ .text = .{ .buffer = &rename.buffer } }, opts, .{});
        if (rename.focus) {
            dvui.focusWidget(entry.data().id, null, null);
            rename.focus = false;
        }
        enter = entry.enter_pressed;
        entry.deinit();
    } else {
        var entry: dvui.TextEntryWidget = undefined;
        entry.init(@src(), .{ .text = .{ .buffer = &rename.buffer } }, opts);
        if (rename.focus) {
            dvui.focusWidget(entry.data().id, null, null);
            rename.focus = false;
        }
        entry.processEvents();
        entry.draw();
        enter = entry.enter_pressed;
        entry.deinit();
    }
    const save = plainButton(@src(), state, "保存", .{ .x = rect.w - 128, .y = 112, .w = 80, .h = 40 });
    const cancel = plainButton(@src(), state, "取消", .{ .y = 112, .w = 80, .h = 40 });
    if ((enter or save) and std.mem.sliceTo(&rename.buffer, 0).len > 0) {
        state.edit = .{ .rename = rename.* };
        state.rename = null;
    }
    if (cancel) state.rename = null;
}
fn applyEdit(state: *State, config: *Model.Config) !void {
    state.message = null;
    switch (state.edit) {
        .none => {},
        .pin => |app| {
            state.selected.tile = try config.pin(app.slice());
        },
        .remove, .dissolve => |id| config.remove(id),
        .remove_folder => |id| {
            var index: usize = 0;
            while (index < config.len) {
                if (config.tiles[index].parent == id) config.remove(config.tiles[index].id) else index += 1;
            }
            config.remove(id);
        },
        .size => |value| {
            if (config.get(value.id)) |tile| tile.size = value.value;
        },
        .move => |value| try config.move(value.id, value.parent, value.group),
        .reorder => |value| config.reorder(value.id, value.before),
        .rename => |value| {
            const name = std.mem.trim(u8, std.mem.sliceTo(&value.buffer, 0), " \t\r\n");
            if (name.len == 0) return error.EmptyName;
            switch (value.kind) {
                .folder => {
                    if (config.get(value.id)) |tile| try tile.title.set(name);
                },
                .group => {
                    for (config.groups[0..config.group_len]) |*group| if (group.id == value.id) {
                        try group.name.set(name);
                    };
                },
                .new_folder => {
                    _ = try config.newFolder(name, value.group);
                },
                .new_group => {
                    _ = try config.addGroup(name);
                },
            }
        },
        .drop => |value| {
            const id = if (value.source.tile != 0) value.source.tile else try config.pin(value.source.app.slice());
            if (id == value.target.tile) return;
            const source = (config.get(id) orelse return error.UnknownTile).*;
            const target: ?Model.Tile = if (config.get(value.target.tile)) |tile| tile.* else null;
            if (target) |tile| {
                if (tile.folder and !source.folder and value.merge) {
                    try config.move(id, tile.id, tile.group);
                } else if (value.merge and !source.folder and !tile.folder and tile.parent == 0) {
                    const folder = try config.newFolder("文件夹", tile.group);
                    config.get(folder).?.position = tile.position;
                    config.reorder(folder, tile.id);
                    try config.move(tile.id, folder, tile.group);
                    try config.move(id, folder, tile.group);
                } else {
                    try config.move(id, tile.parent, tile.group);
                    config.reorder(id, tile.id);
                }
            } else try config.move(id, value.target.parent, value.target.group);
            if (!value.merge and config.get(id).?.parent == 0) config.get(id).?.position = value.position;
        },
    }
    try config.validate();
}

const InputHarness = struct {
    var active: *InputHarness = undefined;
    state: State = .{},
    config: Model.Config = Model.Config.init(),
    result: Result = .{},
    fn frame() !dvui.App.Result {
        const self = active;
        self.result = render(&self.state, &self.config, &.{}, null, 1024, 768, null, false);
        return .ok;
    }
};
test "launcher routes printable Unicode once and leaves targeted entry and rename text alone" {
    var state: State = .{};
    state.search.sidebar = false;
    try std.testing.expect(!routeText(&state, null, "\n"));
    try std.testing.expect(routeText(&state, null, "编"));
    try std.testing.expect(routeText(&state, null, "辑器"));
    try std.testing.expectEqualStrings("编辑器", state.search.query());
    state.search_id = @fromBackingInt(@intCast(42));
    try std.testing.expect(!routeText(&state, state.search_id, "x"));
    state.rename = .{ .kind = .new_folder };
    try std.testing.expect(!routeText(&state, null, "y"));
    try std.testing.expectEqualStrings("编辑器", state.search.query());
}
test "launcher first text frame focuses search without losing or duplicating Unicode and Escape collapses" {
    var harness: InputHarness = .{};
    harness.config.sidebar = false;
    InputHarness.active = &harness;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1024, .h = 768 } });
    defer window.deinit();
    try dvui.testing.settle(InputHarness.frame);
    try dvui.testing.writeText("编辑器");
    _ = try dvui.testing.step(InputHarness.frame);
    try std.testing.expectEqualStrings("编辑器", harness.state.search.query());
    try std.testing.expect(harness.state.search.sidebar);
    try std.testing.expectEqual(harness.state.search_id, dvui.focusedWidgetId());
    try dvui.testing.writeText("终端");
    _ = try dvui.testing.step(InputHarness.frame);
    try std.testing.expectEqualStrings("编辑器终端", harness.state.search.query());
    try dvui.testing.pressKey(.escape, .none);
    _ = try dvui.testing.step(InputHarness.frame);
    try std.testing.expectEqualStrings("", harness.state.search.query());
    try std.testing.expect(!harness.state.search.sidebar);
    try std.testing.expect(!harness.result.close);
}

test "launcher deleting query collapses an initially open sidebar" {
    var harness: InputHarness = .{};
    InputHarness.active = &harness;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1024, .h = 768 } });
    defer window.deinit();
    try dvui.testing.settle(InputHarness.frame);
    try std.testing.expect(harness.state.search.sidebar);
    try dvui.testing.writeText("terminal");
    _ = try dvui.testing.step(InputHarness.frame);
    try dvui.testing.pressKey(.a, .lcontrol);
    try dvui.testing.pressKey(.backspace, .none);
    _ = try dvui.testing.step(InputHarness.frame);
    try std.testing.expectEqualStrings("", harness.state.search.query());
    try std.testing.expect(!harness.state.search.sidebar);
    try std.testing.expect(harness.result.changed);
    try dvui.testing.writeText("a");
    _ = try dvui.testing.step(InputHarness.frame);
    try std.testing.expectEqualStrings("a", harness.state.search.query());
    try dvui.testing.writeText("rk");
    _ = try dvui.testing.step(InputHarness.frame);
    try std.testing.expectEqualStrings("ark", harness.state.search.query());
    try std.testing.expect(harness.state.search.sidebar);
}

test "launcher drop creates one-level folder and moving final member removes it" {
    var config = Model.Config.init();
    const first = try config.pin("first.desktop");
    const second = try config.pin("second.desktop");
    var state: State = .{};
    state.edit = .{ .drop = .{ .source = targetFor(config.get(first).?.*), .target = targetFor(config.get(second).?.*), .merge = true } };
    try applyEdit(&state, &config);
    const folder = config.get(first).?.parent;
    try std.testing.expect(folder != 0);
    try std.testing.expectEqual(folder, config.get(second).?.parent);
    state.edit = .{ .move = .{ .id = first, .group = 1 } };
    try applyEdit(&state, &config);
    try std.testing.expect(config.get(folder) != null);
    state.edit = .{ .remove = second };
    try applyEdit(&state, &config);
    try std.testing.expect(config.get(folder) == null);
    try config.validate();
}

test "launcher failed edit restores config without clobbering prior undo snapshot" {
    var config = Model.Config.init();
    var state: State = .{};
    state.edit = .{ .pin = try Model.Text.init("first.desktop") };
    try std.testing.expect(commitEdit(&state, &config));
    try std.testing.expectEqual(@as(usize, 1), config.len);
    try std.testing.expect(state.undo != null);
    try std.testing.expectEqual(@as(usize, 0), state.undo.?.len);

    state.edit = .{ .rename = .{ .kind = .new_group } };
    try std.testing.expect(!commitEdit(&state, &config));
    try std.testing.expectEqual(@as(usize, 1), config.len);
    try std.testing.expect(state.undo != null);
    try std.testing.expectEqual(@as(usize, 0), state.undo.?.len);
    try std.testing.expectEqualStrings("EmptyName", state.message.?);
}
