//! The paths one `lookout.Watcher` holds an individual registration for.
//!
//! A watch is one path the caller asked for; a node is one path the
//! operating system is told about. For a file, or for a non-recursive
//! directory, they are the same thing. For a recursive directory watch
//! there is one node per directory in the tree, because neither `kqueue`
//! nor `inotify` recurses on its own.
//!
//! The `kqueue` and `poll` backends share this; `inotify` keeps its own
//! table keyed by the kernel's watch descriptors, with one by path beside it.

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const assert = aegis.assert.invariant;
const Io = std.Io;

const lookout = @import("types.zig");
const Batch = @import("Batch.zig");
const Filter = @import("Filter.zig");
const identity = @import("identity.zig");
const CompiledFilter = @import("CompiledFilter.zig");
const Snapshot = @import("Snapshot.zig");
const stamp = @import("stamp.zig");
const path_cmp = @import("path.zig");
const refusal = @import("refusal.zig");
const AddOptions = @import("options.zig").AddOptions;
const Refusal = lookout.Refusal;
const Target = lookout.Target;
const WatchId = lookout.WatchId;

const Tree = @This();

gpa: Allocator,
/// Mirrors `@import("options.zig").Options.max_dir_entries`.
max_dir_entries: usize,
/// Whether a directory node also gets a node per regular file inside it.
///
/// The `kqueue` backend needs this: `EVFILT_VNODE` on a directory fires
/// when an entry appears, disappears or is renamed, and says nothing when
/// an entry's contents change, so a file inside a watched directory is
/// only seen to be modified if it is watched itself. The `poll` backend
/// re-stats every entry anyway and leaves this off.
track_entries: bool,
/// Polling enables content checks for timestamps within the snapshot tick.
check_contents: bool = false,
/// The largest file polling reads whole on every scan.
always_to: aegis.units.Bytes(u64) = .fromRaw(0),
/// Every registered path, keyed by an id that is never reused. The nodes
/// live in `pool`, so a node stays where it is while the table grows and
/// shrinks: its directory handle has one owner, at one address.
nodes: std.array_hash_map.Auto(NodeId, *Node),
/// Where the nodes live. A node's slot goes back when the node is dropped.
pool: std.heap.MemoryPool(Node) = .empty,
/// The node of each watch at each path, so that asking whether a path
/// is registered, or finding its node, costs one lookup rather than a
/// pass over every node: a tree of fifty thousand files once took
/// minutes to add, every file asking that of all the others. The path
/// a key holds is the node's own. One node per watch and path: a node
/// made where another is -- the name now naming an object of another
/// kind -- replaces it. See `insert`.
index: std.array_hash_map.Custom(Key, NodeId, KeyContext, true),
/// Told of each directory node once it is open and before it is listed, for a
/// backend the kernel tells of changes: what comes after the listing is then
/// the kernel's to report, and nothing falls between the two.
opened: ?*const fn (*Tree, NodeId) Allocator.Error!void = null,
/// Whether `dropped` is kept, for a backend that holds something per
/// node -- `kqueue`'s file descriptors -- and must let go of it when
/// the node goes.
keeps_dropped: bool = false,
/// The nodes dropped since the backend last took them. See
/// `takeDropped`.
dropped: std.ArrayList(NodeId) = .empty,
/// Set when `dropped` could not grow: which nodes went is then not
/// known, and the backend has to look at all of its own.
dropped_lost: bool = false,
/// The nodes the system would not have looked at when they were last asked
/// about, for a reason that passes. They stand as they were, and are to be
/// scanned again. See `postpone`.
postponed: std.array_hash_map.Auto(NodeId, void) = .empty,
/// The caller's watches, keyed by the id `lookout.Watcher.add` returned.
watches: std.array_hash_map.Auto(WatchId, Watch),
/// The next node id to issue, one per registered path and 64 bits wide: no
/// danger there, since no tree reaches the end of it. A checked issuer would
/// put `IdExhausted` into the error sets of every scan for a case that
/// cannot happen.
next_node: u64,
/// Scratch reused by every scan so that a steady-state watcher does not
/// allocate per event.
changes: std.ArrayList(Snapshot.Change),

/// Identifies one registered path within one tree. Never reused, so a
/// stale kernel event naming a freed node simply finds nothing.
pub const NodeId = aegis.id.Id(struct {}, u64);

pub const Key = struct {
    watch: WatchId,
    path: []const u8,
};

pub const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u32 {
        return @truncate(path_cmp.hashOwned(key.watch.raw(), key.path));
    }

    pub fn eql(_: KeyContext, a: Key, b: Key, _: usize) bool {
        return a.watch == b.watch and path_cmp.eql(a.path, b.path);
    }
};

/// What the caller asked for.
pub const Watch = struct {
    /// Absolute, canonical path, owned by the tree. This is the path
    /// `lookout.Kind.overflow` is reported against.
    root: []u8,
    target: Target,
    /// `@import("options.zig").AddOptions.recursive`.
    recursive: bool,
    /// `@import("options.zig").AddOptions.filter`, copied: the patterns are borrowed
    /// only for the duration of the `add` that supplied them.
    filter: CompiledFilter,
    identity_override: ?identity.Policy = null,
};

/// One registered path.
pub const Node = struct {
    /// The watch this node belongs to.
    watch: WatchId,
    /// Absolute path of this node, owned by the tree.
    path: []u8,
    /// Whether `dir` and `snapshot` or `meta` are the live fields.
    role: Role,
    /// Open directory handle, the node its one owner. Only meaningful
    /// when `role` is `directory`; on POSIX its `handle` is the descriptor
    /// a backend registers.
    dir: OwnedDir,
    /// The directory's remembered listing. Only meaningful when `role` is
    /// `directory`.
    snapshot: Snapshot,
    /// The file's remembered metadata. Only meaningful when `role` is
    /// `file`.
    meta: Snapshot.Meta,
    /// The node of the directory this one was listed in, or `null` for
    /// a watch's own root.
    parent: ?NodeId,
    /// The nodes listed in this one, so that dropping a directory costs
    /// what is below it and not a pass over every node.
    children: std.array_hash_map.Auto(NodeId, void) = .empty,
    names: identity.Capabilities = .{},
    policy: identity.Policy = .{},

    /// What a node stands for.
    pub const Role = enum { file, directory };
};

/// A directory handle with one owner, closed once.
pub const OwnedDir = aegis.own.Dir;

/// Errors adding a watch can return. A question to the watch's filter that
/// fails (`CompiledFilter.QueryError`, an ignore file read out of memory or
/// canceled) is among them already: `OutOfMemory` and `Canceled`.
pub const AddError = Allocator.Error || Io.Dir.OpenError || Io.Dir.StatFileError ||
    Io.Dir.RealPathFileAllocError || Snapshot.RefreshError || CompiledFilter.Error;

/// Errors rescanning a watch can return: memory, and a cancel. What the
/// file system refuses is told of the watch it is in. See `refused`.
pub const ScanError = Allocator.Error || CompiledFilter.QueryError;

/// A tree that holds nothing.
pub fn init(gpa: Allocator, max_dir_entries: usize, track_entries: bool) Tree {
    return .{
        .gpa = gpa,
        .max_dir_entries = max_dir_entries,
        .track_entries = track_entries,
        .nodes = .empty,
        .index = .empty,
        .watches = .empty,
        .next_node = 0,
        .changes = .empty,
    };
}

/// Closes every directory handle and frees every path.
pub fn deinit(t: *Tree, io: Io) void {
    for (t.nodes.values()) |node| t.destroy(io, node);
    t.nodes.deinit(t.gpa);
    t.pool.deinit(t.gpa);
    t.index.deinit(t.gpa);
    t.dropped.deinit(t.gpa);
    t.postponed.deinit(t.gpa);
    for (t.watches.values()) |*watch| {
        t.gpa.free(watch.root);
        watch.filter.deinit();
    }
    t.watches.deinit(t.gpa);
    Snapshot.freeChanges(t.gpa, &t.changes);
    t.changes.deinit(t.gpa);
    t.* = undefined;
}

