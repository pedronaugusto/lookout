//! The BSD backend: `kqueue` with the `EVFILT_VNODE` filter.
//!
//! `EVFILT_VNODE` watches an open descriptor, not a name, and it reports
//! that a directory changed without saying which entry changed. So this
//! backend holds one descriptor per watched file and per watched
//! directory, and answers "which entry" by re-listing the directory and
//! comparing it against `Snapshot` — the same comparison the `poll`
//! backend makes, driven by the kernel instead of by a timer.
//!
//! Two consequences follow from watching descriptors:
//!
//! * A watched tree costs one descriptor per directory, against the
//!   per-process descriptor limit.
//! * A watched file that is replaced rather than written — the
//!   write-to-temporary-and-rename an editor does — reports `renamed` or
//!   `removed` and then stops producing events, because the descriptor
//!   still refers to the old file. Watch the containing directory to
//!   follow a path rather than a file.
//!
//! A directory is read again only when the kernel says it changed. One that
//! cannot be read then is lost, and said so as `lookout.Kind.unwatched`: a
//! hole below a watch's root, and the end of the watch at it. One refused
//! only for the moment is `lookout.Kind.overflow`, and read again by `retry`.
//! The event is dealt with either way, so what is queued behind it is never
//! held up.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const reactor = @import("reactor");

const lookout = @import("../types.zig");
const Batch = @import("../Batch.zig");
const Tree = @import("../Tree.zig");
const timing = @import("../timing.zig");
const Options = @import("../options.zig").Options;
const contract = @import("../watch_contract.zig");
const AddOptions = @import("../options.zig").AddOptions;
const Refusal = lookout.Refusal;
const WatchId = lookout.WatchId;

const Kqueue = @This();

gpa: Allocator,
/// The kqueue descriptor, which is what `lookout.Watcher.fd` hands out.
kq: posix.fd_t,
tree: Tree,
/// Only registrations the kernel has accepted. Files own their descriptor
/// here; directory descriptors remain owned by Tree. A node missing from
/// this table still needs registration, even after its creation was scanned.
registrations: std.array_hash_map.Auto(Tree.NodeId, Registration),
retry_registration: bool = false,
/// What the kernel is asked of each path. See `every_note`.
interest: u32 = every_note,

/// EV_CLEAR has already removed these flags from the kernel queue.
/// Keep the delivery and its position across a reporting attempt that ran
/// out of memory, the one failure an event has that is not its path's own.
delivery: [events_per_call]posix.Kevent = undefined,
delivery_len: usize = 0,
delivery_at: usize = 0,
/// Test builds only: the last events this backend read from the kernel and
/// what each directory's listing then held, which a wait that missed an
/// event prints (testing/timeout.zig): a change the kernel never posted shows no
/// event, one it posted and the listing did not show shows its count.
log: if (builtin.is_test) Log else void = if (builtin.is_test) .{} else {},

pub const Log = struct {
    pub const size = 64;
    lines: [size]Line = undefined,
    next: usize = 0,

    pub const Line = struct {
        node: u64,
        fflags: u32,
        /// The node's listing after the rescan the event caused; null for
        /// the event itself, or where no rescan followed.
        entries: ?usize,
        truncated: bool,
        tail: [96]u8,
        tail_len: usize,
    };

    fn add(l: *Log, node: u64, fflags: u32, path: []const u8, entries: ?usize, truncated: bool) void {
        const line = &l.lines[l.next % size];
        const tail = path[path.len -| line.tail.len..];
        line.* = .{ .node = node, .fflags = fflags, .entries = entries, .truncated = truncated, .tail = undefined, .tail_len = tail.len };
        @memcpy(line.tail[0..tail.len], tail);
        l.next += 1;
    }
};

const Registration = struct {
    fd: posix.fd_t,
    owns_file: bool,
};

