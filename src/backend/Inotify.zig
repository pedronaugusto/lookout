//! The Linux backend: `inotify`.
//!
//! The kernel names the entry that changed, so this backend keeps no
//! directory listings — only a table from kernel watch descriptor to the
//! path it stands for. A watched directory is one kernel watch; a
//! recursive watch is one kernel watch per directory, registered by
//! walking the tree at `add` time and extended as new directories appear.
//!
//! Two limits are worth knowing:
//!
//! * The number of watches is capped per user by
//!   `/proc/sys/fs/inotify/max_user_watches`. Exhausting it fails
//!   `lookout.Watcher.add` with `error.WatchLimitReached` for the path the
//!   caller named, and reports `lookout.Kind.unwatched` for a directory
//!   below it that there was no room for.
//! * The kernel event queue is bounded, per inotify instance, by
//!   `/proc/sys/fs/inotify/max_queued_events` -- 16384 by default. Past
//!   it the kernel drops what does not fit and queues one `IN_Q_OVERFLOW`
//!   in its place, saying nothing about what was lost; lookout reports
//!   `lookout.Kind.overflow` against every watch root and the caller should
//!   rescan. What the caller reads again is watched by then: each tree is
//!   walked and its registrations made what it holds now. A watcher polled
//!   less often than its tree changes wants the limit raised, which is the
//!   administrator's to do.
//!
//! Neither walk fails a poll for what one path is. A directory it cannot
//! list is reported as `lookout.Kind.unwatched` and let go of: a hole below
//! a watch's root, and the end of the watch at it. One refused only for the
//! moment is `lookout.Kind.overflow`: the watch keeps what it has, and its
//! tree is walked again by `retry`. The rest is walked, and the records
//! behind the one that asked for the walk are read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = aegis.assert.invariant;
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const reactor = @import("reactor");

const lookout = @import("../types.zig");
const Batch = @import("../Batch.zig");
const Budget = @import("../Budget.zig");
const identity = @import("../identity.zig");
const intake = @import("../intake.zig");
const CompiledFilter = @import("../CompiledFilter.zig");
const path_cmp = @import("../path.zig");
const records = @import("inotify/records.zig");
const walk = @import("../walk.zig");
const timing = @import("../timing.zig");
const Options = @import("../options.zig").Options;
const contract = @import("../watch_contract.zig");
const refusal = @import("../refusal.zig");
const AddOptions = @import("../options.zig").AddOptions;
const builtin = @import("builtin");
const aegis = @import("aegis");
const Target = lookout.Target;
const WatchId = lookout.WatchId;

const Inotify = @This();

gpa: Allocator,
/// The inotify descriptor, which is what `lookout.Watcher.fd` hands out.
ifd: posix.fd_t,
/// The caller's watches.
watches: std.array_hash_map.Auto(WatchId, Watch),
/// Kernel watch descriptor to what each of the caller's watches has on it.
wds: std.array_hash_map.Auto(i32, Registration),
/// How many entries each watched directory holds, against
/// `@import("../options.zig").Options.max_dir_entries`.
budget: Budget,
/// What every kernel watch is registered with: `base_mask`, plus
/// `IN_CLOSE_WRITE` when `@import("../options.zig").Options.report_closes` asked for it.
/// Kept rather than recomputed, because every `register` needs it and
/// the kernel is not asked for events nobody wants.
mask: u32,
/// The `IN_MOVED_FROM` halves of renames whose `IN_MOVED_TO` has not
/// arrived, keyed by the cookie the kernel pairs them with. Paths owned
/// here.
///
/// The kernel emits the two halves back to back, but "back to back" is
/// about the queue and not about the read: a burst of renames large
/// enough to fill the read buffer puts one pair either side of a
/// boundary. So a half is held across reads and released only when the
/// whole wait is over -- see `flushRenames` -- and what stays behind
/// then is a path that moved out of the watch, which from inside the
/// watch is a removal.
pending_renames: std.array_hash_map.Auto(PendingKey, Pending),
/// A read belongs to the backend until all its records are accounted for.
read_buffer: [read_buffer_len]u8 align(@alignOf(linux.inotify_event)) = undefined,
read_len: usize = 0,
read_offset: usize = 0,

/// What the caller asked for.
const Watch = struct {
    /// Absolute, canonical path, owned by the backend.
    root: []u8,
    target: Target,
    recursive: bool,
    /// `@import("../options.zig").AddOptions.filter`, copied. An excluded directory is
    /// never registered, so the kernel is never asked for a watch on it.
    filter: CompiledFilter,
    identity_override: ?identity.Policy = null,
    /// The tree is to be walked again, a directory in it having been
    /// refused in passing, and the caller was told. See `postpone`.
    owed: bool = false,
    /// Whether the walk under way was refused one.
    put_off: bool = false,
};

/// One half of a rename, waiting for the other.
const Pending = struct {
    /// Absolute path the entry moved from, owned by the backend.
    path: []u8,
    is_dir: bool,
};

const PendingKey = struct {
    watch: WatchId,
    cookie: u32,
};

/// One kernel watch descriptor.
///
/// The kernel gives an inode one descriptor however many names lead to it,
/// so the name is each watch's own: two watched files can be hard links of
/// one, and a directory two watches reach is moved for one of them when
/// its records are handled and for the other after.
const Registration = struct {
    /// Every caller watch that owns this kernel descriptor.
    owners: std.ArrayList(Owner),

    /// What `id` has on the descriptor, or null when it is not an owner.
    fn owner(r: *const Registration, id: WatchId) ?Owner {
        for (r.owners.items) |held| if (held.watch == id) return held;
        return null;
    }

    fn deinit(r: *Registration, gpa: Allocator) void {
        for (r.owners.items) |held| gpa.free(held.path);
        r.owners.deinit(gpa);
        r.* = undefined;
    }
};

