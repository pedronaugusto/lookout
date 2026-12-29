//! Which volumes are mounted where, and the kernel's word that it changed.
//!
//! A stream on one device is told nothing of a volume mounted below its root,
//! nor of its own volume being ejected. The kernel says of every mount and
//! unmount on the machine that there was one (`EVFILT_FS`), and not which: the
//! mount table says that.
//!
//! The kernel is asked to say so before the table is first read, so no mount
//! falls between the two. The table is read as the kernel has it in memory
//! (`MNT_NOWAIT`): no volume is asked, so one on a server that has gone holds
//! nothing up, and none is kept from being ejected.
//!
//! A volume can take the place of another with its path and its number both,
//! which leaves the table as it was. So each unmount has the table read at once,
//! on the delivery queue, and a mount found missing is gone from then on.

const std = @import("std");
const reactor = @import("reactor");
const aegis = @import("aegis");
const filesystem = @import("../../filesystem.zig");
const path_cmp = @import("../../path.zig");
const Allocator = std.mem.Allocator;
const dispatch = std.c.dispatch;
const Row = filesystem.mount.Stat;
const Mounts = @This();

shared: *Shared,
source: dispatch.source_t,

/// One volume at one place.
pub const Mount = struct {
    /// The file system's number, whose first half is its device's.
    id: [2]i32,
    /// Owned.
    path: []u8,
    /// The turn it was found at, 0 where it was there from the first.
    came: u64,
    /// The turn it was found missing at.
    gone: ?u64 = null,

    fn is(m: *const Mount, row: *const Row) bool {
        return std.meta.eql(m.id, row.fsid) and std.mem.eql(u8, m.path, placeOf(row));
    }
};

const Table = struct {
    /// Only the polling thread says what is in it: a notice marks one as gone.
    mounts: std.ArrayList(Mount) = .empty,
    /// Counts what was found, to say what was before what.
    turn: u64 = 0,
    /// Whether the kernel said something since `take`.
    changed: bool = false,
};

/// What the delivery queue and the polling thread share.
const Shared = struct {
    /// The kernel queue that holds the one filter.
    kq: std.c.fd_t,
    wake: *reactor.Wake,
    table: aegis.Guarded(Table),
    /// What a notice reads the table into, on the delivery queue alone: it may
    /// not allocate. A table that fills it is not all there, and says of nothing
    /// that it is missing; `refresh` finds that later.
    rows: [128]Row,
    canceled: dispatch.semaphore_t,
};

/// The kernel's words for a volume that came and one that went, `VQ_MOUNT` and
/// `VQ_UNMOUNT`. It has others, of a disk that fills up and of a server.
const vq_mount: u32 = 0x8;
const vq_unmount: u32 = 0x10;

pub const InitError = error{ OutOfMemory, ProcessFdQuotaExceeded, SystemResources, Unexpected };

