//! Single-flight launcher worker. Owner submit/poll never wait or perform I/O.
//! io must be thread-capable and outlive destroy; owner calls must not race destroy.
const std = @import("std");
const Model = @import("model.zig");
pub const Catalog = @import("catalog.zig");
pub const Storage = @import("storage.zig");
pub const Files = @import("desktop_launch");
const a = std.heap.smp_allocator;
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
    loaded: ?Storage.Loaded = null,
    catalog_error: ?anyerror = null,
    load_error: ?anyerror = null,
};
pub const Completion = union(enum) {
    refresh: Refresh,
    save: struct { hash: ?u64 = null, err: ?anyerror = null },
    launch: struct { err: ?anyerror = null },
    /// Releases an unclaimed catalog; clear refresh.catalog after moving it out.
    pub fn deinit(self: *Completion) void {
        if (self.* == .refresh) {
            if (self.refresh.catalog) |*catalog| catalog.deinit();
            self.refresh.catalog = null;
        }
    }
};
pub const Launch = struct { path: Files.Text, action: ?Files.Text = null };
const Request = union(enum) {
    refresh,
    save: struct { config: Model.Config, expected: ?u64 },
    launch: Launch,
};
pub const Worker = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    env: Environment,
    settings_path: ?[]const u8,
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    stopping: bool = false,
    outstanding: bool = true,
    pending: ?Request = .refresh,
    completion: ?Completion = null,

    /// Copies all borrowed strings before spawning and queues startup refresh.
    /// Allocation only: path derivation, disk access and service creation are on worker.
    pub fn create(io: std.Io, env: Environment, settings_path: ?[]const u8) !*Worker {
        const self = try a.create(Worker);
        errdefer a.destroy(self);
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const owned = arena.allocator();
        var copied: Environment = .{};
        inline for (@typeInfo(Environment).@"struct".field_names) |field| {
            if (@field(env, field)) |value| @field(copied, field) = try owned.dupe(u8, value);
        }
        const copied_path = if (settings_path) |path| try owned.dupe(u8, path) else null;
        self.* = .{ .io = io, .arena = arena, .env = copied, .settings_path = copied_path };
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
    pub fn submitRefresh(self: *Worker) bool {
        return self.submit(.refresh);
    }
    pub fn submitSave(self: *Worker, config: *const Model.Config, expected: ?u64) bool {
        return self.submit(.{ .save = .{ .config = config.*, .expected = expected } });
    }
    pub fn submitLaunch(self: *Worker, request: Launch) bool {
        return self.submit(.{ .launch = request });
    }
    pub fn busy(self: *Worker) bool {
        if (!self.mutex.tryLock()) return true;
        defer self.mutex.unlock(self.io);
        return self.outstanding;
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
        self.mutex.unlock(self.io);
        self.thread.?.join();
        if (self.completion) |*completion| completion.deinit();
        self.arena.deinit();
        a.destroy(self);
    }
    fn execute(self: *Worker, request: *const Request) Completion {
        switch (request.*) {
            .refresh => {
                var result: Refresh = .{};
                result.catalog = Catalog.scan(a, self.io, .{ .home = self.env.home, .data_home = self.env.data_home, .data_dirs = self.env.data_dirs, .locale = self.env.locale, .current_desktop = self.env.current_desktop, .path = self.env.path }) catch |err| blk: {
                    result.catalog_error = err;
                    break :blk null;
                };
                const path = Storage.configPath(a, self.settings_path) catch |err| {
                    result.load_error = err;
                    return .{ .refresh = result };
                };
                defer if (path) |p| a.free(p);
                result.loaded = Storage.load(a, self.io, path) catch |err| blk: {
                    result.load_error = err;
                    break :blk null;
                };
                return .{ .refresh = result };
            },
            .save => |*snapshot| {
                const path = Storage.configPath(a, self.settings_path) catch |err| return .{ .save = .{ .err = err } };
                defer if (path) |p| a.free(p);
                const hash = Storage.save(a, self.io, path, &snapshot.config, snapshot.expected) catch |err| return .{ .save = .{ .err = err } };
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
        }
    }
};

test "launcher worker owns environment and never waits in owner calls" {
    const io = std.testing.io;
    var borrowed = [_]u8{'x'};
    const worker = try Worker.create(io, .{ .data_dirs = &borrowed, .data_home = "relative-ignored" }, null);
    defer worker.destroy();
    borrowed[0] = 'y';
    try std.testing.expectEqualStrings("x", worker.env.data_dirs.?);
    worker.mutex.lockUncancelable(io);
    try std.testing.expect(worker.poll() == null);
    try std.testing.expect(worker.busy());
    try std.testing.expect(!worker.submitRefresh());
    worker.mutex.unlock(io);
    var done = false;
    for (0..100_000) |_| {
        if (worker.poll()) |value| {
            var completion = value;
            defer completion.deinit();
            try std.testing.expect(completion == .refresh);
            try std.testing.expect(completion.refresh.catalog_error == null);
            try std.testing.expect(completion.refresh.load_error == null);
            try std.testing.expect(completion.refresh.loaded != null);
            try std.testing.expectEqual(@as(usize, 0), completion.refresh.catalog.?.apps.len);
            done = true;
            break;
        }
        try std.Thread.yield();
    }
    try std.testing.expect(done);
    // Destroy must finish this accepted refresh and release its unread catalog.
    for (0..100_000) |_| {
        if (worker.submitRefresh()) return;
        try std.Thread.yield();
    }
    return error.TestSubmitTimedOut;
}
