//! What a watcher has handed out, kept in memory so that it can say what
//! changed since a moment of its own: `Watcher.clock` names the moment,
//! `Watcher.since` answers for it, and `Watcher.sync` makes the answer
//! reach a change made just before the question. It is the question git
//! asks a file monitor (its hook, its daemon) and relic's `ChangeSource`
//! asks a program.
//!
//! Every watch keeps each path that changed, once, with the tick of the
//! `poll` that handed it out last. A watch answers only for what it has
//! seen whole: a clock from before the watch was added, before it lost
//! changes (`overflow`, an allocation failure), before its filter changed,
//! or before the history forgot its paths for want of room, is answered
//! with null, which says look at everything. A watch that stopped (its
//! root removed or moved) or that has a hole in it (`unwatched`) answers
//! null from then on.
//!
//! The watcher's thread writes it as `poll` hands out; any thread reads
//! it, under a blocking lock. Nothing here survives the watcher: a clock
//! names the watcher it came from, and another watcher's, or one from an
//! earlier run, is answered with null.

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Batch = @import("Batch.zig");
const identity = @import("identity.zig");
const path_cmp = @import("path.zig");
const types = @import("types.zig");
const Event = types.Event;
const Target = types.Target;
const WatchId = types.WatchId;

const ChangeLog = @This();

gpa: Allocator,
/// Names this watcher's clocks, so that one from another is not misread.
epoch: u64,
/// The most paths kept across every watch; past it the history forgets
/// them all.
limit: usize,
state: aegis.BlockingGuarded(State),
/// Signaled whenever `poll` hands out one of `sync`'s files.
seen: aegis.Condition,

/// A moment in one watcher's history, as `Watcher.clock` gives it: what
/// that watcher had handed out by then.
pub const Clock = struct {
    /// The watcher's own, chosen at random when it was made.
    epoch: u64,
    /// How far the history had gone: one step for each `poll` that
    /// handed out a change, and for each watch added or refiltered.
    tick: u64,

    /// The longest text `format` writes.
    pub const max_text = "lookout:".len + 16 + 1 + 20;

    /// `lookout:<epoch, 16 hexadecimal digits>:<tick>`: a token for a
    /// program to keep, as git keeps a monitor's token in the index.
    pub fn format(c: Clock, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("lookout:{x:0>16}:{d}", .{ c.epoch, c.tick });
    }

    /// The clock `format` wrote, or null for any other text: a token from
    /// some other monitor is not an error, only not this one's.
    pub fn parse(text: []const u8) ?Clock {
        const rest = if (std.mem.startsWith(u8, text, "lookout:")) text["lookout:".len..] else return null;
        if (rest.len < 18 or rest[16] != ':') return null;
        const epoch_text = rest[0..16];
        const tick_text = rest[17..];
        for (epoch_text) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return null;
        if (tick_text.len == 0 or tick_text.len > 20) return null;
        for (tick_text) |c| if (!std.ascii.isDigit(c)) return null;
        if (tick_text.len > 1 and tick_text[0] == '0') return null;
        return .{
            .epoch = std.fmt.parseInt(u64, epoch_text, 16) catch return null,
            .tick = std.fmt.parseInt(u64, tick_text, 10) catch return null,
        };
    }
};

/// One path that changed.
pub const Change = struct {
    /// Absolute and canonical, spelled as `Event.path` is.
    path: []const u8,
    /// What the path was when it last changed, as `Event.target` said.
    target: Target,
};

/// `Watcher.since`'s answer.
pub const Changes = struct {
    /// The moment this answer reaches: the clock to ask with next time.
    clock: Clock,
    /// Every path of the watch that changed after the clock asked with,
    /// once each, in no order. A rename names both its paths.
    paths: []const Change,
};

