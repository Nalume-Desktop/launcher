//! Single-flight launcher worker. Owner submit/poll never wait or perform I/O.
//! io must be thread-capable and outlive destroy; owner calls must not race destroy.
const std = @import("std");
const Model = @import("model.zig");
pub const Catalog = @import("catalog.zig");
pub const Storage = @import("storage.zig");
pub const Files = @import("desktop_launch");

pub const Environment = struct {
    home: ?[]const u8 = null,
    data_home: ?[]const u8 = null,
    data_dirs: ?[]const u8 = null,
    locale: ?[]const u8 = null,
    current_desktop: ?[]const u8 = null,
    path: ?[]const u8 = null,
    terminal: ?[]const u8 = null,
};
pub const Refresh = struct {
    catalog: ?Catalog.Catalog = null,
    loaded: ?*Storage.Loaded = null,
    catalog_error: ?anyerror = null,
    load_error: ?anyerror = null,
};
pub const Completion = union(enum) {
    refresh: Refresh,
    save: struct { hash: ?u64 = null, err: ?anyerror = null },
    launch: struct { err: ?anyerror = null },
    /// Releases an unclaimed catalog or loaded config; clear refresh.catalog after moving it out.
    pub fn deinit(self: *Completion, allocator: std.mem.Allocator) void {
        if (self.* == .refresh) {
            if (self.refresh.catalog) |*catalog| catalog.deinit();
            self.refresh.catalog = null;
            if (self.refresh.loaded) |loaded| allocator.destroy(loaded);
            self.refresh.loaded = null;
        }
    }
};
pub const Launch = struct { path: Files.Text, action: ?Files.Text = null };
const Request = union(enum) {
    load,
    refresh_catalog,
    save: struct { config: *Model.Config, expected: ?u64 },
    launch: Launch,
};
pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    env: Environment,
    settings_path: ?[]const u8,
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    done: std.Io.Condition = .init,
    stopping: bool = false,
    outstanding: bool = true,
    pending: ?Request = .load,
    completion: ?Completion = null,

    /// Copies all borrowed strings before spawning and queues startup load.
    /// Allocation only: path derivation, disk access and service creation are on worker.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, env: Environment, settings_path: ?[]const u8) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const owned = arena.allocator();
        var copied: Environment = .{};
        inline for (@typeInfo(Environment).@"struct".field_names) |field| {
            if (@field(env, field)) |value| @field(copied, field) = try owned.dupe(u8, value);
        }
        const copied_path = if (settings_path) |path| try owned.dupe(u8, path) else null;
        self.* = .{ .allocator = allocator, .io = io, .arena = arena, .env = copied, .settings_path = copied_path };
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }
    fn submit(self: *Worker, request: Request) bool {
        if (!self.mutex.tryLock()) return false;
        defer self.mutex.unlock(self.io);
        if (self.stopping or self.outstanding) return false;
        self.pending = request;
        self.outstanding = true;
        self.wake.signal(self.io);
        return true;
    }
    /// False means busy (including an unread completion); caller retains request.
    pub fn submitLoad(self: *Worker) bool {
        return self.submit(.load);
    }
    pub fn submitCatalogRefresh(self: *Worker) bool {
        return self.submit(.refresh_catalog);
    }
    pub fn submitSave(self: *Worker, config: *const Model.Config, expected: ?u64) bool {
        if (!self.mutex.tryLock()) return false;
        defer self.mutex.unlock(self.io);
        if (self.stopping or self.outstanding) return false;
        const copy = self.allocator.create(Model.Config) catch return false;
        copy.* = config.*;
        self.pending = .{ .save = .{ .config = copy, .expected = expected } };
        self.outstanding = true;
        self.wake.signal(self.io);
        return true;
    }
    pub fn submitLaunch(self: *Worker, request: Launch) bool {
        return self.submit(.{ .launch = request });
    }
    pub fn busy(self: *Worker) bool {
        if (!self.mutex.tryLock()) return true;
        defer self.mutex.unlock(self.io);
        return self.outstanding;
    }
    /// Blocks until any in-flight request has produced a completion (or worker is idle).
    pub fn waitForCompletion(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.outstanding and self.completion == null and !self.stopping) {
            self.done.waitUncancelable(self.io, &self.mutex);
        }
    }
    /// Ownership transfers exactly once. Caller must deinit the returned completion.
    pub fn poll(self: *Worker) ?Completion {
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock(self.io);
        const completion = self.completion orelse return null;
        self.completion = null;
        self.outstanding = false;
        return completion;
    }
    /// Finishes accepted work, joins and releases unread results. The only blocking
    /// owner operation; may wait for storage/locks or an external launcher to exit.
    pub fn destroy(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.wake.signal(self.io);
        self.done.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.thread.?.join();
        if (self.completion) |*completion| completion.deinit(self.allocator);
        self.arena.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }
    fn execute(self: *Worker, request: *const Request) Completion {
        switch (request.*) {
            .load, .refresh_catalog => {
                var result: Refresh = .{};
                result.catalog = Catalog.scan(self.allocator, self.io, .{ .home = self.env.home, .data_home = self.env.data_home, .data_dirs = self.env.data_dirs, .locale = self.env.locale, .current_desktop = self.env.current_desktop, .path = self.env.path }) catch |err| blk: {
                    result.catalog_error = err;
                    break :blk null;
                };
                if (request.* == .refresh_catalog) return .{ .refresh = result };
                const path = Storage.configPath(self.allocator, self.settings_path) catch |err| {
                    result.load_error = err;
                    return .{ .refresh = result };
                };
                defer if (path) |p| self.allocator.free(p);
                const loaded = self.allocator.create(Storage.Loaded) catch |err| {
                    result.load_error = err;
                    return .{ .refresh = result };
                };
                if (Storage.loadInto(self.allocator, self.io, path, &loaded.config)) |hash| {
                    loaded.hash = hash;
                    result.loaded = loaded;
                } else |err| {
                    self.allocator.destroy(loaded);
                    result.load_error = err;
                }
                return .{ .refresh = result };
            },
            .save => |snapshot| {
                defer self.allocator.destroy(snapshot.config);
                const path = Storage.configPath(self.allocator, self.settings_path) catch |err| return .{ .save = .{ .err = err } };
                defer if (path) |p| self.allocator.free(p);
                const hash = Storage.save(self.allocator, self.io, path, snapshot.config, snapshot.expected) catch |err| return .{ .save = .{ .err = err } };
                return .{ .save = .{ .hash = hash } };
            },
            .launch => |request_launch| {
                const service = Files.Service.init(self.io, .{ .locale = self.env.locale, .path = self.env.path, .terminal = self.env.terminal }) catch |err| return .{ .launch = .{ .err = err } };
                if (request_launch.action) |action| {
                    service.openDesktopAction(request_launch.path, action.slice()) catch |err| return .{ .launch = .{ .err = err } };
                } else {
                    service.open(request_launch.path) catch |err| return .{ .launch = .{ .err = err } };
                }
                return .{ .launch = .{} };
            },
        }
    }
    fn workerMain(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            while (self.pending == null and !self.stopping) self.wake.waitUncancelable(self.io, &self.mutex);
            const work = self.pending orelse return;
            self.pending = null;
            self.mutex.unlock(self.io);
            const result = self.execute(&work);
            self.mutex.lockUncancelable(self.io);
            std.debug.assert(self.completion == null);
            self.completion = result;
            self.done.broadcast(self.io);
        }
    }
};