/// Registers `abs_path` under `id`, appending the ids of every node
/// created to `added`. The path is copied; the caller keeps its own.
///
/// When `recursive` and the path is a directory, every directory below it
/// becomes a node too. On failure nothing is left registered.
pub fn addWatch(
    t: *Tree,
    io: Io,
    id: WatchId,
    abs_path: []const u8,
    options: AddOptions,
    added: *std.ArrayList(NodeId),
    batch: *Batch,
) Tree.AddError!void {
    const taken = stamp.now(io);
    const stat = try Io.Dir.cwd().statFile(io, abs_path, .{});
    const recursive = options.recursive;

    const root = try t.gpa.dupe(u8, abs_path);
    errdefer t.gpa.free(root);
    var filter = try CompiledFilter.compilePolicy(t.gpa, options.filter, identity.read(io, abs_path).policy(options.identity));
    errdefer filter.deinit();
    try t.watches.put(t.gpa, id, .{
        .root = root,
        .target = .of(stat.kind),
        .recursive = recursive,
        .filter = filter,
        .identity_override = options.identity,
    });
    errdefer _ = t.watches.swapRemove(id);

    const start = added.items.len;
    errdefer t.rollback(io, added, start);

    const node_path = try t.gpa.dupe(u8, abs_path);
    {
        // Scoped so that the node takes ownership on success and this
        // frees it on failure, without the two ever both happening.
        errdefer t.gpa.free(node_path);
        if (stat.kind != .directory) {
            _ = try t.createFile(io, id, null, node_path, try Snapshot.capture(io, .cwd(), abs_path, stat, taken, t.reading(), null), added);
            return;
        }
        _ = try t.createDirectory(io, id, null, node_path, added, batch);
    }
    // The initial listing of each directory is the list of subdirectories
    // to descend into, so the walk costs no extra syscalls. The frontier
    // is an index into `added` rather than a pointer because creating a
    // node can rehash `nodes`.
    var frontier = start;
    while (recursive and frontier < added.items.len) : (frontier += 1) {
        try t.descend(io, added.items[frontier], added, batch);
    }
    if (options.existing) try t.tellListed(io, added.items[start..], batch);
}

/// Tells each entry the directory nodes `ids` were listed with as existing.
/// Those listings are what the next ones are compared with, so whatever
/// becomes of an entry told here is told as well.
fn tellListed(t: *Tree, io: Io, ids: []const NodeId, batch: *Batch) Batch.PushError!void {
    for (ids) |id| {
        const node = t.nodes.get(id) orelse continue;
        if (node.role != .directory) continue;
        for (node.snapshot.entries.keys(), node.snapshot.entries.values()) |name, meta| {
            const child = try std.Io.Dir.path.join(t.gpa, &.{ node.path, name });
            defer t.gpa.free(child);
            if (try t.excludedKnown(io, node.watch, child, .of(meta.file_kind))) continue;
            try batch.deferChange(t.gpa, io, node.watch, child, .existing, null, .of(meta.file_kind));
        }
    }
}

/// Undoes the nodes one `addWatch` created, for an `addWatch` that fails
/// partway: a half-registered watch would report a fraction of a tree.
fn rollback(t: *Tree, io: Io, added: *std.ArrayList(NodeId), start: usize) void {
    for (added.items[start..]) |node_id| {
        const at = t.nodes.getIndex(node_id) orelse continue;
        t.dropAt(io, at);
    }
    added.shrinkRetainingCapacity(start);
}

/// Creates a node for every subdirectory already listed in `parent`'s
/// snapshot.
fn descend(t: *Tree, io: Io, parent_id: NodeId, added: *std.ArrayList(NodeId), batch: *Batch) AddError!void {
    const parent = t.nodes.get(parent_id) orelse return;
    if (parent.role != .directory) return;
    const watch = parent.watch;
    const parent_path = parent.path;
    if (t.endsBelow(watch, parent_path)) return;

    var i: usize = 0;
    while (true) : (i += 1) {
        // Re-resolved each round: `createDirectory` can rehash `nodes`.
        const node = t.nodes.get(parent_id) orelse return;
        if (i >= node.snapshot.entries.count()) break;
        if (node.snapshot.entries.values()[i].file_kind != .directory) continue;
        const name = node.snapshot.entries.keys()[i];
        const child_path = try std.Io.Dir.path.join(t.gpa, &.{ parent_path, name });
        errdefer t.gpa.free(child_path);
        // An excluded directory is not opened and not registered, which
        // is the whole point of filtering here rather than on the way
        // out: the tree below it costs nothing.
        if (try t.pruned(io, watch, child_path)) {
            t.gpa.free(child_path);
            continue;
        }
        if (t.hasNode(watch, child_path)) {
            t.gpa.free(child_path);
            continue;
        }
        _ = t.createDirectory(io, watch, parent_id, child_path, added, batch) catch |err| switch (err) {
            // A subdirectory that vanished between the listing and the
            // open is not an error; the parent's next scan reports it.
            // One that is not ours to read is neither, and it is not
            // nothing either: it is a hole in the watch, and saying so
            // is the difference between a quiet subtree and a silent one.
            error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.NotDir => {
                if (err != error.FileNotFound) {
                    try batch.trouble(t.gpa, io, watch, child_path, .of(err), .directory);
                }
                t.gpa.free(child_path);
                continue;
            },
            else => |e| return e,
        };
    }
}

/// Registers the directory at `path` and takes its listing. One past the
/// budget is said to be: an entry the listing did not come to has no node,
/// and nothing that happens in it alone would have the directory listed
/// again.
fn createDirectory(t: *Tree, io: Io, watch: WatchId, parent: ?NodeId, path: []u8, added: *std.ArrayList(NodeId), batch: *Batch) AddError!NodeId {
    const opened = try Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    const names = identity.read(io, path);
    const id: NodeId = .fromRaw(t.next_node);
    // The node owns the handle from here, and `insert` closes it if it fails.
    try t.insert(io, id, .{
        .watch = watch,
        .path = path,
        .role = .directory,
        .names = names,
        .policy = names.policy(t.watches.get(watch).?.identity_override),
        .dir = .init(opened),
        .snapshot = .{ .entries = .empty, .truncated = false, .check_contents = t.check_contents, .always_to = t.always_to },
        .meta = undefined,
        .parent = parent,
    });
    errdefer {
        // The path is still the caller's; the children, if any, have been
        // rolled back.
        const node = t.nodes.get(id).?;
        t.unlink(id, node);
        _ = t.nodes.swapRemove(id);
        t.release(io, node);
        t.noteDropped(id);
    }
    t.next_node += 1;
    if (t.opened) |opened_hook| try opened_hook(t, id);

    // The listing taken here is the baseline: the caller asked to be told
    // what changes from now on, not what already exists. It goes into a
    // local list rather than `t.changes`, which a scan in progress above
    // this call is iterating.
    var baseline: std.ArrayList(Snapshot.Change) = .empty;
    defer {
        Snapshot.freeChanges(t.gpa, &baseline);
        baseline.deinit(t.gpa);
    }
    const node = t.nodes.get(id).?;
    try node.snapshot.refresh(t.gpa, io, node.dir.borrow().*, t.max_dir_entries, &baseline);

    const start = added.items.len;
    try added.append(t.gpa, id);
    errdefer {
        // This scope still owns the directory's handle and snapshot, and
        // its caller still owns the path. Child nodes have already taken
        // theirs, so roll them back before releasing this directory.
        t.rollback(io, added, start + 1);
        added.shrinkRetainingCapacity(start);
    }
    if (t.track_entries) try t.trackEntries(io, id, added);
    if (node.snapshot.truncated)
        try batch.deferChange(t.gpa, io, watch, t.watchRoot(watch), .overflow, null, t.watchRootTarget(watch));
    return id;
}

/// Gives every regular file already listed in a directory node its own
/// node, so a backend that watches descriptors can watch them too.
fn trackEntries(t: *Tree, io: Io, dir_id: NodeId, added: *std.ArrayList(NodeId)) AddError!void {
    var i: usize = 0;
    while (true) : (i += 1) {
        // Re-resolved each round: creating a node can rehash `nodes`.
        const dir_node = t.nodes.get(dir_id) orelse return;
        if (i >= dir_node.snapshot.entries.count()) return;
        const meta = dir_node.snapshot.entries.values()[i];
        if (meta.file_kind != .file) continue;
        const name = dir_node.snapshot.entries.keys()[i];
        const child = try std.Io.Dir.path.join(t.gpa, &.{ dir_node.path, name });
        errdefer t.gpa.free(child);
        if (try t.excluded(io, dir_node.watch, child)) {
            t.gpa.free(child);
            continue;
        }
        if (t.hasNode(dir_node.watch, child)) {
            t.gpa.free(child);
            continue;
        }
        _ = try t.createFile(io, dir_node.watch, dir_id, child, meta, added);
    }
}

fn createFile(t: *Tree, io: Io, watch: WatchId, parent: ?NodeId, path: []u8, meta: Snapshot.Meta, added: *std.ArrayList(NodeId)) Allocator.Error!NodeId {
    const id: NodeId = .fromRaw(t.next_node);
    try t.insert(io, id, .{
        .watch = watch,
        .path = path,
        .role = .file,
        .dir = undefined,
        .snapshot = undefined,
        .meta = meta,
        .parent = parent,
    });
    errdefer {
        const node = t.nodes.get(id).?;
        t.unlink(id, node);
        _ = t.nodes.swapRemove(id);
        t.release(io, node);
    }
    t.next_node += 1;
    try added.append(t.gpa, id);
    return id;
}

