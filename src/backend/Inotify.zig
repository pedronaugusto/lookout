//! The Linux backend: `inotify`.
//!
//! The kernel names the entry that changed, so this backend keeps no
//! directory listings — only a table from kernel watch descriptor to the
//! path it stands for, and one from path to descriptor beside it. A
//! watched directory is one kernel watch; a recursive watch is one kernel
//! watch per directory, registered by walking the tree at `add` time and
//! extended as new directories appear. The directory a watched root is in is
//! watched beside it, for the removal of the root alone: see `listenAbove`.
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
const PathTree = @import("../path/tree.zig").PathTree;
const records = @import("inotify/records.zig");
const walk = @import("../walk.zig");
const timing = @import("../timing.zig");
const trace = @import("../trace.zig");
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
/// The same registrations by path: who holds a descriptor under each name,
/// so that finding a watch's registration at a path, or all of them below
/// one, costs what is there and not a pass over every registration. An owner
/// in `wds` has one holder here, at its path, and a holder one owner.
/// `register`, `release` and `drop` alone change either, and each changes
/// both or neither.
places: Places,
/// The directories that watched directories are in, by kernel descriptor, with
/// the watches: a directory that is removed while a process has it open is
/// told of by none of its own records. They are beside `wds`, where a descriptor
/// can be as well: `letGo` asks both. See `listenAbove`.
above: std.array_hash_map.Auto(i32, std.ArrayList(WatchId)) = .empty,
/// How many entries each watched directory holds, against
/// `@import("../options.zig").Options.max_dir_entries`.
budget: Budget,
/// What every kernel watch is registered with: `base_mask`, and what
/// `@import("../options.zig").Options.kinds` chose of `IN_MODIFY`, `IN_ATTRIB` and
/// `IN_CLOSE_WRITE`. The kernel is not asked for events nobody wants. A filter
/// that reads ignore files wants every write (`heedRules`), and then every
/// watch from there on is registered for them: a followed link's does not say
/// whose filter its changes are judged by.
mask: u32,
/// Whether `mask` holds writes only for the ignore files.
widened: bool = false,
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
/// The watches whose root was not at its name when a record of its metadata was
/// read, each with the kernel descriptor of the root. The kernel says that a
/// name was removed no other way while a process has the file open, and says of
/// a change before a move the same, so each is held as half a rename is: until
/// the record of the move is read, or the wait for one is over. See
/// `flushNameless`.
nameless: std.array_hash_map.Auto(WatchId, i32) = .empty,
/// Room for what `handle` copies of one record, kept so that a record that
/// changes no registration allocates nothing: the watches it reaches with
/// the bytes of their paths, and the path of the entry it names, for one
/// watch at a time.
owners: std.ArrayList(Owner) = .empty,
owner_paths: std.ArrayList(u8) = .empty,
named: std.ArrayList(u8) = .empty,
/// The name policy of the directory a filter was last asked in. Forgotten
/// when a read's records or a tree's walk begins, and at a record about a
/// directory.
names: identity.Last = .{},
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
    /// The descriptor in `above` this watch is listed under.
    above: ?i32 = null,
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
};

/// One caller watch on one kernel descriptor.
const Owner = struct {
    watch: WatchId,
    /// Absolute path the descriptor stands for in that watch. In `wds` it is
    /// the place's own, in `places`, which outlives the owner; in a copy
    /// (`ownersOf`) it is the copy's.
    path: []const u8,
};

/// What is registered at each path. A path is there once, whichever watches
/// reach it, so that whether any does is one lookup too.
const Places = PathTree(std.ArrayList(Holder));

/// One caller watch at one path, and the kernel descriptor it has there. A
/// watch can have two at a path: a directory that went and the one made in
/// its place, until the record of the first is read.
const Holder = struct {
    watch: WatchId,
    wd: i32,
};

/// What lookout asks the kernel to report of every path. `IN.EXCL_UNLINK` keeps a
/// still-open but unlinked file from producing events nobody can act on;
/// `IN.DONT_FOLLOW` keeps a symbolic link from silently widening a watch.
///
/// What says that a name came or went, which lookout keeps its registrations
/// by, and so asks for whatever the caller chose.
const base_mask: u32 = linux.IN.CREATE | linux.IN.DELETE |
    linux.IN.MOVED_FROM | linux.IN.MOVED_TO |
    linux.IN.DELETE_SELF | linux.IN.MOVE_SELF |
    linux.IN.EXCL_UNLINK | linux.IN.DONT_FOLLOW;

/// What is asked of the directory a watched directory is in. Added to what is
/// asked of it already, where it is itself watched.
const above_mask: u32 = linux.IN.DELETE | linux.IN.ONLYDIR | linux.IN.DONT_FOLLOW;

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
        .places = .empty,
        .budget = .init(gpa, options.max_dir_entries),
        .mask = maskOf(options.kinds),
        .pending_renames = .empty,
    };
}

/// What the kernel is asked for a watcher that tells `kinds`.
fn maskOf(kinds: lookout.Kinds) u32 {
    var mask = base_mask;
    if (kinds.modified) mask |= linux.IN.MODIFY;
    if (kinds.attributes) mask |= linux.IN.ATTRIB;
    if (kinds.closed) mask |= linux.IN.CLOSE_WRITE;
    return mask;
}