/// Everything `EVFILT_VNODE` can report. lookout asks for all of it and
/// decides what to do with each bit when it arrives, but for changes of
/// metadata that nobody chose: `Options.kinds`. A write is asked for whatever
/// was chosen, being how a directory says that its entries changed and an
/// ignore file that the rules did.
const every_note: u32 = std.c.NOTE.DELETE | std.c.NOTE.WRITE | std.c.NOTE.EXTEND |
    std.c.NOTE.ATTRIB | std.c.NOTE.LINK | std.c.NOTE.RENAME | std.c.NOTE.REVOKE;

/// How many events one `kevent` call collects. A larger batch costs a
/// larger stack frame; the kernel keeps whatever does not fit.
const events_per_call = 64;

/// `O_EVTONLY` on Darwin opens a descriptor that does not count as a
/// reference for unmounting, which is what a watcher wants. The other BSDs
/// have no equivalent. The descriptor is never read, and is opened without
/// waiting: a named pipe would have the open wait for a writer.
const file_open_flags: posix.O = switch (builtin.target.os.tag) {
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => .{
        .ACCMODE = .RDONLY,
        .EVTONLY = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    },
    else => .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true },
};

/// Creates the kernel queue.
pub fn init(gpa: Allocator, _: Io, options: Options) contract.InitError!Kqueue {
    const rc = std.c.kqueue();
    if (rc < 0) return switch (posix.errno(rc)) {
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
    var k: Kqueue = .{
        .gpa = gpa,
        .kq = rc,
        .tree = .init(gpa, options.max_dir_entries, true),
        .registrations = .empty,
        .interest = if (options.kinds.attributes) every_note else every_note & ~@as(u32, std.c.NOTE.ATTRIB),
    };
    // A file's descriptor is this backend's, and goes with its node.
    k.tree.keeps_dropped = true;
    k.tree.opened = registerOpened;
    return k;
}

/// Closes the kernel queue and every watched descriptor.
pub fn deinit(k: *Kqueue, io: Io) void {
    for (k.registrations.values()) |registration| {
        if (registration.owns_file) _ = std.c.close(registration.fd);
    }
    k.registrations.deinit(k.gpa);
    k.tree.deinit(io);
    // Through `io`: a reactor runtime keeps what it knows of a descriptor
    // it has waited on until it is told the descriptor is gone.
    const queue: Io.File = .{ .handle = k.kq, .flags = .{ .nonblocking = true } };
    queue.close(io);
    k.* = undefined;
}

/// The kqueue descriptor. Readable exactly when `lookout.Watcher.poll` has
/// something to report.
pub fn fd(k: *const Kqueue) ?posix.fd_t {
    return k.kq;
}

/// Test builds only: takes what the queue holds unread into `out`, for a
/// wait that missed an event to print beside `log` and the registrations.
/// How many it took.
pub fn takeUnread(k: *Kqueue, out: []posix.Kevent) error{Unexpected}!usize {
    if (!builtin.is_test) @compileError("takeUnread is the tests'");
    const empty: [0]posix.Kevent = .{};
    const now: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    const count = std.c.kevent(k.kq, &empty, 0, out.ptr, @intCast(out.len), &now);
    if (count < 0) return error.Unexpected;
    return @intCast(count);
}

/// How many paths the kernel queue has accepted. Nodes awaiting a retry
/// are not registrations yet. See `lookout.Watcher.Stats`.
pub fn registrationCount(k: *const Kqueue) usize {
    return k.registrations.count();
}

/// Registers `abs_path`, a copy of which the backend keeps.
pub fn add(
    k: *Kqueue,
    io: Io,
    id: WatchId,
    abs_path: []const u8,
    options: AddOptions,
    batch: *Batch,
) contract.AddError!void {
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(k.gpa);
    // A watch the kernel only half accepted is worse than none: it would
    // report a fraction of a tree and look like a quiet one.
    errdefer k.remove(io, id);

    try k.tree.addWatch(io, id, abs_path, options, &added, batch);
    try k.register(io, added.items, batch);
}

/// Stops watching `id` and closes its descriptors.
pub fn remove(k: *Kqueue, io: Io, id: WatchId) void {
    k.tree.removeWatch(io, id);
    k.closeOrphanedRegistrations();
}

/// Reconciles descriptors with a live watch's new filter.
pub fn refilter(k: *Kqueue, io: Io, id: WatchId, filter: lookout.Filter, batch: *Batch) contract.RefilterError!void {
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(k.gpa);
    defer k.closeOrphanedRegistrations();
    try k.tree.refilter(io, id, filter, &added, batch);
    try k.register(io, added.items, batch);
}

/// Waits on the kernel queue until it reports something `batch` did not
/// already hold, `wakeup` is set, or `timeout` runs out.
pub fn wait(k: *Kqueue, io: Io, batch: *Batch, wakeup: *reactor.Wake, timeout: Io.Timeout) contract.PollError!void {
    // `kevent` takes the events off the queue, so once it has returned,
    // what it returned is recorded before anything stops: see
    // `Watcher.poll`. Only the wait for the queue to be readable, which
    // takes nothing, can be canceled: `timing.ready`.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const before = batch.revision;
    if (k.retry_registration) try k.retryRegistrations(io, batch);
    const until = timeout.toDeadline(io);
    var patience: timing.Patience = .{};

    while (true) {
        const read = k.delivery_len != 0;
        try k.drain(io, batch);
        if (batch.revision != before) return;
        if (read and try patience.over(io, wakeup, until, protection)) return;
        const member = try timing.ready(io, &.{ .{ .readable = k.kq }, .{ .wake = wakeup } }, until, protection) orelse return;
        if (member == 1) return;

        // Readable: the events are there, so this call does not wait.
        const empty: [0]posix.Kevent = .{};
        const now: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        const count = std.c.kevent(k.kq, &empty, 0, &k.delivery, k.delivery.len, &now);
        if (count < 0) switch (posix.errno(count)) {
            .INTR => continue,
            else => return error.Unexpected,
        };
        k.delivery_len = @intCast(count);
        k.delivery_at = 0;
    }
}

/// Whether a look was refused in passing, and is to be made again: `retry`.
pub fn owes(k: *const Kqueue) bool {
    return k.tree.postponed.count() != 0;
}

/// Looks again at what the system would not have looked at before. What
/// changed there meanwhile is found by comparing listings, as at any event.
pub fn retry(k: *Kqueue, io: Io, batch: *Batch) contract.PollError!void {
    // Copied first: each look can put off, or drop, what is in the table.
    const ids = try k.gpa.dupe(Tree.NodeId, k.tree.postponed.keys());
    defer k.gpa.free(ids);
    for (ids) |id| {
        if (!try k.registered(io, id, batch)) continue;
        switch ((k.tree.nodes.get(id) orelse continue).role) {
            .directory => try k.rescan(io, id, batch),
            .file => try k.tree.rescanFile(io, id, batch),
        }
    }
    k.closeOrphanedRegistrations();
}

/// Reports every event of the delivery, in order.
///
/// An event stays at the head until it is dealt with, and the ones behind
/// it, any watch's, wait. So `handle` fails for memory alone: a path the
/// system will not have read is told as that path's loss.
fn drain(k: *Kqueue, io: Io, batch: *Batch) Tree.ScanError!void {
    while (k.delivery_at < k.delivery_len) : (k.delivery_at += 1) {
        try k.handle(io, k.delivery[k.delivery_at], batch);
    }
    k.delivery_len = 0;
    k.delivery_at = 0;
}

/// Turns one kernel event into lookout events.
fn handle(k: *Kqueue, io: Io, event: posix.Kevent, batch: *Batch) Tree.ScanError!void {
    // A C/OS boundary: `udata` is the node id given at registration.
    const node_id: Tree.NodeId = .fromRaw(event.udata);
    const node = k.tree.nodes.get(node_id) orelse {
        if (builtin.is_test) k.log.add(event.udata, event.fflags, "(no such node)", null, false);
        return;
    };
    var flags = event.fflags;
    if (builtin.is_test) k.log.add(event.udata, flags, node.path, null, false);

    // The path is copied first: reporting the disappearance of a node is
    // also what frees it.
    const path = try k.gpa.dupe(u8, node.path);
    defer k.gpa.free(path);
    const watch = node.watch;
    const target: lookout.Target = switch (node.role) {
        .directory => .directory,
        .file => .file,
    };

    // A file goes by every name it has, and the kernel says so to whoever
    // holds it when any one of them is taken away or changed.
    const unnamed = std.c.NOTE.DELETE | std.c.NOTE.RENAME;
    if (node.role == .file and flags & unnamed != 0 and flags & std.c.NOTE.REVOKE == 0 and try k.leadsTo(io, node_id, path))
        flags = (flags & ~@as(u32, unnamed)) | std.c.NOTE.LINK;

    const gone: ?lookout.Kind = gone: {
        if (flags & (std.c.NOTE.DELETE | std.c.NOTE.REVOKE) != 0) break :gone .removed;
        if (flags & std.c.NOTE.RENAME != 0) break :gone .renamed;
        break :gone null;
    };
    // An ignore file written, replaced or removed is a change to the rules, and
    // so is a directory that goes from its name.
    k.tree.noticeEvent(watch, path, if (gone == null) .contents else .name);
    if (gone) |kind| {
        // A directory the filter leaves out is registered all the same, for
        // what it wants below it.
        if (try k.tree.excluded(io, watch, path)) {
            try batch.leaveOut(k.gpa, io, watch, path, kind);
        } else try batch.push(k.gpa, io, watch, path, kind, target);
        k.tree.removeSubtree(io, watch, path);
        k.closeOrphanedRegistrations();
        return;
    }

    switch (node.role) {
        .directory => {
            if (flags & (std.c.NOTE.WRITE | std.c.NOTE.EXTEND) != 0) {
                try k.rescan(io, node_id, batch);
                if (builtin.is_test) if (k.tree.nodes.get(node_id)) |scanned| {
                    k.log.add(event.udata, flags, scanned.path, scanned.snapshot.entries.count(), scanned.snapshot.truncated);
                };
                // Gone, or lost, which the scan has said: nothing else the
                // event holds is news of it.
                if (!k.tree.nodes.contains(node_id)) return;
            }
            // NOTE_LINK on a directory only says its subdirectory count
            // moved, which the listing already reports as a creation or a
            // removal, so only a real metadata change is an event here.
            if (flags & std.c.NOTE.ATTRIB != 0 and !try k.tree.excluded(io, watch, path)) {
                try batch.push(k.gpa, io, watch, path, .attributes, target);
            }
        },
        .file => {
            if (flags & (std.c.NOTE.WRITE | std.c.NOTE.EXTEND) != 0) {
                try batch.push(k.gpa, io, watch, path, .modified, target);
            }
            if (flags & (std.c.NOTE.ATTRIB | std.c.NOTE.LINK) != 0) {
                try batch.push(k.gpa, io, watch, path, .attributes, target);
            }
        },
    }
}

/// Whether `path` still names the file registered for the node `id`. The
/// descriptor keeps the file, so no other can have its number.
fn leadsTo(k: *Kqueue, io: Io, id: Tree.NodeId, path: []const u8) Io.Cancelable!bool {
    const registration = k.registrations.get(id) orelse return k.astray(id, "nothing registered", .{});
    const file: Io.File = .{ .handle = registration.fd, .flags = .{ .nonblocking = false } };
    const held = file.stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return k.astray(id, "the file held: {t}", .{err}),
    };
    const named = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return k.astray(id, "the path: {t}", .{err}),
    };
    if (held.inode == named.inode) return true;
    return k.astray(id, "file {d} held, the path names {d}", .{ held.inode, named.inode });
}