/// Puts `node` into the table, the index and its parent's children,
/// all or none. A node of the same watch already at the path is of an
/// object that name no longer names -- a file where a directory was --
/// and goes first, with everything below it.
fn insert(t: *Tree, io: Io, id: NodeId, node: Node) Allocator.Error!void {
    // Node ids are never reused.
    assert(!t.nodes.contains(id), "!t.nodes.contains(id)");
    // A directory node arrives owning its handle, unused yet: it is closed
    // here if the node cannot be put anywhere.
    var unplaced = node;
    errdefer if (unplaced.role == .directory) unplaced.dir.deinit(io);
    const key: Key = .{ .watch = node.watch, .path = node.path };
    if (t.index.get(key)) |stale| t.dropSubtree(io, stale);
    try t.nodes.ensureUnusedCapacity(t.gpa, 1);
    try t.index.ensureUnusedCapacity(t.gpa, 1);
    const slot = try t.pool.create(t.gpa);
    errdefer t.pool.destroy(slot);
    if (node.parent) |parent| try t.nodes.get(parent).?.children.put(t.gpa, id, {});
    slot.* = unplaced;
    t.nodes.putAssumeCapacity(id, slot);
    t.index.putAssumeCapacity(key, id);
    // One index entry per node: a node made where another was replaced it.
    assert(t.index.count() == t.nodes.count(), "t.index.count() == t.nodes.count()");
}

/// Takes the node `id` out of the index and out of its parent's
/// children, leaving it in the table.
fn unlink(t: *Tree, id: NodeId, node: *const Node) void {
    const key: Key = .{ .watch = node.watch, .path = node.path };
    if (t.index.getIndex(key)) |at| {
        if (t.index.values()[at] == id) t.index.swapRemoveAt(at);
    }
    if (node.parent) |parent| {
        if (t.nodes.get(parent)) |above| _ = above.children.swapRemove(id);
    }
}

/// Drops the node at position `at` of the table, alone: the nodes below
/// it, if any, stay, no longer anyone's children. Every caller drops
/// those too, in the same pass. The order of the table's other entries
/// changes as `swapRemoveAt` changes it.
fn dropAt(t: *Tree, io: Io, at: usize) void {
    const id = t.nodes.keys()[at];
    const node = t.nodes.values()[at];
    t.unlink(id, node);
    for (node.children.keys()) |child| {
        if (t.nodes.get(child)) |below| below.parent = null;
    }
    t.destroy(io, node);
    t.nodes.swapRemoveAt(at);
    t.noteDropped(id);
    assert(t.index.count() == t.nodes.count(), "t.index.count() == t.nodes.count()");
}

/// Drops `top` and every node below it, deepest first, at the cost of
/// what is dropped. Allocates nothing.
fn dropSubtree(t: *Tree, io: Io, top: NodeId) void {
    var current = top;
    while (true) {
        const node = t.nodes.get(current) orelse return;
        if (node.children.count() != 0) {
            current = node.children.keys()[node.children.count() - 1];
            continue;
        }
        const parent = node.parent;
        t.dropAt(io, t.nodes.getIndex(current).?);
        if (current == top) return;
        current = parent orelse return;
    }
}

fn noteDropped(t: *Tree, id: NodeId) void {
    _ = t.postponed.swapRemove(id);
    if (!t.keeps_dropped) return;
    t.dropped.append(t.gpa, id) catch {
        t.dropped_lost = true;
    };
}

/// The nodes dropped since the last call, for a backend that set
/// `keeps_dropped`; `null` when which ones is not known, and the
/// backend has to compare everything it holds with `nodes`. Valid
/// until the next change to the tree; `clearDropped` once handled.
pub fn takeDropped(t: *const Tree) ?[]const NodeId {
    return if (t.dropped_lost) null else t.dropped.items;
}

pub fn clearDropped(t: *Tree) void {
    t.dropped.clearRetainingCapacity();
    t.dropped_lost = false;
}

/// Drops `id` and every node it created, releasing their descriptors.
/// Unknown ids are ignored.
pub fn removeWatch(t: *Tree, io: Io, id: WatchId) void {
    var watch = t.watches.fetchSwapRemove(id) orelse return;
    t.gpa.free(watch.value.root);
    watch.value.filter.deinit();

    // One pass over every node rather than the root's subtree: it is
    // one pass per call, and it leaves nothing of the watch whatever
    // the links say. Every node of the watch goes, parents with their
    // children, so none is unlinked from another, and the index loses
    // its entries by position: hashing each path again to find its
    // entry made removing a watch twice as slow as its nodes.
    var i: usize = 0;
    while (i < t.index.count()) {
        if (t.index.keys()[i].watch == id) t.index.swapRemoveAt(i) else i += 1;
    }
    i = 0;
    while (i < t.nodes.count()) {
        if (t.nodes.values()[i].watch == id) {
            const node_id = t.nodes.keys()[i];
            t.destroy(io, t.nodes.values()[i]);
            t.nodes.swapRemoveAt(i);
            t.noteDropped(node_id);
        } else {
            i += 1;
        }
    }
    assert(t.index.count() == t.nodes.count(), "t.index.count() == t.nodes.count()");
}

/// Reconciles the nodes of one watch with a new filter. The root remains
/// registered while newly admitted descendants are opened and then old
/// excluded descendants are released.
pub fn refilter(t: *Tree, io: Io, id: WatchId, next: Filter, added: *std.ArrayList(NodeId), batch: *Batch) Tree.AddError!void {
    const watch = t.watches.getPtr(id) orelse return;
    const replacement = try CompiledFilter.compilePolicy(t.gpa, next, watch.filter.policy);
    var previous = watch.filter;
    watch.filter = replacement;
    errdefer {
        watch.filter.deinit();
        watch.filter = previous;
        t.rollback(io, added, 0);
    }

    if (watch.target == .directory) {
        var frontier: usize = 0;
        // The existing directory nodes are reconsidered, followed by the
        // nodes this pass opens. Their snapshots supply the first frontier.
        var dirs: std.ArrayList(NodeId) = .empty;
        defer dirs.deinit(t.gpa);
        for (t.nodes.keys(), t.nodes.values()) |node_id, node| {
            if (node.watch == id and node.role == .directory and
                (path_cmp.eql(node.path, watch.root) or !try t.pruned(io, id, node.path)))
                try dirs.append(t.gpa, node_id);
        }
        while (frontier < dirs.items.len) : (frontier += 1) {
            const start = added.items.len;
            if (t.track_entries) try t.trackEntries(io, dirs.items[frontier], added);
            if (watch.recursive) try t.descend(io, dirs.items[frontier], added, batch);
            for (added.items[start..]) |node_id| {
                if ((t.nodes.get(node_id) orelse continue).role == .directory)
                    try dirs.append(t.gpa, node_id);
            }
        }
    }

    // Keep the root even when a predicate rejects its spelling: the root
    // is the watch's anchor, and filters apply to entries beneath it.
    // Every node is decided before any is dropped: a question that fails
    // (an ignore file read out of memory) leaves the watch as it was.
    var rejected: std.ArrayList(NodeId) = .empty;
    defer rejected.deinit(t.gpa);
    for (t.nodes.keys(), t.nodes.values()) |node_id, node| {
        if (node.watch != id or path_cmp.eql(node.path, watch.root)) continue;
        const out = switch (node.role) {
            .directory => watch.filter.ends(watch.root, node.path) or try t.pruned(io, id, node.path),
            .file => try t.excluded(io, id, node.path),
        };
        if (out) try rejected.append(t.gpa, node_id);
    }
    for (rejected.items) |node_id| {
        if (t.nodes.getIndex(node_id)) |at| t.dropAt(io, at);
    }
    previous.deinit();
}

/// Whether the watch `id` has a node at `subject`. A watch whose root
/// has none has no nodes at all: every other node was listed in one.
pub fn hasNode(t: *const Tree, id: WatchId, subject: []const u8) bool {
    return t.index.contains(.{ .watch = id, .path = subject });
}

/// Drops the node of `watch` at `root` and every node of it below.
/// Used when a watched directory itself disappears.
///
/// Only that one watch's: another watch holding a node on the same path
/// -- a pending watch parked on a folder that is also watched, or two
/// watches that overlap -- is told of the disappearance by its own node
/// and reports it itself. Dropping its nodes here would have taken its
/// event with them.
///
/// What is below a node was listed in it, so the node's children are
/// the whole subtree, and a path with no node has none below it.
/// `root` may be the path of the node being dropped: it is looked up
/// once, before anything is freed.
pub fn removeSubtree(t: *Tree, io: Io, watch: WatchId, root: []const u8) void {
    const id = t.index.get(.{ .watch = watch, .path = root }) orelse return;
    t.dropSubtree(io, id);
}