/// Asks for writes from here on where `filter` reads ignore files: a write to
/// one is a change to its rules, whatever the caller chose to be told.
fn heedRules(n: *Inotify, filter: *const CompiledFilter) void {
    if (filter.ignore_files == null or n.mask & linux.IN.MODIFY != 0) return;
    n.mask |= linux.IN.MODIFY;
    n.widened = true;
}

/// Closes the descriptors and releases every watch.
pub fn deinit(n: *Inotify, io: Io) void {
    for (n.wds.values()) |*registration| registration.owners.deinit(n.gpa);
    n.wds.deinit(n.gpa);
    var places = n.places.all();
    while (places.next()) |place| place.value.?.deinit(n.gpa);
    n.places.deinit(n.gpa);
    for (n.above.values()) |*ids| ids.deinit(n.gpa);
    n.above.deinit(n.gpa);
    for (n.watches.values()) |*watch| {
        n.gpa.free(watch.root);
        watch.filter.deinit();
    }
    n.watches.deinit(n.gpa);
    for (n.pending_renames.values()) |half| n.gpa.free(half.path);
    n.pending_renames.deinit(n.gpa);
    n.nameless.deinit(n.gpa);
    n.owners.deinit(n.gpa);
    n.owner_paths.deinit(n.gpa);
    n.named.deinit(n.gpa);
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

/// How many paths have a kernel watch, which the per-user
/// `max_user_watches` cap counts. See `lookout.Watcher.Stats`.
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
    errdefer n.removeWatchDescriptors(id, n.watches.getPtr(id).?);
    n.heedRules(&n.watches.getPtr(id).?.filter);

    _ = try n.register(id, abs_path, .of(stat.kind));
    if (stat.kind == .directory) {
        try n.listenAbove(id);
        try n.budget.seed(io, abs_path);
    }
    if (stat.kind != .directory or !(options.recursive or options.existing)) return;
    try n.coverTree(io, id, abs_path, .{ .existing = options.existing }, batch);
}

/// What `coverTree` does with what it finds, beside registering it.
const Covering = struct {
    /// Whether the entries of each new directory are counted now, or at its
    /// first change.
    counted: bool = false,
    /// Whether each entry is told as existing.
    existing: bool = false,
};

/// Registers every directory below `root` the watch `id` has not, one
/// kernel watch each: inotify does not recurse. A watch that does not either
/// has only the entries of `root` looked at.
///
/// Each directory is registered before it is listed, `root` by the caller:
/// what is made or goes after that has a record, and what was there before
/// is in the listing, so an entry told as existing is one whose going is told.
///
/// One that cannot be listed is a hole in the watch, and said so, or put
/// off: `forgo`. That `root` itself cannot be is returned, for the caller to
/// say what becomes of the watch; no other refusal is.
fn coverTree(
    n: *Inotify,
    io: Io,
    id: WatchId,
    root: []const u8,
    covering: Covering,
    batch: *Batch,
) (Allocator.Error || walk.Refused)!void {
    const Registering = struct {
        n: *Inotify,
        io: Io,
        id: WatchId,
        root: []const u8,
        root_refused: ?walk.Refused = null,
        covering: Covering,
        recursive: bool,
        batch: *Batch,

        const Self = @This();

        fn hole(r: *Self, dir: []const u8, refused: walk.Refused) walk.Ended!void {
            if (path_cmp.eql(dir, r.root)) {
                r.root_refused = refused;
                return;
            }
            r.n.budget.partial(dir);
            try r.n.forgo(r.io, r.id, dir, refused, r.batch);
        }

        fn visit(r: *Self, entry: walk.Entry) walk.Ended!walk.Step {
            // Whatever the filter says of the name: it is an entry.
            try r.n.budget.found(entry.dir, entry.name);
            if (r.covering.existing and !try r.n.excluded(r.io, r.id, entry.path, .of(entry.kind)))
                try r.batch.deferChange(r.n.gpa, r.io, r.id, entry.path, .existing, null, .of(entry.kind));
            if (entry.kind != .directory or !r.recursive) return .over;
            // An excluded directory costs no kernel watch and is not
            // descended into, so its whole tree costs nothing.
            if (r.n.ended(r.id, entry.path) or try r.n.pruned(r.io, r.id, entry.path)) return .over;
            switch (try r.n.cover(r.io, r.id, entry.path, r.batch)) {
                .new => if (r.covering.counted) try r.n.budget.begin(entry.path),
                .held => {},
                .gone, .refused => return .over,
            }
            return .into;
        }
    };
    n.names.forget();
    // The walk's own listing is the count of each directory it goes into.
    defer n.budget.end();
    errdefer n.budget.abandon();
    var registering: Registering = .{ .n = n, .io = io, .id = id, .root = root, .covering = covering, .recursive = n.recursive(id), .batch = batch };
    try walk.treeWithHoles(*Registering, false, Registering.visit, Registering.hole, n.gpa, io, root, &registering);
    if (registering.root_refused) |refused| return refused;
}