/// `leadsTo`'s no, with its reason in the tests' log.
fn astray(k: *Kqueue, id: Tree.NodeId, comptime reason: []const u8, args: anytype) bool {
    if (builtin.is_test) {
        var line: [96]u8 = undefined;
        k.log.add(id.raw(), 0, std.mem.print(&line, reason, args) catch reason, null, false);
    }
    return false;
}

/// Lists the directory node `id` again, reports what changed in it, and
/// registers what is new.
fn rescan(k: *Kqueue, io: Io, id: Tree.NodeId, batch: *Batch) Tree.ScanError!void {
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(k.gpa);
    {
        defer k.closeOrphanedRegistrations();
        try k.tree.rescanDirectory(io, id, batch, &added);
    }
    k.register(io, added.items, batch) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Only a root is refused with an error, and a scan finds none.
        // `register` has already said which paths it could not take.
        else => {},
    };
}

/// Registers the directory `id`, which is open and not listed yet: an entry
/// made as it is listed is then either in the listing or an event. One the
/// kernel refuses is left to `register`, which says so.
fn registerOpened(t: *Tree, id: Tree.NodeId) Allocator.Error!void {
    const k: *Kqueue = @alignCast(@fieldParentPtr("tree", t)); // safe: only a backend's own tree is given this function
    const target = t.nodes.get(id).?.dir.borrow().handle;
    try k.registrations.ensureUnusedCapacity(k.gpa, 1);
    if (k.attach(id, target) == .SUCCESS)
        k.registrations.putAssumeCapacity(id, .{ .fd = target, .owns_file = false });
}