/// Reports the node `id`, which can no longer be looked at, as
/// `lookout.Kind.unwatched` for `why`, and drops it with every node below
/// it: a hole in the watch, or the end of it where the node is the root.
///
/// Told of the path and not returned: an error would be every watch's, and
/// a path that stays refused would fail each scan for all of them. A failed
/// report leaves the node for the next try.
fn lose(t: *Tree, io: Io, id: NodeId, why: Refusal, batch: *Batch) Batch.PushError!void {
    const node = t.nodes.get(id) orelse return;
    try batch.unwatched(t.gpa, io, node.watch, node.path, why, switch (node.role) {
        .directory => .directory,
        .file => .file,
    });
    t.dropSubtree(io, id);
}

/// Keeps the node `id`, which cannot be looked at for the moment, as it is:
/// what changed is found by comparison once it can be. `overflow` says so of
/// the watch, once for as long as the refusal goes on.
///
/// Who scans again, and when, is the backend's: `postponed` says what.
pub fn postpone(t: *Tree, io: Io, id: NodeId, batch: *Batch) Batch.PushError!void {
    if (t.postponed.contains(id)) return;
    const watch = (t.nodes.get(id) orelse return).watch;
    try t.postponed.ensureUnusedCapacity(t.gpa, 1);
    try batch.push(t.gpa, io, watch, t.watchRoot(watch), .overflow, t.watchRootTarget(watch));
    t.postponed.putAssumeCapacity(id, {});
}

/// What becomes of the node `id`, a look at which failed with `err`: see
/// `@import("refusal.zig")`.
pub fn refused(t: *Tree, io: Io, id: NodeId, err: anyerror, batch: *Batch) Batch.PushError!void {
    return if (refusal.lasts(err)) t.lose(io, id, .of(err), batch) else t.postpone(io, id, batch);
}

/// The node a watch's root is, or null when the watch has ended.
pub fn rootNode(t: *const Tree, id: WatchId) ?NodeId {
    return t.index.get(.{ .watch = id, .path = t.watchRoot(id) });
}

/// Frees everything `node` holds, its path included, and gives its slot
/// back. It is out of the table already, or about to be.
fn destroy(t: *Tree, io: Io, node: *Node) void {
    t.gpa.free(node.path);
    t.release(io, node);
}

/// Closes `node`'s directory and frees what it holds but its path, then
/// gives its slot back.
fn release(t: *Tree, io: Io, node: *Node) void {
    if (node.role == .directory) {
        node.dir.deinit(io);
        node.snapshot.deinit(t.gpa);
    }
    node.children.deinit(t.gpa);
    t.pool.destroy(node);
}

/// Whether the watch `id` is still registered on what its root names:
/// `named` is a look at the name, and a directory's node holds the one that
/// was there when it was added. True where the held one cannot be asked.
pub fn rootStands(t: *const Tree, io: Io, id: WatchId, named: Io.File.Stat) Io.Cancelable!bool {
    const node_id = t.rootNode(id) orelse return false;
    const node = t.nodes.get(node_id).?;
    // A file is looked at by name on every scan, whichever file it is.
    if (node.role != .directory) return true;
    const held = node.dir.borrow().stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return true,
    };
    return held.inode == named.inode;
}

/// The absolute path of the watch a node belongs to, for reporting
/// `lookout.Kind.overflow`.
pub fn watchRoot(t: *const Tree, id: WatchId) []const u8 {
    return (t.watches.get(id) orelse return "").root;
}

pub fn watchRootTarget(t: *Tree, id: WatchId) Target {
    return (t.watches.get(id) orelse return .unknown).target;
}

/// Whether the watch a node belongs to asked for recursion.
fn isRecursive(t: *Tree, id: WatchId) bool {
    return (t.watches.get(id) orelse return false).recursive;
}

/// Longest registered parent determines the name policy; canonical paths
/// remain exact keys even when descendant directories differ in sensitivity.
fn parentPolicy(t: *const Tree, id: WatchId, subject: []const u8) identity.Policy {
    const watch = t.watches.get(id) orelse return .{};
    // Directory descriptors are registered at mount boundaries. The exact
    // parent is normally present; a root/file watch uses its own policy.
    const dir = std.Io.Dir.path.dirname(subject) orelse return watch.filter.policy;
    if (t.index.get(.{ .watch = id, .path = dir })) |node_id| {
        const node = t.nodes.get(node_id).?;
        if (node.role == .directory) return node.policy;
    }
    return watch.filter.policy;
}

/// Notes an event for `subject` under the watch `id` with its filter
/// (`CompiledFilter.noticeEvent`): one naming an ignore file is a change to
/// the rules, and so is another directory at a name. A backend calls it for
/// each event it reads, before it asks whether to report it.
pub fn noticeEvent(t: *const Tree, id: WatchId, subject: []const u8, noticed: CompiledFilter.Noticed) void {
    const watch = t.watches.get(id) orelse return;
    watch.filter.noticeEvent(watch.root, subject, noticed);
}

/// Whether `subject` is outside what the watch `id` is about, so no
/// event for it is reported. See `@import("options.zig").AddOptions.filter`.
pub fn excluded(t: *const Tree, io: Io, id: WatchId, subject: []const u8) CompiledFilter.QueryError!bool {
    return t.excludedKnown(io, id, subject, .unknown);
}

fn excludedKnown(t: *const Tree, io: Io, id: WatchId, subject: []const u8, known: CompiledFilter.Known) CompiledFilter.QueryError!bool {
    const watch = t.watches.get(id) orelse return false;
    return watch.filter.excludesKnown(io, t.parentPolicy(id, subject), watch.root, subject, known);
}

/// Whether a directory is so far outside the watch that it need not be
/// registered at all. See `CompiledFilter.prunes`.
fn pruned(t: *const Tree, io: Io, id: WatchId, subject: []const u8) CompiledFilter.QueryError!bool {
    const watch = t.watches.get(id) orelse return false;
    return watch.filter.prunesPolicy(io, t.parentPolicy(id, subject), watch.root, subject);
}

/// Whether the watch `id` goes no further down than the entries of `dir`.
fn endsBelow(t: *const Tree, id: WatchId, dir: []const u8) bool {
    const watch = t.watches.get(id) orelse return false;
    return watch.filter.endsBelow(watch.root, dir);
}

