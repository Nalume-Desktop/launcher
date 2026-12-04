const std = @import("std");
pub fn build(b: *std.Build) void {
    if (b.graph.environ_map.get("PKG_CONFIG")) |value| {
        if (value.len == 0) _ = b.graph.environ_map.swapRemove("PKG_CONFIG");
    }
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const native = makeModule(b, target, optimize, false, "src/main.zig");
    const exe = b.addExecutable(.{ .name = "launcher", .root_module = native, .use_llvm = true });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the standalone launcher").dependOn(&run.step);
    const tests = b.addTest(.{ .root_module = makeModule(b, target, optimize, true, "src/root.zig"), .use_llvm = true });
    b.step("test", "Run model, catalog, persistence, worker and headless UI regressions").dependOn(&b.addRunArtifact(tests).step);
}
fn makeModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, comptime testing: bool, source: []const u8) *std.Build.Module {
    const options = .{ .target = target, .optimize = optimize, .backend = if (testing) .testing else .wayland, .@"native-types" = testing };
    const root = b.createModule(.{ .root_source_file = b.path(source), .target = target, .optimize = optimize, .link_libc = true });
    inline for (.{ "dvui", "views", "nalume_ui", "system_icons" }) |name| root.addImport(name, b.dependency(name, options).module(name));
    if (!testing) root.addImport("appearance_bus", b.dependency("nalume_ui", options).module("appearance_bus"));
    inline for (.{ "desktop_entry", "desktop_launch", "system_fonts" }) |name| root.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    return root;
}