const State = struct {
    tick: u64 = 0,
    /// Paths kept across every watch.
    count: usize = 0,
    watches: std.array_hash_map.Auto(WatchId, Watch) = .empty,
    /// The files `sync` is waiting for, by number.
    cookies: std.array_hash_map.Auto(u64, Cookie) = .empty,
    next_cookie: u64 = 0,

    /// Ends each wait for a file under `root`, whose watch lost changes or
    /// answers for nothing any more: the file may be among what was lost.
    /// Another watch the file is under may not have come as far as the file
    /// yet, and nothing says so any more: it forgets what is before `tick`
    /// too, so no clock from before the wait ended is answered by either.
    fn endWaits(state: *State, gpa: Allocator, root: []const u8, tick: u64) bool {
        var ended = false;
        for (state.cookies.values()) |*cookie| {
            if (cookie.seen == .gone or !cookie.under(root)) continue;
            cookie.seen = .gone;
            ended = true;
            for (state.watches.values()) |*w| if (cookie.under(w.root)) w.forget(gpa, state, tick);
        }
        return ended;
    }
};

/// A file `sync` waits for. Its paths are borrowed from the `sync` that
/// waits, which takes it out before it frees them.
const Cookie = struct {
    /// The directory it is in, as the caller spelled it.
    dir: []const u8,
    /// The same directory as the kernel spells it, which is how a watch
    /// does; null where it could not be asked.
    real: ?[]const u8,
    seen: Seen = .no,

    /// How far `poll` has come with the file. A watch that says it is there
    /// says nothing of its removal, however many watches say so.
    const Seen = enum { no, there, gone };

    /// Either spelling: below a followed link a watch keeps the link's.
    fn under(c: *const Cookie, root: []const u8) bool {
        if (path_cmp.within(root, c.dir)) return true;
        return path_cmp.within(root, c.real orelse return false);
    }
};

const Watch = struct {
    /// The watch's root, owned here.
    root: []u8,
    /// The first tick this watch answers from: a clock before it is null.
    from: u64,
    /// The watch stopped or has a hole: it answers nothing any more.
    holed: bool = false,
    /// Each path that changed, owned here, and the tick it last did.
    paths: std.array_hash_map.String(Entry) = .empty,

    fn forget(w: *Watch, gpa: Allocator, state: *State, from: u64) void {
        for (w.paths.keys()) |p| gpa.free(p);
        state.count -= w.paths.count();
        w.paths.clearRetainingCapacity();
        w.from = from;
    }

    fn deinit(w: *Watch, gpa: Allocator, state: *State) void {
        w.forget(gpa, state, 0);
        w.paths.deinit(gpa);
        gpa.free(w.root);
    }
};

const Entry = struct { tick: u64, target: Target };

pub fn create(gpa: Allocator, io: Io, limit: usize) Allocator.Error!*ChangeLog {
    const h = try gpa.create(ChangeLog);
    var raw: [8]u8 = undefined;
    io.random(&raw);
    h.* = .{
        .gpa = gpa,
        .epoch = std.mem.readInt(u64, &raw, .little),
        .limit = limit,
        .state = .init(.{}),
        .seen = .init(),
    };
    return h;
}

/// Only once nothing else can reach the history.
pub fn destroy(h: *ChangeLog) void {
    const state = h.state.teardown();
    for (state.watches.values()) |*w| w.deinit(h.gpa, state);
    state.watches.deinit(h.gpa);
    state.cookies.deinit(h.gpa);
    h.gpa.destroy(h);
}

/// `Watcher.add` took the watch `id` on `root`: it answers from the next
/// tick, which a clock taken before the watch never is.
pub fn added(h: *ChangeLog, io: Io, id: WatchId, root: []const u8) Allocator.Error!void {
    const owned = try h.gpa.dupe(u8, root);
    errdefer h.gpa.free(owned);
    var guard = h.state.acquireUncancelable(io);
    defer guard.deinit(io);
    const state = guard.value();
    try state.watches.ensureUnusedCapacity(h.gpa, 1);
    state.tick += 1;
    state.watches.putAssumeCapacity(id, .{ .root = owned, .from = state.tick });
}

/// The watch `id`, which waited for its path, found it at `root`, which is
/// how its events are spelled from now on. Takes `root`, of `h.gpa`.
pub fn rerooted(h: *ChangeLog, io: Io, id: WatchId, root: []u8) void {
    var guard = h.state.acquireUncancelable(io);
    defer guard.deinit(io);
    const w = guard.value().watches.getPtr(id) orelse return h.gpa.free(root);
    h.gpa.free(w.root);
    w.root = root;
}