/// Re-lists the directory node `id`, pushes what changed into `batch`, and
/// appends the ids of nodes created for newly appeared subdirectories to
/// `added`.
///
/// A node whose directory has disappeared is dropped along with everything
/// below it, and reported as `lookout.Kind.removed`. One that can no longer
/// be read, the watch's root among them, is dropped the same way, and
/// reported as `lookout.Kind.unwatched`. One the system refuses only for the
/// moment stays: see `postpone`.
/// The baseline advances only after reporting and adoption succeed.
/// Failure releases newly adopted nodes and leaves the listing retryable.
pub fn rescanDirectory(
    t: *Tree,
    io: Io,
    id: NodeId,
    batch: *Batch,
    added: *std.ArrayList(NodeId),
) Tree.ScanError!void {
    const node = t.nodes.get(id) orelse return;
    if (node.role != .directory) return;
    const watch = node.watch;
    // The last directory the depth reaches is one of a watch that does not
    // recurse.
    const recursive = t.isRecursive(watch) and !t.endsBelow(watch, node.path);
    const registration = t.watches.get(watch).?;
    if (!registration.filter.isEmpty()) {
        node.names = identity.read(io, node.path);
        node.policy = node.names.policy(registration.identity_override);
    }

    Snapshot.freeChanges(t.gpa, &t.changes);
    defer Snapshot.freeChanges(t.gpa, &t.changes);
    var next = node.snapshot.prepare(t.gpa, io, node.dir.borrow().*, t.max_dir_entries, &t.changes) catch |err| switch (err) {
        // The directory is gone, or is no longer a directory. Report it and
        // stop watching what is below it.
        error.FileNotFound, error.NotDir => {
            const gone = try t.gpa.dupe(u8, node.path);
            defer t.gpa.free(gone);
            t.noticeEvent(watch, gone, .name);
            if (try t.excluded(io, watch, gone)) {
                try batch.leaveOut(t.gpa, io, watch, gone, .removed);
            } else try batch.push(t.gpa, io, watch, gone, .removed, .directory);
            t.removeSubtree(io, watch, gone);
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return t.refused(io, id, err, batch),
    };

    errdefer next.deinit(t.gpa);
    const start = added.items.len;
    // A retry must adopt the whole newly discovered subtree, rather than
    // treating partially created nodes as a baseline it never reported.
    errdefer t.rollback(io, added, start);

    // Once more when the directory is within the budget again: a name found
    // now may be one the listing cut short did not come to.
    if (next.truncated or node.snapshot.truncated) {
        try batch.push(t.gpa, io, watch, t.watchRoot(watch), .overflow, t.watchRootTarget(watch));
    }

    const dir_path = t.nodes.get(id).?.path;
    var put_off = false;
    for (t.changes.items) |change| {
        // A subdirectory's own modification time moves whenever anything
        // inside it moves. Reporting that would make every ancestor of a
        // change produce an event, which `inotify` does not do and a
        // caller cannot use; a recursive watch reports the change itself,
        // and a non-recursive one deliberately does not look inside.
        // Another directory at the name is not that: the one registered
        // here is gone, and its handle lists nothing of the new one.
        // Where the watch does not go into it, its name is all there is to tell.
        const remade = change.replaced and change.file_kind == .directory;
        if (change.file_kind == .directory and !remade and
            (change.kind == .modified or change.kind == .attributes)) continue;

        const child = try std.Io.Dir.path.join(t.gpa, &.{ dir_path, change.name });
        defer t.gpa.free(child);
        // An ignore file changed is a change to the rules, whether or not
        // the file itself is reported. What is new at a name has its own.
        const named = change.replaced or change.kind == .created or change.kind == .removed;
        registration.filter.noticeEvent(registration.root, child, if (named) .name else .contents);
        // What held the name before it was new is not what is there now,
        // whatever that is: a directory moved away goes on listing through
        // its handle, and would be reported under the name it left.
        if (change.kind == .created) t.removeSubtree(io, watch, child);
        // Excluded before it is reported and before a node is made for
        // it, so an excluded directory never becomes a registration.
        // Only a directory or a file with a node of its own is asked whether
        // it is walked: nothing else becomes one.
        const pruned_here = (change.file_kind == .directory or (change.file_kind == .file and t.track_entries)) and
            try t.pruned(io, watch, child);
        const out = try t.excludedKnown(io, watch, child, if (change.kind == .removed) .unknown else .of(change.file_kind));
        if (recursive and !pruned_here and change.file_kind == .directory and (remade or change.kind == .created)) {
            if (remade) {
                if (!out) try batch.push(t.gpa, io, watch, child, .removed, .directory);
                t.removeSubtree(io, watch, child);
            }
            // The one note stands for both: what is there now is looked at.
            if (out) try batch.leaveOut(t.gpa, io, watch, child, .created);
            // Left out of the listing, it is found new by the next scan.
            if (!try t.adopt(io, watch, id, child, !out, batch, added)) {
                next.forget(t.gpa, change.name);
                put_off = true;
            }
            continue;
        }
        if (!out) {
            try batch.push(t.gpa, io, watch, child, if (remade) .removed else change.kind, .of(change.file_kind));
        } else if (change.file_kind != .file or change.kind == .created or change.kind == .removed) {
            // A write to a file leads nowhere. A link made to lead elsewhere
            // is a change to it in place.
            try batch.leaveOut(t.gpa, io, watch, child, change.kind);
        }
        if (pruned_here) continue;

        if (change.file_kind == .file) {
            if (t.track_entries) try t.followFile(io, watch, id, child, change, out, &next, added);
            continue;
        }
        if (recursive and change.file_kind == .directory and change.kind == .removed) t.removeSubtree(io, watch, child);
    }
    try t.keepUncertain(io, watch, dir_path, &next, batch);
    if (put_off) try t.postpone(io, id, batch);
    t.nodes.get(id).?.snapshot.accept(t.gpa, &next);
    if (!put_off) _ = t.postponed.swapRemove(id);
}

/// Makes or drops the node of the file at `child`, in the directory node
/// `id`, as `change` of the listing `next` says. `out` says that the path is
/// not reported.
fn followFile(
    t: *Tree,
    io: Io,
    watch: WatchId,
    id: NodeId,
    child: []const u8,
    change: Snapshot.Change,
    out: bool,
    next: *const Snapshot,
    added: *std.ArrayList(NodeId),
) Allocator.Error!void {
    // A file saved by renaming another over it is another file,
    // whether or not the old one's node has gone yet.
    const other = change.replaced or !t.hasNode(watch, child);
    switch (change.kind) {
        .created, .modified, .attributes => {
            // What is not reported is not registered either.
            if (out or (change.kind != .created and !other)) return;
            const meta = next.entries.get(change.name) orelse return;
            const owned = try t.gpa.dupe(u8, child);
            errdefer t.gpa.free(owned);
            _ = try t.createFile(io, watch, id, owned, meta, added);
        },
        .removed => t.removeSubtree(io, watch, child),
        else => {},
    }
}

/// Keeps the hold of each file of the listing `next`, of the directory at
/// `dir_path`, that its scan cannot yet call settled.
fn keepUncertain(t: *Tree, io: Io, watch: WatchId, dir_path: []const u8, next: *const Snapshot, batch: *Batch) Allocator.Error!void {
    if (batch.held.count() == 0) return;
    for (next.entries.keys(), next.entries.values()) |name, meta| {
        if (!meta.uncertain()) continue;
        const child = try std.Io.Dir.path.join(t.gpa, &.{ dir_path, name });
        defer t.gpa.free(child);
        batch.keep(io, watch, child);
    }
}

/// Registers a directory that has appeared under a recursive watch, and
/// everything already inside it, reporting all of it as created.
///
/// A directory can be created and filled before lookout is told it exists
/// -- an archive unpacked, a `mkdir -p`, a build writing a tree in one
/// go -- and the listing taken when it is registered is its baseline, so
/// without this everything already inside would be taken for something
/// that had always been there, and the directories among them would
/// never be registered at all.
///
/// Iterative rather than recursive: the tree being adopted was made by
/// somebody else and its depth is not this library's to bound.
///
/// `told` says whether `root` itself is reported. False when `root` could
/// not be opened for the moment: nothing is reported of it then, and the
/// caller has the directory it is in scanned again, which finds it new. One
/// further down is put off the same way here.
fn adopt(
    t: *Tree,
    io: Io,
    watch: WatchId,
    parent: ?NodeId,
    root: []const u8,
    told: bool,
    batch: *Batch,
    added: *std.ArrayList(NodeId),
) ScanError!bool {
    // Each directory still to register, with the node it was listed in.
    const Found = struct { path: []u8, parent: ?NodeId };
    var frontier: std.ArrayList(Found) = .empty;
    defer {
        for (frontier.items) |found| t.gpa.free(found.path);
        frontier.deinit(t.gpa);
    }
    {
        const owned = try t.gpa.dupe(u8, root);
        errdefer t.gpa.free(owned);
        try frontier.append(t.gpa, .{ .path = owned, .parent = parent });
    }

    var i: usize = 0;
    while (i < frontier.items.len) : (i += 1) {
        const current = frontier.items[i].path;
        const above = frontier.items[i].parent;
        const registered: ?NodeId = registering: {
            const owned = try t.gpa.dupe(u8, current);
            errdefer t.gpa.free(owned);
            break :registering t.createDirectory(io, watch, above, owned, added, batch) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                // Created and gone again, or not ours to open: reported
                // through its parent, and as a hole in the watch when the
                // reason is that it cannot be read rather than that it has
                // gone.
                else => {
                    if (!refusal.lasts(err)) {
                        if (i == 0) {
                            t.gpa.free(owned);
                            return false;
                        }
                        // Below `root`, it was listed in a node made here.
                        try t.postpone(io, above.?, batch);
                        t.nodes.get(above.?).?.snapshot.forget(t.gpa, std.Io.Dir.path.basename(owned));
                    } else if (err != error.FileNotFound) {
                        try batch.trouble(t.gpa, io, watch, owned, .of(err), .directory);
                    }
                    t.gpa.free(owned);
                    break :registering null;
                },
            };
        };
        if (i == 0 and told) try batch.push(t.gpa, io, watch, root, .created, .directory);
        const id = registered orelse continue;
        const last = t.endsBelow(watch, current);

        var j: usize = 0;
        while (true) : (j += 1) {
            // Re-resolved each round: the node table is rehashed by the
            // next directory this loop creates.
            const node = t.nodes.get(id) orelse break;
            if (j >= node.snapshot.entries.count()) break;
            const name = node.snapshot.entries.keys()[j];
            const file_kind = node.snapshot.entries.values()[j].file_kind;

            const entry = try std.Io.Dir.path.join(t.gpa, &.{ current, name });
            errdefer t.gpa.free(entry);
            if (try t.pruned(io, watch, entry)) {
                t.gpa.free(entry);
                continue;
            }
            if (!try t.excludedKnown(io, watch, entry, .of(file_kind))) {
                try batch.push(t.gpa, io, watch, entry, .created, .of(file_kind));
            }
            if (file_kind == .directory and !last) {
                try frontier.append(t.gpa, .{ .path = entry, .parent = id });
            } else {
                t.gpa.free(entry);
            }
        }
    }
    return true;
}

fn reading(t: *const Tree) Snapshot.Reading {
    return .{ .racy = t.check_contents, .always_to = t.always_to };
}

