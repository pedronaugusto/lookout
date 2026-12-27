//! What the test files share: the timeouts they hand
//! `lookout.Watcher.poll`, how they wait for what it reports, and the
//! backends they run against.
//!
//! A wait is paced by the system's own deliveries (`Pace`): a loaded
//! machine delivers late, and a wait on a wall-clock budget turns its
//! lateness into a red. A clock only ends a wait whose deliveries have
//! stopped, at bounds far past any lateness (`Bounds`): a wait never
//! holds the run.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const lookout = @import("../lookout.zig");

/// A timeout of `n` milliseconds on the monotonic clock: how long one
/// `poll` blocks, never how long a wait lasts.
pub fn ms(n: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(n), .clock = .awake } };
}

/// The name of every control sentinel: an event naming one is the wait's.
const sentinel_prefix = "lookout-pace-";

/// How many control rounds, each with the watched watcher quiet at its end,
/// end a wait on a backend whose watchers share one order (`Pace`).
const quiet_rounds = 2;

/// Where a clock ends a wait whose deliveries stopped (`Pace`), in
/// milliseconds on the monotonic clock: far past any lateness, so a wait
/// never holds the run and a late one is never failed.
pub const Bounds = struct {
    /// How long a control sentinel may take to be reported. A delivery
    /// comes in milliseconds, and late on a loaded machine by seconds; a
    /// sentinel not reported for a minute was not delivered to the
    /// control's own stream (`ControlNotDelivered`; on FSEvents
    /// `FsEventsBackedUp`).
    sentinel: i64 = 60_000,
    /// How long, on FSEvents, a wait for a change (`Pace.until`) may take
    /// for the change itself to be reported (`FsEventsBackedUp`).
    change: i64 = 60_000,
    /// How long a wait may last in all: a watched watcher never quiet for
    /// `quiet_rounds` in a row, or a polling scan that never comes back
    /// empty, ends it (`NeverQuiet`).
    wait: i64 = 300_000,
};

/// What a wait that the system stopped pacing fails with (`Pace`):
/// `FsEventsBackedUp` is fseventsd delivering nothing within a bound, to
/// the watched streams or to a control's, which is the machine's red.
pub const Stalled = error{ ControlNotDelivered, NeverQuiet, FsEventsBackedUp };