/// One caller watch on one kernel descriptor.
const Owner = struct {
    watch: WatchId,
    /// Absolute path the descriptor stands for in that watch, owned by the
    /// backend.
    path: []u8,
};

/// Everything lookout asks the kernel to report. `IN.EXCL_UNLINK` keeps a
/// still-open but unlinked file from producing events nobody can act on;
/// `IN.DONT_FOLLOW` keeps a symbolic link from silently widening a watch.
const base_mask: u32 = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MODIFY |
    linux.IN.ATTRIB | linux.IN.MOVED_FROM | linux.IN.MOVED_TO |
    linux.IN.DELETE_SELF | linux.IN.MOVE_SELF |
    linux.IN.EXCL_UNLINK | linux.IN.DONT_FOLLOW;

/// Big enough that a burst of renames in one directory is one read. The
/// kernel refuses a read smaller than the next event, never a short one.
const read_buffer_len = 8192;

/// Creates the inotify descriptor.
pub fn init(gpa: Allocator, _: Io, options: Options) contract.InitError!Inotify {
    // `linux.errno`, not `posix.errno`: these are raw syscalls, and on a
    // target that links libc `posix.errno` reads libc's thread-local
    // variable, which a raw syscall never writes.
    const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
    const ifd: posix.fd_t = @intCast(rc);

    return .{
        .gpa = gpa,
        .ifd = ifd,
        .watches = .empty,
        .wds = .empty,
        .budget = .init(gpa, options.max_dir_entries),
        .mask = if (options.report_closes)
            base_mask | linux.IN.CLOSE_WRITE
        else
            base_mask,
        .pending_renames = .empty,
    };
}

/// Closes the descriptors and releases every watch.
pub fn deinit(n: *Inotify, io: Io) void {
    for (n.wds.values()) |*registration| registration.deinit(n.gpa);
    n.wds.deinit(n.gpa);
    for (n.watches.values()) |*watch| {
        n.gpa.free(watch.root);
        watch.filter.deinit();
    }
    n.watches.deinit(n.gpa);
    for (n.pending_renames.values()) |half| n.gpa.free(half.path);
    n.pending_renames.deinit(n.gpa);
    n.budget.deinit();
    // Through `io`: a reactor runtime keeps what it knows of a descriptor
    // it has waited on until it is told the descriptor is gone.
    const queue: Io.File = .{ .handle = n.ifd, .flags = .{ .nonblocking = true } };
    queue.close(io);
    n.* = undefined;
}

/// The inotify descriptor. Readable exactly when `lookout.Watcher.poll` has
/// something to report.
pub fn fd(n: *const Inotify) ?posix.fd_t {
    return n.ifd;
}

/// How many kernel watches this backend holds, which is what the
/// per-user `max_user_watches` cap counts. See `lookout.Watcher.Stats`.
pub fn registrationCount(n: *const Inotify) usize {
    return n.wds.count();
}

/// Registers `abs_path`, a copy of which the backend keeps.
pub fn add(
    n: *Inotify,
    io: Io,
    id: WatchId,
    abs_path: []const u8,
    options: AddOptions,
    batch: *Batch,
) contract.AddError!void {
    const stat = try Io.Dir.cwd().statFile(io, abs_path, .{});

    const root = try n.gpa.dupe(u8, abs_path);
    errdefer n.gpa.free(root);
    var filter = try CompiledFilter.compilePolicy(n.gpa, options.filter, identity.read(io, abs_path).policy(options.identity));
    errdefer filter.deinit();
    try n.watches.put(n.gpa, id, .{
        .root = root,
        .target = .of(stat.kind),
        .recursive = options.recursive,
        .filter = filter,
        .identity_override = options.identity,
    });
    errdefer _ = n.watches.swapRemove(id);
    // A watch the kernel only half accepted is worse than none: it would
    // report a fraction of a tree and look like a quiet one.
    errdefer n.removeWatchDescriptors(id);

    _ = try n.register(id, try n.gpa.dupe(u8, abs_path), .of(stat.kind));
    if (stat.kind == .directory) try n.budget.seed(io, abs_path);
    if (stat.kind != .directory or !options.recursive) return;
    try n.coverTree(io, id, abs_path, .uncounted, batch);
}

/// Registers every directory below `root` the watch `id` has not, one
/// kernel watch each: inotify does not recurse. `counting` says whether
/// the entries of each new one are counted now or at its first change.
///
/// One that cannot be listed is a hole in the watch, and said so, or put
/// off: `forgo`. That `root` itself cannot be is returned, for the caller to
/// say what becomes of the watch; no other refusal is.
fn coverTree(
    n: *Inotify,
    io: Io,
    id: WatchId,
    root: []const u8,
    counting: enum { counted, uncounted },
    batch: *Batch,
) (Allocator.Error || walk.Refused)!void {
    const Registering = struct {
        n: *Inotify,
        io: Io,
        id: WatchId,
        root: []const u8,
        root_refused: ?walk.Refused = null,
        counted: bool,
        batch: *Batch,

        const Self = @This();

        fn hole(r: *Self, dir: []const u8, refused: walk.Refused) walk.Ended!void {
            if (path_cmp.eql(dir, r.root)) {
                r.root_refused = refused;
                return;
            }
            try r.n.forgo(r.io, r.id, dir, refused, r.batch);
        }

        fn visit(r: *Self, entry: walk.Entry) walk.Ended!walk.Step {
            if (entry.kind != .directory) return .over;
            // An excluded directory costs no kernel watch and is not
            // descended into, so its whole tree costs nothing.
            if (try r.n.pruned(r.io, r.id, entry.path)) return .over;
            switch (try r.n.cover(r.io, r.id, entry.path, r.batch)) {
                .new => if (r.counted) try r.n.budget.seed(r.io, entry.path),
                .held => {},
                .gone, .refused => return .over,
            }
            return .into;
        }
    };
    var registering: Registering = .{ .n = n, .io = io, .id = id, .root = root, .counted = counting == .counted, .batch = batch };
    try walk.treeWithHoles(*Registering, Registering.visit, Registering.hole, n.gpa, io, root, &registering);
    if (registering.root_refused) |refused| return refused;
}