/// Re-stats the file node `id` and pushes what changed into `batch`. Used
/// by the `poll` backend, which is told nothing by the kernel. One that can
/// no longer be looked at is dropped, and reported as
/// `lookout.Kind.unwatched`; one refused only for the moment stays, as in
/// `rescanDirectory`.
pub fn rescanFile(t: *Tree, io: Io, id: NodeId, batch: *Batch) Tree.ScanError!void {
    const node = t.nodes.get(id) orelse return;
    if (node.role != .file) return;
    t.noticeEvent(node.watch, node.path, .contents);

    const taken = stamp.now(io);
    const stat = Io.Dir.cwd().statFile(io, node.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            const gone = try t.gpa.dupe(u8, node.path);
            defer t.gpa.free(gone);
            try batch.push(t.gpa, io, node.watch, gone, .removed, .file);
            t.removeSubtree(io, node.watch, gone);
            return;
        },
        error.Canceled => return error.Canceled,
        else => return t.refused(io, id, err, batch),
    };
    const before = node.meta;
    const next = try Snapshot.capture(io, .cwd(), node.path, stat, taken, t.reading(), before);
    if (before.size != stat.size or !before.mtime.eql(stamp.of(stat.mtime)) or before.contentChanged(next)) {
        try batch.push(t.gpa, io, node.watch, node.path, .modified, .of(stat.kind));
    } else if (!before.ctime.eql(stamp.of(stat.ctime))) {
        try batch.push(t.gpa, io, node.watch, node.path, .attributes, .of(stat.kind));
    }
    if (next.uncertain()) batch.keep(io, node.watch, node.path);
    node.meta = next;
    _ = t.postponed.swapRemove(id);
}

const shakedown = @import("shakedown");

test "a path refused for good is lost to its own watch and one refused for the moment is kept, each said once, and a cancel loses none" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "kept", .data = "one" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const file = try std.Io.Dir.path.join(gpa, &.{ root, "kept" });
    defer gpa.free(file);

    inline for (.{ error.AccessDenied, error.Canceled, error.SystemResources }) |failure| {
        var tree: Tree = .init(gpa, 4096, false);
        defer tree.deinit(io);
        var batch: Batch = .init(.{});
        defer batch.deinit(gpa);
        var added: std.ArrayList(NodeId) = .empty;
        defer added.deinit(gpa);
        try tree.addWatch(io, .fromRaw(0), root, .{}, &added, &batch);
        const directory_id = added.items[0];
        try tree.addWatch(io, .fromRaw(1), file, .{}, &added, &batch);
        const file_id = added.items[1];

        const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{
            .{ .at = .{ .nth = .{ .call = .dirRead, .n = 1 } }, .fault = .{ .fail = failure }, .times = 0 },
            .{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } }, .fault = .{ .fail = failure }, .times = 0 },
        } });
        defer fio.deinit();
        const failing = fio.io();
        if (failure == error.Canceled) {
            // No answer about the path: it reaches the caller, and nothing
            // is reported or dropped.
            try expect.failure(error.Canceled, tree.rescanDirectory(failing, directory_id, &batch, &added));
            try expect.failure(error.Canceled, tree.rescanFile(failing, file_id, &batch));
            try expect.equal(@as(usize, 2), tree.nodes.count());
            try expect.equal(@as(usize, 0), batch.events.items.len);
            try tree.rescanDirectory(io, directory_id, &batch, &added);
            try tree.rescanFile(io, file_id, &batch);
            try expect.equal(@as(usize, 0), batch.events.items.len);
            continue;
        }
        if (failure == error.SystemResources) {
            // Asked again and again while it lasts, and told once.
            for (0..2) |_| {
                try tree.rescanDirectory(failing, directory_id, &batch, &added);
                try tree.rescanFile(failing, file_id, &batch);
            }
            try expect.equal(@as(usize, 2), tree.nodes.count());
            try expect.equal(@as(usize, 2), tree.postponed.count());
            try expect.equal(@as(usize, 2), batch.events.items.len);
            for (batch.events.items, [_][]const u8{ root, file }, 0..) |event, path, watch| {
                try expect.equal(WatchId.fromRaw(@intCast(watch)), event.id);
                try expect.equal(lookout.Kind.overflow, event.kind);
                try testing.expectEqualStrings(path, event.path);
            }
            // What changed meanwhile is found once it can be looked for.
            batch.reset(gpa);
            try tmp.dir.writeFile(io, .{ .sub_path = "meanwhile", .data = "one" });
            defer tmp.dir.deleteFile(io, "meanwhile") catch {};
            try tree.rescanDirectory(io, directory_id, &batch, &added);
            try tree.rescanFile(io, file_id, &batch);
            try expect.equal(@as(usize, 0), tree.postponed.count());
            try expect.equal(@as(usize, 1), batch.events.items.len);
            try expect.equal(lookout.Kind.created, batch.events.items[0].kind);
            continue;
        }
        try tree.rescanDirectory(failing, directory_id, &batch, &added);
        // The other watch's node on what was inside stands.
        try expect.equal(@as(usize, 1), tree.nodes.count());
        try tree.rescanFile(failing, file_id, &batch);
        try expect.equal(@as(usize, 0), tree.nodes.count());
        try expect.equal(@as(usize, 2), batch.events.items.len);
        for (batch.events.items, [_][]const u8{ root, file }, 0..) |event, path, watch| {
            try expect.equal(WatchId.fromRaw(@intCast(watch)), event.id);
            try expect.equal(lookout.Kind.unwatched, event.kind);
            try expect.equal(@as(?Refusal, .access_denied), event.refusal);
            try testing.expectEqualStrings(path, event.path);
        }
        // Readable again: the watches are over, and say nothing more.
        batch.reset(gpa);
        try tree.rescanDirectory(io, directory_id, &batch, &added);
        try tree.rescanFile(io, file_id, &batch);
        try expect.equal(@as(usize, 0), batch.events.items.len);
    }
}

test "a new directory refused for the moment is found new once it can be opened" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var tree: Tree = .init(gpa, 4096, false);
    defer tree.deinit(io);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    try tree.addWatch(io, .fromRaw(0), root, .{ .recursive = true }, &added, &batch);
    const root_id = added.items[0];
    try tmp.dir.createDirPath(io, "outer/inner");

    // The directory itself, then one in it.
    for ([_][]const u8{ "outer", "inner" }, [_]usize{ 0, 1 }, [_]usize{ 1, 2 }) |name, reported, nodes| {
        const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .suffix = name } } },
            .fault = .{ .fail = error.ProcessFdQuotaExceeded },
            .times = 0,
        }} });
        defer fio.deinit();
        batch.reset(gpa);
        try tree.rescanDirectory(fio.io(), root_id, &batch, &added);
        var created: usize = 0;
        for (batch.events.items) |event| {
            if (event.kind == .created) created += 1 else try expect.equal(lookout.Kind.overflow, event.kind);
        }
        try testing.expect(created >= reported);
        try expect.equal(nodes, tree.nodes.count());
        try expect.equal(@as(usize, 1), tree.postponed.count());
    }
    batch.reset(gpa);
    const outer = tree.postponed.keys()[0];
    try tree.rescanDirectory(io, outer, &batch, &added);
    try expect.equal(@as(usize, 1), batch.events.items.len);
    try expect.equal(lookout.Kind.created, batch.events.items[0].kind);
    try testing.expect(std.mem.endsWith(u8, batch.events.items[0].path, "inner"));
    try expect.equal(@as(usize, 3), tree.nodes.count());
    try expect.equal(@as(usize, 0), tree.postponed.count());
}

test "a failed tree registration releases every snapshot and path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "entry", .data = "x" });
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        {
            var tree: Tree = .init(gpa, 8, true);
            defer tree.deinit(io);
            var added: std.ArrayList(NodeId) = .empty;
            defer added.deinit(gpa);
            var batch: Batch = .init(.{});
            defer batch.deinit(gpa);
            if (tree.addWatch(io, .fromRaw(0), root, .{}, &added, &batch)) |_| {
                break;
            } else |err| {
                try expect.equal(error.OutOfMemory, err);
                try expect.equal(@as(usize, 0), tree.nodes.count());
                try expect.equal(@as(usize, 0), tree.watches.count());
                try expect.equal(@as(usize, 0), added.items.len);
            }
        }
        try expect.equal(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "a failed tree adoption releases every unregistered path" {
    const io = std.testing.io;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(testing.io, "child/deeper");
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        var succeeded = false;
        {
            var tree: Tree = .init(gpa, 8, false);
            defer tree.deinit(io);
            defer {
                const watch = tree.watches.fetchSwapRemove(.fromRaw(0)).?.value;
                testing.allocator.free(watch.root);
                tree.watches.deinit(testing.allocator);
                tree.watches = .empty;
            }
            // Adoption needs the watch policy, but not a parent node.
            try tree.watches.put(testing.allocator, .fromRaw(0), .{
                .root = try testing.allocator.dupe(u8, root),
                .target = .directory,
                .recursive = true,
                .filter = .none,
            });
            var added: std.ArrayList(NodeId) = .empty;
            defer added.deinit(gpa);
            var batch: Batch = .init(.{});
            defer batch.deinit(gpa);
            if (tree.adopt(io, .fromRaw(0), null, root, true, &batch, &added)) |whole| {
                try testing.expect(whole);
                succeeded = true;
            } else |err| try expect.equal(error.OutOfMemory, err);
        }
        // The watch's policy was allocated by the underlying allocator.
        // Count only adoption's allocations, all of which are now released.
        try expect.equal(failing.allocated_bytes, failing.freed_bytes);
        if (succeeded) break;
    }
}