/// `Watcher.remove` let `id` go.
pub fn removed(h: *ChangeLog, io: Io, id: WatchId) void {
    var guard = h.state.acquireUncancelable(io);
    defer guard.deinit(io);
    const state = guard.value();
    var entry = state.watches.fetchSwapRemove(id) orelse return;
    entry.value.deinit(h.gpa, state);
}

/// `id`'s filter changed: what it now admits had no changes kept, so no
/// clock taken before answers.
pub fn refiltered(h: *ChangeLog, io: Io, id: WatchId) void {
    var guard = h.state.acquireUncancelable(io);
    defer guard.deinit(io);
    const state = guard.value();
    const w = state.watches.getPtr(id) orelse return;
    state.tick += 1;
    w.forget(h.gpa, state, state.tick);
}

/// The name of every file `sync` writes, before its number.
fn cookiePrefix(h: *const ChangeLog, buffer: *[32]u8) []const u8 {
    return std.mem.print(buffer, types.sync_prefix ++ "{x:0>16}-", .{h.epoch}) catch aegis.assert.never("the prefix is 30 bytes, which fit in 32");
}

/// Whether `event` is about one of `sync`'s files, whatever became of its
/// wait: never handed out.
pub fn discards(h: *const ChangeLog, event: Event) bool {
    return h.cookieNumber(event.path) != null;
}

/// The number of the file of `sync`'s that `path` is, or null for any other
/// path. Its name says which it is, whatever its directory is spelled as: a
/// watch spells it as the kernel does, and `sync`'s caller need not.
fn cookieNumber(h: *const ChangeLog, path: []const u8) ?u64 {
    var buffer: [32]u8 = undefined;
    const prefix = h.cookiePrefix(&buffer);
    const name = std.Io.Dir.path.basename(path);
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    return std.fmt.parseInt(u64, name[prefix.len..], 10) catch null;
}

/// What `poll` is about to hand out, `events`: each path is kept with the
/// tick it is handed out at, and each of `sync`'s files is counted and not
/// kept (the batch takes them out next: `discards`). Never fails: what
/// cannot be kept is forgotten, which makes the watch answer null for any
/// earlier clock.
///
/// A path `batch` still holds back (`settle`, `debounce`) has changed as
/// well, and has not been handed out: where one of `sync`'s files is among
/// `events`, each of those is kept too, before the wait ends, so that the
/// answer `sync` promises names it. It is kept again when it is handed out.
/// `sync`'s own files are held back like any other path, and are not kept
/// from there either.
///
/// What exists (`Kind.existing`) is no change and is not kept, unless `batch`
/// merged one into it.
pub fn record(h: *ChangeLog, io: Io, events: []const Event, batch: *const Batch) void {
    var guard = h.state.acquireUncancelable(io);
    defer guard.deinit(io);
    const state = guard.value();
    var signal = false;
    var changed = false;
    // Waiters see nothing of this before the guard is let go of.
    defer if (signal) h.seen.broadcast(io);
    for (events) |event| {
        const number = h.cookieNumber(event.path) orelse {
            changed = true;
            continue;
        };
        const cookie = state.cookies.getPtr(number) orelse continue;
        if (event.kind == .removed) {
            cookie.seen = .gone;
        } else if (cookie.seen == .no) cookie.seen = .there;
        signal = true;
    }
    const held = if (signal) batch.held.count() else 0;
    if (!changed and held == 0) return;
    state.tick += 1;
    const tick = state.tick;
    for (events) |event| {
        if (h.discards(event)) continue;
        const w = state.watches.getPtr(event.id) orelse continue;
        if (w.holed) continue;
        switch (event.kind) {
            .overflow => {
                w.forget(h.gpa, state, tick);
                if (state.endWaits(h.gpa, w.root, tick)) signal = true;
                continue;
            },
            .unwatched => {
                w.forget(h.gpa, state, tick);
                w.holed = true;
                if (state.endWaits(h.gpa, w.root, tick)) signal = true;
                continue;
            },
            // Told as there: a change only where one was merged into it.
            .existing => if (!batch.changedHere(event.id, event.path)) continue,
            else => {},
        }
        h.keep(state, w, event.path, event.target, tick);
        if (event.from) |from| h.keep(state, w, from, event.target, tick);
        // A watch on a path is about that path: once it is gone or moved
        // the watch reports nothing more, and so answers for nothing.
        if ((event.kind == .removed or event.kind == .renamed) and std.mem.eql(u8, event.path, w.root)) {
            w.forget(h.gpa, state, tick);
            w.holed = true;
            if (state.endWaits(h.gpa, w.root, tick)) signal = true;
        }
    }
    for (batch.held.keys()[0..held], batch.held.values()[0..held]) |key, entry| {
        if (h.cookieNumber(key.path) != null) continue;
        const w = state.watches.getPtr(key.id) orelse continue;
        if (w.holed) continue;
        h.keep(state, w, key.path, entry.target, tick);
        if (entry.from) |from| h.keep(state, w, from, entry.target, tick);
    }
    if (state.count > h.limit) {
        for (state.watches.values()) |*w| w.forget(h.gpa, state, tick);
    }
}