/// Stops watching `id` and releases its kernel watches.
pub fn remove(n: *Inotify, io: Io, id: WatchId) void {
    _ = io; // Every backend takes it; this one closes nothing through it.
    var watch = n.watches.fetchSwapRemove(id) orelse return;
    n.removeWatchDescriptors(id);
    n.budget.release(*const Inotify, stillCounted, watch.value.root, n);
    n.gpa.free(watch.value.root);
    watch.value.filter.deinit();
    var i: usize = 0;
    while (i < n.pending_renames.count()) {
        if (n.pending_renames.keys()[i].watch != id) {
            i += 1;
            continue;
        }
        n.gpa.free(n.pending_renames.values()[i].path);
        n.pending_renames.swapRemoveAt(i);
    }
}

/// Reconciles this watch's directory registrations with a new filter.
/// New directories are registered before excluded ones are released.
pub fn refilter(n: *Inotify, io: Io, id: WatchId, next: lookout.Filter, batch: *Batch) contract.RefilterError!void {
    const watch = n.watches.getPtr(id) orelse return error.UnknownWatch;
    const replacement = try CompiledFilter.compilePolicy(n.gpa, next, watch.filter.policy);
    var previous = watch.filter;
    watch.filter = replacement;
    errdefer {
        watch.filter.deinit();
        watch.filter = previous;
        var rollback: usize = 0;
        while (rollback < n.wds.count()) {
            const owner = n.wds.values()[rollback].owner(id) orelse {
                rollback += 1;
                continue;
            };
            // Patterns only: an error path cannot ask a question that
            // fails. A registration the ignore files would prune stays, a
            // cost and never a hole.
            if (!path_cmp.eql(owner.path, watch.root) and
                previous.prunesWithoutReading(previous.policy, watch.root, owner.path))
            {
                if (!n.removeOwner(rollback, id)) rollback += 1;
            } else rollback += 1;
        }
        n.budget.release(*const Inotify, stillCounted, watch.root, n);
    }

    // A watch that has stopped holds nothing, its root included, and a new
    // filter does not start it again.
    if (watch.recursive and watch.target == .directory and n.rootDescriptor(id) != null) {
        try n.coverTree(io, id, watch.root, .counted, batch);
    }
    // Every registration is decided before any is dropped: a question that
    // fails leaves the watch to the rollback above.
    var pruning: std.ArrayList(bool) = .empty;
    defer pruning.deinit(n.gpa);
    try pruning.ensureTotalCapacity(n.gpa, n.wds.count());
    for (n.wds.values()) |*registration| {
        const drops = if (registration.owner(id)) |owner|
            !path_cmp.eql(owner.path, watch.root) and try n.pruned(io, id, owner.path)
        else
            false;
        pruning.appendAssumeCapacity(drops);
    }
    // From the last, so a removal moves in only an entry already decided.
    var i: usize = n.wds.count();
    while (i > 0) {
        i -= 1;
        if (pruning.items[i]) _ = n.removeOwner(i, id);
    }
    n.budget.release(*const Inotify, stillCounted, watch.root, n);
    previous.deinit();
}

/// Makes what the watch `id` has registered what its tree holds now, after
/// the records that would have said so were lost: a directory made
/// meanwhile is registered, one moved is registered under its new name, one
/// gone is released. A root that is no longer at its name ends the watch,
/// which `unwatched` says: no record of it is coming. So does one that
/// cannot be listed, and what the tree holds now with it; one that cannot be
/// for the moment is walked again later. That is told and not returned: the
/// records behind the loss are every watch's.
///
/// Changes read after this and made before it are already in what it
/// found. Each leaves the registrations as the change does, so the last
/// one about a name leaves them as they should be.
fn rescan(n: *Inotify, io: Io, id: WatchId, batch: *Batch) contract.PollError!void {
    const watch = n.watches.getPtr(id) orelse return;
    const root_wd = n.rootDescriptor(id) orelse return;
    if (!n.leadsTo(watch.root, root_wd)) return n.end(io, id, .gone, batch);
    if (!watch.recursive or watch.target != .directory) return;

    // From the last: what a release moves into a freed place has been
    // looked at already, or is still to be.
    var i: usize = n.wds.count();
    while (i > 0) : (i = @min(i, n.wds.count())) {
        i -= 1;
        const owner = n.wds.values()[i].owner(id) orelse continue;
        if (n.leadsTo(owner.path, n.wds.keys()[i])) continue;
        // With everything below it: a name through one that has gone is
        // not a name in this tree, wherever it leads.
        const gone = try n.gpa.dupe(u8, owner.path);
        defer n.gpa.free(gone);
        n.forgetSubtree(id, gone);
        n.budget.forget(gone);
    }
    // Nothing in the walk adds or removes a watch: `watch` stays good.
    watch.put_off = false;
    n.coverTree(io, id, watch.root, .counted, batch) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => |refused| {
            if (refusal.lasts(refused)) return n.end(io, id, .of(refused), batch);
            try n.postpone(io, id, batch);
        },
    };
    if (!watch.put_off) watch.owed = false;
}

/// Whether a walk was refused a directory in passing, and is to be made
/// again: `retry`.
pub fn owes(n: *const Inotify) bool {
    for (n.watches.values()) |watch| if (watch.owed) return true;
    return false;
}