/// Stops watching `id` and releases its kernel watches.
pub fn remove(n: *Inotify, io: Io, id: WatchId) void {
    _ = io; // Every backend takes it; this one closes nothing through it.
    var watch = n.watches.fetchSwapRemove(id) orelse return;
    n.removeWatchDescriptors(id, &watch.value);
    n.budget.release(*const Inotify, stillCounted, watch.value.root, n);
    n.budget.leave(watch.value.root, id);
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
        // A watch that does not recurse has nothing below its root.
        if (watch.recursive) {
            var below = n.places.below(watch.root);
            while (below.next()) |place| {
                // Patterns only: an error path cannot ask a question that
                // fails. A registration the ignore files would prune stays,
                // a cost and never a hole.
                if (!holds(place, id) or path_cmp.eql(place.path, watch.root)) continue;
                if (previous.ends(watch.root, place.path) or previous.prunesWithoutReading(previous.policy, watch.root, place.path)) n.releaseAt(place, id);
            }
        }
        n.budget.release(*const Inotify, stillCounted, watch.root, n);
    }

    // A watch that has stopped holds nothing, its root included, and a new
    // filter does not start it again.
    n.heedRules(&watch.filter);
    if (n.widened) try n.widen(id, watch);
    if (watch.recursive and watch.target == .directory and n.rootDescriptor(id) != null) {
        try n.coverTree(io, id, watch.root, .{ .counted = true }, batch);
    }
    // Every registration is decided before any is dropped: a question that
    // fails leaves the watch to the rollback above. A place in the list has
    // the watch's own registration, so dropping another leaves it be.
    var rejected: std.ArrayList(*Places.Node) = .empty;
    defer rejected.deinit(n.gpa);
    if (watch.recursive) {
        var below = n.places.below(watch.root);
        while (below.next()) |place| {
            if (!holds(place, id) or path_cmp.eql(place.path, watch.root)) continue;
            if (n.ended(id, place.path) or try n.pruned(io, id, place.path)) try rejected.append(n.gpa, place);
        }
    }
    for (rejected.items) |place| n.releaseAt(place, id);
    n.budget.release(*const Inotify, stillCounted, watch.root, n);
    previous.deinit();
}