fn keep(h: *ChangeLog, state: *State, w: *Watch, path: []const u8, target: Target, tick: u64) void {
    if (w.paths.getPtr(path)) |entry| {
        entry.* = .{ .tick = tick, .target = target };
        return;
    }
    const owned = h.gpa.dupe(u8, path) catch return w.forget(h.gpa, state, tick);
    w.paths.put(h.gpa, owned, .{ .tick = tick, .target = target }) catch {
        h.gpa.free(owned);
        return w.forget(h.gpa, state, tick);
    };
    state.count += 1;
}

pub fn clock(h: *ChangeLog, io: Io) Clock {
    var guard = h.state.acquireUncancelable(io);
    defer guard.deinit(io);
    return .{ .epoch = h.epoch, .tick = guard.value().tick };
}

/// What `id` saw change after `since`, in `arena`, or null where it cannot
/// say: see the file's top.
pub fn changes(h: *ChangeLog, io: Io, arena: Allocator, id: WatchId, since: Clock) Allocator.Error!?Changes {
    var guard = h.state.acquireUncancelable(io);
    defer guard.deinit(io);
    const state = guard.value();
    if (since.epoch != h.epoch or since.tick > state.tick) return null;
    const w = state.watches.getPtr(id) orelse return null;
    if (w.holed or since.tick < w.from) return null;
    var paths: std.ArrayList(Change) = .empty;
    for (w.paths.keys(), w.paths.values()) |p, entry| {
        if (entry.tick <= since.tick) continue;
        try paths.append(arena, .{ .path = try arena.dupe(u8, p), .target = entry.target });
    }
    return .{ .clock = .{ .epoch = h.epoch, .tick = state.tick }, .paths = paths.items };
}

pub const SyncError = error{
    /// `poll` did not hand out the file in time: nothing polls, the
    /// directory is not one the watch reports, or the timeout was short.
    SyncTimeout,
    /// `dir` is not absolute.
    RelativePath,
    /// Another wait was already as many as one history takes.
    WaiterLimit,
} || Io.Cancelable || Allocator.Error || Io.File.OpenError || Io.Dir.DeleteFileError;