/// Walks again each tree a directory of which was refused in passing.
///
/// One walked whole says `overflow` once more: until its directories were
/// registered nothing said what changed in them, and the caller's look at
/// the tree was before that.
pub fn retry(n: *Inotify, io: Io, batch: *Batch) contract.PollError!void {
    for (n.watches.keys(), n.watches.values()) |id, *watch| {
        if (!watch.owed) continue;
        try n.rescan(io, id, batch);
        // A watch that ended has said more than that, and holds nothing.
        if (n.rootDescriptor(id) == null) watch.owed = false;
        if (watch.owed or n.rootDescriptor(id) == null) continue;
        errdefer watch.owed = true;
        try batch.push(n.gpa, io, id, watch.root, .overflow, watch.target);
    }
}

/// Keeps the watch `id` as it is where the system would not, for the
/// moment, have a directory in it listed or registered. `overflow` says so,
/// once for as long as it goes on, and `retry` walks the tree again.
fn postpone(n: *Inotify, io: Io, id: WatchId, batch: *Batch) Batch.PushError!void {
    const watch = n.watches.getPtr(id) orelse return;
    watch.put_off = true;
    if (watch.owed) return;
    // Not `push`: `add` and `refilter` come here too.
    try batch.deferChange(n.gpa, io, id, watch.root, .overflow, null, watch.target);
    watch.owed = true;
}

/// Goes on without the directory `subject`, which was refused with `err`:
/// see `@import("../refusal.zig")`.
fn forgo(n: *Inotify, io: Io, id: WatchId, subject: []const u8, err: anyerror, batch: *Batch) Batch.PushError!void {
    return if (refusal.lasts(err)) n.lose(io, id, subject, .of(err), batch) else n.postpone(io, id, batch);
}

/// Ends the watch `id` and says so and why, as `lookout.Kind.unwatched` at
/// its root.
fn end(n: *Inotify, io: Io, id: WatchId, why: lookout.Refusal, batch: *Batch) Batch.PushError!void {
    const watch = n.watches.get(id) orelse return;
    try batch.unwatched(n.gpa, io, id, watch.root, why, watch.target);
    n.retire(id);
}

/// The kernel watch on the root of `id`, or null when the watch has
/// stopped.
fn rootDescriptor(n: *const Inotify, id: WatchId) ?i32 {
    const watch = n.watches.getPtr(id) orelse return null;
    for (n.wds.keys(), n.wds.values()) |wd, *registration| {
        const owner = registration.owner(id) orelse continue;
        if (path_cmp.eql(owner.path, watch.root)) return wd;
    }
    return null;
}

/// Whether the kernel still watches `dir` for a watch that is left, so
/// that its count outlives the watch being removed. See
/// `Budget.release`.
fn stillCounted(n: *const Inotify, dir: []const u8) bool {
    for (n.wds.values()) |registration| {
        for (registration.owners.items) |owner| if (path_cmp.eql(owner.path, dir)) return true;
    }
    return false;
}

/// Whether `subject` is outside what the watch `id` is about, so no
/// event for it is reported. See `@import("../options.zig").AddOptions.filter`.
fn excluded(n: *const Inotify, io: Io, id: WatchId, subject: []const u8) CompiledFilter.QueryError!bool {
    const watch = n.watches.get(id) orelse return false;
    if (watch.filter.isEmpty()) return false;
    const parent = std.Io.Dir.path.dirname(subject) orelse watch.root;
    return watch.filter.excludesPolicy(io, identity.read(io, parent).policy(watch.identity_override), watch.root, subject);
}

/// Whether a directory is so far outside the watch that it need not be
/// registered at all. See `CompiledFilter.prunes`.
fn pruned(n: *const Inotify, io: Io, id: WatchId, subject: []const u8) CompiledFilter.QueryError!bool {
    const watch = n.watches.get(id) orelse return false;
    if (watch.filter.isEmpty()) return false;
    const parent = std.Io.Dir.path.dirname(subject) orelse watch.root;
    return watch.filter.prunesPolicy(io, identity.read(io, parent).policy(watch.identity_override), watch.root, subject);
}

/// Waits on the inotify descriptor until it reports something `batch` did
/// not already hold, `wakeup` is set, or `timeout` runs out.
pub fn wait(n: *Inotify, io: Io, batch: *Batch, wakeup: *reactor.Wake, timeout: Io.Timeout) contract.PollError!void {
    // A read takes records off the descriptor, and a directory that
    // appears is registered below it one directory at a time, so nothing
    // in here is a place to stop but the wait for the descriptor to be
    // readable, which takes nothing: see `Watcher.poll` and
    // `timing.ready`.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try n.collect(io, batch, wakeup, timeout.toDeadline(io));
    // Whatever is still held when the wait is over never found its other
    // half, however many reads it waited through.
    try n.flushRenames(io, batch);
}

fn collect(n: *Inotify, io: Io, batch: *Batch, wakeup: *reactor.Wake, until: Io.Timeout) contract.PollError!void {
    const before = batch.revision;

    while (true) {
        if (n.read_len != 0) {
            _ = try n.read(io, batch);
            while (n.pending_renames.count() != 0) {
                if (!try n.read(io, batch)) break;
            }
            if (batch.revision != before) return;
        }
        // A timeout already run out still gets one look.
        const member = try timing.ready(io, &.{ .{ .readable = n.ifd }, .{ .wake = wakeup } }, until) orelse return;
        const woken = member == 1;
        if (!woken and !try n.read(io, batch)) continue;
        if (!woken and batch.revision == before) continue;
        // A half with no partner yet is worth one more look: the other
        // half is in the queue if the burst was simply longer than one
        // read, and flushing here would turn a rename into a removal and
        // a creation on a backend that says it pairs them.
        while (n.pending_renames.count() != 0) {
            if (!try n.read(io, batch)) break;
        }
        return;
    }
}