/// Has the kernel say of the root of `watch` what is asked for now, as
/// `coverTree` does for each directory below it.
fn widen(n: *Inotify, id: WatchId, watch: *const Watch) contract.AddError!void {
    const held = n.rootDescriptor(id) orelse return;
    const found = n.kernelWatch(watch.root, n.mask | linux.IN.MASK_ADD) catch |err| switch (err) {
        // The root is not at its name any more, and a record of that is to
        // be read. The last is another there, that would take a watch of its own.
        error.FileNotFound, error.NotDir, error.WatchLimitReached => return,
        else => return err,
    };
    if (found != held) n.letGo(found);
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

    // A directory before what is in it, and with everything below it: a name
    // through one that has gone is not a name in this tree, wherever it
    // leads.
    var below = n.places.below(watch.root);
    while (below.next()) |place| {
        if (n.stands(place, id)) continue;
        below.over();
        n.budget.forget(place.path);
        n.forgetSubtree(id, place.path);
    }
    // Nothing in the walk adds or removes a watch: `watch` stays good.
    watch.put_off = false;
    n.coverTree(io, id, watch.root, .{ .counted = true }, batch) catch |err| switch (err) {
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
    for (n.holdersAt(watch.root)) |holder| if (holder.watch == id) return holder.wd;
    return null;
}

/// What the watches have registered at `subject`.
fn holdersAt(n: *const Inotify, subject: []const u8) []const Holder {
    const holders = n.places.getPtr(subject) orelse return &.{};
    return holders.items;
}

/// Whether the watch `id` has something registered at `place`.
fn holds(place: *const Places.Node, id: WatchId) bool {
    for (place.value.?.items) |holder| if (holder.watch == id) return true;
    return false;
}

/// Whether the path of `place` still leads to everything the watch `id` has
/// registered there. See `leadsTo`.
fn stands(n: *const Inotify, place: *const Places.Node, id: WatchId) bool {
    for (place.value.?.items) |holder| {
        if (holder.watch == id and !n.leadsTo(place.path, holder.wd)) return false;
    }
    return true;
}

/// Whether the kernel still watches `dir` for a watch that is left, so
/// that its count outlives the watch being removed. See
/// `Budget.release`.
fn stillCounted(n: *const Inotify, dir: []const u8) bool {
    return n.holdersAt(dir).len != 0;
}

/// Whether `subject` is outside what the watch `id` is about, so no
/// event for it is reported. See `@import("../options.zig").AddOptions.filter`.
fn excluded(n: *Inotify, io: Io, id: WatchId, subject: []const u8, known: CompiledFilter.Known) CompiledFilter.QueryError!bool {
    const watch = n.watches.get(id) orelse return false;
    if (watch.filter.isEmpty()) return false;
    const parent = std.Io.Dir.path.dirname(subject) orelse watch.root;
    return watch.filter.excludesKnown(io, n.names.policy(io, parent, watch.identity_override), watch.root, subject, known);
}

/// Whether a directory is so far outside the watch that it need not be
/// registered at all. See `CompiledFilter.prunes`.
fn pruned(n: *Inotify, io: Io, id: WatchId, subject: []const u8) CompiledFilter.QueryError!bool {
    const watch = n.watches.get(id) orelse return false;
    if (watch.filter.isEmpty()) return false;
    const parent = std.Io.Dir.path.dirname(subject) orelse watch.root;
    return watch.filter.prunesPolicy(io, n.names.policy(io, parent, watch.identity_override), watch.root, subject);
}

/// Whether the directory `subject` is as far down as the watch `id` goes, so
/// that it is not registered either. See `CompiledFilter.ends`.
fn ended(n: *const Inotify, id: WatchId, subject: []const u8) bool {
    const watch = n.watches.getPtr(id) orelse return false;
    return watch.filter.ends(watch.root, subject);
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
    try n.collect(io, batch, wakeup, timeout.toDeadline(io), protection);
    // Whatever is still held when the wait is over never found its other
    // half, however many reads it waited through.
    try n.flushRenames(io, batch);
    try n.flushNameless(io, batch);
}

/// Whether something read is held for a record that may still come.
fn undecided(n: *const Inotify) bool {
    return n.pending_renames.count() != 0 or n.nameless.count() != 0;
}

fn collect(n: *Inotify, io: Io, batch: *Batch, wakeup: *reactor.Wake, until: Io.Timeout, protection: Io.CancelProtection) contract.PollError!void {
    const before = batch.revision;
    var patience: timing.Patience = .{};

    while (true) {
        // What is still held is of a wait that was canceled.
        if (n.read_len != 0 or n.undecided()) {
            _ = try n.read(io, batch);
            const woken = try n.awaitPartners(io, batch, wakeup, protection);
            if (woken or batch.revision != before or n.undecided()) return;
        }
        // A timeout already run out still gets one look.
        const member = try timing.ready(io, &.{ .{ .readable = n.ifd }, .{ .wake = wakeup } }, until, protection) orelse return;
        const woken = member == 1;
        if (!woken and !try n.read(io, batch)) continue;
        // A half alone is something to report: the entry moved out of the
        // watch, and a wait with no deadline would keep that to itself. So is
        // a root that is not at its name.
        if (!woken and batch.revision == before and !n.undecided()) {
            if (try patience.over(io, wakeup, until, protection)) return;
            continue;
        }
        _ = try n.awaitPartners(io, batch, wakeup, protection);
        return;
    }
}

/// How long a rename's first half is held for its second, and how many
/// times in a row. The kernel queues the two one after the other, so what is
/// missing is there within microseconds: the grace is for the renaming
/// thread to be scheduled. Paid only for a half that is alone, and for a root
/// removed while a process has it open.
const grace_ms = 25;
const grace_rounds = 4;

/// Reads on while a rename has only its first half, or a root is not at its
/// name and nothing read says that it moved: deciding at once would turn a
/// rename into a removal on a backend that says it tells the two apart. A
/// descriptor that always has more to read ends it about when the rounds would.
/// True when that did, or `wakeup`, which the wait that saw it has consumed.
fn awaitPartners(n: *Inotify, io: Io, batch: *Batch, wakeup: *reactor.Wake, protection: Io.CancelProtection) contract.PollError!bool {
    const until = timing.within(grace_ms * grace_rounds).toDeadline(io);
    var patience: timing.Patience = .{};
    var round: usize = 0;
    while (n.undecided()) {
        if (try n.read(io, batch)) {
            // The wake is the next wait's where there is no more to wait for.
            if (!n.undecided()) break;
            if (try patience.over(io, wakeup, until, protection)) return true;
            continue;
        }
        if (round == grace_rounds) break;
        round += 1;
        const member = try timing.ready(io, &.{ .{ .readable = n.ifd }, .{ .wake = wakeup } }, timing.within(grace_ms), protection) orelse break;
        if (member == 1) return true;
    }
    return false;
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
    n.names.forget();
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
    /// The absolute path of the entry, in `named` until the next is decoded.
    path: []const u8,
    /// The filter leaves the entry out: it is not reported, but is part of
    /// the watch for what is wanted below it, or can lead there.
    out: bool,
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
    if (event.mask & linux.IN.ISDIR != 0) n.names.forget();
    if (event.mask & (linux.IN.DELETE_SELF | linux.IN.UNMOUNT | linux.IN.IGNORED) != 0) n.dropAbove(event.wd);
    if (event.name) |name| if (event.mask & linux.IN.DELETE != 0) try n.unseat(io, event.wd, name, batch);
    // Copied: what a record says changes the registrations.
    const owners = try n.ownersOf(event.wd) orelse return;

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
            // A file goes by every name it has, and it can be another of
            // them that moved.
            const stays = n.leadsTo(watch.root, event.wd);
            try batch.push(n.gpa, io, owner.watch, owner.path, if (stays) .attributes else .renamed, watch.target);
            _ = n.nameless.swapRemove(owner.watch);
            if (!stays) n.retire(owner.watch);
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
        if (try n.unlinked(event, owner)) continue;
        const change = (try n.decode(io, event, owner)) orelse continue;
        const paired = try n.pair(io, &change, batch);
        try n.emit(io, change, paired, batch);
        try n.bookkeep(io, change, paired, batch);
    }
}