/// Writes a file of the history's own in `dir`, and waits until `poll` has
/// handed it out, and then its removal: by then `poll` has handed out every
/// change the watch reported before it, on the backends whose kernel reports
/// in order, and, on a polling registration, a whole scan begun after the file
/// was seen. A change `poll` still holds back is in the history by then all
/// the same: see `record`. A watch that loses changes, or stops, ends the
/// wait: what was lost may be the file, and `changes` answers null for every
/// clock from before, for each watch `dir` is under. Called from any thread
/// but the one that polls, which must be polling meanwhile. The file is never
/// handed out, and is deleted however the wait ends, by a cancel too.
pub fn sync(h: *ChangeLog, io: Io, dir: []const u8, timeout: Io.Timeout) SyncError!void {
    if (!std.Io.Dir.path.isAbsolute(dir)) return error.RelativePath;
    const deadline = timeout.toDeadline(io);
    var buffer: [32]u8 = undefined;
    const prefix = h.cookiePrefix(&buffer);
    const real: ?[]const u8 = identity.canonical(h.gpa, io, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        // Where it is not there, creating the file says so.
        else => null,
    };
    defer if (real) |spelled| h.gpa.free(spelled);
    const number = number: {
        var guard = try h.state.acquire(io);
        defer guard.deinit(io);
        const state = guard.value();
        try state.cookies.put(h.gpa, state.next_cookie, .{ .dir = dir, .real = real });
        defer state.next_cookie += 1;
        break :number state.next_cookie;
    };
    defer {
        var guard = h.state.acquireUncancelable(io);
        _ = guard.value().cookies.swapRemove(number);
        guard.deinit(io);
    }
    var name_buffer: [64]u8 = undefined;
    const name = std.mem.print(&name_buffer, "{s}{d}", .{ prefix, number }) catch aegis.assert.never("the 30-byte prefix and a u64's 20 digits fit in 64 bytes");
    const path = try std.Io.Dir.path.join(h.gpa, &.{ dir, name });
    defer h.gpa.free(path);
    const file = try Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    file.close(io);
    // The cookie is deleted whether its creation was seen or not; a wait that failed is
    // returned before a delete that failed.
    const created = h.waitFor(io, number, .there, deadline);
    const deleted = deleted: {
        // A cancel does not keep the file there. It is still to come after,
        // and ends the wait below.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        break :deleted Io.Dir.cwd().deleteFile(io, path);
    };
    try created;
    try deleted;
    try h.waitFor(io, number, .gone, deadline);
}

fn waitFor(h: *ChangeLog, io: Io, number: u64, wanted: Cookie.Seen, deadline: Io.Timeout) SyncError!void {
    var guard = try h.state.acquire(io);
    defer guard.deinit(io);
    while (@backingInt(guard.value().cookies.get(number).?.seen) < @backingInt(wanted)) {
        guard.wait(&h.seen, io, deadline) catch |err| switch (err) {
            error.Timeout => return error.SyncTimeout,
            else => |e| return e,
        };
    }
}

test "a clock is written and read back, and no other text is one" {
    const testing = std.testing;
    var buffer: [Clock.max_text]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    const c: Clock = .{ .epoch = 0x00ab_cdef_0123_4567, .tick = std.math.maxInt(u64) };
    try w.print("{f}", .{c});
    try testing.expectEqualStrings("lookout:00abcdef01234567:18446744073709551615", w.buffered());
    try expect.equal(c, Clock.parse(w.buffered()).?);
    for ([_][]const u8{
        "",                            "builtin:fake",
        "lookout:00abcdef01234567",    "lookout:00abcdef01234567:",
        "lookout:00ABCDEF01234567:1",  "lookout:00abcdef0123456:1",
        "lookout:00abcdef01234567:01", "lookout:00abcdef01234567:18446744073709551616",
        "lookout:00abcdef01234567:1 ", "lookout:00abcdef01234567:-1",
    }) |text| try testing.expect(Clock.parse(text) == null);
}