/// Asks the kernel to report on the descriptor `target` as the node `id`.
fn attach(k: *const Kqueue, id: Tree.NodeId, target: posix.fd_t) posix.E {
    const change: posix.Kevent = .{
        .ident = @intCast(target),
        .filter = std.c.EVFILT.VNODE,
        // EV_CLEAR: report the flags accumulated since the last read
        // and then reset them, so a quiet file does not keep waking us.
        .flags = std.c.EV.ADD | std.c.EV.CLEAR,
        .fflags = k.interest,
        .data = 0,
        // A C/OS boundary: the kernel hands this back with the event.
        .udata = id.raw(),
    };
    return posix.errno(std.c.kevent(k.kq, (&change)[0..1], 1, undefined, 0, null));
}

/// Tells the kernel about newly created nodes, but for the directories it was
/// told of as they were opened.
///
/// One the system refuses is reported as `lookout.Kind.unwatched` and
/// dropped, and the rest are registered. Refusing the path the caller named
/// is an error instead.
fn register(k: *Kqueue, io: Io, ids: []const Tree.NodeId, batch: *Batch) contract.AddError!void {
    errdefer k.retry_registration = true;
    for (ids) |id| {
        if (k.registrations.contains(id)) continue;
        const node = k.tree.nodes.get(id) orelse continue;
        // Read now: a failure below can drop the node.
        const role = node.role;
        // Reserve the ownership handoff before asking the kernel.
        try k.registrations.ensureUnusedCapacity(k.gpa, 1);
        const target: posix.fd_t = switch (role) {
            .directory => node.dir.borrow().handle,
            .file => file: {
                const opened = posix.openat(posix.AT.FDCWD, node.path, file_open_flags, 0) catch |err| {
                    // Failing to watch the path the caller named is an
                    // error. Failing to watch a file that merely happens
                    // to sit inside a watched directory is not: the
                    // directory still reports it appearing, disappearing
                    // and being renamed, and this is the path a process
                    // near its descriptor limit takes. It is told of the
                    // file, once, and the file is tried again when a scan
                    // of the directory finds it changed.
                    if (std.mem.eql(u8, node.path, k.tree.watchRoot(node.watch)))
                        return translateOpen(err);
                    // Gone since it was listed is no loss: its going is an
                    // event of the directory.
                    if (err != error.FileNotFound and err != error.NotDir)
                        try batch.trouble(k.gpa, io, node.watch, node.path, .of(err), .file);
                    k.tree.removeSubtree(io, node.watch, node.path);
                    continue;
                };
                break :file opened;
            },
        };
        var installed = false;
        defer if (role == .file and !installed) {
            _ = std.c.close(target);
        };
        const refused = k.attach(id, target);
        if (refused != .SUCCESS) {
            if (refused == .NOENT or refused == .BADF) continue;
            if (std.mem.eql(u8, node.path, k.tree.watchRoot(node.watch)))
                return if (refused == .NOMEM) error.WatchLimitReached else error.Unexpected;
            const why: Refusal = if (refused == .NOMEM) .resources else .{ .system = @backingInt(refused) };
            try batch.trouble(k.gpa, io, node.watch, node.path, why, if (role == .directory) .directory else .file);
            k.tree.removeSubtree(io, node.watch, node.path);
            continue;
        }
        k.registrations.putAssumeCapacity(id, .{ .fd = target, .owns_file = role == .file });
        installed = true;
        // Refused as it was opened, and listed since: what was made in
        // between is found by listing it again.
        if (role == .directory) try k.tree.postpone(io, id, batch);
    }
}