/// Holds the watch whose root the record is about where the root is not at its
/// name any more, and answers whether it did.
///
/// `IN_DELETE_SELF` waits for the last process that has the file open. What
/// the kernel says of a file at once is that its number of names changed. The
/// record is the same for its other metadata, and the name can have moved
/// since: the record of the move is then still to be read, in this read or in
/// a later one, and is what the watch ends with.
fn unlinked(n: *Inotify, event: records.Record, owner: Owner) Allocator.Error!bool {
    if (event.name != null or event.mask & linux.IN.ATTRIB == 0) return false;
    const watch = n.rootedAt(owner) orelse return false;
    if (n.leadsTo(watch.root, event.wd)) return false;
    try n.nameless.put(n.gpa, owner.watch, event.wd);
    return true;
}

/// Has the kernel say when the directory the watch `id` is on is removed from
/// the directory it is in, which `IN_DELETE_SELF` does only once no process has
/// it open. Where that one cannot be watched the later record is what there is:
/// it is not this process's to read, a link, or one more than the user may have.
/// `lookout.Watcher.add` says what that comes to.
fn listenAbove(n: *Inotify, id: WatchId) contract.AddError!void {
    const watch = n.watches.getPtr(id).?;
    const dir = std.Io.Dir.path.dirname(watch.root) orelse return;
    const wd = n.kernelWatch(dir, above_mask | linux.IN.MASK_ADD) catch |err| switch (err) {
        error.AccessDenied, error.NotDir, error.WatchLimitReached => return,
        else => return err,
    };
    errdefer n.letGo(wd);
    const slot = try n.above.getOrPut(n.gpa, wd);
    if (!slot.found_existing) slot.value_ptr.* = .empty;
    errdefer if (slot.value_ptr.items.len == 0) {
        _ = n.above.swapRemove(wd);
    };
    try slot.value_ptr.append(n.gpa, id);
    watch.above = wd;
    // Removed before anybody was listening.
    if (!n.leadsTo(watch.root, n.rootDescriptor(id).?)) return error.FileNotFound;
}

/// Ends each watch on the directory `name`, which was removed from the one
/// that `wd` watches. One made again and watched since is another.
fn unseat(n: *Inotify, io: Io, wd: i32, name: []const u8, batch: *Batch) Batch.PushError!void {
    var i = (n.above.getPtr(wd) orelse return).items.len;
    while (i > 0) {
        i -= 1;
        // Read each time: a watch that ends leaves the list, and the last
        // takes the list with it.
        const id = (n.above.getPtr(wd) orelse return).items[i];
        const watch = n.watches.getPtr(id).?;
        if (!std.mem.eql(u8, std.Io.Dir.path.basename(watch.root), name)) continue;
        const held = n.rootDescriptor(id) orelse continue;
        if (n.leadsTo(watch.root, held)) continue;
        try batch.push(n.gpa, io, id, watch.root, .removed, watch.target);
        n.retire(id);
    }
}

/// Takes the watch `id` off the directory its root is in. See `listenAbove`.
fn leaveAbove(n: *Inotify, id: WatchId, watch: *Watch) void {
    const wd = watch.above orelse return;
    watch.above = null;
    const ids = n.above.getPtr(wd) orelse aegis.assert.never("a watch is listed where it says it is");
    const at = std.mem.findScalar(WatchId, ids.items, id) orelse aegis.assert.never("a watch is listed where it says it is");
    _ = ids.swapRemove(at);
    if (ids.items.len != 0) return;
    ids.deinit(n.gpa);
    _ = n.above.swapRemove(wd);
    n.letGo(wd);
}

/// Forgets a directory watches are in that the kernel has already let go of.
fn dropAbove(n: *Inotify, wd: i32) void {
    var entry = n.above.fetchSwapRemove(wd) orelse return;
    for (entry.value.items) |id| n.watches.getPtr(id).?.above = null;
    entry.value.deinit(n.gpa);
}

/// Takes `wd` off the kernel where nothing has it.
fn letGo(n: *const Inotify, wd: i32) void {
    if (n.wds.contains(wd) or n.above.contains(wd)) return;
    _ = linux.inotify_rm_watch(n.ifd, wd);
}

/// Has the kernel say no more of `wd`, which no watch is on any longer, than
/// the watches in it need: see `listenAbove`.
fn narrow(n: *const Inotify, wd: i32) void {
    const ids = n.above.getPtr(wd) orelse return;
    const watch = n.watches.getPtr(ids.items[0]) orelse return;
    const dir = std.Io.Dir.path.dirname(watch.root) orelse return;
    // Asked first, which takes nothing off what is there: another directory by
    // now can be one a watch is on, and narrowed it would say no more to it.
    if (!n.leadsTo(dir, wd)) return;
    // Left wide it says more than is needed, and nothing is lost.
    _ = n.kernelWatch(dir, above_mask) catch |err| trace.log("inotify not narrowed wd={d} path={s} err={t}", .{ wd, dir, err });
}