test "a failed tree scan keeps its directory baseline and retries adoption" {
    const io = std.testing.io;
    const testing = std.testing;
    for ([_]bool{ false, true }) |track_entries| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(root);
            var failing = testing.FailingAllocator.init(testing.allocator, .{});
            var tree = Tree.init(failing.allocator(), 64, track_entries);
            defer tree.deinit(io);
            var batch = Batch.init(.{});
            defer batch.deinit(failing.allocator());
            var added: std.ArrayList(NodeId) = .empty;
            defer added.deinit(failing.allocator());
            try tree.addWatch(io, .fromRaw(0), root, .{ .recursive = true }, &added, &batch);
            const parent = added.items[0];
            added.clearRetainingCapacity();
            try tmp.dir.createDirPath(testing.io, "child/deeper");
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "child/first", .data = "one" });
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "child/deeper/last", .data = "two" });
            failing.fail_index = failing.alloc_index + fail_index;
            const answer = tree.rescanDirectory(io, parent, &batch, &added);
            failing.fail_index = std.math.maxInt(usize);
            if (answer) |_| break else |err| try expect.equal(error.OutOfMemory, err);
            try expect.equal(@as(usize, 0), tree.nodes.get(parent).?.snapshot.entries.count());
            try expect.equal(@as(usize, 1), tree.nodes.count());
            try expect.equal(@as(usize, 0), added.items.len);
            try tree.rescanDirectory(io, parent, &batch, &added);
            try expect.equal(@as(usize, if (track_entries) 5 else 3), tree.nodes.count());
            var first = false;
            var last = false;
            for (batch.events.items) |event| {
                if (std.mem.endsWith(u8, event.path, "first")) first = true;
                if (std.mem.endsWith(u8, event.path, "last")) last = true;
            }
            try testing.expect(first and last);
            batch.reset(failing.allocator());
            try tree.rescanDirectory(io, parent, &batch, &added);
            try expect.equal(@as(usize, 0), batch.events.items.len);
        }
        try testing.expect(fail_index > 0);
    }
}

test "a failed tree scan keeps file metadata until reporting succeeds" {
    const io = std.testing.io;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "one" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, "file", testing.allocator);
    defer testing.allocator.free(root);
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var tree = Tree.init(failing.allocator(), 64, false);
    defer tree.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(failing.allocator());
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(failing.allocator());
    try tree.addWatch(io, .fromRaw(0), root, .{}, &added, &batch);
    const id = added.items[0];
    const before = tree.nodes.get(id).?.meta;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "changed size" });
    failing.fail_index = failing.alloc_index;
    try expect.failure(error.OutOfMemory, tree.rescanFile(io, id, &batch));
    try expect.equalDeep(before, tree.nodes.get(id).?.meta);
    failing.fail_index = std.math.maxInt(usize);
    try tree.rescanFile(io, id, &batch);
    try expect.equal(@as(usize, 1), batch.events.items.len);
    try expect.equal(lookout.Kind.modified, batch.events.items[0].kind);
}

test "refilter registers newly admitted files without recursion" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old", .data = "x" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var tree = Tree.init(gpa, 4096, true);
    defer tree.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try tree.addWatch(io, id, root, .{ .filter = .{ .only = &.{"old"} } }, &added, &batch);
    try expect.equal(@as(usize, 2), tree.nodes.count());
    added.clearRetainingCapacity();
    try tree.refilter(io, id, .{ .only = &.{"new"} }, &added, &batch);
    try expect.equal(@as(usize, 1), added.items.len);
    const node = tree.nodes.get(added.items[0]).?;
    try expect.equal(Node.Role.file, node.role);
    try testing.expectEqualStrings("new", std.Io.Dir.path.basename(node.path));
    try expect.equal(@as(usize, 2), tree.nodes.count());
}

test "refilter releases files that only lead to an included path" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "prefix", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var tree = Tree.init(gpa, 4096, true);
    defer tree.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try tree.addWatch(io, id, root, .{}, &added, &batch);
    try expect.equal(@as(usize, 2), tree.nodes.count());
    added.clearRetainingCapacity();
    // A directory named prefix would lead to a match. A regular file
    // cannot, so keeping its descriptor would only waste a registration.
    try tree.refilter(io, id, .{ .only = &.{"prefix/inside"} }, &added, &batch);
    try expect.equal(@as(usize, 1), tree.nodes.count());
}

/// Every node is in the index under its own watch and path, and listed
/// in its parent's children, and every child names its parent.
fn expectLinked(tree: *const Tree) !void {
    const testing = std.testing;
    try expect.equal(tree.nodes.count(), tree.index.count());
    for (tree.nodes.keys(), tree.nodes.values()) |id, node| {
        try testing.expect(id.eql(tree.index.get(.{ .watch = node.watch, .path = node.path }).?));
        if (node.parent) |parent| {
            try testing.expect(tree.nodes.get(parent).?.children.contains(id));
            try testing.expect(path_cmp.eql(std.Io.Dir.path.dirname(node.path).?, tree.nodes.get(parent).?.path));
        } else {
            try testing.expect(path_cmp.eql(node.path, tree.watchRoot(node.watch)));
        }
        for (node.children.keys()) |child| try testing.expect(id.eql(tree.nodes.get(child).?.parent.?));
    }
}

test "removing a directory drops its subtree and only it, and says which nodes went" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gone/deeper");
    try tmp.dir.createDirPath(io, "kept");
    try tmp.dir.createDirPath(io, "gone-sibling");
    for ([_][]const u8{ "gone/a", "gone/deeper/b", "kept/c", "gone-sibling/d", "e" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var tree: Tree = .init(gpa, 4096, true);
    defer tree.deinit(io);
    tree.keeps_dropped = true;
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try tree.addWatch(io, id, root, .{ .recursive = true }, &added, &batch);
    // The root, four directories and five files.
    try expect.equal(@as(usize, 10), tree.nodes.count());
    try expectLinked(&tree);
    tree.clearDropped();

    const gone = try std.Io.Dir.path.join(gpa, &.{ root, "gone" });
    defer gpa.free(gone);
    tree.removeSubtree(io, id, gone);
    try expectLinked(&tree);
    try expect.equal(@as(usize, 6), tree.nodes.count());
    try expect.equal(@as(usize, 4), tree.takeDropped().?.len);
    for (tree.takeDropped().?) |dropped| try testing.expect(!tree.nodes.contains(dropped));
    for (tree.nodes.values()) |node| try testing.expect(!path_cmp.within(gone, node.path));
    for ([_][]const u8{ "gone-sibling", "gone-sibling/d", "kept/c", "e" }) |name| {
        const requested = try std.Io.Dir.path.join(gpa, &.{ root, name });
        defer gpa.free(requested);
        const path = try identity.canonical(gpa, io, requested);
        defer gpa.free(path);
        try testing.expect(tree.hasNode(id, path));
    }
    // A path with no node has nothing below it to drop.
    tree.removeSubtree(io, id, gone);
    try expect.equal(@as(usize, 6), tree.nodes.count());

    tree.clearDropped();
    tree.removeWatch(io, id);
    try expect.equal(@as(usize, 0), tree.nodes.count());
    try expect.equal(@as(usize, 0), tree.index.count());
    try expect.equal(@as(usize, 6), tree.takeDropped().?.len);
}

test "a file the filter leaves out takes no node when it appears, as at add" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "before.txt", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var tree: Tree = .init(gpa, 4096, true);
    defer tree.deinit(io);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    try tree.addWatch(io, .fromRaw(0), root, .{ .filter = .{ .only = &.{"*.toml"} } }, &added, &batch);
    try expect.equal(@as(usize, 1), tree.nodes.count());

    // A directory of that name could lead to a match, a file cannot.
    try tmp.dir.writeFile(io, .{ .sub_path = "after.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "after.toml", .data = "x" });
    try tree.rescanDirectory(io, added.items[0], &batch, &added);
    try expect.equal(@as(usize, 2), tree.nodes.count());
    try testing.expect(std.mem.endsWith(u8, tree.nodes.values()[1].path, "after.toml"));
    try expect.equal(@as(usize, 1), batch.events.items.len);
}

test "a name that comes back as another kind replaces its node" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "name", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var tree: Tree = .init(gpa, 4096, true);
    defer tree.deinit(io);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    try tree.addWatch(io, .fromRaw(0), root, .{ .recursive = true }, &added, &batch);
    const directory = added.items[0];
    try expect.equal(@as(usize, 2), tree.nodes.count());

    try tmp.dir.deleteFile(io, "name");
    try tmp.dir.createDirPath(io, "name");
    try tmp.dir.writeFile(io, .{ .sub_path = "name/inside", .data = "y" });
    added.clearRetainingCapacity();
    try tree.rescanDirectory(io, directory, &batch, &added);
    try expectLinked(&tree);
    // The root, the directory where the file was, and the file in it.
    try expect.equal(@as(usize, 3), tree.nodes.count());
    const name = try std.Io.Dir.path.join(gpa, &.{ root, "name" });
    defer gpa.free(name);
    try expect.equal(Node.Role.directory, tree.nodes.get(tree.index.get(.{ .watch = .fromRaw(0), .path = name }).?).?.role);
}

test "a directory whose name a file or a link took is let go of, and says nothing under that name" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |linked| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "watched/current");
        try tmp.dir.writeFile(io, .{ .sub_path = "watched/current/old", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, "watched", gpa);
        defer gpa.free(root);
        var tree: Tree = .init(gpa, 4096, false);
        defer tree.deinit(io);
        var batch: Batch = .init(.{});
        defer batch.deinit(gpa);
        var added: std.ArrayList(NodeId) = .empty;
        defer added.deinit(gpa);
        try tree.addWatch(io, .fromRaw(0), root, .{ .recursive = true }, &added, &batch);
        const top = added.items[0];
        const inner = added.items[1];

        try tmp.dir.rename("watched/current", tmp.dir, "elsewhere", io);
        if (linked)
            try tmp.dir.symLink(io, "../elsewhere", "watched/current", .{ .is_directory = true })
        else
            try tmp.dir.writeFile(io, .{ .sub_path = "watched/current", .data = "x" });
        try tree.rescanDirectory(io, top, &batch, &added);
        try expect.equal(@as(usize, 1), batch.events.items.len);
        try expect.equal(@as(usize, 1), tree.nodes.count());
        batch.reset(gpa);
        try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/new", .data = "x" });
        try tree.rescanDirectory(io, inner, &batch, &added);
        try tree.rescanDirectory(io, top, &batch, &added);
        try expect.equal(@as(usize, 0), batch.events.items.len);
    }
}