/// Reconciles an interrupted registration pass without depending on the
/// caller's temporary list of newly created nodes. Only failures need
/// this full traversal; ordinary waits still do work per kernel event.
fn retryRegistrations(k: *Kqueue, io: Io, batch: *Batch) Tree.ScanError!void {
    k.closeOrphanedRegistrations();
    // Copied first: a node refused is dropped, and the table moves another
    // into its place.
    const ids = try k.gpa.dupe(Tree.NodeId, k.tree.nodes.keys());
    defer k.gpa.free(ids);
    for (ids) |id| _ = try k.registered(io, id, batch);
    k.closeOrphanedRegistrations();
    k.retry_registration = false;
}

/// Registers the node `id` if it is not, and answers whether it is now. A
/// watch's root refused is told of that watch, and no reason to keep the
/// others from being waited on.
fn registered(k: *Kqueue, io: Io, id: Tree.NodeId, batch: *Batch) Tree.ScanError!bool {
    const pass_owed = k.retry_registration;
    k.register(io, &.{id}, batch) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // What the kernel being out of memory is called on this backend.
            error.WatchLimitReached => try k.tree.postpone(io, id, batch),
            else => |refused| try k.tree.refused(io, id, refused, batch),
        }
        // Told: the pass over every node is for what was not.
        k.retry_registration = pass_owed;
    };
    return k.registrations.contains(id);
}