/// Has the kernel say so on `queue` from here on, and then reads the table.
/// `wake` is set at every notice, and has to outlive this.
pub fn init(gpa: Allocator, queue: dispatch.queue_t, wake: *reactor.Wake) InitError!Mounts {
    const shared = try gpa.create(Shared);
    errdefer gpa.destroy(shared);
    const kq = std.c.kqueue();
    if (kq == -1) return switch (std.c.errno(kq)) {
        .MFILE, .NFILE => error.ProcessFdQuotaExceeded,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
    shared.* = .{
        .kq = kq,
        .wake = wake,
        .table = .init(.{}),
        .rows = undefined,
        .canceled = dispatch.semaphore_create(0) orelse {
            _ = std.c.close(kq);
            return error.SystemResources;
        },
    };
    errdefer dispatch.release(shared.canceled.as_object());
    const source = source: {
        errdefer _ = std.c.close(kq);
        const filter = [1]std.c.Kevent{.{ .ident = 0, .filter = std.c.EVFILT.FS, .flags = std.c.EV.ADD | std.c.EV.CLEAR, .fflags = 0, .data = 0, .udata = 0 }};
        var none: [0]std.c.Kevent = .{};
        if (std.c.kevent(kq, &filter, 1, &none, 0, null) == -1) return error.Unexpected;
        break :source dispatch.source_create(dispatch.SOURCE_TYPE_READ, @intCast(kq), .none, queue) orelse return error.SystemResources;
    };
    // The descriptor is the source's from here on: `canceled` closes it.
    source.as_object().set_context(shared);
    source.set_event_handler(noticed);
    source.set_cancel_handler(canceled);
    source.as_object().@"resume"();
    var mounts: Mounts = .{ .shared = shared, .source = source };
    errdefer mounts.stop();
    try mounts.refresh(gpa);
    var held = shared.table.acquire();
    defer held.deinit();
    for (held.value().mounts.items) |*mount| mount.came = 0;
    return mounts;
}

/// No notice is under way once this returns.
pub fn deinit(m: *Mounts, gpa: Allocator) void {
    m.stop();
    // Nothing contends for the table now.
    {
        var held = m.shared.table.acquire();
        defer held.deinit();
        for (held.value().mounts.items) |mount| gpa.free(mount.path);
        held.value().mounts.deinit(gpa);
    }
    dispatch.release(m.shared.canceled.as_object());
    gpa.destroy(m.shared);
    m.* = undefined;
}

fn stop(m: *Mounts) void {
    m.source.cancel();
    _ = m.shared.canceled.wait(.FOREVER);
    dispatch.release(m.source.as_object());
}

/// The last thing the source does. Until then it may look at the descriptor.
fn canceled(context: ?*anyopaque) callconv(.c) void {
    // the source's context is the `Shared` that `init` gave it, alive until `stop` has waited for this
    const shared: *Shared = @ptrCast(@alignCast(context.?));
    _ = std.c.close(shared.kq);
    _ = shared.canceled.signal();
}

/// What the queue runs when the kernel has said something.
fn noticed(context: ?*anyopaque) callconv(.c) void {
    // the source's context is the `Shared` that `init` gave it, alive until `stop` has waited for `canceled`
    const shared: *Shared = @ptrCast(@alignCast(context.?));
    var events: [4]std.c.Kevent = undefined;
    const at_once: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    var said: u32 = 0;
    const count = std.c.kevent(shared.kq, &events, 0, &events, events.len, &at_once);
    if (count <= 0) return;
    for (events[0..@intCast(count)]) |event| said |= event.fflags;
    if (said & (vq_mount | vq_unmount) == 0) return;
    const rows = filesystem.mount.list(&shared.rows) orelse shared.rows[0..0];
    // Read whole, and never empty: there is always a root.
    note(shared, if (rows.len == 0 or rows.len == shared.rows.len) null else rows);
}

/// Marks what is not in `rows` as gone, and says that something changed.
fn note(shared: *Shared, rows: ?[]const Row) void {
    {
        var held = shared.table.acquire();
        defer held.deinit();
        const table = held.value();
        table.changed = true;
        if (rows) |now| markGone(table, now);
    }
    // After the lock: it is a system call.
    shared.wake.signal();
}

fn markGone(table: *Table, rows: []const Row) void {
    table.turn += 1;
    for (table.mounts.items) |*mount| {
        if (mount.gone != null) continue;
        for (rows) |*row| {
            if (mount.is(row)) break;
        } else mount.gone = table.turn;
    }
}

fn placeOf(row: *const Row) []const u8 {
    return std.mem.sliceTo(&row.mounted_on, 0);
}

/// Whether the kernel said something since the last `take`.
pub fn take(m: *const Mounts) bool {
    var held = m.shared.table.acquire();
    defer held.deinit();
    defer held.value().changed = false;
    return held.value().changed;
}

/// Undoes a `take` that nothing came of.
pub fn giveBack(m: *const Mounts) void {
    var held = m.shared.table.acquire();
    defer held.deinit();
    held.value().changed = true;
}

/// What is found from here on is found at a later turn.
pub fn turn(m: *const Mounts) u64 {
    var held = m.shared.table.acquire();
    defer held.deinit();
    return held.value().turn;
}

/// Whether a volume of `device` is known, and not gone.
pub fn has(m: *const Mounts, device: i32) bool {
    var held = m.shared.table.acquire();
    defer held.deinit();
    for (held.value().mounts.items) |mount| if (mount.gone == null and mount.id[0] == device) return true;
    return false;
}

/// Reads the table, takes in what is new and marks what is missing. What is
/// gone is kept until `settle`. On failure nothing changed.
pub fn refresh(m: *const Mounts, gpa: Allocator) error{ OutOfMemory, Unexpected }!void {
    while (true) {
        const count = filesystem.mount.count() orelse return error.Unexpected;
        const rows = try gpa.alloc(Row, count + 4);
        defer gpa.free(rows);
        const read = filesystem.mount.list(rows) orelse return error.Unexpected;
        // Full, it may be cut short.
        if (read.len < rows.len) return m.takeIn(gpa, read);
    }
}

/// `refresh`, of a table already read.
fn takeIn(m: *const Mounts, gpa: Allocator, rows: []const Row) Allocator.Error!void {
    // What the lock is held for allocates nothing and frees nothing.
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |path| gpa.free(path);
        paths.deinit(gpa);
    }
    try paths.ensureTotalCapacity(gpa, rows.len);
    for (rows) |*row| paths.appendAssumeCapacity(try gpa.dupe(u8, placeOf(row)));
    var next: std.ArrayList(Mount) = .empty;
    defer next.deinit(gpa);
    // Nobody but this thread makes the table longer.
    try next.ensureTotalCapacity(gpa, m.len() + rows.len);

    var held = m.shared.table.acquire();
    defer held.deinit();
    const table = held.value();
    markGone(table, rows);
    next.appendSliceAssumeCapacity(table.mounts.items);
    // From the last, so that a path taken out leaves those before it.
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        for (table.mounts.items) |*mount| {
            if (mount.gone == null and mount.is(&rows[i])) break;
        } else next.appendAssumeCapacity(.{ .id = rows[i].fsid, .path = paths.swapRemove(i), .came = table.turn });
    }
    std.mem.swap(std.ArrayList(Mount), &table.mounts, &next);
}