/// A wait for what a watcher reports, paced by deliveries. What says the
/// watched watcher is past everything the test caused before the wait
/// began depends on what order its backend promises:
///
/// * `inotify`, `kqueue` and Windows notify during the call that made the
///   change: the kernel queues the event before that call returns, for
///   every watcher at once. A control watcher of the same backend, on a
///   directory of its own, is given a sentinel, and the next once the last
///   is reported; the wait ends after `quiet_rounds` sentinels in a row
///   each found the watched watcher quiet through their round. What was
///   queued before the sentinel was written is in the watched watcher's
///   queue by then.
/// * FSEvents promises no order across files and events: a loaded Mac's
///   fseventsd hands a stream a change after a sentinel written later
///   (relic's fsmonitor test saw a write reach git's daemon 3 ms after the
///   cookie of a later query), and gives a new stream nothing for a minute
///   while the system's event ids run on. So a wait for a change waits for
///   the change itself (`until`): each round flushes the watched streams
///   (`FSEventStreamFlushSync`), the wait ends when the test has what it
///   waits for, and a change not reported within `Bounds.change` fails it
///   as `FsEventsBackedUp`. A wait for nothing (`running`: a drain, a
///   check that something is not reported) has no change to wait for; it
///   ends as above, by a control's sentinels, each delivery followed by a
///   flush of the watched streams. On FSEvents that is as far as the
///   system has delivered, not a bound: an absence is checked that far.
/// * Polling has no events and promises no order between directories, on
///   a network share none at all; what it has is the scan. A `poll` that
///   returns nothing has scanned the whole watch since the wait began and
///   found nothing new, so the wait ends at the first such `poll` with
///   nothing held.
///
/// The loop calls `poll` here, not on the watcher, so the wait sees what is
/// delivered. A clock ends a wait only where the deliveries stopped: a
/// sentinel not reported within `Bounds.sentinel` fails it as
/// `ControlNotDelivered` (on FSEvents `FsEventsBackedUp`), and a wait not
/// over within `Bounds.wait` as `NeverQuiet`, each after saying what the
/// watchers hold.
pub const Pace = struct {
    watched: *lookout.Watcher,
    how: How,
    /// Set by the round that ends the wait: one more look at the watched
    /// watcher, then `running` says no.
    last: bool = false,
    /// When the wait began, for `Bounds.wait`.
    began: Io.Timestamp,
    /// Where the clock ends this wait; a test of the bounds sets them low.
    bounds: Bounds = .{},

    const How = union(enum) {
        /// Started by the first round that needs one (`running`): a wait
        /// for a change on FSEvents (`until`) never starts a stream of its
        /// own.
        control: ?Control,
        /// The bound is the scan inside each `poll`.
        empty_poll,
    };

    const Control = struct {
        watcher: lookout.Watcher,
        /// The control's one watch, on `tmp`.
        watch: lookout.WatchId,
        tmp: std.testing.TmpDir,
        sent: u32 = 0,
        pending: bool = false,
        quiet: u8 = 0,
        /// The watched watcher reported or held something this round.
        busy: bool = false,
        /// When the sentinel awaited was written, for `Bounds.sentinel`.
        sent_at: Io.Timestamp = .zero,
    };

    /// A wait over every watch `watched` holds.
    pub fn start(watched: *lookout.Watcher) !Pace {
        return switch (watched.backend()) {
            .poll => .{ .watched = watched, .how = .empty_poll, .began = .now(std.testing.io, .awake) },
            else => .{ .watched = watched, .how = .{ .control = null }, .began = .now(std.testing.io, .awake) },
        };
    }

    fn startControl(watched: *lookout.Watcher) !Control {
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const options = watched.options;
        var control: lookout.Watcher = try .init(gpa, io, .{
            .backend = watched.backend(),
            .poll_interval = options.poll_interval,
            .latency = options.latency,
            .settle = options.settle,
            .debounce = options.debounce,
        });
        errdefer control.deinit(io);
        const watch = try add(&control, io, root, .{});
        return .{ .watcher = control, .watch = watch, .tmp = tmp };
    }

    pub fn end(p: *Pace) void {
        switch (p.how) {
            .control => |*slot| if (slot.*) |*c| {
                c.watcher.deinit(std.testing.io);
                c.tmp.cleanup();
            },
            .empty_poll => {},
        }
        p.* = undefined;
    }

    /// Whether the watched watcher may still report something caused before
    /// the wait began: true until the backend's bound says it is past it.
    /// A wait for nothing in particular: a drain, or a check that something
    /// is not reported. A wait for a change is `until`.
    pub fn running(p: *Pace) !bool {
        if (p.last) return false;
        if (p.waited() > p.bounds.wait) return p.stalled(error.NeverQuiet, "the wait was not over within {d} ms: the watched watcher was never quiet through {d} rounds in a row", .{ p.bounds.wait, quiet_rounds });
        switch (p.how) {
            .control => |*slot| {
                if (slot.* == null) slot.* = try startControl(p.watched);
                try p.controlRound(&slot.*.?);
            },
            .empty_poll => {},
        }
        return true;
    }

    /// A wait for a change the test made: true until `have`, the test's own
    /// word that what it waits for was reported. On FSEvents nothing but the
    /// change itself ends it, never a sentinel (`Pace`): each round flushes
    /// the watched streams, and a change not reported within `Bounds.change`
    /// fails it as `FsEventsBackedUp`. Elsewhere it is `running`, ended early
    /// by `have`.
    pub fn until(p: *Pace, have: bool) !bool {
        if (have) return false;
        if (p.watched.backend() != .fsevents) return p.running();
        if (p.waited() > p.bounds.change) return p.stalled(error.FsEventsBackedUp, "the change waited for was not reported within {d} ms: fseventsd delivered nothing of it (backed up: each stream's latest event against the system's is below), or the watcher lost it", .{p.bounds.change});
        flush(p.watched);
        return true;
    }

    /// `until` `have`, then `running`: a wait for a change and past it, for
    /// what must not be reported beside it.
    pub fn past(p: *Pace, have: bool) !bool {
        return if (have) p.running() else p.until(false);
    }

    fn waited(p: *const Pace) i64 {
        return p.began.durationTo(.now(std.testing.io, .awake)).toMilliseconds();
    }

    fn controlRound(p: *Pace, c: *Control) !void {
        const io = std.testing.io;
        var buffer: [32]u8 = undefined;
        if (!c.pending) {
            c.sent += 1;
            try c.tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&buffer, sentinel_prefix ++ "{d}", .{c.sent}), .data = "" });
            c.pending = true;
            c.sent_at = .now(io, .awake);
        }
        if (p.watched.stats().held != 0) c.busy = true;
        const awaited = try std.mem.print(&buffer, sentinel_prefix ++ "{d}", .{c.sent});
        var delivered = false;
        var lost = false;
        for (try c.watcher.poll(io, ms(0))) |event| switch (event.kind) {
            .overflow, .unwatched => lost = true,
            else => if (std.mem.eql(u8, std.Io.Dir.path.basename(event.path), awaited)) {
                delivered = true;
            },
        };
        if (lost) {
            c.pending = false;
        } else if (delivered) {
            // What fseventsd read before the sentinel reaches the watched
            // streams' queue; the next `poll` reads it.
            flush(p.watched);
            c.pending = false;
            c.quiet = if (c.busy) 0 else c.quiet + 1;
            c.busy = false;
            if (c.quiet == quiet_rounds) p.last = true;
        } else if (c.sent_at.durationTo(.now(io, .awake)).toMilliseconds() > p.bounds.sentinel) {
            if (p.watched.backend() == .fsevents) return p.stalled(error.FsEventsBackedUp, "the control watcher's sentinel {d} was not reported within {d} ms: fseventsd delivered nothing to its stream (backed up)", .{ c.sent, p.bounds.sentinel });
            return p.stalled(error.ControlNotDelivered, "the control watcher's sentinel {d} was not reported within {d} ms: the system did not deliver to its stream", .{ c.sent, p.bounds.sentinel });
        }
    }

    /// Says what stopped the wait, `why`, and what the watchers hold, and
    /// returns `err`.
    fn stalled(p: *Pace, err: Stalled, comptime why: []const u8, args: anytype) Stalled {
        std.debug.print("{t}: ", .{p.watched.backend()});
        std.debug.print(why ++ "\n", args);
        describeWatcher("watched", p.watched);
        switch (p.how) {
            .control => |*slot| if (slot.*) |*c| describeWatcher("control", &c.watcher),
            .empty_poll => {},
        }
        return err;
    }

    /// `Watcher.poll` on the watched watcher. Valid until the next call, as
    /// `poll`'s slice is.
    pub fn poll(p: *Pace, io: Io, timeout: Io.Timeout) ![]const lookout.Event {
        const events = try p.watched.poll(io, timeout);
        switch (p.how) {
            .control => |*slot| if (slot.*) |*c| {
                if (events.len != 0) c.busy = true;
            },
            .empty_poll => if (events.len == 0 and p.watched.stats().held == 0) {
                p.last = true;
            },
        }
        return events;
    }
};