test "a watch answers for what it saw whole, and null for the rest" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    const h = try ChangeLog.create(gpa, io, 4);
    defer h.destroy();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var none: Batch = .init(.{});
    defer none.deinit(gpa);
    const a: WatchId = .fromRaw(1);
    const b: WatchId = .fromRaw(2);
    try h.added(io, a, "/w");
    const start = h.clock(io);
    h.record(io, &.{
        .{ .id = a, .path = "/w/one", .kind = .created, .target = .file },
        .{ .id = a, .path = "/w/new", .from = "/w/old", .kind = .renamed, .target = .file },
    }, &none);
    const first = h.clock(io);
    h.record(io, &.{.{ .id = a, .path = "/w/one", .kind = .modified, .target = .file }}, &none);
    try h.added(io, b, "/v");

    const all = (try h.changes(io, arena, a, start)).?;
    try expect.equal(h.clock(io), all.clock);
    try expect.equal(3, all.paths.len);
    const later = (try h.changes(io, arena, a, first)).?;
    try expect.equal(1, later.paths.len);
    try testing.expectEqualStrings("/w/one", later.paths[0].path);
    try expect.equal(0, (try h.changes(io, arena, a, h.clock(io))).?.paths.len);

    // Before b was added; another watcher's clock; one from the future.
    try testing.expect(try h.changes(io, arena, b, start) == null);
    try testing.expect(try h.changes(io, arena, a, .{ .epoch = h.epoch +% 1, .tick = 0 }) == null);
    try testing.expect(try h.changes(io, arena, a, .{ .epoch = h.epoch, .tick = 99 }) == null);

    // An overflow forgets what came before it, but not what follows.
    h.record(io, &.{.{ .id = a, .path = "/w", .kind = .overflow, .target = .directory }}, &none);
    const lost = h.clock(io);
    try testing.expect(try h.changes(io, arena, a, first) == null);
    try expect.equal(0, (try h.changes(io, arena, a, lost)).?.paths.len);

    // Past the limit everything is forgotten.
    h.record(io, &.{
        .{ .id = b, .path = "/v/1", .kind = .created, .target = .file },
        .{ .id = b, .path = "/v/2", .kind = .created, .target = .file },
        .{ .id = b, .path = "/v/3", .kind = .created, .target = .file },
        .{ .id = a, .path = "/w/4", .kind = .created, .target = .file },
        .{ .id = a, .path = "/w/5", .kind = .created, .target = .file },
    }, &none);
    try testing.expect(try h.changes(io, arena, a, lost) == null);
    try expect.equal(0, (try h.changes(io, arena, b, h.clock(io))).?.paths.len);

    // A changed filter forgets; a hole or a removed root answers no more.
    const now = h.clock(io);
    h.refiltered(io, a);
    try testing.expect(try h.changes(io, arena, a, now) == null);
    const refiltered_at = h.clock(io);
    h.record(io, &.{.{ .id = a, .path = "/w/6", .kind = .created, .target = .file }}, &none);
    try expect.equal(1, (try h.changes(io, arena, a, refiltered_at)).?.paths.len);
    h.record(io, &.{.{ .id = a, .path = "/w/sub", .kind = .unwatched, .target = .directory }}, &none);
    h.record(io, &.{.{ .id = b, .path = "/v", .kind = .removed, .target = .directory }}, &none);
    try testing.expect(try h.changes(io, arena, a, h.clock(io)) == null);
    try testing.expect(try h.changes(io, arena, b, h.clock(io)) == null);

    h.removed(io, a);
    try testing.expect(try h.changes(io, arena, a, h.clock(io)) == null);
}

test "a change held back is kept for the answer, and another wait's file is not" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    const h = try ChangeLog.create(gpa, io, 100);
    defer h.destroy();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const id: WatchId = .fromRaw(1);
    try h.added(io, id, "/w");
    const start = h.clock(io);
    var buffers: [2][64]u8 = undefined;
    var prefix: [32]u8 = undefined;
    const mine = try std.mem.print(&buffers[0], "/w/{s}0", .{h.cookiePrefix(&prefix)});
    const other = try std.mem.print(&buffers[1], "/w/{s}1", .{h.cookiePrefix(&prefix)});
    {
        var guard = h.state.acquireUncancelable(io);
        defer guard.deinit(io);
        for (0..2) |number| try guard.value().cookies.put(gpa, number, .{ .dir = "/w", .real = null });
    }
    // Far past what the test takes: both are held to its end.
    var batch: Batch = .init(.{ .debounce = .fromSeconds(600) });
    defer batch.deinit(gpa);
    try batch.push(gpa, io, id, "/w/changed", .modified, .file);
    try batch.push(gpa, io, id, other, .created, .file);
    try expect.equal(@as(usize, 2), batch.held.count());

    h.record(io, &.{.{ .id = id, .path = mine, .kind = .removed, .target = .file }}, &batch);
    const answer = (try h.changes(io, arena_state.allocator(), id, start)).?;
    try expect.equal(@as(usize, 1), answer.paths.len);
    try testing.expectEqualStrings("/w/changed", answer.paths[0].path);
}