/// Closes the file descriptors of nodes the tree no longer holds. Closing
/// a descriptor is also what removes its registration from the queue, so
/// there is nothing else to undo.
///
/// The tree says which nodes went, so this costs what went rather than
/// a pass over every registration after every event; only when it could
/// not keep that list are all of them compared with the tree.
fn closeOrphanedRegistrations(k: *Kqueue) void {
    defer k.tree.clearDropped();
    const dropped = k.tree.takeDropped() orelse {
        var i: usize = 0;
        while (i < k.registrations.count()) {
            if (k.tree.nodes.contains(k.registrations.keys()[i])) {
                i += 1;
            } else {
                k.release(i);
            }
        }
        return;
    };
    for (dropped) |id| {
        const at = k.registrations.getIndex(id) orelse continue;
        k.release(at);
    }
}

fn release(k: *Kqueue, at: usize) void {
    const registration = k.registrations.values()[at];
    if (registration.owns_file) _ = std.c.close(registration.fd);
    k.registrations.swapRemoveAt(at);
}

/// Maps the POSIX open errors onto the error set `lookout.Watcher.add`
/// publishes, which is the same on every backend.
fn translateOpen(err: posix.OpenError) contract.AddError {
    return switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.NotDir => error.NotDir,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.SymLinkLoop => error.SymLinkLoop,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.NoDevice => error.NoDevice,
        else => error.Unexpected,
    };
}