/// Every event fseventsd holds for the watcher's streams in its queue, on
/// FSEvents (`Pace`); every other backend has nothing to flush.
fn flush(w: *lookout.Watcher) void {
    if (comptime @hasField(@TypeOf(w.impl), "fsevents")) {
        if (w.impl == .fsevents) w.impl.fsevents.flush();
    }
}

/// Polls until the watcher is past everything caused before (`Pace`),
/// dropping what is reported: the next assertion starts clean.
pub fn drain(w: *lookout.Watcher, io: Io) !void {
    var pace: Pace = try .start(w);
    defer pace.end();
    while (try pace.running()) _ = try pace.poll(io, ms(20));
}

/// What a wait for an event that ended without it fails with: the event was
/// not reported, or the system said it lost track first (`Stats.overflows`),
/// or, on FSEvents, refused a stream, a control watcher's own as well.
pub const Missed = error{ EventNotObserved, EventsDropped, FsEventsRefused };

/// The failure of a wait that ended without its event: the backend's bound
/// (`Pace`) says the watcher is past it, and the event did not come. A
/// watcher that handed out an overflow notice first was told the system lost
/// track, and says so. Never a pass.
pub fn missed(w: *const lookout.Watcher) Missed {
    if (comptime @hasField(@TypeOf(w.impl), "kqueue")) {
        if (w.impl == .kqueue) describeKqueue(@constCast(&w.impl.kqueue));
    }
    const overflows = w.stats().overflows;
    if (overflows != 0) {
        std.debug.print("{t}: the system lost track before the wait ended: the watcher handed out {d} overflow notice(s); the event was not reported\n", .{ w.backend(), overflows });
        return error.EventsDropped;
    }
    std.debug.print("{t}: the watcher is past the change by its backend's bound (wait.Pace), and did not report it\n", .{w.backend()});
    return error.EventNotObserved;
}