test "a wait ends at the file's removal, whichever watch says it, and at a loss" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    const h = try ChangeLog.create(gpa, io, 100);
    defer h.destroy();
    var none: Batch = .init(.{});
    defer none.deinit(gpa);
    const a: WatchId = .fromRaw(1);
    const b: WatchId = .fromRaw(2);
    try h.added(io, a, "/real/w");
    try h.added(io, b, "/real/w/sub");
    const seen = struct {
        fn of(log: *ChangeLog, number: u64) Cookie.Seen {
            var guard = log.state.acquireUncancelable(testing.io);
            defer guard.deinit(testing.io);
            return guard.value().cookies.get(number).?.seen;
        }
    }.of;
    {
        var guard = h.state.acquireUncancelable(io);
        defer guard.deinit(io);
        for (0..3) |number| try guard.value().cookies.put(gpa, number, .{ .dir = "/w/sub", .real = "/real/w/sub" });
        try guard.value().cookies.put(gpa, 3, .{ .dir = "/elsewhere", .real = null });
    }
    var buffers: [2][64]u8 = undefined;
    var prefix: [32]u8 = undefined;
    const first = try std.mem.print(&buffers[0], "/real/w/sub/{s}0", .{h.cookiePrefix(&prefix)});
    const second = try std.mem.print(&buffers[1], "/real/w/sub/{s}1", .{h.cookiePrefix(&prefix)});

    // Two watches say one file is there: it is not gone.
    h.record(io, &.{
        .{ .id = a, .path = first, .kind = .created, .target = .file },
        .{ .id = b, .path = first, .kind = .created, .target = .file },
    }, &none);
    try expect.equal(Cookie.Seen.there, seen(h, 0));
    h.record(io, &.{.{ .id = b, .path = first, .kind = .removed, .target = .file }}, &none);
    h.record(io, &.{.{ .id = a, .path = second, .kind = .created, .target = .file }}, &none);
    try expect.equal(Cookie.Seen.gone, seen(h, 0));
    try expect.equal(Cookie.Seen.there, seen(h, 1));
    try expect.equal(Cookie.Seen.no, seen(h, 2));

    // What a watch lost may be the file. The other watch it is under may
    // not have come as far, so it answers for nothing before either; one the
    // file is not under does.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c: WatchId = .fromRaw(3);
    try h.added(io, c, "/apart");
    const before = h.clock(io);
    h.record(io, &.{.{ .id = a, .path = "/real/w", .kind = .overflow, .target = .directory }}, &none);
    try testing.expect(try h.changes(io, arena, a, before) == null);
    try testing.expect(try h.changes(io, arena, b, before) == null);
    try testing.expect(try h.changes(io, arena, c, before) != null);
    // With no wait to end, a loss is the watch's own.
    const after = h.clock(io);
    h.record(io, &.{.{ .id = a, .path = "/real/w", .kind = .overflow, .target = .directory }}, &none);
    try testing.expect(try h.changes(io, arena, b, after) != null);
    try expect.equal(Cookie.Seen.gone, seen(h, 1));
    try expect.equal(Cookie.Seen.gone, seen(h, 2));
    try expect.equal(Cookie.Seen.no, seen(h, 3));
}

test "what exists is no change until one is merged into it" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    const h = try ChangeLog.create(gpa, io, 16);
    defer h.destroy();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    const id: WatchId = .fromRaw(1);
    try h.added(io, id, "/w");
    const start = h.clock(io);
    try batch.push(gpa, io, id, "/w", .existing, .directory);
    try batch.push(gpa, io, id, "/w/still", .existing, .file);
    try batch.push(gpa, io, id, "/w/written", .existing, .file);
    try batch.push(gpa, io, id, "/w/written", .modified, .file);
    h.record(io, batch.events.items, &batch);
    const changed = (try h.changes(io, arena, id, start)).?;
    try expect.equal(@as(usize, 1), changed.paths.len);
    try testing.expectEqualStrings("/w/written", changed.paths[0].path);
}