test "allocation failure during delivery retains unread kqueue flags" {
    const io = std.testing.io;
    const testing = std.testing;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "first", .data = "x" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "last", .data = "x" });
        const first = try tmp.dir.realPathFileAlloc(testing.io, "first", testing.allocator);
        defer testing.allocator.free(first);
        const last = try tmp.dir.realPathFileAlloc(testing.io, "last", testing.allocator);
        defer testing.allocator.free(last);
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var k = try Kqueue.init(failing.allocator(), io, .{});
        defer k.deinit(io);
        var wakeup: reactor.Wake = try .init(io);
        defer wakeup.deinit(io);
        var batch = Batch.init(.{});
        defer batch.deinit(failing.allocator());
        try k.add(io, .fromRaw(0), first, .{}, &batch);
        try k.add(io, .fromRaw(1), last, .{}, &batch);
        try k.wait(io, &batch, &wakeup, timing.within(0));
        batch.reset(failing.allocator());
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "first", .data = "changed" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "last", .data = "changed" });
        failing.fail_index = failing.alloc_index + fail_index;
        const answer = k.wait(io, &batch, &wakeup, timing.within(0));
        failing.fail_index = std.math.maxInt(usize);
        if (answer) |_| break else |err| try expect.equal(error.OutOfMemory, err);
        try k.wait(io, &batch, &wakeup, timing.within(0));
        var saw_first = false;
        var saw_last = false;
        for (batch.events.items) |event| {
            if (std.mem.eql(u8, event.path, first)) saw_first = true;
            if (std.mem.eql(u8, event.path, last)) saw_last = true;
        }
        try testing.expect(saw_first and saw_last);
    }
    try testing.expect(fail_index > 0);
}

test "a failed kqueue registration is retried before waiting again" {
    const io = std.testing.io;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var k = try Kqueue.init(failing.allocator(), io, .{});
    defer k.deinit(io);
    var wakeup: reactor.Wake = try .init(io);
    defer wakeup.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(failing.allocator());
    try k.add(io, .fromRaw(0), root, .{ .recursive = true }, &batch);
    const parent = k.tree.nodes.keys()[0];
    try tmp.dir.createDirPath(testing.io, "child");
    for (0..40) |i| {
        var name: [64]u8 = undefined;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.mem.print(&name, "child/file{d}", .{i}), .data = "one" });
    }
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(failing.allocator());
    try k.tree.rescanDirectory(io, parent, &batch, &added);
    // The snapshot is now committed, but the kernel has not accepted
    // these nodes. A later scan cannot rediscover their creation.
    failing.fail_index = failing.alloc_index;
    try expect.failure(error.OutOfMemory, k.register(io, added.items, &batch));
    failing.fail_index = std.math.maxInt(usize);
    try expect.equal(k.registrations.count(), k.registrationCount());
    try k.wait(io, &batch, &wakeup, timing.within(0));
    batch.reset(failing.allocator());
    for (0..40) |i| {
        var name: [64]u8 = undefined;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.mem.print(&name, "child/file{d}", .{i}), .data = "changed size" });
    }
    try k.wait(io, &batch, &wakeup, timing.within(0));
    var modified: usize = 0;
    for (batch.events.items) |event| {
        if (event.kind == .modified) modified += 1;
    }
    try expect.equal(@as(usize, 40), modified);
}