/// Reads one buffer of kernel events and turns them into lookout events.
/// `false` when there was nothing to read.
fn read(n: *Inotify, io: Io, batch: *Batch) contract.PollError!bool {
    if (n.read_len == 0) {
        n.read_len = intake.readDescriptor(n.ifd, &n.read_buffer) catch |err| switch (err) {
            error.WouldBlock => return false,
            else => return error.Unexpected,
        };
        n.read_offset = 0;
        if (n.read_len == 0) return false;
    }
    // A read held across calls is resumed where its walk stopped.
    assert(n.read_len <= n.read_buffer.len, "n.read_len <= n.read_buffer.len");
    assert(n.read_offset <= n.read_len, "n.read_offset <= n.read_len");
    try n.consume(io, n.read_buffer[0..n.read_len], &n.read_offset, batch);
    n.read_len = 0;
    return true;
}

/// Turns one buffer the kernel filled into lookout events.
///
/// A queue overflow among them lost changes nobody was told about, so
/// every entry count is off by them; they are read again from disk once
/// the buffer is done -- see `Budget.reread`. Once it is done and not at
/// the overflow record, because the records after that one are changes
/// made since: counted from their records and then taken in again by a
/// re-read made before them, they would be counted twice.
fn handleRead(n: *Inotify, io: Io, bytes: []const u8, batch: *Batch) contract.PollError!void {
    var offset: usize = 0;
    try n.consume(io, bytes, &offset, batch);
}

fn consume(n: *Inotify, io: Io, bytes: []const u8, offset: *usize, batch: *Batch) contract.PollError!void {
    assert(offset.* <= bytes.len, "offset.* <= bytes.len");
    // Partial bookkeeping can no longer supply reliable entry counts.
    errdefer n.budget.reread(void, everyDirectory, io, {});
    var lost = false;
    defer if (lost) n.budget.reread(void, everyDirectory, io, {});
    var it = records.iterate(bytes);
    it.offset = offset.*;
    while (true) {
        // The kernel refuses a read smaller than the next record rather
        // than returning half of one, so a tail this cannot decode is
        // not something it produced. What has been decoded is already
        // reported; whatever the tail held is taken as lost, so every
        // directory is read again.
        const event = (it.next() catch |err| switch (err) {
            error.TruncatedRecord => {
                lost = true;
                return;
            },
        }) orelse return;
        if (event.mask & linux.IN.Q_OVERFLOW != 0) lost = true;
        try n.handle(io, event, batch);
        offset.* = it.offset;
    }
}

/// The queue is the whole watcher's, and so is what it lost.
fn everyDirectory(_: void, _: []const u8) bool {
    return true;
}

/// What one kernel event says, once the flags have been read.
const Change = struct {
    watch: WatchId,
    /// The kernel watch descriptor the event arrived on.
    wd: i32,
    /// The directory the watch descriptor stands for in the watch, borrowed
    /// from `handle`.
    dir: []const u8,
    /// The absolute path of the entry, owned by `handle`.
    path: []u8,
    /// Whether the kernel named an entry of `dir`, rather than reporting
    /// on the watched path itself -- a watched file, say.
    named: bool,
    cookie: u32,
    is_dir: bool,
    appeared: bool,
    vanished: bool,
    moved_from: bool,
    moved_to: bool,
    modified: bool,
    closed: bool,
    attributes: bool,

    fn target(c: Change) Target {
        return if (c.is_dir) .directory else .file;
    }
};

/// Turns one kernel event into lookout events: read the flags, pair what
/// can be paired, report, then keep the books.
fn handle(n: *Inotify, io: Io, event: records.Record, batch: *Batch) contract.PollError!void {
    if (event.mask & linux.IN.Q_OVERFLOW != 0) {
        // The kernel does not say what was lost, so every watch is suspect.
        for (n.watches.keys(), n.watches.values()) |id, watch| {
            try batch.push(n.gpa, io, id, watch.root, .overflow, watch.target);
        }
        // Before the caller is handed the overflow and looks again, so
        // that a change made after its look is reported.
        for (n.watches.keys()) |id| try n.rescan(io, id, batch);
        return;
    }
    // Copied: what a record says changes the registrations.
    const owners = try n.ownersOf(event.wd) orelse return;
    defer n.freeOwners(owners);

    // A deletion or a move of the watched path itself is news only to a
    // watch whose root it is. A directory below a root is an entry of one
    // the watch has too, whose records name it, both names of a move, and
    // are asked of the filter. None names one whose file system was
    // unmounted: that one is a hole in the watch.
    //
    // IN_IGNORED is the kernel saying the watch is already gone. It
    // follows IN_DELETE_SELF and IN_UNMOUNT, so none of them asks for
    // `inotify_rm_watch`, and finds nothing registered after either; one
    // that does find something is all there is to say the watch ended.
    const deleted = event.mask & linux.IN.DELETE_SELF != 0;
    if (deleted or event.mask & (linux.IN.UNMOUNT | linux.IN.IGNORED) != 0) {
        for (owners) |owner| {
            if (n.rootedAt(owner)) |watch| {
                try batch.push(n.gpa, io, owner.watch, owner.path, .removed, watch.target);
            } else if (!deleted) {
                try batch.unwatched(n.gpa, io, owner.watch, owner.path, .gone, .directory);
            }
        }
        n.drop(event.wd);
        for (owners) |owner| {
            if (n.rootedAt(owner) != null) {
                n.retire(owner.watch);
            } else if (!deleted) {
                // What was below it went with it.
                n.forgetSubtree(owner.watch, owner.path);
                n.budget.forget(owner.path);
            }
        }
        return;
    }
    if (event.mask & linux.IN.MOVE_SELF != 0) {
        for (owners) |owner| {
            const watch = n.rootedAt(owner) orelse continue;
            try batch.push(n.gpa, io, owner.watch, owner.path, .renamed, watch.target);
            n.retire(owner.watch);
        }
        return;
    }

    // The folder's entries move with the change whatever the watches
    // make of it: before any of them is asked, and whether or not one
    // keeps the entry. A pending watch parked on the folder, which is
    // about one name in it, lets every other change there go by, and a
    // directory watch taken there later counts on what this keeps. A
    // count is a set of names, so one told of a change twice moves once.
    if (event.name) |name| {
        const move: Budget.Move = if (event.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0)
            .appeared
        else if (event.mask & (linux.IN.DELETE | linux.IN.MOVED_FROM) != 0)
            .vanished
        else
            .unchanged;
        if (move != .unchanged) for (owners) |owner| {
            if (n.budget.count(owner.path) != null) _ = try n.budget.note(io, owner.path, name, move);
        };
    }
    for (owners) |owner| {
        const change = (try n.decode(io, event, owner)) orelse continue;
        defer n.gpa.free(change.path);
        const paired = try n.pair(io, &change, batch);
        try n.emit(io, change, paired, batch);
        try n.bookkeep(io, change, paired, batch);
    }
}