/// Reads the flags, and answers everything that is over before an entry
/// is named: the queue overflowing, a watch going away, and the watched
/// path itself being deleted or moved.
fn decode(n: *Inotify, io: Io, event: records.Record, owner: Owner) contract.PollError!?Change {
    const watch = owner.watch;
    const base = owner.path;
    n.named.clearRetainingCapacity();
    try n.named.appendSlice(n.gpa, base);
    if (event.name) |name| {
        if (!std.mem.endsWith(u8, base, "/")) try n.named.append(n.gpa, '/');
        try n.named.appendSlice(n.gpa, name);
    }
    const full: []const u8 = n.named.items;

    // An ignore file changed is a change to the rules, reported or not, and so
    // is another directory at a name.
    const moves = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO;
    if (n.watches.get(watch)) |held| held.filter.noticeEvent(held.root, full, if (event.mask & moves != 0) .name else .contents);
    // Excluded before anything is reported, registered or counted: the
    // path is not part of this watch at all.
    const vanished = event.mask & (linux.IN.DELETE | linux.IN.MOVED_FROM) != 0;
    const known: CompiledFilter.Known = if (event.name == null or vanished or event.mask & linux.IN.ISDIR != 0) .unknown else .file;
    const out = try n.excluded(io, watch, full, known);
    if (out and try n.pruned(io, watch, full)) return null;

    return .{
        .watch = watch,
        .wd = event.wd,
        .dir = base,
        .path = full,
        .out = out,
        .named = event.name != null,
        .cookie = event.cookie,
        .is_dir = event.mask & linux.IN.ISDIR != 0,
        .appeared = event.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0,
        .vanished = vanished,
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
        const keeps_to = !change.out;
        const keeps_from = !try n.excluded(io, change.watch, half.path, .unknown);
        if (keeps_to and keeps_from) {
            try batch.pushRename(n.gpa, io, change.watch, change.path, half.path, change.target());
        } else if (keeps_to) {
            try batch.push(n.gpa, io, change.watch, change.path, .created, change.target());
        } else if (keeps_from) {
            try batch.push(n.gpa, io, change.watch, half.path, .removed, change.target());
        }
        if (!keeps_to) try batch.leaveOut(n.gpa, io, change.watch, change.path, .created);
        if (!keeps_from) try batch.leaveOut(n.gpa, io, change.watch, half.path, .removed);
        if (change.is_dir) _ = try n.revisit(io, change.watch, half.path, batch);
        _ = n.pending_renames.swapRemove(key);
        n.gpa.free(half.path);
        return true;
    }
    return false;
}

