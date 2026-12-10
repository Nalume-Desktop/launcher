pub const model = @import("model.zig");
pub const catalog = @import("catalog.zig");
pub const storage = @import("storage.zig");
pub const settings = @import("settings.zig");
pub const worker = @import("worker.zig");
pub const controller = @import("controller.zig");
pub const ui = @import("ui.zig");
test {
    _ = model;
    _ = catalog;
    _ = storage;
    _ = settings;
    _ = worker;
    _ = controller;
    _ = ui;
}