test "a name that leads to another object of the same kind takes a node of its own" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/old", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "one" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const sub = try std.Io.Dir.path.join(gpa, &.{ root, "sub" });
    defer gpa.free(sub);
    const inner = try std.Io.Dir.path.join(gpa, &.{ sub, "inner" });
    defer gpa.free(inner);
    const file = try std.Io.Dir.path.join(gpa, &.{ root, "file" });
    defer gpa.free(file);

    var tree: Tree = .init(gpa, 4096, true);
    defer tree.deinit(io);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try tree.addWatch(io, id, root, .{ .recursive = true }, &added, &batch);
    const top = added.items[0];
    const old_sub = tree.index.get(.{ .watch = id, .path = sub }).?;
    const old_file = tree.index.get(.{ .watch = id, .path = file }).?;

    // Both remade between two scans, the directory with something in it.
    try tmp.dir.deleteTree(io, "sub");
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/inner", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "next", .data = "one and two" });
    try tmp.dir.rename("next", tmp.dir, "file", io);
    added.clearRetainingCapacity();
    try tree.rescanDirectory(io, top, &batch, &added);

    try testing.expect(tree.nodes.get(old_sub) == null);
    try testing.expect(tree.nodes.get(old_file) == null);
    try testing.expect(tree.hasNode(id, sub));
    try testing.expect(tree.hasNode(id, inner));
    try testing.expect(tree.hasNode(id, file));
    var kinds: [3]?lookout.Kind = @splat(null);
    for (batch.events.items) |event| {
        for ([_][]const u8{ sub, inner, file }, 0..) |path, i| {
            if (std.mem.eql(u8, event.path, path)) kinds[i] = event.kind;
        }
    }
    // Gone and made again inside one window is `removed`.
    try expect.equal(@as(?lookout.Kind, .removed), kinds[0]);
    try expect.equal(@as(?lookout.Kind, .created), kinds[1]);
    try expect.equal(@as(?lookout.Kind, .modified), kinds[2]);

    // Once: the next scan compares with the objects there now.
    batch.reset(gpa);
    added.clearRetainingCapacity();
    try tree.rescanDirectory(io, top, &batch, &added);
    try expect.equal(@as(usize, 0), batch.events.items.len);
    try expect.equal(@as(usize, 0), added.items.len);
}

// F03: two kernel names on a known case-sensitive root are distinct.
test "filesystem identity preserves case-distinct kernel names" {
    const context: KeyContext = .{};
    const a: Key = .{ .watch = .fromRaw(1), .path = "/w/A" };
    const b: Key = .{ .watch = .fromRaw(1), .path = "/w/a" };
    try std.testing.expect(!context.eql(a, b, 0));
}

test "filesystem identity keys preserve mixed directory policies and spellings" {
    var tree = init(std.testing.allocator, 4096, false);
    defer tree.deinit(std.testing.io);
    const watch: WatchId = .fromRaw(1);
    const filter = try CompiledFilter.compilePolicy(std.testing.allocator, .{}, .{ .case_sensitive = false });
    try tree.watches.put(tree.gpa, watch, .{ .root = try tree.gpa.dupe(u8, "/w"), .target = .directory, .recursive = true, .filter = filter });
    const cases = [_]struct { []const u8, bool }{ .{ "/w/A", true }, .{ "/w/a", false } };
    for (cases, 0..) |c, i| {
        const id: NodeId = .fromRaw(i);
        const spelling = try tree.gpa.dupe(u8, c[0]);
        try tree.insert(std.testing.io, id, .{ .watch = watch, .path = spelling, .role = .file, .dir = undefined, .snapshot = undefined, .meta = undefined, .parent = null, .policy = .{ .case_sensitive = c[1] } });
    }
    try expect.equal(@as(usize, 2), tree.index.count());
    try std.testing.expect(!path_cmp.eql(tree.nodes.values()[0].path, tree.nodes.values()[1].path));
}

test "filesystem identity chooses each parent directory policy across mixed roots" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "one/sub");
    try tmp.dir.createDirPath(io, "two/sub");
    var t = init(gpa, 4096, false);
    defer t.deinit(io);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    for ([_][]const u8{ "one", "two" }, 0..) |name, i| {
        const root = try tmp.dir.realPathFileAlloc(io, name, gpa);
        defer gpa.free(root);
        const id: WatchId = .fromRaw(@intCast(i));
        try t.addWatch(io, id, root, .{ .recursive = true, .filter = .{ .ignore = &.{"FOO"} } }, &added, &batch);
        const sub = try std.Io.Dir.path.join(gpa, &.{ root, "sub" });
        defer gpa.free(sub);
        // Native directory flags are independent facts. Simulate their two
        // possible values on actual directory nodes, without changing names.
        const root_node = t.index.get(.{ .watch = id, .path = root }).?;
        const sub_node = t.index.get(.{ .watch = id, .path = sub }).?;
        t.nodes.get(root_node).?.policy = .{ .case_sensitive = i != 0 };
        t.nodes.get(sub_node).?.policy = .{ .case_sensitive = i == 0 };
        const direct = try std.Io.Dir.path.join(gpa, &.{ root, "foo" });
        defer gpa.free(direct);
        const nested = try std.Io.Dir.path.join(gpa, &.{ sub, "foo" });
        defer gpa.free(nested);
        try expect.equal(i == 0, try t.excluded(io, id, direct));
        try expect.equal(i != 0, try t.excluded(io, id, nested));
    }
}

test "a directory's handle stays its node's while the table grows past a resize" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "first");
    var t = init(gpa, 4096, true);
    defer t.deinit(io);
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(gpa);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    const first = try tmp.dir.realPathFileAlloc(io, "first", gpa);
    defer gpa.free(first);
    try t.addWatch(io, .fromRaw(0), first, .{}, &added, &batch);
    const node = t.nodes.get(t.index.get(.{ .watch = .fromRaw(0), .path = first }).?).?;
    // Borrowed, the owner is bound to where it is.
    const handle = node.dir.borrow().handle;
    const capacity = t.nodes.capacity();

    // A second watch with more files than the table has room for makes it
    // grow, and move every entry it holds.
    try tmp.dir.createDirPath(io, "second");
    for (0..capacity + 8) |i| {
        var name: [32]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "second/file{d}", .{i}), .data = "x" });
    }
    const second = try tmp.dir.realPathFileAlloc(io, "second", gpa);
    defer gpa.free(second);
    try t.addWatch(io, .fromRaw(1), second, .{}, &added, &batch);
    try std.testing.expect(t.nodes.capacity() > capacity);

    // The node did not move: its owner borrows from where it was bound, and
    // holds the handle it held.
    try expect.equal(node, t.nodes.get(t.index.get(.{ .watch = .fromRaw(0), .path = first }).?).?);
    try expect.equal(handle, node.dir.borrow().handle);
    var it = node.dir.borrow().iterate();
    try std.testing.expect(try it.next(io) == null);
}