fn len(m: *const Mounts) usize {
    var held = m.shared.table.acquire();
    defer held.deinit();
    return held.value().mounts.items.len;
}

/// What is mounted, what has gone since `settle`, and the turn it is true of.
/// The list is the caller's to free, and its paths are borrowed until `settle`.
pub fn copy(m: *const Mounts, gpa: Allocator) Allocator.Error!struct { []Mount, u64 } {
    const copied = try gpa.alloc(Mount, m.len());
    var held = m.shared.table.acquire();
    defer held.deinit();
    @memcpy(copied, held.value().mounts.items);
    return .{ copied, held.value().turn };
}

/// Forgets what was gone by `until`.
pub fn settle(m: *const Mounts, gpa: Allocator, until: u64) void {
    while (m.oneGone(until)) |path| gpa.free(path);
}

fn oneGone(m: *const Mounts, until: u64) ?[]u8 {
    var held = m.shared.table.acquire();
    defer held.deinit();
    const list = &held.value().mounts;
    for (list.items, 0..) |mount, i| if ((mount.gone orelse continue) <= until) return list.swapRemove(i).path;
    return null;
}

/// Whether the volume a root on `device` lies on, or is, went after `seen`, or
/// another one was mounted over the root.
pub fn covers(list: []const Mount, seen: u64, device: i32, root: []const u8) bool {
    for (list) |mount| {
        if (!path_cmp.within(mount.path, root)) continue;
        const own = mount.id[0] == device;
        if (mount.gone) |gone| {
            if (own and gone > seen) return true;
        } else if (!own and mount.came > seen) return true;
    }
    return false;
}

/// A row of the mount table, for the tests.
fn rowOf(id: [2]i32, path: []const u8) Row {
    var row: Row = std.mem.zeroes(Row);
    row.fsid = id;
    @memcpy(row.mounted_on[0..path.len], path);
    return row;
}

test "a volume that takes another's place, path and number, is another one" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var wake: reactor.Wake = try .init(testing.io);
    defer wake.deinit(testing.io);
    const queue = dispatch.queue_create("dev.lookout.mounts.test", null) orelse return error.SystemResources;
    defer dispatch.release(queue.as_object());
    var m: Mounts = try .init(gpa, queue, &wake);
    defer m.deinit(gpa);
    // The queue does nothing while the table is this test's own.
    dispatch.@"suspend"(queue.as_object());
    defer dispatch.@"resume"(queue.as_object());

    const root = rowOf(.{ 1, 26 }, "/");
    const disk = rowOf(.{ 7, 26 }, "/v/disk");
    const beside = rowOf(.{ 8, 26 }, "/v/disk2");
    try m.takeIn(gpa, &.{ root, disk });
    const seen = m.turn();
    try testing.expect(m.has(7) and !m.has(8));
    try testing.expect(!try lost(&m, gpa, seen, 7, "/v/disk/w"));

    // Another volume beside it is nothing to a watch on this one.
    try m.takeIn(gpa, &.{ root, disk, beside });
    try testing.expect(!try lost(&m, gpa, seen, 7, "/v/disk/w"));

    // It goes, which a notice sees, and one just like it is there by the time
    // the table is read again.
    note(m.shared, &.{ root, beside });
    try testing.expect(m.take());
    try m.takeIn(gpa, &.{ root, disk, beside });
    try testing.expect(try lost(&m, gpa, seen, 7, "/v/disk/w"));
    try testing.expect(try lost(&m, gpa, seen, 7, "/v/disk"));
    try testing.expect(!try lost(&m, gpa, seen, 8, "/v/disk2/w"));
    // For a watch taken now it is the one that is there.
    try testing.expect(!try lost(&m, gpa, m.turn(), 7, "/v/disk/w"));
    m.settle(gpa, m.turn());
    try testing.expect(m.has(7));

    // One mounted over a watched folder hides it.
    const now = m.turn();
    try m.takeIn(gpa, &.{ root, disk, beside, rowOf(.{ 9, 26 }, "/v/disk/w") });
    try testing.expect(try lost(&m, gpa, now, 7, "/v/disk/w/deep"));
    try testing.expect(!try lost(&m, gpa, now, 7, "/v/disk/other"));
}

fn lost(m: *const Mounts, gpa: Allocator, seen: u64, device: i32, root: []const u8) !bool {
    const list, _ = try m.copy(gpa);
    defer gpa.free(list);
    return covers(list, seen, device, root);
}

test "a mount table that runs out of memory is as it was" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var wake: reactor.Wake = try .init(testing.io);
    defer wake.deinit(testing.io);
    const queue = dispatch.queue_create("dev.lookout.mounts.test", null) orelse return error.SystemResources;
    defer dispatch.release(queue.as_object());
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var m = Mounts.init(failing.allocator(), queue, &wake) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer m.deinit(failing.allocator());
        try testing.expect(m.len() != 0 and fail_index != 0);
        return;
    }
}