/// Reads the flags, and answers everything that is over before an entry
/// is named: the queue overflowing, a watch going away, and the watched
/// path itself being deleted or moved.
fn decode(n: *Inotify, io: Io, event: records.Record, owner: Owner) contract.PollError!?Change {
    const watch = owner.watch;
    const base = owner.path;
    const full = if (event.name) |name|
        try std.Io.Dir.path.join(n.gpa, &.{ base, name })
    else
        try n.gpa.dupe(u8, base);
    errdefer n.gpa.free(full);

    // An ignore file changed is a change to the rules, reported or not.
    if (n.watches.get(watch)) |held| held.filter.noticeEvent(held.root, full);
    // Excluded before anything is reported, registered or counted: the
    // path is not part of this watch at all.
    if (try n.excluded(io, watch, full) and try n.pruned(io, watch, full)) {
        n.gpa.free(full);
        return null;
    }

    return .{
        .watch = watch,
        .wd = event.wd,
        .dir = base,
        .path = full,
        .named = event.name != null,
        .cookie = event.cookie,
        .is_dir = event.mask & linux.IN.ISDIR != 0,
        .appeared = event.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0,
        .vanished = event.mask & (linux.IN.DELETE | linux.IN.MOVED_FROM) != 0,
        .moved_from = event.mask & linux.IN.MOVED_FROM != 0,
        .moved_to = event.mask & linux.IN.MOVED_TO != 0,
        .modified = event.mask & linux.IN.MODIFY != 0,
        .closed = event.mask & linux.IN.CLOSE_WRITE != 0,
        .attributes = event.mask & linux.IN.ATTRIB != 0,
    };
}

/// Holds one half of a move, or joins it to the half already held.
///
/// The kernel gives both halves one cookie, and two halves make one
/// `renamed` instead of a removal and a creation nobody can connect.
///
/// The halves are paired before the filter is asked, and a name it
/// excludes is then treated exactly as a name outside the watch: both
/// names kept is `renamed`; only the new one kept is `created` there;
/// only the old one kept is `removed` there; neither is nothing.
fn pair(n: *Inotify, io: Io, change: *const Change, batch: *Batch) contract.PollError!bool {
    if (change.moved_from) {
        const owned = try n.gpa.dupe(u8, change.path);
        errdefer n.gpa.free(owned);
        const key: PendingKey = .{ .watch = change.watch, .cookie = change.cookie };
        if (n.pending_renames.fetchSwapRemove(key)) |stale| n.gpa.free(stale.value.path);
        try n.pending_renames.put(n.gpa, key, .{
            .path = owned,
            .is_dir = change.is_dir,
        });
        // The watches below a moved directory are still on the right
        // inodes but under the wrong names, so they are dropped with the
        // old name, and taken again at the new one if it has one here.
        // Not at the second half: until then the name is free, and a
        // directory made under it is one to watch.
        if (change.is_dir) {
            n.forgetSubtree(change.watch, change.path);
            n.budget.forget(change.path);
        }
        return true;
    }
    if (change.moved_to) {
        const key: PendingKey = .{ .watch = change.watch, .cookie = change.cookie };
        const half = n.pending_renames.get(key) orelse return false;
        const keeps_to = !try n.excluded(io, change.watch, change.path);
        const keeps_from = !try n.excluded(io, change.watch, half.path);
        if (keeps_to and keeps_from) {
            try batch.pushRename(n.gpa, io, change.watch, change.path, half.path, change.target());
        } else if (keeps_to) {
            try batch.push(n.gpa, io, change.watch, change.path, .created, change.target());
        } else if (keeps_from) {
            try batch.push(n.gpa, io, change.watch, half.path, .removed, change.target());
        }
        _ = n.pending_renames.swapRemove(key);
        n.gpa.free(half.path);
        return true;
    }
    return false;
}

/// Reports what happened to the entry, for everything a pairing did not
/// already answer.
fn emit(n: *Inotify, io: Io, change: Change, paired: bool, batch: *Batch) contract.PollError!void {
    if (try n.excluded(io, change.watch, change.path)) return;
    const target = change.target();
    if (change.appeared and !paired) {
        try batch.push(n.gpa, io, change.watch, change.path, .created, target);
    }
    if (change.vanished and !paired) {
        try batch.push(n.gpa, io, change.watch, change.path, .removed, target);
    }
    if (change.modified) {
        try batch.push(n.gpa, io, change.watch, change.path, .modified, target);
    }
    // Only asked for when `@import("../options.zig").Options.report_closes` is set, so a
    // watcher that did not ask never sees one of these.
    if (change.closed) {
        try batch.push(n.gpa, io, change.watch, change.path, .closed, target);
    }
    if (change.attributes) {
        try batch.push(n.gpa, io, change.watch, change.path, .attributes, target);
    }
}