/// Prints what the kqueue backend read last, oldest first, with the listing
/// each rescan left; the registrations the kernel holds; and what the queue
/// holds unread. A change the kernel never posted shows no event after it,
/// one it posted and the listing did not show shows the count, and one
/// still on the queue shows there.
fn describeKqueue(k: anytype) void {
    const Log = @TypeOf(k.log);
    const first = k.log.next -| Log.size;
    std.debug.print("kqueue: the last {d} event(s) read, with the listing each rescan left:\n", .{k.log.next - first});
    for (first..k.log.next) |i| {
        const line = &k.log.lines[i % Log.size];
        const tail = line.tail[0..line.tail_len];
        if (line.entries) |entries| {
            std.debug.print("  node {d} fflags 0x{x} ...{s}: rescanned, {d} entries{s}\n", .{ line.node, line.fflags, tail, entries, if (line.truncated) ", cut at the budget" else "" });
        } else {
            std.debug.print("  node {d} fflags 0x{x} ...{s}\n", .{ line.node, line.fflags, tail });
        }
    }
    std.debug.print("kqueue: {d} registration(s):\n", .{k.registrations.count()});
    for (k.registrations.keys(), k.registrations.values()) |id, registration| {
        const path = if (k.tree.nodes.get(id)) |node| node.path else "(no such node)";
        std.debug.print("  node {d} fd {d} {s}\n", .{ id.raw(), registration.fd, path });
    }
    var unread: [64]std.posix.Kevent = undefined;
    const count = k.takeUnread(&unread) catch |err| {
        std.debug.print("kqueue: the queue could not be read: {t}\n", .{err});
        return;
    };
    std.debug.print("kqueue: {d} event(s) unread on the queue, {d} read and not yet handled\n", .{ count, k.delivery_len - k.delivery_at });
    for (unread[0..count]) |event| std.debug.print("  unread: node {d} fflags 0x{x}\n", .{ event.udata, event.fflags });
}

/// Prints what `w` holds beside a stalled wait (`Pace.stalled`): its counts,
/// and on FSEvents each stream's state, where whether the system finished
/// reading its log back (`HistoryDone`) and how far the stream's and the
/// system's event ids are apart tell a stream fseventsd stopped serving
/// from one it never started, and what the system said last: the records on
/// FSEvents, the events on kqueue.
pub fn describeWatcher(label: []const u8, w: *lookout.Watcher) void {
    const s = w.stats();
    std.debug.print("{s} watcher ({t}): {d} watch(es), {d} registration(s), {d} held, {d} overflow notice(s)\n", .{ label, w.backend(), s.watches, s.registrations, s.held, s.overflows });
    if (comptime @hasField(@TypeOf(w.impl), "kqueue")) {
        if (w.impl == .kqueue) describeKqueue(&w.impl.kqueue);
    }
    if (comptime @hasField(@TypeOf(w.impl), "fsevents")) {
        if (w.impl == .fsevents) {
            const f = &w.impl.fsevents;
            const cs = f.core_services;
            for (f.streams.values()) |stream| {
                std.debug.print("  stream {s}: history {s}, reported through event {d}, the stream's latest event {d}, the system's {d}\n", .{
                    stream.root,
                    if (stream.replayed == null) "still being read back" else "read back",
                    stream.cursor,
                    cs.FSEventStreamGetLatestEventId(stream.ref),
                    cs.FSEventsGetCurrentEventId(),
                });
            }
            const Log = @TypeOf(f.log);
            const first = f.log.next -| Log.size;
            std.debug.print("fsevents: the last {d} record(s) read:\n", .{f.log.next - first});
            for (first..f.log.next) |i| {
                const line = &f.log.lines[i % Log.size];
                std.debug.print("  watch {d} event {d} flags 0x{x} ...{s}\n", .{ line.watch.raw(), line.event, line.flags, line.tail[0..line.tail_len] });
            }
        }
    }
}