/// Reports what happened to the entry, for everything a pairing did not
/// already answer.
fn emit(n: *Inotify, io: Io, change: Change, paired: bool, batch: *Batch) contract.PollError!void {
    if (change.out) {
        // A link is made to lead elsewhere by another put in its place.
        if (!paired and (change.appeared or change.vanished))
            try batch.leaveOut(n.gpa, io, change.watch, change.path, if (change.appeared) .created else .removed);
        return;
    }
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
    // Only asked for when `@import("../options.zig").Options.kinds` chose it, so a
    // watcher that did not never sees one of these.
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
    // is what the listing backends do. It is said once, and once more when
    // the directory is within the budget again. The count itself moved in
    // `handle`, once for the folder. A change to a watched file is no
    // entry of anything: the file is no directory, and has no count.
    if (change.named) {
        const standing = try n.budget.note(io, change.dir, std.Io.Dir.path.basename(change.path), .unchanged);
        if (try n.budget.owes(change.dir, change.watch, standing)) {
            const watch = n.watches.get(change.watch) orelse return;
            try batch.push(n.gpa, io, change.watch, watch.root, .overflow, watch.target);
            n.budget.said(change.dir, change.watch, standing);
        }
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
/// It is good until the next one is made.
fn ownersOf(n: *Inotify, wd: i32) Allocator.Error!?[]const Owner {
    const registration = n.wds.getPtr(wd) orelse return null;
    const held = registration.owners.items;
    var bytes: usize = 0;
    for (held) |owner| bytes += owner.path.len;
    n.owners.clearRetainingCapacity();
    n.owner_paths.clearRetainingCapacity();
    try n.owners.ensureUnusedCapacity(n.gpa, held.len);
    // Whole at once, so that no path moves as the next is copied.
    try n.owner_paths.ensureUnusedCapacity(n.gpa, bytes);
    for (held) |owner| {
        const at = n.owner_paths.items.len;
        n.owner_paths.appendSliceAssumeCapacity(owner.path);
        n.owners.appendAssumeCapacity(.{ .watch = owner.watch, .path = n.owner_paths.items[at..] });
    }
    return n.owners.items;
}

/// Releases every kernel watch of a watch whose root is no longer at its
/// name, or can no longer be looked into. The watch has stopped: what is
/// still below the root goes on changing under names that are not the
/// watch's any more. The id stays until `remove`.
fn retire(n: *Inotify, id: WatchId) void {
    const watch = n.watches.getPtr(id) orelse return;
    n.removeWatchDescriptors(id, watch);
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
        if (!try n.excluded(io, key.watch, half.path, .unknown)) try batch.push(
            n.gpa,
            io,
            key.watch,
            half.path,
            .removed,
            if (half.is_dir) .directory else .file,
        ) else try batch.leaveOut(n.gpa, io, key.watch, half.path, .removed);
        if (half.is_dir and try n.revisit(io, key.watch, half.path, batch) and !try n.excluded(io, key.watch, half.path, .unknown))
            try batch.push(n.gpa, io, key.watch, half.path, .created, .directory);
        n.pending_renames.swapRemoveAt(0);
        n.gpa.free(half.path);
    }
}

/// Ends every watch held in `nameless`, no record having said that its root
/// moved: the name was removed. One whose name leads to the root again goes on,
/// and only its metadata changed.
fn flushNameless(n: *Inotify, io: Io, batch: *Batch) Batch.PushError!void {
    while (n.nameless.count() != 0) {
        const id = n.nameless.keys()[0];
        const watch = n.watches.getPtr(id) orelse aegis.assert.never("a watch that is let go of is held no longer");
        const stays = n.leadsTo(watch.root, n.nameless.values()[0]);
        try batch.push(n.gpa, io, id, watch.root, if (stays) .attributes else .removed, watch.target);
        n.nameless.swapRemoveAt(0);
        if (!stays) n.retire(id);
    }
}

/// Registers directories that appeared inside a recursive watch, and
/// reports whatever is already inside them as created -- a directory can
/// be populated before the watch on it exists, and those events would
/// otherwise be lost. One that cannot be listed is let go of and reported,
/// or put off, `root` among them: `forgo`.
fn adopt(n: *Inotify, io: Io, id: WatchId, root: []const u8, batch: *Batch) contract.PollError!void {
    if (n.ended(id, root)) return;
    switch (try n.cover(io, id, root, batch)) {
        .new, .held => {},
        .gone, .refused => return,
    }
    // The walk's own listing is the count of each directory it goes into.
    try n.budget.begin(root);
    defer n.budget.end();
    errdefer n.budget.abandon();

    const Adopting = struct {
        n: *Inotify,
        io: Io,
        id: WatchId,
        batch: *Batch,

        const Self = @This();

        fn hole(a: *Self, dir: []const u8, refused: walk.Refused) walk.Ended!void {
            a.n.budget.partial(dir);
            try a.n.forgo(a.io, a.id, dir, refused, a.batch);
        }

        fn visit(a: *Self, entry: walk.Entry) walk.Ended!walk.Step {
            // Whatever the filter says of the name: it is an entry.
            try a.n.budget.found(entry.dir, entry.name);
            if (try a.n.pruned(a.io, a.id, entry.path)) return .over;
            if (!try a.n.excluded(a.io, a.id, entry.path, .of(entry.kind))) {
                try a.batch.push(a.n.gpa, a.io, a.id, entry.path, .created, .of(entry.kind));
            }
            if (entry.kind != .directory or a.n.ended(a.id, entry.path)) return .over;
            switch (try a.n.cover(a.io, a.id, entry.path, a.batch)) {
                .new, .held => try a.n.budget.begin(entry.path),
                .gone, .refused => return .over,
            }
            return .into;
        }
    };
    var adopting: Adopting = .{ .n = n, .io = io, .id = id, .batch = batch };
    try walk.treeWithHoles(*Adopting, false, Adopting.visit, Adopting.hole, n.gpa, io, root, &adopting);
}

/// Registers what is at `subject`, a name a directory was moved from, where
/// that is a directory again, and answers whether it is.
///
/// Two names exchanged are two moves, and the one from a name can be read
/// after the one to it: what the first registered there is then let go of
/// with what the name had led to, and no record after them names it.
fn revisit(n: *Inotify, io: Io, id: WatchId, subject: []const u8, batch: *Batch) contract.PollError!bool {
    if (!n.recursive(id) or n.ended(id, subject) or try n.pruned(io, id, subject)) return false;
    try n.adopt(io, id, subject, batch);
    for (n.holdersAt(subject)) |holder| {
        if (holder.watch == id) break;
    } else return false;
    // The same two records left its name out of the directory's count.
    if (std.Io.Dir.path.dirname(subject)) |dir| {
        if (n.budget.count(dir) != null) _ = try n.budget.note(io, dir, std.Io.Dir.path.basename(subject), .appeared);
    }
    return true;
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
    const new = n.register(id, subject, .directory) catch |err| switch (err) {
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
/// it and below it, so that what was reported is what is so. `subject` is not
/// the path of a place: that is freed here.
fn lose(n: *Inotify, io: Io, id: WatchId, subject: []const u8, why: lookout.Refusal, batch: *Batch) Batch.PushError!void {
    try batch.trouble(n.gpa, io, id, subject, why, .directory);
    n.forgetSubtree(id, subject);
    n.budget.forget(subject);
}

/// Has the watch `id` watch `watched`, which is a `target`, and answers
/// whether that is new to it. The path is copied. On failure nothing is
/// registered that was not, by lookout or by the kernel.
fn register(n: *Inotify, id: WatchId, watched: []const u8, target: Target) contract.AddError!bool {
    // What was a directory when it was listed or reported can be a file by
    // now, and is then not what was meant.
    // Only a root is a file, and its link count is what says that its name
    // went while a process has it open: see `unlinked`.
    const only: u32 = if (target == .directory) linux.IN.ONLYDIR else linux.IN.ATTRIB;
    // Added to what is asked of the object already, which may be a watched
    // file under another name.
    const wd = try n.kernelWatch(watched, n.mask | only | linux.IN.MASK_ADD);
    const holder: Holder = .{ .watch = id, .wd = wd };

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
            const settled = try n.settle(watched, holder);
            n.vacate(owner.path, holder);
            owner.path = settled;
            return true;
        }
        try registration.owners.ensureUnusedCapacity(n.gpa, 1);
        registration.owners.appendAssumeCapacity(.{ .watch = id, .path = try n.settle(watched, holder) });
        return true;
    }

    errdefer n.letGo(wd);
    var owners: std.ArrayList(Owner) = try .initCapacity(n.gpa, 1);
    errdefer owners.deinit(n.gpa);
    try n.wds.ensureUnusedCapacity(n.gpa, 1);
    // The last that can fail: what follows puts the owner beside its holder.
    owners.appendAssumeCapacity(.{ .watch = id, .path = try n.settle(watched, holder) });
    n.wds.putAssumeCapacityNoClobber(wd, .{ .owners = owners });
    return true;
}

/// Puts `holder` at `subject` and answers the place's own copy of the path,
/// which is there for as long as the holder is. On failure it is not there.
fn settle(n: *Inotify, subject: []const u8, holder: Holder) Allocator.Error![]const u8 {
    if (n.places.get(subject)) |place| {
        try place.value.?.append(n.gpa, holder);
        return place.path;
    }
    var holders: std.ArrayList(Holder) = try .initCapacity(n.gpa, 1);
    errdefer holders.deinit(n.gpa);
    holders.appendAssumeCapacity(holder);
    const place = try n.places.put(n.gpa, subject, holders);
    return place.path;
}

/// Takes `holder` from `subject`, its owner's path, which is freed when
/// nothing else is registered there.
fn vacate(n: *Inotify, subject: []const u8, holder: Holder) void {
    const place = n.places.get(subject) orelse aegis.assert.never("an owner's path is a place");
    const holders = &place.value.?;
    const at = for (holders.items, 0..) |held, i| {
        if (held.watch == holder.watch and held.wd == holder.wd) break i;
    } else aegis.assert.never("an owner is a holder at its path");
    _ = holders.swapRemove(at);
    if (holders.items.len != 0) return;
    holders.deinit(n.gpa);
    n.places.remove(n.gpa, place);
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
    // Everything a descriptor is held for asks for as much, so one that is
    // held goes on as it is.
    const found = n.kernelWatch(subject, linux.IN.DELETE | linux.IN.DONT_FOLLOW | linux.IN.MASK_ADD) catch |err| return switch (err) {
        // The last is a directory that would take a watch of its own.
        error.FileNotFound, error.NotDir, error.WatchLimitReached => false,
        else => true,
    };
    // Asked about and not wanted: whoever wants it registers it.
    n.letGo(found);
    return found == wd;
}

/// Forgets a watch the kernel has already dropped.
fn drop(n: *Inotify, wd: i32) void {
    var entry = n.wds.fetchSwapRemove(wd) orelse return;
    for (entry.value.owners.items) |owner| n.vacate(owner.path, .{ .watch = owner.watch, .wd = wd });
    entry.value.owners.deinit(n.gpa);
}

/// Drops one caller watch's ownership of `root` and everything below it, at
/// the cost of what is registered there. `root` can be a place's own path:
/// it is not read once anything is freed.
fn forgetSubtree(n: *Inotify, id: WatchId, root: []const u8) void {
    var below = n.places.below(root);
    while (below.next()) |place| n.releaseAt(place, id);
}

/// Drops every kernel watch belonging to `watch`, one of the caller's, whose
/// id is `id`: all of them are at its root or below it, but for the one on the
/// directory the root is in.
fn removeWatchDescriptors(n: *Inotify, id: WatchId, watch: *Watch) void {
    _ = n.nameless.swapRemove(id);
    n.leaveAbove(id, watch);
    if (watch.recursive) return n.forgetSubtree(id, watch.root);
    // What is below the root is other watches'.
    if (n.places.get(watch.root)) |place| n.releaseAt(place, id);
}

/// Drops what the watch `id` has at `place`, which goes with the last that
/// any watch has there.
fn releaseAt(n: *Inotify, place: *Places.Node, id: WatchId) void {
    // From the last, so a removal moves in only a holder looked at already.
    // While any is still to be looked at, the place is there.
    var i: usize = place.value.?.items.len;
    while (i > 0) {
        i -= 1;
        const holder = place.value.?.items[i];
        if (holder.watch == id) n.release(holder.wd, id);
    }
}

/// Takes the watch `id` off the descriptor `wd`, and `wd` off the kernel
/// when no other watch is on it.
fn release(n: *Inotify, wd: i32, id: WatchId) void {
    const registration = n.wds.getPtr(wd) orelse aegis.assert.never("a holder's descriptor is registered");
    const at = for (registration.owners.items, 0..) |held, i| {
        if (held.watch == id) break i;
    } else aegis.assert.never("a holder is an owner of its descriptor");
    const owner = registration.owners.orderedRemove(at);
    n.vacate(owner.path, .{ .watch = id, .wd = wd });
    if (registration.owners.items.len != 0) return;
    registration.owners.deinit(n.gpa);
    _ = n.wds.swapRemove(wd);
    n.letGo(wd);
    n.narrow(wd);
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