/// Keeps the entry budget and the registrations current.
fn bookkeep(
    n: *Inotify,
    io: Io,
    change: Change,
    paired: bool,
    batch: *Batch,
) contract.PollError!void {
    // Checked on every event for the directory rather than only on the
    // ones that move the count, so that a watch added to a directory
    // that is already too big says so at the first sign of life, which
    // is what the listing backends do. The count itself moved in
    // `handle`, once for the folder. A change to a watched file is no
    // entry of anything: the file is no directory, and has no count.
    if (change.named and try n.budget.note(io, change.dir, std.Io.Dir.path.basename(change.path), .unchanged)) {
        const watch = n.watches.get(change.watch) orelse return;
        try batch.push(n.gpa, io, change.watch, watch.root, .overflow, watch.target);
    }

    if (!change.is_dir) return;
    if (change.appeared and !paired and n.recursive(change.watch)) {
        try n.adopt(io, change.watch, change.path, batch);
    }
    if (change.moved_to and paired and n.recursive(change.watch)) {
        try n.adopt(io, change.watch, change.path, batch);
    }
    if (change.vanished and !paired) {
        n.forgetSubtree(change.watch, change.path);
        n.budget.forget(change.path);
    }
}

fn recursive(n: *const Inotify, id: WatchId) bool {
    return (n.watches.get(id) orelse return false).recursive;
}

/// The watch whose own root `owner` is on, or null when it is on a
/// directory below one.
fn rootedAt(n: *const Inotify, owner: Owner) ?*const Watch {
    const watch = n.watches.getPtr(owner.watch) orelse return null;
    return if (path_cmp.eql(watch.root, owner.path)) watch else null;
}

/// A copy of what every watch has on `wd`, or null when there is nothing.
/// The caller frees it with `freeOwners`.
fn ownersOf(n: *const Inotify, wd: i32) Allocator.Error!?[]Owner {
    const registration = n.wds.getPtr(wd) orelse return null;
    const owners = try n.gpa.alloc(Owner, registration.owners.items.len);
    errdefer n.gpa.free(owners);
    var copied: usize = 0;
    errdefer for (owners[0..copied]) |owner| n.gpa.free(owner.path);
    for (registration.owners.items, owners) |held, *owner| {
        owner.* = .{ .watch = held.watch, .path = try n.gpa.dupe(u8, held.path) };
        copied += 1;
    }
    return owners;
}

fn freeOwners(n: *const Inotify, owners: []Owner) void {
    for (owners) |owner| n.gpa.free(owner.path);
    n.gpa.free(owners);
}

/// Releases every kernel watch of a watch whose root is no longer at its
/// name, or can no longer be looked into. The watch has stopped: what is
/// still below the root goes on changing under names that are not the
/// watch's any more. The id stays until `remove`.
fn retire(n: *Inotify, id: WatchId) void {
    const watch = n.watches.get(id) orelse return;
    n.removeWatchDescriptors(id);
    n.budget.release(*const Inotify, stillCounted, watch.root, n);
}

/// Reports every held `IN_MOVED_FROM` whose other half never came as a
/// removal: the entry moved somewhere this watch cannot see it, which
/// from inside the watch is indistinguishable from a deletion. A half on
/// a name the filter excludes is held only so that its partner can be
/// told apart from a rename in, and is not reported.
fn flushRenames(n: *Inotify, io: Io, batch: *Batch) contract.PollError!void {
    while (n.pending_renames.count() != 0) {
        const key = n.pending_renames.keys()[0];
        const half = n.pending_renames.values()[0];
        if (!try n.excluded(io, key.watch, half.path)) try batch.push(
            n.gpa,
            io,
            key.watch,
            half.path,
            .removed,
            if (half.is_dir) .directory else .file,
        );
        n.pending_renames.swapRemoveAt(0);
        n.gpa.free(half.path);
    }
}

/// Registers directories that appeared inside a recursive watch, and
/// reports whatever is already inside them as created -- a directory can
/// be populated before the watch on it exists, and those events would
/// otherwise be lost. One that cannot be listed is let go of and reported,
/// or put off, `root` among them: `forgo`.
fn adopt(n: *Inotify, io: Io, id: WatchId, root: []const u8, batch: *Batch) contract.PollError!void {
    switch (try n.cover(io, id, root, batch)) {
        .new, .held => try n.budget.seed(io, root),
        .gone, .refused => return,
    }

    const Adopting = struct {
        n: *Inotify,
        io: Io,
        id: WatchId,
        batch: *Batch,

        const Self = @This();

        fn hole(a: *Self, dir: []const u8, refused: walk.Refused) walk.Ended!void {
            try a.n.forgo(a.io, a.id, dir, refused, a.batch);
        }

        fn visit(a: *Self, entry: walk.Entry) walk.Ended!walk.Step {
            if (try a.n.pruned(a.io, a.id, entry.path)) return .over;
            if (!try a.n.excluded(a.io, a.id, entry.path)) {
                try a.batch.push(a.n.gpa, a.io, a.id, entry.path, .created, .of(entry.kind));
            }
            if (entry.kind != .directory) return .over;
            switch (try a.n.cover(a.io, a.id, entry.path, a.batch)) {
                .new, .held => try a.n.budget.seed(a.io, entry.path),
                .gone, .refused => return .over,
            }
            return .into;
        }
    };
    var adopting: Adopting = .{ .n = n, .io = io, .id = id, .batch = batch };
    try walk.treeWithHoles(*Adopting, Adopting.visit, Adopting.hole, n.gpa, io, root, &adopting);
}

/// What came of watching a directory below a root. See `cover`.
const Covered = enum {
    /// The watch has it, and had not.
    new,
    /// The watch had it already.
    held,
    /// It is not there any more, or is no directory any more.
    gone,
    /// The system would not have it watched, which was reported.
    refused,
};