/// `found`, or the failure of the wait that looked for it (`missed`).
pub fn seen(w: *const lookout.Watcher, found: bool) Missed!void {
    if (!found) return missed(w);
}

/// `seen`, for an event naming the entry `name` of `dir`: a wait that
/// ended without it also says whether a listing of `dir` shows the entry
/// now. Shown, the watcher did not report what the system holds; not
/// shown, the system had not made it visible by the time the backend's
/// bound (`Pace`) said the watcher was past it.
pub fn seenIn(w: *const lookout.Watcher, found: bool, dir: Io.Dir, name: []const u8) Missed!void {
    if (found) return;
    const shown: []const u8 = if (listed(dir, name)) |is| (if (is) "shows" else "does not show") else |_| "could not be read for";
    std.debug.print("{t}: a listing of the directory now {s} {s}, with {d} registration(s)\n", .{ w.backend(), shown, name, w.stats().registrations });
    return missed(w);
}

/// Prints what a look of its own finds in the directory `path`: each entry
/// a listing through a handle opened now names, and what a stat of it by
/// name says. Beside a miss it tells the watcher's side from the system's:
/// an entry the fresh listing names and stats, the watcher did not report;
/// one it does not name, or names and cannot stat, the system was not
/// showing when the watcher looked either.
pub fn describe(w: *const lookout.Watcher, path: []const u8) void {
    const io = std.testing.io;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        std.debug.print("{t}: {s} could not be opened for a fresh listing: {t}\n", .{ w.backend(), path, err });
        return;
    };
    defer dir.close(io);
    std.debug.print("{t}: a fresh listing of {s}:\n", .{ w.backend(), path });
    var it = dir.iterate();
    var names: usize = 0;
    while (it.next(io) catch |err| {
        std.debug.print("  the listing failed after {d} entries: {t}\n", .{ names, err });
        return;
    }) |entry| {
        names += 1;
        if (dir.statFile(io, entry.name, .{ .follow_symlinks = false })) |stat| {
            std.debug.print("  {s}: {t}\n", .{ entry.name, stat.kind });
        } else |err| {
            std.debug.print("  {s}: listed, and its stat by name fails: {t}\n", .{ entry.name, err });
        }
    }
    std.debug.print("  {d} entries\n", .{names});
}

fn listed(dir: Io.Dir, name: []const u8) !bool {
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

/// `Watcher.add`, whose `WatchLimitReached` on FSEvents asks the system
/// first: fseventsd refusing a control watcher's stream as well is
/// `FsEventsRefused`, the machine's red, not the watcher's.
pub fn add(w: *lookout.Watcher, io: Io, path: []const u8, options: lookout.Watcher.AddOptions) (lookout.Watcher.AddError || Missed)!lookout.WatchId {
    return w.add(io, path, options) catch |err| switch (err) {
        error.WatchLimitReached => if (w.backend() == .fsevents and controlRefused(io)) refused() else err,
        else => err,
    };
}

/// Makes what the system refused `w` in passing due now, and not when its
/// time comes: the next `poll` asks again.
pub fn hurry(w: *lookout.Watcher) void {
    w.again = ms(0);
}

fn refused() Missed {
    std.debug.print("the system's FSEvents refused a new stream (fseventsd unavailable, restarting or at its client limit): a control watcher's own stream would not start\n", .{});
    return error.FsEventsRefused;
}

/// Whether the system's FSEvents refuses a stream of a control watcher's own,
/// on a directory of its own.
fn controlRefused(io: Io) bool {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.realPathFileAlloc(io, ".", gpa) catch return false;
    defer gpa.free(root);
    var watcher: lookout.Watcher = lookout.Watcher.init(gpa, io, .{ .backend = .fsevents }) catch return false;
    defer watcher.deinit(io);
    _ = watcher.add(io, root, .{}) catch |err| return err == error.WatchLimitReached;
    return false;
}

/// Every backend this target was built with. A suite that runs whole
/// against each of them makes the package's central claim checkable: a
/// program written against `lookout.Watcher` sees the same events whichever
/// mechanism is underneath.
pub const backends: []const lookout.Backend = all: {
    const values = std.enums.values(lookout.Backend);
    var list: [values.len]lookout.Backend = undefined;
    var len: usize = 0;
    for (values) |backend| {
        if (backend == .auto or !lookout.supported(backend)) continue;
        list[len] = backend;
        len += 1;
    }
    const final = list[0..len].*;
    break :all &final;
};

/// A watcher of `backend` on a directory of its own, for a wait to watch.
const Watched = struct {
    watcher: lookout.Watcher,
    tmp: std.testing.TmpDir,

    fn init(backend: lookout.Backend) !Watched {
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = backend });
        errdefer watcher.deinit(io);
        _ = try add(&watcher, io, root, .{});
        return .{ .watcher = watcher, .tmp = tmp };
    }

    fn deinit(w: *Watched) void {
        w.watcher.deinit(std.testing.io);
        w.tmp.cleanup();
    }
};