test "launcher worker owns environment and never waits in owner calls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var borrowed = [_]u8{'x'};
    const worker = try Worker.create(allocator, io, .{ .data_dirs = &borrowed, .data_home = "relative-ignored" }, null);
    defer worker.destroy();
    borrowed[0] = 'y';
    try std.testing.expectEqualStrings("x", worker.env.data_dirs.?);
    worker.mutex.lockUncancelable(io);
    try std.testing.expect(worker.poll() == null);
    try std.testing.expect(worker.busy());
    try std.testing.expect(!worker.submitCatalogRefresh());
    worker.mutex.unlock(io);
    var done = false;
    for (0..500) |_| {
        if (worker.poll()) |value| {
            var completion = value;
            defer completion.deinit(allocator);
            try std.testing.expect(completion == .refresh);
            try std.testing.expect(completion.refresh.catalog_error == null);
            try std.testing.expect(completion.refresh.load_error == null);
            try std.testing.expect(completion.refresh.loaded != null);
            try std.testing.expectEqual(@as(usize, 0), completion.refresh.catalog.?.apps.len);
            done = true;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(done);
    // Destroy must finish this accepted catalog refresh and release its unread catalog.
    for (0..500) |_| {
        if (worker.submitCatalogRefresh()) return;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.TestSubmitTimedOut;
}