test "a file there is no descriptor for is said once, with why, and watched when a scan finds it changed" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var k = try Kqueue.init(gpa, io, .{});
    defer k.deinit(io);
    var wakeup: reactor.Wake = try .init(io);
    defer wakeup.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    try k.add(io, .fromRaw(0), root, .{}, &batch);
    for ([_][]const u8{ "one", "two" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(gpa);
    try k.tree.rescanDirectory(io, k.tree.nodes.keys()[0], &batch, &added);
    try expect.equal(@as(usize, 2), added.items.len);

    // Room for one descriptor more, and two files to open.
    const free = std.c.dup(k.kq);
    try testing.expect(free >= 0);
    _ = std.c.close(free);
    const before = try posix.getrlimit(.NOFILE);
    {
        try posix.setrlimit(.NOFILE, .{ .cur = @intCast(free + 1), .max = before.max });
        // The hard limit that stands now, not the one before: FreeBSD holds any it is given to
        // `kern.maxfilesperproc`, and only root raises one again.
        const max = (try posix.getrlimit(.NOFILE)).max;
        // macOS takes no more than `OPEN_MAX` where the limit was unlimited.
        defer posix.setrlimit(.NOFILE, .{ .cur = @min(before.cur, max), .max = max }) catch
            posix.setrlimit(.NOFILE, .{ .cur = @min(10_240, max), .max = max }) catch
            std.debug.panic("the descriptor limit stays lowered", .{});
        try k.register(io, added.items, &batch);
    }
    batch.reset(gpa);
    _ = try batch.flush(gpa, io);
    try expect.equal(@as(usize, 1), batch.events.items.len);
    try expect.equal(lookout.Kind.unwatched, batch.events.items[0].kind);
    try expect.equal(lookout.Target.file, batch.events.items[0].target);
    try expect.equal(@as(?Refusal, .resources), batch.events.items[0].refusal);
    const lost = try gpa.dupe(u8, std.Io.Dir.path.basename(batch.events.items[0].path));
    defer gpa.free(lost);
    // The directory and the other file.
    try expect.equal(@as(usize, 2), k.registrationCount());

    // Not said by each wait after it.
    for (0..2) |_| {
        batch.reset(gpa);
        try k.wait(io, &batch, &wakeup, timing.within(0));
        for (batch.events.items) |event| try testing.expect(event.kind != .unwatched);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = lost, .data = "longer" });
    try tmp.dir.writeFile(io, .{ .sub_path = "three", .data = "x" });
    batch.reset(gpa);
    try k.wait(io, &batch, &wakeup, timing.within(0));
    try expect.equal(@as(usize, 4), k.registrationCount());
}

test "what is made in a new directory after it is listed is reported, and a directory among it watched" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var k = try Kqueue.init(gpa, io, .{});
    defer k.deinit(io);
    var wakeup: reactor.Wake = try .init(io);
    defer wakeup.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    try k.add(io, .fromRaw(0), root, .{ .recursive = true }, &batch);
    try tmp.dir.createDirPath(io, "sub");
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(gpa);
    try k.tree.rescanDirectory(io, k.tree.nodes.keys()[0], &batch, &added);
    try expect.equal(@as(usize, 1), added.items.len);
    try tmp.dir.createDirPath(io, "sub/late");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/file", .data = "x" });
    try k.register(io, added.items, &batch);

    // Two waits: the first can be for the root alone.
    for (0..2) |_| try k.wait(io, &batch, &wakeup, timing.within(0));
    var found: usize = 0;
    for (batch.events.items) |event| {
        const name = std.Io.Dir.path.basename(event.path);
        if (event.kind == .created and (std.mem.eql(u8, name, "late") or std.mem.eql(u8, name, "file"))) found += 1;
    }
    try expect.equal(@as(usize, 2), found);
    // The root, `sub`, `late` and the file.
    try expect.equal(@as(usize, 4), k.registrationCount());
}

test "a file gone again before it is registered is no hole in the watch" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var k = try Kqueue.init(gpa, io, .{});
    defer k.deinit(io);
    var wakeup: reactor.Wake = try .init(io);
    defer wakeup.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    try k.add(io, .fromRaw(0), root, .{}, &batch);
    try tmp.dir.writeFile(io, .{ .sub_path = "save.tmp", .data = "x" });
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(gpa);
    try k.tree.rescanDirectory(io, k.tree.nodes.keys()[0], &batch, &added);
    try expect.equal(@as(usize, 1), added.items.len);
    try tmp.dir.rename("save.tmp", tmp.dir, "save", io);
    try k.register(io, added.items, &batch);
    try expect.equal(@as(usize, 1), k.registrationCount());
    _ = try batch.flush(gpa, io);
    for (batch.events.items) |event| try testing.expect(event.kind != .unwatched);
    // The directory says the rest.
    batch.reset(gpa);
    try k.wait(io, &batch, &wakeup, timing.within(0));
    var saved = false;
    for (batch.events.items) |event| {
        if (event.kind == .created and std.mem.endsWith(u8, event.path, "save")) saved = true;
    }
    try testing.expect(saved);
}