test "a wait whose control sentinel is never reported fails by name at its bound, and does not hold the run" {
    const io = std.testing.io;
    for (backends) |backend| {
        if (backend == .poll) continue;
        var watched: Watched = try .init(backend);
        defer watched.deinit();
        var pace: Pace = try .start(&watched.watcher);
        defer pace.end();
        pace.bounds.sentinel = 200;
        // The control watches nothing now: no sentinel of its is reported.
        _ = try pace.running();
        pace.how.control.?.watcher.remove(io, pace.how.control.?.watch);
        const ended = while (pace.running()) |going| {
            if (!going) break error.TestUnexpectedResult;
            _ = try pace.poll(io, ms(20));
        } else |err| err;
        try expect.equal(if (backend == .fsevents) error.FsEventsBackedUp else error.ControlNotDelivered, ended);
    }
}

test "a wait whose watched watcher is never quiet fails by name at its bound, and does not hold the run" {
    const io = std.testing.io;
    for (backends) |backend| {
        var watched: Watched = try .init(backend);
        defer watched.deinit();
        var pace: Pace = try .start(&watched.watcher);
        defer pace.end();
        pace.bounds.wait = 500;
        var round: u32 = 0;
        const ended = while (pace.running()) |going| : (round += 1) {
            if (!going) break error.TestUnexpectedResult;
            // A change in every round: the watched watcher is never quiet.
            var name: [16]u8 = undefined;
            try watched.tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "busy-{d}", .{round}), .data = "" });
            _ = try pace.poll(io, ms(20));
        } else |err| err;
        try expect.equal(error.NeverQuiet, ended);
    }
}

test "a wait for a change ends when the change is reported" {
    const io = std.testing.io;
    for (backends) |backend| {
        var watched: Watched = try .init(backend);
        defer watched.deinit();
        try drain(&watched.watcher, io);
        try watched.tmp.dir.writeFile(io, .{ .sub_path = "awaited", .data = "" });
        var have = false;
        var pace: Pace = try .start(&watched.watcher);
        defer pace.end();
        while (try pace.until(have)) {
            for (try pace.poll(io, ms(20))) |event| {
                if (std.mem.eql(u8, std.Io.Dir.path.basename(event.path), "awaited")) have = true;
            }
        }
        try seen(&watched.watcher, have);
        // On FSEvents the change alone ended it: no control stream was started.
        if (backend == .fsevents) try std.testing.expect(pace.how.control == null);
    }
}

test "a wait for a change that is never reported fails on FSEvents as backed up at its bound, and does not hold the run" {
    const io = std.testing.io;
    for (backends) |backend| {
        if (backend != .fsevents) continue;
        var watched: Watched = try .init(backend);
        defer watched.deinit();
        var pace: Pace = try .start(&watched.watcher);
        defer pace.end();
        pace.bounds.change = 300;
        // Nothing is changed: what the wait waits for never comes.
        const ended = while (pace.until(false)) |going| {
            if (!going) break error.TestUnexpectedResult;
            _ = try pace.poll(io, ms(20));
        } else |err| err;
        try expect.equal(error.FsEventsBackedUp, ended);
    }
}