/// Has the watch `id` watch the directory `subject`, found below its root.
///
/// One that is gone again is no hole in the watch: the directory it was in
/// is watched, so the record of what became of it is there to be read. One
/// that is not ours to read, or that is past the per-user watch limit, is,
/// and saying so is the difference between a quiet subtree and a silent
/// one. See `forgo`.
fn cover(n: *Inotify, io: Io, id: WatchId, subject: []const u8, batch: *Batch) Batch.PushError!Covered {
    const new = n.register(id, try n.gpa.dupe(u8, subject), .directory) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return .gone,
        else => {
            try n.forgo(io, id, subject, err, batch);
            return .refused;
        },
    };
    return if (new) .new else .held;
}

/// Reports the directory `subject`, below the root of `id`, as
/// `lookout.Kind.unwatched` for `why`, and lets go of what the watch has on
/// it and below it, so that what was reported is what is so. `subject` is not a
/// path a registration owns.
fn lose(n: *Inotify, io: Io, id: WatchId, subject: []const u8, why: lookout.Refusal, batch: *Batch) Batch.PushError!void {
    try batch.trouble(n.gpa, io, id, subject, why, .directory);
    n.forgetSubtree(id, subject);
    n.budget.forget(subject);
}

/// Has the watch `id` watch `watched`, which is a `target`, taking
/// ownership of the path, and answers whether that is new to it.
fn register(n: *Inotify, id: WatchId, watched: []u8, target: Target) contract.AddError!bool {
    var kept = false;
    defer if (!kept) n.gpa.free(watched);
    // What was a directory when it was listed or reported can be a file by
    // now, and is then not what was meant.
    const only: u32 = if (target == .directory) linux.IN.ONLYDIR else 0;
    const wd = try n.kernelWatch(watched, n.mask | only);

    // The kernel returns the existing descriptor when the same inode is
    // registered twice. Keep both caller watches attached to it.
    if (n.wds.getPtr(wd)) |registration| {
        for (registration.owners.items) |*owner| {
            if (owner.watch != id) continue;
            // One watch reaches a directory under two names where one is
            // mounted over the other, and keeps the first. A name that no
            // longer leads there is one the directory was moved from, by a
            // change this has not read yet. The root keeps its name even
            // so: its own move, still to be read, ends the watch.
            if (path_cmp.eql(owner.path, watched) or n.rootedAt(owner.*) != null or n.leadsTo(owner.path, wd)) return false;
            n.gpa.free(owner.path);
            owner.path = watched;
            kept = true;
            return true;
        }
        try registration.owners.append(n.gpa, .{ .watch = id, .path = watched });
        kept = true;
        return true;
    }

    errdefer _ = linux.inotify_rm_watch(n.ifd, wd);
    var owners: std.ArrayList(Owner) = .empty;
    errdefer owners.deinit(n.gpa);
    try owners.append(n.gpa, .{ .watch = id, .path = watched });
    try n.wds.put(n.gpa, wd, .{ .owners = owners });
    kept = true;
    return true;
}

/// The kernel's descriptor for what `subject` leads to: the one it already
/// has when that is watched, a new one when it is not.
fn kernelWatch(n: *const Inotify, subject: []const u8, mask: u32) contract.AddError!i32 {
    const path_z = posix.toPosixPath(subject) catch return error.NameTooLong;
    const rc = linux.inotify_add_watch(n.ifd, &path_z, mask);
    switch (linux.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        .NOSPC => return error.WatchLimitReached,
        .ACCES => return error.AccessDenied,
        .NOENT => return error.FileNotFound,
        .NOTDIR => return error.NotDir,
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
}

/// Whether `subject` still leads to what `wd` watches, which only the
/// kernel can say. Yes when it cannot be asked: what is held stays held.
fn leadsTo(n: *const Inotify, subject: []const u8, wd: i32) bool {
    const found = n.kernelWatch(subject, n.mask) catch |err| return switch (err) {
        // The last is a directory that would take a watch of its own.
        error.FileNotFound, error.NotDir, error.WatchLimitReached => false,
        else => true,
    };
    // Asked about and not wanted: whoever wants it registers it.
    if (!n.wds.contains(found)) _ = linux.inotify_rm_watch(n.ifd, found);
    return found == wd;
}

/// Forgets a watch the kernel has already dropped.
fn drop(n: *Inotify, wd: i32) void {
    var entry = n.wds.fetchSwapRemove(wd) orelse return;
    entry.value.deinit(n.gpa);
}

/// Drops one caller watch's ownership of `root` and everything below it.
/// `root` is not a path a registration owns: those are freed here.
fn forgetSubtree(n: *Inotify, id: WatchId, root: []const u8) void {
    var i: usize = 0;
    while (i < n.wds.count()) {
        const owner = n.wds.values()[i].owner(id);
        if (owner != null and path_cmp.within(root, owner.?.path)) {
            if (!n.removeOwner(i, id)) i += 1;
        } else {
            i += 1;
        }
    }
}

/// Drops every kernel watch belonging to one of the caller's watches.
fn removeWatchDescriptors(n: *Inotify, id: WatchId) void {
    var i: usize = 0;
    while (i < n.wds.count()) {
        if (!n.removeOwner(i, id)) i += 1;
    }
}

/// Removes `id`; answers whether the registration itself became empty.
fn removeOwner(n: *Inotify, registration_index: usize, id: WatchId) bool {
    const registration = &n.wds.values()[registration_index];
    for (registration.owners.items, 0..) |owner, owner_index| {
        if (owner.watch != id) continue;
        n.gpa.free(owner.path);
        _ = registration.owners.orderedRemove(owner_index);
        if (registration.owners.items.len != 0) return false;
        _ = linux.inotify_rm_watch(n.ifd, n.wds.keys()[registration_index]);
        registration.deinit(n.gpa);
        n.wds.swapRemoveAt(registration_index);
        return true;
    }
    return false;
}

pub const test_access = if (builtin.is_test) struct {
    pub const handleRead = handleReadFixture;
    pub const forgo = forgoFixture;
} else struct {};
const handleReadFixture = handleRead;
const forgoFixture = forgo;

test {
    _ = records;
}
