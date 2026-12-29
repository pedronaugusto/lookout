//! The events one `lookout.Watcher.poll` call has collected so far, and
//! the paths it is still holding back.
//!
//! Backends push raw, uncoalesced events in as they read them from the
//! operating system. The batch keeps at most one `Event` per watch and
//! absolute path and merges each new kind into the one already recorded,
//! which is what turns a burst of writes on one file into one `modified`.
//!
//! Two options hold a path back rather than recording it at once.
//! `@import("options.zig").Options.settle` holds `modified` until the file has
//! stopped changing; `@import("options.zig").Options.debounce` holds ordinary changes
//! until the path has been quiet, and then reports the kind seen last, but
//! for `attributes`, which no other kind gives way to.
//! Loss notices are recorded at once and outrank ordinary changes in
//! every mode: `overflow` < `unwatched`. See `promote`.

const std = @import("std");
const aegis = @import("aegis");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = aegis.assert.invariant;
const Io = std.Io;

const lookout = @import("types.zig");
const path_cmp = @import("path.zig");
const CompiledFilter = @import("CompiledFilter.zig");

/// Why a change could not be recorded: memory, or a question the watch's
/// filter could not answer for a change spelled under a followed link
/// (`CompiledFilter.QueryError`).
pub const PushError = Allocator.Error || CompiledFilter.QueryError;
const identity = @import("identity.zig");
const Options = @import("options.zig").Options;
const milliseconds = @import("options.zig").milliseconds;
const Event = lookout.Event;
const Kind = lookout.Kind;
const Target = lookout.Target;
const Refusal = lookout.Refusal;
const WatchId = lookout.WatchId;

const Batch = @This();

/// A reading of the awake clock, which holds are measured on.
const Awake = aegis.units.Instant(.awake, .nanosecond, i96);
/// A span on it.
const Span = aegis.units.Duration(.nanosecond, i96);
const checkpoint_format = @import("Checkpoint/format.zig");

/// How long a held path must be quiet before it is reported. Zero means
/// nothing is ever held.
hold: Span,
/// Whether every ordinary kind is held (`@import("options.zig").Options.debounce`) or only
/// `modified` (`@import("options.zig").Options.settle`).
hold_all: bool,
/// The events of the current window, in no order until `arrange`. Every
/// `path` and every `from` is owned by this batch.
events: std.ArrayList(Event),
/// When what each of `events` tells happened, beside it at the same position.
marks: std.ArrayList(Mark) = .empty,
/// Maps an event's watch and path to its index in `events`. Path keys are
/// the same allocations as `Event.path`, owned by `events`, and are
/// compared with lookout's platform folding rules: two supported
/// spellings of one path under one watch are one event, not two.
index: std.HashMapUnmanaged(EventKey, u32, EventKeyContext, std.hash_map.default_max_load_percentage),
/// Paths that have changed but have not been quiet long enough to be
/// reported. Survives `reset`, because a file still being written is not
/// news that expires with the poll that noticed it. Keys are owned here,
/// and so is each `Held.from`.
held: std.array_hash_map.Custom(EventKey, Held, EventKeyArrayContext, true),
/// No held path is due before this, so that a wake before it looks at none
/// of them. Whatever makes a path due calls `dueBy`; a path that goes or is
/// put off leaves it early, which costs one pass of `promote`, and that
/// finds it again.
none_due_before: Awake = never,
/// The most events one window may hold, or zero for no ceiling. See
/// `@import("options.zig").Options.max_events`. A plain count and not an
/// aegis `Limit`, whose zero is a limit of nothing: here zero is the
/// option's "no ceiling" (a design reason).
limit: usize,
/// `Options.kinds`: what else is pushed is dropped. See `pushChosen`.
kinds: lookout.Kinds = .{},
/// Whether `kinds` leaves out anything a backend reports unasked. Nothing
/// below is kept or asked where it does not.
narrowed: bool = false,
/// The root of each of the caller's watches, whose going is told whatever was
/// chosen, where `narrowed`. Borrowed from the watcher, which takes an entry
/// out before it frees the path. An id not here is one the watcher keeps for
/// itself, parked on an ancestor, and all of its changes are kept.
roots: std.array_hash_map.Auto(WatchId, []const u8) = .empty,
/// Changes queued during add: registration troubles and restored checkpoint
/// changes. They survive reset and move into the next delivery in flush.
deferred: std.ArrayList(Deferred),
/// The watches whose events the ceiling has turned away, which
/// `lookout.Watcher.poll` answers with `lookout.Kind.overflow` against
/// their roots -- the batch knows it had to stop, and only the watcher
/// knows what to say so against.
dropped: std.array_hash_map.Auto(WatchId, void),
/// Registrations on the directories followed links lead to, by the id
/// the backend knows each one by. Their changes are spelled under the
/// link and recorded as the watch's the link is in. Borrowed: the
/// watcher owns each alias and takes it out of here before freeing it.
/// See `@import("options.zig").AddOptions.follow_symlinks`.
aliases: std.array_hash_map.Auto(WatchId, *const Alias) = .empty,
/// The watches that follow links. A change to a name under one of them is
/// noted for the watcher, which looks for links appearing, changing and
/// going there. What each entry borrows is the watcher's, which takes the
/// entry out before freeing it.
noting: std.array_hash_map.Auto(WatchId, Following) = .empty,
/// The name policy of the directory last asked about for either of those.
/// Forgotten when a poll begins and at a change to a directory.
names: identity.Last = .{},
/// What has changed under `noting` watches since the watcher last took
/// the notes. Paths owned here.
notes: std.ArrayList(Note) = .empty,
/// A note could not be kept, or there were too many to be worth reading
/// one by one, or a watch lost changes: which names changed is not
/// known, and the watcher looks at every link again.
notes_lost: bool = false,
/// Some watch lost changes (`Kind.overflow`) and the watcher has not yet
/// answered for its ignore files: what was lost may be a change to one.
/// Set by every overflow, one that merged into a notice already there
/// included, and cleared by the watcher once each reading is dropped. The
/// watches are the ones `overflowed` names.
changes_lost: bool = false,
/// Counts every push, whether it produced an event or was held back, and
/// every note of a change that is not reported (`leaveOut`).
///
/// A backend waits until the batch has changed, not until it has grown:
/// under `@import("options.zig").Options.debounce` a push produces no event for a
/// while, and a backend watching `events.items.len` would sleep through
/// its own deadline and, with no timeout at all, forever.
///
/// Compared for equality with an earlier reading and never ordered or
/// handed out, so it is not an id: no danger there, and a push a nanosecond
/// does not reach 2^64.
revision: u64,

/// When, by `revision`, things happened to a recorded event: which of a
/// rename and a change to the name it came from was first is what says
/// whether that name is still gone, and which comes first in a delivery.
const Mark = struct {
    /// Its path last changed.
    last: u64,
    /// What the event tells happened, which a delivery is in order of. A
    /// path's name came, went or was taken from another when its event says so,
    /// whatever its contents did after: a directory made and then given another
    /// mode still comes before what was made in it. Contents that change again
    /// are told by the change that was last.
    told: u64,
    /// A rename took the path away after it last changed. The next change to
    /// it is of something else at the name, and is told in place of this one,
    /// after the rename. See `returns`.
    left: bool = false,
    /// Whether anything but `Kind.existing` was recorded of the path: what
    /// tells a path listed and changed from one only listed.
    changed: bool,
};

/// A change produced before the next poll can take ownership of it.
const Deferred = struct {
    id: WatchId,
    /// Absolute path, owned here.
    path: []const u8,
    target: Target,
    kind: Kind,
    from: ?[]const u8,
    /// Becomes `Event.refusal`.
    refusal: ?Refusal = null,
};

/// A watch registered on the directory a followed link leads to.
pub const Alias = struct {
    /// The watch the link is in, which its changes are reported as.
    owner: WatchId,
    identity_override: ?identity.Policy = null,
    /// That watch's root, which `Kind.overflow` is reported against.
    root: []const u8,
    /// That watch's filter, asked of each path spelled under the link.
    filter: *const CompiledFilter,
    /// Where the registration is: the directory the link leads to,
    /// canonical, as the backend reports it.
    physical: []const u8,
    /// The link's own path, which everything below `physical` is spelled
    /// under.
    logical: []const u8,

    /// `subject`, which is at or below `physical`, spelled under the link
    /// into `buffer`. Null when it is not below `physical` or does not fit.
    pub fn spell(alias: *const Alias, buffer: []u8, subject: []const u8) ?[]const u8 {
        const rest = path_cmp.relative(alias.physical, subject) orelse return null;
        const length = alias.logical.len + @as(usize, if (rest.len == 0) 0 else 1 + rest.len);
        if (length > buffer.len) return null;
        @memcpy(buffer[0..alias.logical.len], alias.logical);
        if (rest.len != 0) {
            buffer[alias.logical.len] = std.Io.Dir.path.sep;
            @memcpy(buffer[alias.logical.len + 1 ..][0..rest.len], rest);
        }
        return buffer[0..length];
    }

    /// `spell`, allocated. The caller owns the result.
    fn spellAlloc(alias: *const Alias, gpa: Allocator, subject: []const u8) Allocator.Error!?[]u8 {
        const rest = path_cmp.relative(alias.physical, subject) orelse return null;
        const spelled = if (rest.len == 0)
            try gpa.dupe(u8, alias.logical)
        else
            try std.Io.Dir.path.join(gpa, &.{ alias.logical, rest });
        return spelled;
    }

    fn keeps(alias: *const Alias, names: *identity.Last, io: Io, subject: []const u8, kind: Kind, target: Target, known: CompiledFilter.Known) CompiledFilter.QueryError!bool {
        if (alias.filter.isEmpty()) return true;
        const parent = std.Io.Dir.path.dirname(subject) orelse alias.root;
        const policy = names.policy(io, parent, alias.identity_override);
        if (losesBelow(kind, target)) return !try alias.filter.prunesPolicy(io, policy, alias.root, subject);
        return !try alias.filter.excludesKnown(io, policy, alias.root, subject, known);
    }
};

/// What a change that has just been read says of its path: a file that was
/// made or written is there.
fn knownOf(kind: Kind, target: Target) CompiledFilter.Known {
    return switch (kind) {
        .created, .existing, .modified, .attributes, .closed => if (target == .file) .file else .unknown,
        .removed, .renamed, .overflow, .unwatched => .unknown,
    };
}

/// Whether a change is the loss of what may be on the way to something a
/// filter wants without being wanted itself: a directory, whose loss is a
/// hole in the watch wherever the filter would have had it walked. A file
/// leads to nothing, and is judged like any other change to it.
fn losesBelow(kind: Kind, target: Target) bool {
    return kind == .unwatched and target != .file;
}

/// How a watch that follows links tells which names can lead to one.
pub const Following = struct {
    root: []const u8,
    filter: *const CompiledFilter,
    identity_override: ?identity.Policy = null,

    /// Whether nothing at `subject` or below it is wanted. See
    /// `CompiledFilter.prunes`.
    fn prunes(f: Following, names: *identity.Last, io: Io, subject: []const u8) CompiledFilter.QueryError!bool {
        if (f.filter.isEmpty()) return false;
        const parent = std.Io.Dir.path.dirname(subject) orelse f.root;
        const policy = names.policy(io, parent, f.identity_override);
        return f.filter.prunesPolicy(io, policy, f.root, subject);
    }
};

/// A change to a name under a watch that follows links. See `noting`.
pub const Note = struct {
    id: WatchId,
    /// Absolute path, owned by the batch until taken.
    path: []u8,
    kind: Kind,
};

/// The notes the batch held, now the caller's. See `takeNotes`.
pub const Notes = struct {
    items: std.ArrayList(Note),
    /// See `notes_lost`.
    lost: bool,

    pub fn deinit(n: *Notes, gpa: Allocator) void {
        for (n.items.items) |item| gpa.free(item.path);
        n.items.deinit(gpa);
        n.* = undefined;
    }
};

/// More notes than this between two takes are not worth reading one by
/// one: the watcher looks at every link instead.
const notes_limit = 4096;

const Held = struct {
    id: WatchId,
    /// What happened. Under `debounce` this is the kind seen last, and
    /// `attributes` only where nothing else was.
    kind: Kind,
    /// Where a paired rename came from, owned here.
    from: ?[]u8,
    /// A directory above `from` was renamed since, so that `from` is where the
    /// path came from only until that rename is told.
    from_moved: bool = false,
    /// What the path is. Becomes `Event.target`.
    target: Target,
    /// When this path first changed in this window. Becomes `Event.time`.
    first: Awake,
    /// When it last changed, which is what the quiet window is measured
    /// from.
    last: Awake,
    /// How large the file was when it was last looked at, or `null` for
    /// a path `settle` does not measure this way. See `promote`.
    size: ?u64,
    /// `Batch.revision` when it last changed, `Mark.told` once it is recorded.
    at: u64,
    /// The backend said since the last change that it cannot yet tell
    /// whether the path stopped changing (`keep`): not due until another is
    /// pushed, or `pin_limit` has passed since it first said so.
    pinned: bool = false,

    /// When it is reported, if nothing more happens to it.
    fn due(entry: *const Held, hold: Span) Awake {
        if (builtin.is_test) test_access.held_looked_at += 1;
        return entry.last.saturatingAdd(if (entry.pinned) pin_limit else hold);
    }
};

pub const EventKey = struct {
    id: WatchId,
    path: []const u8,
};

pub const EventKeyContext = struct {
    pub fn hash(_: EventKeyContext, key: EventKey) u64 {
        return path_cmp.hashOwned(key.id.raw(), key.path);
    }

    pub fn eql(_: EventKeyContext, a: EventKey, b: EventKey) bool {
        return a.id == b.id and path_cmp.eql(a.path, b.path);
    }
};

pub const EventKeyArrayContext = struct {
    pub fn hash(_: EventKeyArrayContext, key: EventKey) u32 {
        return @truncate(EventKeyContext.hash(.{}, key));
    }

    pub fn eql(_: EventKeyArrayContext, a: EventKey, b: EventKey, _: usize) bool {
        return EventKeyContext.eql(.{}, a, b);
    }
};

/// A batch that owns nothing.
///
/// `debounce` supersedes `settle`: it already holds every ordinary kind
/// until the path is quiet, which is the stronger of the two rules.
pub fn init(options: Options) Batch {
    const debouncing = milliseconds(options.debounce) > 0;
    const hold_ms: u32 = milliseconds(if (debouncing) options.debounce else options.settle);
    return .{
        .hold = aegis.units.Duration(.millisecond, u32).fromRaw(hold_ms).convert(.nanosecond, i96, .exact),
        .hold_all = debouncing,
        .events = .empty,
        .index = .empty,
        .held = .empty,
        .limit = options.max_events,
        .kinds = options.kinds,
        .narrowed = !(options.kinds.created and options.kinds.modified and options.kinds.removed and
            options.kinds.renamed and options.kinds.attributes),
        .deferred = .empty,
        .dropped = .empty,
        .revision = 0,
    };
}

/// Releases the events, their paths, and anything still held.
pub fn deinit(b: *Batch, gpa: Allocator) void {
    b.reset(gpa);
    b.events.deinit(gpa);
    b.marks.deinit(gpa);
    b.index.deinit(gpa);
    for (b.held.keys(), b.held.values()) |key, entry| {
        gpa.free(key.path);
        if (entry.from) |from| gpa.free(from);
    }
    b.held.deinit(gpa);
    for (b.deferred.items) |t| {
        gpa.free(t.path);
        if (t.from) |from| gpa.free(from);
    }
    b.deferred.deinit(gpa);
    b.dropped.deinit(gpa);
    b.aliases.deinit(gpa);
    b.noting.deinit(gpa);
    b.roots.deinit(gpa);
    var notes = b.takeNotes();
    notes.deinit(gpa);
    b.* = undefined;
}

/// Keeps the root of the watch `id`, for `tells`. Borrowed until `moveRoot` or
/// `forgetRoot`.
pub fn placeRoot(b: *Batch, gpa: Allocator, id: WatchId, root: []const u8) Allocator.Error!void {
    if (b.narrowed) try b.roots.put(gpa, id, root);
}

pub fn moveRoot(b: *Batch, id: WatchId, root: []const u8) void {
    if (b.roots.getPtr(id)) |held| held.* = root;
}

pub fn forgetRoot(b: *Batch, id: WatchId) void {
    _ = b.roots.swapRemove(id);
}

/// Drops every event of the previous window. This is what invalidates the
/// slice the previous `poll` returned.
pub fn reset(b: *Batch, gpa: Allocator) void {
    for (b.events.items) |event| {
        gpa.free(event.path);
        if (event.from) |from| gpa.free(from);
    }
    b.events.clearRetainingCapacity();
    b.marks.clearRetainingCapacity();
    b.index.clearRetainingCapacity();
}

/// Records that `kind` happened to `path`, merging with anything already
/// recorded for that path in this window. `path` is copied.
pub fn push(
    b: *Batch,
    gpa: Allocator,
    io: Io,
    id: WatchId,
    subject: []const u8,
    kind: Kind,
    target: Target,
) PushError!void {
    return b.pushDetail(gpa, io, id, subject, kind, null, target);
}

/// Records that `subject` is no longer watched, and why. The path is copied.
/// Said again of one path in a window, the first reason stands.
pub fn unwatched(
    b: *Batch,
    gpa: Allocator,
    io: Io,
    id: WatchId,
    subject: []const u8,
    why: Refusal,
    target: Target,
) PushError!void {
    try b.push(gpa, io, id, subject, .unwatched, target);
    // Under a followed link the event is the link's watch's, spelled there.
    const alias = b.aliases.get(id);
    const spelled = if (alias) |a| try a.spellAlloc(gpa, subject) orelse return else null;
    defer if (spelled) |path| gpa.free(path);
    const at = b.index.get(.{ .id = if (alias) |a| a.owner else id, .path = spelled orelse subject });
    // None where that watch's filter left it out.
    const event = &b.events.items[at orelse return];
    if (event.kind == .unwatched and event.refusal == null) event.refusal = why;
}

/// Records that `from` is now `path`: one event rather than a removal and
/// a creation, for the backends whose kernel pairs the two halves. Both
/// paths are copied.
pub fn pushRename(
    b: *Batch,
    gpa: Allocator,
    io: Io,
    id: WatchId,
    subject: []const u8,
    from: []const u8,
    target: Target,
) PushError!void {
    return b.pushDetail(gpa, io, id, subject, .renamed, from, target);
}

pub fn pushDetail(
    b: *Batch,
    gpa: Allocator,
    io: Io,
    id: WatchId,
    subject: []const u8,
    kind: Kind,
    from: ?[]const u8,
    target: Target,
) PushError!void {
    // Only a paired rename says where it came from.
    aegis.assert.invariant(from == null or kind == .renamed, "from == null or kind == .renamed");
    if (b.aliases.get(id)) |alias| return b.pushAliased(gpa, io, alias, subject, kind, from, target);
    if (b.noting.contains(id)) b.note(gpa, id, subject, kind, from);
    if (kind == .overflow) b.changes_lost = true;
    try b.pushChosen(gpa, io, id, subject, kind, from, target);
}

/// Records a change if its kind is one the caller chose. One it did not is
/// dropped here, where it cannot outrank one it did in the same window; what
/// else reads changes, the links and the ignore files, has read it.
fn pushChosen(b: *Batch, gpa: Allocator, io: Io, id: WatchId, subject: []const u8, kind: Kind, from: ?[]const u8, target: Target) PushError!void {
    if (b.narrowed and !b.tells(id, subject, kind, from)) {
        // Counted, so that the wait ends: the change may be one to the rules
        // the next is judged by.
        b.revision += 1;
        const source = from orelse {
            // Moved to where the kernel does not say, a path is gone from here.
            if (kind == .renamed) try b.pushChosen(gpa, io, id, subject, .removed, null, target);
            return;
        };
        // A rename nobody asked for is the two changes it is made of.
        if (path_cmp.eql(source, subject)) return b.pushChosen(gpa, io, id, subject, .created, null, target);
        // `created` says all there is of the path itself. Where nobody asked
        // for that either, what is held of it is what there is to say.
        const own = if (b.kinds.created) null else b.held.get(.{ .id = id, .path = source });
        const stays = if (own) |entry| entry.kind != .removed else false;
        var moves = try b.planMoves(gpa, id, subject, source, if (stays) own else null, null, target);
        defer moves.deinit(gpa);
        try b.pushChosen(gpa, io, id, source, .removed, null, target);
        try b.pushChosen(gpa, io, id, subject, .created, null, target);
        if (!b.kinds.removed) b.release(gpa, id, source);
        b.moveHolds(gpa, io, id, &moves);
        return;
    }
    const source = from orelse return b.pushAtPath(gpa, io, id, subject, kind, null, target, 0);
    if (path_cmp.eql(subject, source)) return b.pushAtPath(gpa, io, id, subject, kind, source, target, 0);
    try b.pushPair(gpa, io, id, subject, source, target);
}

/// Records that `source` is `subject` now, another name, and moves what is
/// held under the old one. This applies to native renames and restored
/// deferred changes alike, and nothing of it is done where it fails.
fn pushPair(b: *Batch, gpa: Allocator, io: Io, id: WatchId, subject: []const u8, source: []const u8, target: Target) Allocator.Error!void {
    // Under `debounce` the rename itself is what is held of the path now.
    const own = if (b.hold_all) null else b.held.get(.{ .id = id, .path = source });
    const first = b.firstName(id, source);
    var moves = try b.planMoves(gpa, id, subject, source, own, first, target);
    defer moves.deinit(gpa);
    if (first) |name| {
        try b.pushChain(gpa, io, id, subject, source, name, target);
    } else {
        try b.reserveRelease(gpa, id, source);
        const replaced_hold = @intFromBool(b.held.contains(.{ .id = id, .path = source }));
        try b.pushAtPath(gpa, io, id, subject, .renamed, source, target, replaced_hold);
        b.release(gpa, id, source);
    }
    b.moveHolds(gpa, io, id, &moves);
}

/// Where the path at `source` came from, while the rename that brought it is
/// held and so untold. Null too where that name means something else by now: it
/// is held as there again, which is to be told after the rename that took it
/// away, or a directory it is in was renamed. One below `source` never does:
/// what happened there since is held of what is in `source` now, and goes with
/// it. Borrowed from the hold.
fn firstName(b: *const Batch, id: WatchId, source: []const u8) ?[]const u8 {
    const entry = b.held.get(.{ .id = id, .path = source }) orelse return null;
    const first = entry.from orelse return null;
    if (isBelow(source, first)) return first;
    if (entry.from_moved) return null;
    return if (b.held.contains(.{ .id = id, .path = first })) null else first;
}

/// Records that what went from `first` to `source` is `subject` now, as the
/// one rename it comes to: `source` was not told, so nobody could move what
/// they have of it. It is told as gone, for what may have been there before.
/// Back at its first name, the path is told as `modified`: it is what was
/// there, and may have been written since.
///
/// The name between is told as gone before the path comes to its last, but
/// after it where the path came from below it, and would be gone with it.
fn pushChain(b: *Batch, gpa: Allocator, io: Io, id: WatchId, subject: []const u8, source: []const u8, first: []const u8, target: Target) Allocator.Error!void {
    const replaced_hold = @intFromBool(!b.kinds.removed);
    const from_below = isBelow(source, first);
    b.revision += 1;
    const gone_at = b.revision;
    if (!path_cmp.eql(first, subject)) {
        try b.pushAtPath(gpa, io, id, subject, .renamed, first, target, replaced_hold);
    } else if (b.kinds.modified or b.kinds.created) {
        try b.pushAtPath(gpa, io, id, subject, if (b.kinds.modified) .modified else .created, null, target, replaced_hold);
    }
    const i = b.held.getIndex(.{ .id = id, .path = source }).?;
    const entry = &b.held.values()[i];
    gpa.free(entry.from.?);
    entry.from = null;
    entry.kind = .removed;
    entry.size = null;
    entry.at = gone_at;
    if (from_below) {
        b.revision += 1;
        entry.at = b.revision;
        // Not due before the rename it is told after.
        entry.last = .fromTimestamp(Io.Timestamp.now(io, .awake), .exact);
        entry.pinned = false;
    }
    if (!b.kinds.removed) b.release(gpa, id, source);
}

/// What is held of a renamed path, with the names it is to be held under.
const Moves = struct {
    items: std.ArrayList(Move) = .empty,

    const Move = struct {
        /// The path it is held under, which `Batch.held` owns until the hold is
        /// taken out. Null for the renamed path itself, whose hold has ended by
        /// then.
        old: ?[]const u8,
        /// The hold: of the renamed path itself from the start, of a path below
        /// it once it is taken out.
        entry: ?Held,
        /// Null where the path stays and only `Held.from` is seen to. Owned
        /// until the hold takes it, and so is `from`.
        path: ?[]u8,
        /// What `Held.from` is to be, where that was below the old name. Null
        /// with `path`, it stays as it is and `Held.from_moved` is set.
        from: ?[]u8,
        /// `Held.from` names something else now: it was at the new name or
        /// below it, or is held as there again, which would be told before.
        from_taken: bool,
        /// `Held.at`.
        at: u64,

        fn before(_: void, a: Move, b: Move) bool {
            return a.at < b.at;
        }
    };

    fn deinit(m: *Moves, gpa: Allocator) void {
        for (m.items.items) |move| {
            if (move.path) |path| gpa.free(path);
            if (move.from) |from| gpa.free(from);
        }
        m.items.deinit(gpa);
        m.* = undefined;
    }
};

/// Finds what is held below `source`, which becomes `subject`, and takes in
/// `own`, what of `source` itself is to be held under the new name. Makes the
/// new names and the room for them, and moves nothing yet. A file has nothing
/// below it, and costs one look-up.
///
/// `first` is the name `source` had where the rename that brought it there is
/// never to be told: what came from below `source` came from below that.
fn planMoves(b: *Batch, gpa: Allocator, id: WatchId, subject: []const u8, source: []const u8, own: ?Held, first: ?[]const u8, target: Target) Allocator.Error!Moves {
    var moves: Moves = .{};
    errdefer moves.deinit(gpa);
    if (own) |entry| {
        assert(entry.from == null, "entry.from == null");
        try moves.items.ensureUnusedCapacity(gpa, 1);
        moves.items.appendAssumeCapacity(.{ .old = null, .entry = entry, .path = try gpa.dupe(u8, subject), .from = null, .from_taken = false, .at = entry.at });
    }
    const since: u64 = if (target == .file) 0 else b.cameAt(id, source);
    if (target != .file) for (b.held.keys(), b.held.values()) |key, entry| {
        // What is held of either name itself is the rename's to end, and what
        // was below the old one before this directory came there stays there.
        if (key.id != id or entry.at < since) continue;
        if (path_cmp.eql(key.path, subject) or path_cmp.eql(key.path, source)) continue;
        const path = try respelled(gpa, subject, source, key.path) orelse {
            const held = entry.from orelse continue;
            if (!path_cmp.within(source, held)) continue;
            const from: ?[]u8 = if (first) |name| try respelled(gpa, name, source, held) orelse continue else null;
            errdefer if (from) |made| gpa.free(made);
            try moves.items.append(gpa, .{ .old = key.path, .entry = null, .path = null, .from = from, .from_taken = false, .at = entry.at });
            continue;
        };
        errdefer gpa.free(path);
        const from = if (entry.from) |held| try respelled(gpa, subject, source, held) else null;
        errdefer if (from) |made| gpa.free(made);
        const taken = if (entry.from) |held|
            from == null and (path_cmp.within(subject, held) or b.held.contains(.{ .id = id, .path = held }))
        else
            false;
        try moves.items.append(gpa, .{ .old = key.path, .entry = null, .path = path, .from = from, .from_taken = taken, .at = entry.at });
    };
    if (moves.items.items.len == 0) return moves;
    // Each is as if it changed again after the rename, in the order they did.
    std.mem.sort(Moves.Move, moves.items.items, {}, Moves.Move.before);
    try b.held.ensureUnusedCapacity(gpa, moves.items.items.len + 2);
    try b.dropped.ensureUnusedCapacity(gpa, 1);
    return moves;
}

/// `Held.at` of the last change held that brought the directory at `source`
/// there, its own or the rename of a directory it is in, or 0 where none is.
fn cameAt(b: *const Batch, id: WatchId, source: []const u8) u64 {
    var at: u64 = if (b.held.get(.{ .id = id, .path = source })) |entry| switch (entry.kind) {
        .created, .renamed => entry.at,
        .existing, .modified, .attributes, .closed, .removed, .overflow, .unwatched => 0,
    } else 0;
    var next = path_cmp.above(source);
    while (next) |dir| : (next = path_cmp.above(dir)) {
        const entry = b.held.get(.{ .id = id, .path = dir }) orelse continue;
        if (entry.kind == .renamed) at = @max(at, entry.at);
    }
    return at;
}

/// Whether `path` is in the directory `dir`, at any depth.
fn isBelow(dir: []const u8, path: []const u8) bool {
    const rest = path_cmp.relative(dir, path) orelse return false;
    return rest.len != 0;
}

/// The name `old` has now that `source` is `subject`, or null where it is not
/// below `source`.
fn respelled(gpa: Allocator, subject: []const u8, source: []const u8, old: []const u8) Allocator.Error!?[]u8 {
    const rest = path_cmp.relative(source, old) orelse return null;
    if (rest.len == 0) return null;
    // With the separator before it, as the kernel wrote it.
    return try std.mem.concat(gpa, u8, &.{ subject, old[old.len - rest.len - 1 ..] });
}

/// Holds what `moves` names under its new names, for which `planMoves` made
/// the room. Every one is out before the first is put down, as one may come to
/// the name another had. A path still held at a new name was there before the
/// rename, and gives way as to any later change. Under `settle` each stays due
/// when it was; under `debounce` not before the rename, which is held from now.
fn moveHolds(b: *Batch, gpa: Allocator, io: Io, id: WatchId, moves: *Moves) void {
    if (moves.items.items.len == 0) return;
    const now: Awake = .fromTimestamp(Io.Timestamp.now(io, .awake), .exact);
    for (moves.items.items) |*move| {
        const old = move.old orelse continue;
        const entry = b.held.getPtr(.{ .id = id, .path = old }).?;
        if (move.from) |from| {
            gpa.free(entry.from.?);
            entry.from = from;
            move.from = null;
        } else if (move.path == null) {
            entry.from_moved = true;
        }
        if (move.from_taken and (b.kinds.created or b.kinds.modified)) {
            // Nobody is to look for it at that name, so it is told as there.
            gpa.free(entry.from.?);
            entry.from = null;
            entry.kind = if (b.kinds.created) .created else .modified;
        }
    }
    var out: usize = 0;
    for (moves.items.items) |*move| {
        const old = move.old orelse continue;
        if (move.path == null) continue;
        const was = b.held.fetchSwapRemove(.{ .id = id, .path = old }).?;
        gpa.free(was.key.path);
        move.entry = was.value;
        out += 1;
    }
    for (moves.items.items) |*move| {
        const path = move.path orelse continue;
        var entry = move.entry.?;
        if (move.old != null) out -= 1;
        b.revision += 1;
        entry.at = b.revision;
        if (b.hold_all) {
            entry.last = now;
            entry.pinned = false;
        }
        // One hold became two where the going of the old name is held too.
        if (b.hold_all and move.old == null and b.limit != 0 and b.events.items.len + b.held.count() + out >= b.limit) {
            b.dropped.putAssumeCapacity(id, {});
            continue;
        }
        move.path = null;
        b.release(gpa, id, path);
        b.held.putAssumeCapacity(.{ .id = id, .path = path }, entry);
        b.dueBy(entry.due(b.hold));
    }
}

/// Whether a change is told: its kind was chosen, or it is one of those told
/// whatever was. The history's own files are among them, which `sync` waits
/// for and the caller never sees.
fn tells(b: *const Batch, id: WatchId, subject: []const u8, kind: Kind, from: ?[]const u8) bool {
    if (b.kinds.has(kind)) return true;
    const root = b.roots.get(id) orelse return true;
    if (from == null and (kind == .removed or kind == .renamed) and path_cmp.eql(root, subject)) return true;
    return std.mem.startsWith(u8, std.Io.Dir.path.basename(subject), lookout.sync_prefix);
}

/// Records a change to the directory a followed link leads to as the
/// change it is to the watch the link is in: spelled under the link, and
/// kept or dropped by that watch's filter, a rename half outside it being
/// what it is everywhere else. See `pairsRenames`.
fn pushAliased(b: *Batch, gpa: Allocator, io: Io, alias: *const Alias, subject: []const u8, kind: Kind, from: ?[]const u8, target: Target) PushError!void {
    if (kind == .overflow) return b.pushDetail(gpa, io, alias.owner, alias.root, .overflow, null, .directory);
    if (target != .file) b.names.forget();
    const here = try alias.spellAlloc(gpa, subject) orelse return;
    defer gpa.free(here);
    const there = if (from) |source| try alias.spellAlloc(gpa, source) else null;
    defer if (there) |spelled| gpa.free(spelled);
    // An ignore file changed is a change to the rules, kept or not. One
    // that is there is what the rules were read from.
    if (kind != .existing) alias.filter.noticeEvent(alias.root, here, noticedBy(kind));
    if (there) |spelled| alias.filter.noticeEvent(alias.root, spelled, .name);
    const keeps = try alias.keeps(&b.names, io, here, kind, target, knownOf(kind, target));
    if (kind == .renamed and there != null) {
        const keeps_from = try alias.keeps(&b.names, io, there.?, kind, target, .unknown);
        if (keeps and keeps_from) return b.pushDetail(gpa, io, alias.owner, here, .renamed, there, target);
        if (!keeps) try b.leaveOut(gpa, io, alias.owner, here, .created);
        if (!keeps_from) try b.leaveOut(gpa, io, alias.owner, there.?, .removed);
        if (keeps) return b.pushDetail(gpa, io, alias.owner, here, .created, null, target);
        if (keeps_from) return b.pushDetail(gpa, io, alias.owner, there.?, .removed, null, target);
        return;
    }
    if (!keeps) return b.leaveOut(gpa, io, alias.owner, here, kind);
    try b.pushDetail(gpa, io, alias.owner, here, kind, null, target);
}

/// What a change of `kind` says to the ignore files read: see
/// `CompiledFilter.noticeEvent`.
fn noticedBy(kind: Kind) CompiledFilter.Noticed {
    return switch (kind) {
        .created, .removed, .renamed => .name,
        .modified, .attributes, .closed, .existing, .overflow, .unwatched => .contents,
    };
}

/// Records a change to a name the watch's filter leaves out. Nothing is
/// reported, and where the watch follows links the name is noted all the
/// same: a link is followed for what the filter wants below it, whatever it
/// says of the link's own name. A name nothing is wanted below is not noted,
/// so a folder left out whole costs no look however much goes on in it.
pub fn leaveOut(b: *Batch, gpa: Allocator, io: Io, id: WatchId, subject: []const u8, kind: Kind) PushError!void {
    if (b.aliases.get(id)) |alias| {
        const here = try alias.spellAlloc(gpa, subject) orelse return;
        defer gpa.free(here);
        return b.leaveOut(gpa, io, alias.owner, here, kind);
    }
    const following = b.noting.get(id) orelse return;
    if (try following.prunes(&b.names, io, subject)) return;
    b.note(gpa, id, subject, kind, null);
    // Ends the backend's wait, so that the watcher reads the note.
    b.revision += 1;
}

/// Notes a change for the watcher to look for links in. Allocation
/// failure loses the note and says so: the change itself is still
/// recorded, and the watcher looks at every link instead.
fn note(b: *Batch, gpa: Allocator, id: WatchId, subject: []const u8, kind: Kind, from: ?[]const u8) void {
    switch (kind) {
        // One listed is no change: the links there are were looked for.
        .closed, .existing, .unwatched => return,
        .overflow => {
            b.notes_lost = true;
            return;
        },
        else => {},
    }
    b.noteOne(gpa, id, subject, kind);
    if (from) |source| b.noteOne(gpa, id, source, .removed);
}

fn noteOne(b: *Batch, gpa: Allocator, id: WatchId, subject: []const u8, kind: Kind) void {
    if (b.notes_lost) return;
    if (b.notes.items.len >= notes_limit) {
        b.notes_lost = true;
        return;
    }
    const owned = gpa.dupe(u8, subject) catch {
        b.notes_lost = true;
        return;
    };
    b.notes.append(gpa, .{ .id = id, .path = owned, .kind = kind }) catch {
        gpa.free(owned);
        b.notes_lost = true;
    };
    assert(b.notes.items.len <= notes_limit, "b.notes.items.len <= notes_limit");
}

/// Hands the notes over to the caller and starts again with none.
pub fn takeNotes(b: *Batch) Notes {
    const taken: Notes = .{ .items = b.notes, .lost = b.notes_lost };
    b.notes = .empty;
    b.notes_lost = false;
    return taken;
}

fn pushAtPath(b: *Batch, gpa: Allocator, io: Io, id: WatchId, subject: []const u8, kind: Kind, from: ?[]const u8, target: Target, replaced_hold: usize) Allocator.Error!void {
    b.revision += 1;
    const now = Io.Timestamp.now(io, .awake);
    const at: Awake = .fromTimestamp(now, .exact);

    // A loss notice ends the hold for this path. Later changes in the
    // same delivery merge into that notice rather than starting a new
    // hold that could outlive it and imply a complete answer next time.
    // What exists is told at once as well, and what changed of it by then
    // is told with it.
    const recorded_now = if (b.index.get(.{ .id = id, .path = subject })) |i|
        !holds(b.events.items[i].kind)
    else
        false;
    if (kind == .attributes) if (b.held.getPtr(.{ .id = id, .path = subject })) |entry| if (entry.kind != .attributes) {
        // The least of the kinds: what is held says all of it and more, and is
        // due when it was, so that what is held after it is told after it.
        if (entry.target == .unknown) entry.target = target;
        return;
    };
    if (holds(kind) and !recorded_now and b.hold.compare(.fromRaw(0)) == .gt and (b.hold_all or kind == .modified)) {
        // Room for what a replaced rename came from, before anything moves.
        if (b.hold_all) try b.reserveRelease(gpa, id, subject);
        if (b.held.getPtr(.{ .id = id, .path = subject })) |entry| {
            const was = entry.*;
            entry.at = b.revision;
            entry.last = at;
            entry.pinned = false;
            b.dueBy(at.saturatingAdd(b.hold));
            if (kind == .modified) entry.size = sizeOf(io, subject);
            entry.target = target;
            // Under `debounce` the window reports what happened last,
            // which is the end state, `attributes` having been seen to above;
            // under `settle` only `modified`
            // is ever held, so there is nothing to replace.
            if (b.hold_all) {
                const owned_from = if (from) |source| try gpa.dupe(u8, source) else null;
                entry.from = owned_from;
                entry.from_moved = false;
                entry.kind = kind;
                if (was.from) |stale| {
                    if (accounted(stale, subject, from)) gpa.free(stale) else b.holdGone(gpa, id, stale, was);
                }
            }
            return;
        }
        if (b.limit != 0 and b.events.items.len + b.held.count() - replaced_hold >= b.limit) {
            try b.dropped.put(gpa, id, {});
            return;
        }
        const owned_path = try gpa.dupe(u8, subject);
        errdefer gpa.free(owned_path);
        const owned_from = if (from) |source| try gpa.dupe(u8, source) else null;
        errdefer if (owned_from) |f| gpa.free(f);
        try b.held.put(gpa, .{ .id = id, .path = owned_path }, .{
            .id = id,
            .kind = kind,
            .from = owned_from,
            .target = target,
            .first = at,
            .last = at,
            .size = if (kind == .modified) sizeOf(io, subject) else null,
            .at = b.revision,
        });
        b.dueBy(at.saturatingAdd(b.hold));
        return;
    }
    // Anything else that happens to a path ends the question of whether
    // its contents have stopped changing: the name has been created,
    // removed or moved since.
    try b.reserveRelease(gpa, id, subject);
    try b.record(gpa, id, subject, kind, from, target, now, b.revision);
    b.release(gpa, id, subject);
}

/// How large a file is now, or `null` when it cannot be asked. Read only
/// for a path `settle` is holding, so a watcher without that option
/// set never makes this call.
fn sizeOf(io: Io, subject: []const u8) ?u64 {
    const stat = Io.Dir.cwd().statFile(io, subject, .{ .follow_symlinks = false }) catch
        return null;
    return stat.size;
}

/// Drops every event, and everything held back, belonging to `id`.
///
/// A watch whose path does not exist yet is registered on an ancestor
/// while it waits, and the ancestor's own comings and goings are not what
/// the caller asked about. This is how they are kept out of the batch
/// without the backends having to know why.
pub fn discard(b: *Batch, gpa: Allocator, id: WatchId) void {
    b.discardFuture(gpa, id);
    b.discardEvents(gpa, id);
}

/// Whether this window tells the caller that `id` lost changes.
pub fn overflowed(b: *const Batch, id: WatchId) bool {
    for (b.events.items) |event| {
        if (event.id == id and event.kind == .overflow) return true;
    }
    return false;
}

/// Whether what is collected for `id` says its registration on `subject`
/// may be over: the path itself gone or moved, or changes lost, the news
/// of that possibly among them. Asked before `discard` of a watch parked on
/// an ancestor.
pub fn endedFor(b: *const Batch, id: WatchId, subject: []const u8) bool {
    if (b.dropped.contains(id)) return true;
    for (b.events.items) |event| {
        if (event.id == id and ends(event.kind, event.path, subject)) return true;
    }
    for (b.deferred.items) |change| {
        if (change.id == id and ends(change.kind, change.path, subject)) return true;
    }
    for (b.held.keys(), b.held.values()) |key, entry| {
        if (entry.id == id and ends(entry.kind, key.path, subject)) return true;
    }
    return false;
}

/// Whether a change of `kind` at `path` can end a registration on `subject`.
fn ends(kind: Kind, path: []const u8, subject: []const u8) bool {
    return switch (kind) {
        .overflow, .unwatched => true,
        .removed, .renamed => std.mem.eql(u8, path, subject),
        .created, .existing, .modified, .attributes, .closed => false,
    };
}

/// Drops held-back state belonging to `id` without touching events already
/// returned to the caller.
pub fn discardFuture(b: *Batch, gpa: Allocator, id: WatchId) void {
    _ = b.dropped.swapRemove(id);
    var kept: usize = 0;
    for (b.deferred.items) |change| {
        if (change.id == id) {
            gpa.free(change.path);
            if (change.from) |from| gpa.free(from);
            continue;
        }
        b.deferred.items[kept] = change;
        kept += 1;
    }
    b.deferred.shrinkRetainingCapacity(kept);
    var h: usize = 0;
    while (h < b.held.count()) {
        if (b.held.values()[h].id != id) {
            h += 1;
            continue;
        }
        const key = b.held.keys()[h];
        const entry = b.held.values()[h];
        b.held.swapRemoveAt(h);
        gpa.free(key.path);
        if (entry.from) |from| gpa.free(from);
    }
}

/// Applies a replacement filter to changes already collected for one
/// watch. A slice already handed to the caller stays valid; held and
/// unreturned changes are narrowed before the next delivery.
pub fn refilter(
    b: *Batch,
    gpa: Allocator,
    id: WatchId,
    root: []const u8,
    filter: anytype,
    handed_out: bool,
) CompiledFilter.QueryError!void {
    // Every change is judged before any is touched: a question that fails
    // leaves the batch as it was.
    var verdicts: std.ArrayList(Verdict) = .empty;
    defer verdicts.deinit(gpa);
    for (b.deferred.items) |pending| {
        if (pending.id != id) continue;
        try verdicts.append(gpa, b.chosen(try judge(filter, root, pending.path, pending.kind, pending.from, pending.target)));
    }
    for (b.held.keys(), b.held.values()) |key, entry| {
        if (key.id != id) continue;
        try verdicts.append(gpa, b.chosen(try judge(filter, root, key.path, entry.kind, entry.from, entry.target)));
    }
    if (!handed_out) for (b.events.items) |event| {
        if (event.id != id) continue;
        try verdicts.append(gpa, b.chosen(try judge(filter, root, event.path, event.kind, event.from, event.target)));
    };

    // A rename out of what the watch is about is told with the next
    // delivery, as a change of its own.
    try b.deferred.ensureUnusedCapacity(gpa, std.mem.countScalar(Verdict, verdicts.items, .removed));

    var next: usize = 0;
    var kept: usize = 0;
    for (b.deferred.items) |pending| {
        var change = pending;
        if (pending.id == id) {
            defer next += 1;
            switch (verdicts.items[next]) {
                .keep => {},
                .drop => {
                    gpa.free(pending.path);
                    if (pending.from) |from| gpa.free(from);
                    continue;
                },
                .created => {
                    gpa.free(pending.from.?);
                    change.from = null;
                    change.kind = .created;
                },
                .removed => {
                    gpa.free(pending.path);
                    change.path = pending.from.?;
                    change.from = null;
                    change.kind = .removed;
                },
            }
        }
        b.deferred.items[kept] = change;
        kept += 1;
    }
    b.deferred.shrinkRetainingCapacity(kept);
    var held: usize = 0;
    for (b.held.keys()) |key| held += @intFromBool(key.id == id);
    // From the last, so that a swap brings in only a path already decided;
    // the verdicts are in key order.
    var verdict_at = next + held;
    var h = b.held.count();
    while (h > 0) {
        h -= 1;
        const key = b.held.keys()[h];
        if (key.id != id) continue;
        const entry = b.held.values()[h];
        verdict_at -= 1;
        switch (verdicts.items[verdict_at]) {
            .keep => {},
            .drop => {
                b.held.swapRemoveAt(h);
                gpa.free(key.path);
                if (entry.from) |from| gpa.free(from);
            },
            .removed => {
                b.held.swapRemoveAt(h);
                gpa.free(key.path);
                b.deferGone(id, entry.from.?, entry.target);
            },
            .created => {
                gpa.free(entry.from.?);
                b.held.values()[h].from = null;
                b.held.values()[h].kind = .created;
            },
        }
    }
    assert(verdict_at == next, "verdict_at == next");
    if (!handed_out) b.refilterEvents(gpa, id, verdicts.items[next + held ..]);
}

/// Applies `verdicts`, one for each of the events of `id` in their order, to
/// the events no caller holds yet: the last part of `refilter`.
fn refilterEvents(b: *Batch, gpa: Allocator, id: WatchId, verdicts: []const Verdict) void {
    var next: usize = 0;
    var kept: usize = 0;
    for (b.events.items, b.marks.items) |collected, mark| {
        var event = collected;
        if (event.id == id) {
            defer next += 1;
            switch (verdicts[next]) {
                .keep => {},
                .drop => {
                    gpa.free(collected.path);
                    if (collected.from) |from| gpa.free(from);
                    continue;
                },
                .removed => {
                    gpa.free(collected.path);
                    b.deferGone(id, collected.from.?, collected.target);
                    continue;
                },
                .created => {
                    gpa.free(collected.from.?);
                    event.from = null;
                    event.kind = .created;
                },
            }
        }
        b.events.items[kept] = event;
        b.marks.items[kept] = mark;
        kept += 1;
    }
    b.keepEvents(kept);
}

/// Queues the removal of `source`, which a refiltered rename came from.
/// Takes `source`; the room is `refilter`'s to reserve.
fn deferGone(b: *Batch, id: WatchId, source: []const u8, target: Target) void {
    b.deferred.appendAssumeCapacity(.{ .id = id, .path = source, .target = target, .kind = .removed, .from = null });
    b.revision += 1;
}

/// What a refilter does with one change: drop it, keep it, or keep the
/// half of a rename whose other half the filter now excludes as what it is:
/// a creation of the path, or a removal of its source.
const Verdict = enum(u8) { keep, drop, created, removed };

/// `verdict`, or `drop` where the half of a rename it keeps is of a kind the
/// caller did not choose.
fn chosen(b: *const Batch, verdict: Verdict) Verdict {
    return switch (verdict) {
        .keep, .drop => verdict,
        .created => if (b.kinds.created) .created else .drop,
        .removed => if (b.kinds.removed) .removed else .drop,
    };
}

fn judge(filter: anytype, root: []const u8, subject: []const u8, kind: Kind, from: ?[]const u8, target: Target) CompiledFilter.QueryError!Verdict {
    if (losesBelow(kind, target)) return if (try filter.prunes(root, subject)) .drop else .keep;
    const source = if (kind == .renamed) from else null;
    if (try filter.excludes(root, subject)) {
        const kept = if (source) |path| !try filter.excludes(root, path) else false;
        return if (kept) .removed else .drop;
    }
    if (source) |path| if (try filter.excludes(root, path)) return .created;
    return .keep;
}

fn discardEvents(b: *Batch, gpa: Allocator, id: WatchId) void {
    const Of = struct {
        id: WatchId,

        pub fn discards(of: @This(), event: Event) bool {
            return event.id == of.id;
        }
    };
    b.discardWhere(gpa, Of{ .id = id });
}

/// Takes out of the window every event `context.discards` names, before
/// it is handed out: a watch's, and the history's own files
/// (`ChangeLog.sync`).
pub fn discardWhere(b: *Batch, gpa: Allocator, context: anytype) void {
    var kept: usize = 0;
    for (b.events.items, b.marks.items) |event, mark| {
        if (context.discards(event)) {
            gpa.free(event.path);
            if (event.from) |from| gpa.free(from);
            continue;
        }
        b.events.items[kept] = event;
        b.marks.items[kept] = mark;
        kept += 1;
    }
    b.keepEvents(kept);
}

/// Shortens the window to its first `kept` events, to which the caller moved
/// those it keeps. The index is a position per path, so it is made anew where
/// any went; the capacity is still there.
fn keepEvents(b: *Batch, kept: usize) void {
    if (kept == b.events.items.len) return;
    b.events.shrinkRetainingCapacity(kept);
    b.marks.shrinkRetainingCapacity(kept);
    b.rebuildIndex();
}

fn rebuildIndex(b: *Batch) void {
    b.index.clearRetainingCapacity();
    for (b.events.items, 0..) |event, at| {
        b.index.putAssumeCapacity(.{ .id = event.id, .path = event.path }, @intCast(at));
    }
    assert(b.index.count() == b.events.items.len, "b.index.count() == b.events.items.len");
}

/// Records that `subject` could not be watched, for the next `poll` to
/// report as `lookout.Kind.unwatched`, and why. The path is copied.
pub fn trouble(
    b: *Batch,
    gpa: Allocator,
    io: Io,
    id: WatchId,
    subject: []const u8,
    why: Refusal,
    target: Target,
) PushError!void {
    const before = b.deferred.items.len;
    try b.deferChange(gpa, io, id, subject, .unwatched, null, target);
    // None where the filter of a followed link's watch left it out.
    if (b.deferred.items.len != before) b.deferred.items[before].refusal = why;
}

/// Queues a change produced while add runs. It cannot join a slice the
/// previous poll already handed out; flush transfers it after poll resets.
pub fn deferChange(b: *Batch, gpa: Allocator, io: Io, id: WatchId, subject: []const u8, kind: Kind, from: ?[]const u8, target: Target) PushError!void {
    aegis.assert.invariant(from == null or kind == .renamed, "from == null or kind == .renamed");
    if (b.aliases.get(id)) |alias| {
        if (kind == .overflow) return b.deferChange(gpa, io, alias.owner, alias.root, .overflow, null, .directory);
        const here = try alias.spellAlloc(gpa, subject) orelse return;
        defer gpa.free(here);
        const there = if (from) |source| try alias.spellAlloc(gpa, source) else null;
        defer if (there) |spelled| gpa.free(spelled);
        if (target != .file) b.names.forget();
        // Restored from a checkpoint, it says what was there then.
        const keeps = try alias.keeps(&b.names, io, here, kind, target, .unknown);
        if (there) |spelled| {
            const keeps_from = try alias.keeps(&b.names, io, spelled, kind, target, .unknown);
            if (keeps and keeps_from) return b.deferChange(gpa, io, alias.owner, here, .renamed, spelled, target);
            if (keeps) return b.deferChange(gpa, io, alias.owner, here, .created, null, target);
            if (keeps_from) return b.deferChange(gpa, io, alias.owner, spelled, .removed, null, target);
            return;
        }
        if (keeps) try b.deferChange(gpa, io, alias.owner, here, kind, null, target);
        return;
    }
    const owned = try gpa.dupe(u8, subject);
    errdefer gpa.free(owned);
    const owned_from = if (from) |source| try gpa.dupe(u8, source) else null;
    errdefer if (owned_from) |source| gpa.free(source);
    try b.deferred.append(gpa, .{ .id = id, .path = owned, .target = target, .kind = kind, .from = owned_from });
    b.revision += 1;
}

/// Takes back what was queued past the first `kept` deferred changes: an add
/// that failed has nothing to report.
pub fn takeBack(b: *Batch, gpa: Allocator, kept: usize) void {
    for (b.deferred.items[kept..]) |change| {
        gpa.free(change.path);
        if (change.from) |from| gpa.free(from);
    }
    b.deferred.shrinkRetainingCapacity(kept);
}

/// Transfers deferred changes after poll has reset the previous delivery.
/// What was transferred leaves the queue in one move, at the end or where a
/// push fails, so a long queue costs its length.
/// A failed transfer keeps the source for retry.
///
/// A window at the ceiling takes no more of what exists: that and what was
/// queued after it stay for the next one. Answers whether any of what
/// exists was transferred.
pub fn flush(b: *Batch, gpa: Allocator, io: Io) PushError!bool {
    b.names.forget();
    var done: usize = 0;
    var listed = false;
    defer b.deferred.replaceRangeAssumeCapacity(0, done, &.{});
    while (done < b.deferred.items.len) : (done += 1) {
        const t = b.deferred.items[done];
        if (t.kind == .existing) {
            if (b.full()) break;
            listed = true;
        }
        if (t.refusal) |why|
            try b.unwatched(gpa, io, t.id, t.path, why, t.target)
        else
            try b.pushDetail(gpa, io, t.id, t.path, t.kind, t.from, t.target);
        gpa.free(t.path);
        if (t.from) |from| gpa.free(from);
    }
    return listed;
}

/// Whether the window holds as many events as it may.
pub fn full(b: *const Batch) bool {
    return b.limit != 0 and b.events.items.len >= b.limit;
}

/// Whether anything but its being there was recorded of `subject` in this
/// window, which `Kind.existing` outranks and does not say.
pub fn changedHere(b: *const Batch, id: WatchId, subject: []const u8) bool {
    const at = b.index.get(.{ .id = id, .path = subject }) orelse return false;
    return b.marks.items[at].changed;
}

/// Borrows paths into a newly allocated list; Checkpoint copies them before
/// the list is released. Batch alone decides what has not been handed out.
/// They are in the order in which they would have been.
pub fn capture(b: *const Batch, gpa: Allocator, id: WatchId, include_ready: bool) Allocator.Error![]checkpoint_format.Change {
    const Placed = struct {
        at: u64,
        change: checkpoint_format.Change,

        fn before(_: void, a: @This(), c: @This()) bool {
            return a.at < c.at;
        }
    };
    var placed: std.ArrayList(Placed) = .empty;
    defer placed.deinit(gpa);
    if (include_ready) for (b.events.items, b.marks.items) |event, mark| {
        if (event.id == id) try placed.append(gpa, .{ .at = mark.told, .change = .{ .path = event.path, .kind = event.kind, .from = event.from, .target = event.target, .refusal = event.refusal } });
    };
    for (b.held.keys(), b.held.values()) |key, held| {
        if (key.id == id) try placed.append(gpa, .{ .at = held.at, .change = .{ .path = key.path, .kind = held.kind, .from = held.from, .target = held.target } });
    }
    std.mem.sort(Placed, placed.items, {}, Placed.before);
    // What is queued has no place among them yet: it is pushed after.
    for (b.deferred.items) |change| {
        if (change.id == id) try placed.append(gpa, .{ .at = b.revision, .change = .{ .path = change.path, .kind = change.kind, .from = change.from, .target = change.target, .refusal = change.refusal } });
    }
    const changes = try gpa.alloc(checkpoint_format.Change, placed.items.len);
    for (changes, placed.items) |*change, one| change.* = one.change;
    return changes;
}

/// Puts the window in the order in which what its events tell happened
/// (`Mark.told`), so that a program that applies them one after another ends
/// where the file system did: a name taken away before what is made at it
/// next, a directory before what is in it. Costs a pass where they are in
/// order, which they are but for a path that changed again and one that was
/// held, and otherwise a sort.
pub fn arrange(b: *Batch) void {
    const Told = struct {
        events: []Event,
        marks: []Mark,

        pub fn lessThan(t: @This(), i: usize, j: usize) bool {
            return t.marks[i].told < t.marks[j].told;
        }
        pub fn swap(t: @This(), i: usize, j: usize) void {
            std.mem.swap(Event, &t.events[i], &t.events[j]);
            std.mem.swap(Mark, &t.marks[i], &t.marks[j]);
        }
    };
    const told: Told = .{ .events = b.events.items, .marks = b.marks.items };
    for (1..@max(1, told.marks.len)) |i| {
        if (told.lessThan(i, i - 1)) break;
    } else return;
    std.mem.sortUnstableContext(0, told.events.len, told);
    b.rebuildIndex();
}

/// Moves into the batch every path that has now been quiet for
/// `hold_ns` and is not still growing. A no-op when nothing is held back.
///
/// The quiet window on its own is a guess about a writer nobody can see,
/// and a kernel that coalesces several writes into one notification can
/// leave the window closing over a file that is still being written --
/// which is the one thing `@import("options.zig").Options.settle` exists to prevent.
/// So the file is measured as well as timed: one `stat` at the moment
/// the window closes, and a file larger than it was when the window
/// started is still being written, so the window starts again.
///
/// What no measurement can see is a writer that has stopped for longer
/// than the window and will start again. `lookout.Kind.closed` is the
/// only answer to that one, and only one backend is told it.
pub fn promote(b: *Batch, gpa: Allocator, io: Io) Allocator.Error!void {
    if (b.held.count() == 0) return;
    const now: Awake = .fromTimestamp(Io.Timestamp.now(io, .awake), .exact);
    if (now.compare(b.none_due_before) == .lt) return;

    // Set only once every path was looked at: a pass that fails is made
    // again.
    var next = never;
    var i: usize = 0;
    while (i < b.held.count()) {
        const due = b.held.values()[i].due(b.hold);
        if (now.compare(due) == .lt) {
            next = earlier(next, due);
            i += 1;
            continue;
        }
        const entry = b.held.values()[i];
        if (entry.size) |before| {
            const subject = b.held.keys()[i].path;
            if (sizeOf(io, subject)) |after| {
                if (after != before) {
                    b.held.values()[i].size = after;
                    b.held.values()[i].last = now;
                    next = earlier(next, b.held.values()[i].due(b.hold));
                    i += 1;
                    continue;
                }
            }
        }
        const subject = b.held.keys()[i].path;
        // The event is stamped with when the path first changed, not with
        // when the window closed: the caller wants to know when it
        // happened, not when lookout stopped waiting.
        try b.record(
            gpa,
            entry.id,
            subject,
            entry.kind,
            entry.from,
            entry.target,
            entry.first.toTimestamp(),
            entry.at,
        );
        b.held.swapRemoveAt(i);
        gpa.free(subject);
        if (entry.from) |from| gpa.free(from);
    }
    b.none_due_before = next;
}

/// Later than any reading of the clock.
const never: Awake = .fromRaw(std.math.maxInt(i96));

fn earlier(a: Awake, b: Awake) Awake {
    return if (a.compare(b) == .gt) b else a;
}

/// Notes that a held path is due at `due`.
fn dueBy(b: *Batch, due: Awake) void {
    b.none_due_before = earlier(b.none_due_before, due);
}

/// How many held paths this thread's tests have had looked at for when they
/// are due.
pub const test_access = if (builtin.is_test) struct {
    pub threadlocal var held_looked_at: usize = 0;
} else struct {};

/// How long a pin lasts from the first `keep` after a change: past the poll
/// backend's racy window (two two-second ticks), so that neither a backend
/// that stops looking at a path (a refilter, a removed node) nor one that can
/// never say (a file stamped with a time to come) holds it for good.
const pin_limit: Span = aegis.units.Duration(.second, u32).fromRaw(10).convert(.nanosecond, i96, .exact);

/// Keeps a held path held until a change to it is pushed: not due however long
/// it is quiet, for at most `pin_limit` from the first time this is asked
/// after a change. Nothing is recorded and `revision` does not move. For a
/// backend that cannot yet say whether a path it reported has stopped changing
/// (the poll backend's racy entry past the hash cap,
/// `Snapshot.Meta.uncertain`), which pushes a change once it can say: that
/// change merges into the same event. A path not held is left alone.
///
/// A path below a followed link is held as its watch's, spelled under the
/// link, and is looked for as that. One too long for any path the system
/// takes is not held.
pub fn keep(b: *Batch, io: Io, id: WatchId, subject: []const u8) void {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const key: EventKey = if (b.aliases.get(id)) |alias|
        .{ .id = alias.owner, .path = alias.spell(&buffer, subject) orelse return }
    else
        .{ .id = id, .path = subject };
    const entry = b.held.getPtr(key) orelse return;
    if (entry.pinned) return;
    entry.last = .fromTimestamp(Io.Timestamp.now(io, .awake), .exact);
    entry.pinned = true;
    b.dueBy(entry.last.saturatingAdd(pin_limit));
}

/// How long until the earliest held path is due, or `null` when none is.
/// `lookout.Watcher.poll` uses it to wake in time rather than sleep
/// through a deadline it set itself.
pub fn nextDueMs(b: *const Batch, io: Io) ?u32 {
    if (b.held.count() == 0) return null;
    const now: Awake = .fromTimestamp(Io.Timestamp.now(io, .awake), .exact);
    const soonest = now.saturatingDurationTo(b.none_due_before);
    if (soonest.compare(.fromRaw(0)) != .gt) return 0;
    // A millisecond past the whole ones left, as a wait that ends on the
    // due time cannot end before it.
    const ms: aegis.units.Duration(.millisecond, i96) = soonest.convert(.millisecond, i96, .down).saturatingAdd(.fromRaw(1));
    const whole = ms.convert(.millisecond, u32, .exact) catch return std.math.maxInt(u32);
    return whole.raw();
}

/// Drops whatever is held for `path`, because something has happened to
/// it that answers the question the hold was waiting on. What a held
/// rename came from is still gone, and is held in its place. The caller
/// asked `reserveRelease` first.
fn release(b: *Batch, gpa: Allocator, id: WatchId, subject: []const u8) void {
    const entry = b.held.fetchSwapRemove(.{ .id = id, .path = subject }) orelse return;
    gpa.free(entry.key.path);
    const from = entry.value.from orelse return;
    if (accounted(from, subject, null)) gpa.free(from) else b.holdGone(gpa, id, from, entry.value);
}

/// Room for what `holdGone` puts down when the hold on `subject` ends or
/// is replaced, so that neither can fail half way.
fn reserveRelease(b: *Batch, gpa: Allocator, id: WatchId, subject: []const u8) Allocator.Error!void {
    const entry = b.held.get(.{ .id = id, .path = subject }) orelse return;
    if (entry.from == null) return;
    try b.held.ensureUnusedCapacity(gpa, 1);
    try b.dropped.ensureUnusedCapacity(gpa, 1);
}

/// Whether `source`, which a rename came from, needs no word of its own:
/// it is the path the event is about, or what the event now says it came
/// from.
fn accounted(source: []const u8, subject: []const u8, from: ?[]const u8) bool {
    if (path_cmp.eql(source, subject)) return true;
    return if (from) |said| path_cmp.eql(source, said) else false;
}

/// Holds the removal of `source`, which the held rename `was` came from
/// and which nothing else will say is gone. Takes `source`. A path already
/// held came back after the rename, which ended its earlier hold, and what
/// is held says so.
fn holdGone(b: *Batch, gpa: Allocator, id: WatchId, source: []u8, was: Held) void {
    if (!b.kinds.removed) return gpa.free(source);
    if (b.held.contains(.{ .id = id, .path = source })) return gpa.free(source);
    if (b.limit != 0 and b.events.items.len + b.held.count() >= b.limit) {
        b.dropped.putAssumeCapacity(id, {});
        return gpa.free(source);
    }
    b.held.putAssumeCapacity(.{ .id = id, .path = source }, .{
        .id = id,
        .kind = .removed,
        .from = null,
        .target = was.target,
        .first = was.first,
        .last = was.last,
        .size = null,
        .at = was.at,
    });
    b.dueBy(was.last.saturatingAdd(b.hold));
}

/// Records the removal of `source`, which a rename this window no longer
/// tells came from, taken at `taken`. Takes `source`. An event already
/// there for it from before the rename becomes the removal, and when that
/// was a rename itself, what it came from is gone with it. One from after
/// says the name is back, as when an editor moves a file aside, writes it
/// anew and deletes the old one, and stands. Room for one event, its index
/// and a dropped watch is the caller's to reserve.
fn recordGone(b: *Batch, gpa: Allocator, id: WatchId, source: []const u8, target: Target, time: Io.Timestamp, taken: u64) void {
    if (!b.kinds.removed) return gpa.free(source);
    var gone = source;
    var gone_target = target;
    var gone_time = time;
    var gone_at = taken;
    // Each turn takes a rename's source away from its event, so a circle
    // of renames ends where it began.
    while (b.index.get(.{ .id = id, .path = gone })) |i| {
        gpa.free(gone);
        const existing = &b.events.items[i];
        const mark = &b.marks.items[i];
        if (isLoss(existing.kind) or mark.last >= gone_at) return;
        const next = existing.from;
        const next_at = mark.told;
        existing.kind = .removed;
        existing.from = null;
        mark.* = .{ .last = gone_at, .told = gone_at, .left = true, .changed = true };
        gone = next orelse return;
        gone_target = existing.target;
        gone_time = existing.time;
        gone_at = next_at;
    }
    if (b.limit != 0 and b.events.items.len >= b.limit) {
        b.dropped.putAssumeCapacity(id, {});
        return gpa.free(gone);
    }
    b.events.appendAssumeCapacity(.{ .id = id, .path = gone, .kind = .removed, .time = gone_time, .target = gone_target });
    b.marks.appendAssumeCapacity(.{ .last = gone_at, .told = gone_at, .left = true, .changed = true });
    b.index.putAssumeCapacity(.{ .id = id, .path = gone }, @intCast(b.events.items.len - 1));
    assert(b.index.count() == b.events.items.len, "b.index.count() == b.events.items.len");
}

/// Puts one change into the batch, merging it with whatever this window
/// already holds for the same path. `at` is the `revision` the change came
/// with. A rename the merge leaves untold still took a name away, and that is
/// recorded as the removal it is.
fn record(
    b: *Batch,
    gpa: Allocator,
    id: WatchId,
    subject: []const u8,
    kind: Kind,
    from: ?[]const u8,
    target: Target,
    time: Io.Timestamp,
    at: u64,
) Allocator.Error!void {
    if (b.index.get(.{ .id = id, .path = subject })) |i| {
        // Room for the source of the rename that is not told, before
        // anything changes.
        if (from != null or b.events.items[i].from != null) {
            try b.events.ensureUnusedCapacity(gpa, 1);
            try b.marks.ensureUnusedCapacity(gpa, 1);
            try b.index.ensureUnusedCapacity(gpa, 1);
            try b.dropped.ensureUnusedCapacity(gpa, 1);
        }
        const existing = &b.events.items[i];
        // The index names the event recorded for this watch and path.
        assert(existing.id == id, "existing.id == id");
        // Debouncing already decided what the window says: the kind seen
        // last, and the rename it came with or none at all.
        // What exists was looked at after whatever was recorded before it.
        // A change of attributes says less than any other and replaces none.
        const replaces = switch (kind) {
            .existing => !isLoss(existing.kind),
            .attributes => false,
            else => b.hold_all and holds(kind) and holds(existing.kind),
        };
        const pairs = kind == .renamed and existing.kind == .renamed and existing.from == null;
        const mark = &b.marks.items[i];
        const wins = replaces or pairs or b.returns(existing.kind, mark.*, kind) or rank(kind) > rank(existing.kind);
        const incoming: ?[]const u8 = if (from) |source| try gpa.dupe(u8, source) else null;
        const was = existing.*;
        const was_told = mark.told;
        if (was.target == .unknown or (wins and mark.left)) existing.target = target;
        const again = kind == was.kind and switch (kind) {
            .modified, .attributes, .closed => true,
            // The same name moved here once more, being there again meanwhile.
            .renamed => from != null and was.from != null and path_cmp.eql(from.?, was.from.?),
            .created, .existing, .removed, .overflow, .unwatched => false,
        };
        // One listed twice keeps its place in the listing.
        const listed_again = kind == .existing and was.kind == .existing;
        if (again or (wins and !listed_again)) mark.told = @max(mark.told, at);
        mark.last = @max(mark.last, at);
        mark.changed = mark.changed or kind != .existing;
        if (wins) {
            mark.left = false;
            existing.kind = kind;
            existing.from = incoming;
        }
        if (wins or again) if (incoming) |source| b.leave(id, source, at);
        if (if (wins) was.from else incoming) |source| {
            if (accounted(source, subject, existing.from))
                gpa.free(source)
            else if (wins)
                b.recordGone(gpa, id, source, was.target, was.time, was_told)
            else
                b.recordGone(gpa, id, source, target, time, at);
        }
        return;
    }

    // Past the ceiling the batch stops holding names. The two kinds that
    // say the record is incomplete are exactly what a caller needs then,
    // so they are never the ones turned away. What exists is not either:
    // who tells it stops at the ceiling and goes on in the next window.
    if (b.full() and holds(kind)) {
        try b.dropped.put(gpa, id, {});
        return;
    }

    const owned_path = try gpa.dupe(u8, subject);
    errdefer gpa.free(owned_path);
    const owned_from = if (from) |source| try gpa.dupe(u8, source) else null;
    errdefer if (owned_from) |f| gpa.free(f);
    try b.marks.ensureUnusedCapacity(gpa, 1);
    try b.events.append(gpa, .{
        .id = id,
        .path = owned_path,
        .kind = kind,
        .from = owned_from,
        .time = time,
        .target = target,
    });
    errdefer _ = b.events.pop();
    try b.index.put(gpa, .{ .id = id, .path = owned_path }, @intCast(b.events.items.len - 1));
    b.marks.appendAssumeCapacity(.{ .last = at, .told = at, .changed = kind != .existing });
    assert(b.index.count() == b.events.items.len, "b.index.count() == b.events.items.len");
    assert(b.marks.items.len == b.events.items.len, "b.marks.items.len == b.events.items.len");
    if (owned_from) |source| b.leave(id, source, at);
}

/// Whether `kind`, seen of a path whose event is `told`, is of something else
/// than that event, at a name a rename had taken away. A name told as gone is
/// back only with what makes or brings it, or with any change to it where the
/// caller did not ask for those: a record of the old one may come late.
fn returns(b: *const Batch, told: Kind, mark: Mark, kind: Kind) bool {
    if (!mark.left) return false;
    if (told != .removed) return true;
    return switch (kind) {
        .created, .existing, .renamed => true,
        .removed => false,
        .modified, .attributes, .closed, .overflow, .unwatched => !b.kinds.created,
    };
}

/// Notes that a rename the window tells took `source` away at `at`: see
/// `Mark.left`. One that changed since is something else already.
fn leave(b: *Batch, id: WatchId, source: []const u8, at: u64) void {
    const i = b.index.get(.{ .id = id, .path = source }) orelse return;
    const mark = &b.marks.items[i];
    if (!isLoss(b.events.items[i].kind) and mark.last < at) mark.left = true;
}

fn isLoss(kind: Kind) bool {
    return kind == .overflow or kind == .unwatched;
}

/// Whether a kind is an ordinary change, which `settle` and `debounce` may
/// hold back and the ceiling turns away: not a loss, and not what exists.
fn holds(kind: Kind) bool {
    return !isLoss(kind) and kind != .existing;
}

/// How much a kind outranks another when two land on one path in one
/// window. The order is documented on `lookout.Kind`: a stronger statement
/// about the path wins, and loss notices win over every ordinary change.
fn rank(kind: Kind) u4 {
    return switch (kind) {
        .attributes => 0,
        .modified => 1,
        // A write that has finished says more about the path than a
        // write in progress, and less than the name appearing or going.
        .closed => 2,
        .created => 3,
        // A path listed and told as made by the system as well was there
        // when it was listed. Gone or moved since, it is told as that.
        .existing => 4,
        .renamed => 5,
        .removed => 6,
        .overflow => 7,
        // "Look again" is beaten by "looking again is the only way you
        // will ever hear about this path".
        .unwatched => 8,
    };
}

comptime {
    // The precedence `lookout.Kind` documents: each kind a rank of its
    // own, and the two loss notices above every ordinary change.
    for (std.enums.values(Kind)) |a| {
        for (std.enums.values(Kind)) |b| assert(a == b or rank(a) != rank(b), "a == b or rank(a) != rank(b)");
        assert(isLoss(a) == (rank(a) >= rank(.overflow)), "isLoss(a) == (rank(a) >= rank(.overflow))");
    }
}

const testing = std.testing;
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");

test "one event per path, strongest kind wins" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);

    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/tmp/a", .modified, .file);
    try b.push(gpa, io, id, "/tmp/a", .created, .file);
    try b.push(gpa, io, id, "/tmp/a", .attributes, .file);
    try b.push(gpa, io, id, "/tmp/b", .modified, .file);

    try expect.equal(@as(usize, 2), b.events.items.len);
    try testing.expectEqualStrings("/tmp/a", b.events.items[0].path);
    try expect.equal(Kind.created, b.events.items[0].kind);
    try expect.equal(Kind.modified, b.events.items[1].kind);
}

test "removal outranks creation and overflow outranks everything" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);

    const id: WatchId = .fromRaw(7);
    try b.push(gpa, io, id, "/tmp/a", .created, .file);
    try b.push(gpa, io, id, "/tmp/a", .removed, .file);
    try expect.equal(Kind.removed, b.events.items[0].kind);

    try b.push(gpa, io, id, "/tmp/a", .overflow, .file);
    try expect.equal(Kind.overflow, b.events.items[0].kind);
}

test "a finished write outranks the writing, and a creation outranks both" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);

    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/tmp/a", .modified, .file);
    try b.push(gpa, io, id, "/tmp/a", .closed, .file);
    // The window says the writing is over rather than that it happened,
    // which is the more useful of the two statements.
    try expect.equal(Kind.closed, b.events.items[0].kind);

    try b.push(gpa, io, id, "/tmp/a", .created, .file);
    try expect.equal(Kind.created, b.events.items[0].kind);
    try b.push(gpa, io, id, "/tmp/a", .closed, .file);
    try expect.equal(Kind.created, b.events.items[0].kind);
}

test "reset drops the previous window" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);

    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .created, .file);
    b.reset(gpa);
    try expect.equal(@as(usize, 0), b.events.items.len);
    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .modified, .file);
    try expect.equal(Kind.modified, b.events.items[0].kind);
}

test "a paired rename is one event carrying where it came from" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);

    try b.pushRename(gpa, io, .fromRaw(0), "/tmp/new", "/tmp/old", .file);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.renamed, b.events.items[0].kind);
    try testing.expectEqualStrings("/tmp/new", b.events.items[0].path);
    try testing.expectEqualStrings("/tmp/old", b.events.items[0].from.?);
}

/// Every event of a batch as one line each, `kind path` and ` < from`, in
/// the order they stand in: what the rename tests compare.
fn expectEvents(expected: []const u8, b: *const Batch) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (b.events.items) |event| {
        try out.print(testing.allocator, "{t} {s}", .{ event.kind, event.path });
        if (event.from) |from| try out.print(testing.allocator, " < {s}", .{from});
        try out.append(testing.allocator, '\n');
    }
    try testing.expectEqualStrings(expected, out.items);
}

/// `expectEvents`, the lines sorted by their bytes.
fn expectSorted(expected: []const u8, b: *const Batch) !void {
    const gpa = testing.allocator;
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |line| gpa.free(line);
        lines.deinit(gpa);
    }
    for (b.events.items) |event| {
        const line = if (event.from) |from|
            try gpa.print("{t} {s} < {s}\n", .{ event.kind, event.path, from })
        else
            try gpa.print("{t} {s}\n", .{ event.kind, event.path });
        errdefer gpa.free(line);
        try lines.append(gpa, line);
    }
    std.mem.sort([]u8, lines.items, {}, struct {
        fn lessThan(_: void, a: []u8, c: []u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);
    const sorted = try std.mem.concat(gpa, u8, lines.items);
    defer gpa.free(sorted);
    try testing.expectEqualStrings(expected, sorted);
}

/// One change: `source` renamed to `subject`, or `subject` changed otherwise.
const Step = struct { kind: Kind, subject: []const u8, source: ?[]const u8 = null };

const rename_steps = [_]struct { steps: []const Step, coalesced: []const u8, debounced: []const u8 }{
    // mv a b; rm b
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .removed, .subject = "/w/b" } },
        .coalesced = "removed /w/a\nremoved /w/b\n",
        .debounced = "removed /w/a\nremoved /w/b\n",
    },
    // rm b; mv a b
    .{
        .steps = &.{ .{ .kind = .removed, .subject = "/w/b" }, .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" } },
        .coalesced = "removed /w/b\nremoved /w/a\n",
        .debounced = "renamed /w/b < /w/a\n",
    },
    // mv a b; mv c b
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .renamed, .subject = "/w/b", .source = "/w/c" } },
        .coalesced = "renamed /w/b < /w/a\nremoved /w/c\n",
        .debounced = "removed /w/a\nrenamed /w/b < /w/c\n",
    },
    // mv z a; mv a b; rm b
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/a", .source = "/w/z" }, .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .removed, .subject = "/w/b" } },
        .coalesced = "removed /w/z\nremoved /w/a\nremoved /w/b\n",
        .debounced = "removed /w/a\nremoved /w/z\nremoved /w/b\n",
    },
    // mv a b; mv b a; rm a: a circle, which ends
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .renamed, .subject = "/w/a", .source = "/w/b" }, .{ .kind = .removed, .subject = "/w/a" } },
        .coalesced = "removed /w/b\nremoved /w/a\n",
        .debounced = "removed /w/b\nremoved /w/a\n",
    },
    // mv a b; write b
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .modified, .subject = "/w/b" } },
        .coalesced = "renamed /w/b < /w/a\n",
        .debounced = "removed /w/a\nmodified /w/b\n",
    },
    // mv a b; write a; rm b: an editor's save by way of a backup
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .created, .subject = "/w/a" }, .{ .kind = .removed, .subject = "/w/b" } },
        .coalesced = "created /w/a\nremoved /w/b\n",
        .debounced = "created /w/a\nremoved /w/b\n",
    },
    // write b; write a; mv a b; rm b: what happened to a was before the rename
    .{
        .steps = &.{ .{ .kind = .modified, .subject = "/w/b" }, .{ .kind = .modified, .subject = "/w/a" }, .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .removed, .subject = "/w/b" } },
        .coalesced = "removed /w/a\nremoved /w/b\n",
        .debounced = "removed /w/a\nremoved /w/b\n",
    },
    // mv a b, which cannot be watched
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .unwatched, .subject = "/w/b" } },
        .coalesced = "removed /w/a\nunwatched /w/b\n",
        .debounced = "removed /w/a\nunwatched /w/b\n",
    },
    // mv a b; mv b c: b may have been there before
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .renamed, .subject = "/w/c", .source = "/w/b" } },
        .coalesced = "renamed /w/b < /w/a\nrenamed /w/c < /w/b\n",
        .debounced = "removed /w/b\nrenamed /w/c < /w/a\n",
    },
    // mv a b; mv b a
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .renamed, .subject = "/w/a", .source = "/w/b" } },
        .coalesced = "renamed /w/b < /w/a\nrenamed /w/a < /w/b\n",
        .debounced = "removed /w/b\nmodified /w/a\n",
    },
    // mv a b; write a; mv b c: a is there again, and nothing is to say that c
    // was it
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .created, .subject = "/w/a" }, .{ .kind = .renamed, .subject = "/w/c", .source = "/w/b" } },
        .coalesced = "renamed /w/b < /w/a\ncreated /w/a\nrenamed /w/c < /w/b\n",
        .debounced = "created /w/a\nrenamed /w/c < /w/b\n",
    },
    // write a; mv a a~; write a anew: an editor that keeps a backup
    .{
        .steps = &.{ .{ .kind = .modified, .subject = "/w/a" }, .{ .kind = .renamed, .subject = "/w/a~", .source = "/w/a" }, .{ .kind = .created, .subject = "/w/a" } },
        .coalesced = "renamed /w/a~ < /w/a\ncreated /w/a\n",
        .debounced = "renamed /w/a~ < /w/a\ncreated /w/a\n",
    },
    // the same, of a file made in the window
    .{
        .steps = &.{ .{ .kind = .created, .subject = "/w/a" }, .{ .kind = .renamed, .subject = "/w/a~", .source = "/w/a" }, .{ .kind = .created, .subject = "/w/a" } },
        .coalesced = "renamed /w/a~ < /w/a\ncreated /w/a\n",
        .debounced = "renamed /w/a~ < /w/a\ncreated /w/a\n",
    },
    // write b; mv b c; mv a b
    .{
        .steps = &.{ .{ .kind = .modified, .subject = "/w/b" }, .{ .kind = .renamed, .subject = "/w/c", .source = "/w/b" }, .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" } },
        .coalesced = "renamed /w/c < /w/b\nrenamed /w/b < /w/a\n",
        .debounced = "renamed /w/c < /w/b\nrenamed /w/b < /w/a\n",
    },
    // mv a b; write a; mv a b
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .created, .subject = "/w/a" }, .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" } },
        .coalesced = "created /w/a\nrenamed /w/b < /w/a\n",
        .debounced = "renamed /w/b < /w/a\n",
    },
    // mv a b; mv c b; write c: the name the second took away is back
    .{
        .steps = &.{ .{ .kind = .renamed, .subject = "/w/b", .source = "/w/a" }, .{ .kind = .renamed, .subject = "/w/b", .source = "/w/c" }, .{ .kind = .created, .subject = "/w/c" } },
        .coalesced = "renamed /w/b < /w/a\ncreated /w/c\n",
        .debounced = "removed /w/a\nrenamed /w/b < /w/c\ncreated /w/c\n",
    },
    // write a; write b; write a
    .{
        .steps = &.{ .{ .kind = .modified, .subject = "/w/a" }, .{ .kind = .modified, .subject = "/w/b" }, .{ .kind = .modified, .subject = "/w/a" } },
        .coalesced = "modified /w/b\nmodified /w/a\n",
        .debounced = "modified /w/b\nmodified /w/a\n",
    },
    // mkdir a; write a/x; chmod a
    .{
        .steps = &.{ .{ .kind = .created, .subject = "/w/a" }, .{ .kind = .created, .subject = "/w/a/x" }, .{ .kind = .attributes, .subject = "/w/a" } },
        .coalesced = "created /w/a\ncreated /w/a/x\n",
        .debounced = "created /w/a\ncreated /w/a/x\n",
    },
    // write x; mv log log.1; write log anew
    .{
        .steps = &.{ .{ .kind = .created, .subject = "/w/x" }, .{ .kind = .renamed, .subject = "/w/log.1", .source = "/w/log" }, .{ .kind = .created, .subject = "/w/log" } },
        .coalesced = "created /w/x\nrenamed /w/log.1 < /w/log\ncreated /w/log\n",
        .debounced = "created /w/x\nrenamed /w/log.1 < /w/log\ncreated /w/log\n",
    },
};

test "a name a rename took away and nothing brought back is told, whatever the window makes of the rename" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    for (rename_steps) |case| for ([_]Options{ .{}, .{ .debounce = .fromMilliseconds(50) } }) |options| {
        // Refused memory once at every allocation, and made again.
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var clock: shakedown.Clock = .init(testing.io, .{});
            const io = clock.io();
            var b = Batch.init(options);
            defer b.deinit(gpa);
            var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
            for (case.steps) |step| {
                b.pushDetail(failing.allocator(), io, id, step.subject, step.kind, step.source, .file) catch |err| {
                    try expect.equal(error.OutOfMemory, err);
                    failing.fail_index = std.math.maxInt(usize);
                    try b.pushDetail(gpa, io, id, step.subject, step.kind, step.source, .file);
                };
            }
            clock.advance(.fromMilliseconds(100));
            try b.promote(gpa, io);
            try expect.equal(@as(usize, 0), b.held.count());
            b.arrange();
            try expectEvents(if (options.debounce.nanoseconds == 0) case.coalesced else case.debounced, &b);
            if (!failing.has_induced_failure) break;
        }
        try testing.expect(fail_index > 0);
    };
}

/// A run of changes under `debounce`, in directories: `dir` is a directory's.
const DirStep = struct { kind: Kind, subject: []const u8, source: ?[]const u8 = null, dir: bool = false };

const directory_steps = [_]struct { steps: []const DirStep, expected: []const u8 }{
    // mv d/a b; mv d e; mv b e/b: d/a is e/a by the time b goes
    .{
        .steps = &.{
            .{ .kind = .renamed, .subject = "/w/b", .source = "/w/d/a" },
            .{ .kind = .renamed, .subject = "/w/e", .source = "/w/d", .dir = true },
            .{ .kind = .renamed, .subject = "/w/e/b", .source = "/w/b" },
        },
        .expected = "removed /w/d/a\nrenamed /w/e < /w/d\nrenamed /w/e/b < /w/b\n",
    },
    // mv e/a d/b; rm -r e; mv d e: e/a is another path now
    .{
        .steps = &.{
            .{ .kind = .renamed, .subject = "/w/d/b", .source = "/w/e/a" },
            .{ .kind = .removed, .subject = "/w/e", .dir = true },
            .{ .kind = .renamed, .subject = "/w/e", .source = "/w/d", .dir = true },
        },
        .expected = "renamed /w/e < /w/d\ncreated /w/e/b\n",
    },
    // mv a d/a; write a anew; mv d e: a is there again before e/a is told
    .{
        .steps = &.{
            .{ .kind = .renamed, .subject = "/w/d/a", .source = "/w/a" },
            .{ .kind = .created, .subject = "/w/a" },
            .{ .kind = .renamed, .subject = "/w/e", .source = "/w/d", .dir = true },
        },
        .expected = "created /w/a\nrenamed /w/e < /w/d\ncreated /w/e/a\n",
    },
    // rm -r e; mv d e; mv e f: what went from e was not in this one
    .{
        .steps = &.{
            .{ .kind = .removed, .subject = "/w/e/a" },
            .{ .kind = .removed, .subject = "/w/e", .dir = true },
            .{ .kind = .renamed, .subject = "/w/e", .source = "/w/d", .dir = true },
            .{ .kind = .renamed, .subject = "/w/f", .source = "/w/e", .dir = true },
        },
        .expected = "removed /w/e/a\nremoved /w/e\nrenamed /w/f < /w/d\n",
    },
    // mv d e; mv e/a a; mv e f: nobody hears of e, so a came from d/a
    .{
        .steps = &.{
            .{ .kind = .renamed, .subject = "/w/e", .source = "/w/d", .dir = true },
            .{ .kind = .renamed, .subject = "/w/a", .source = "/w/e/a" },
            .{ .kind = .renamed, .subject = "/w/f", .source = "/w/e", .dir = true },
        },
        .expected = "renamed /w/a < /w/d/a\nremoved /w/e\nrenamed /w/f < /w/d\n",
    },
    // d/e comes to d, equal names in it; write d/x; rm d/e; mv d f: all since
    // is of what f is, and d goes last as f was in it
    .{
        .steps = &.{
            .{ .kind = .renamed, .subject = "/w/d", .source = "/w/d/e", .dir = true },
            .{ .kind = .modified, .subject = "/w/d/x" },
            .{ .kind = .removed, .subject = "/w/d/e", .dir = true },
            .{ .kind = .renamed, .subject = "/w/f", .source = "/w/d", .dir = true },
        },
        .expected = "renamed /w/f < /w/d/e\nremoved /w/d\nmodified /w/f/x\nremoved /w/f/e\n",
    },
    // rm -r d/e; d/s comes to d; mv d/e f: what went was not in this d/e
    .{
        .steps = &.{
            .{ .kind = .removed, .subject = "/w/d/e/a" },
            .{ .kind = .removed, .subject = "/w/d/e", .dir = true },
            .{ .kind = .renamed, .subject = "/w/d", .source = "/w/d/s", .dir = true },
            .{ .kind = .renamed, .subject = "/w/f", .source = "/w/d/e", .dir = true },
        },
        .expected = "removed /w/d/e/a\nrenamed /w/d < /w/d/s\nrenamed /w/f < /w/d/e\n",
    },
};

test "where a held rename came from is a name that stands when it is told" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    for (directory_steps) |case| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var clock: shakedown.Clock = .init(testing.io, .{});
            const io = clock.io();
            var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
            defer b.deinit(gpa);
            var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
            for (case.steps) |step| {
                const target: Target = if (step.dir) .directory else .file;
                b.pushDetail(failing.allocator(), io, id, step.subject, step.kind, step.source, target) catch |err| {
                    try expect.equal(error.OutOfMemory, err);
                    failing.fail_index = std.math.maxInt(usize);
                    try b.pushDetail(gpa, io, id, step.subject, step.kind, step.source, target);
                };
            }
            clock.advance(.fromMilliseconds(100));
            try b.promote(gpa, io);
            b.arrange();
            try expectEvents(case.expected, &b);
            if (!failing.has_induced_failure) break;
        }
    }
}

test "a directory that comes to its parent's name and goes on is one rename, whatever kinds are told" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const hold = Io.Duration.fromMilliseconds(50);
    for ([_]bool{ false, true }) |removed| for ([_]bool{ false, true }) |debounced| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        const kinds: lookout.Kinds = .{ .removed = removed };
        var b = Batch.init(if (debounced) .{ .debounce = hold, .kinds = kinds } else .{ .settle = hold, .kinds = kinds });
        defer b.deinit(gpa);
        try b.placeRoot(gpa, id, "/w");
        try b.pushRename(gpa, io, id, "/w/a", "/w/a/b", .directory);
        clock.advance(.fromMilliseconds(30));
        try b.pushRename(gpa, io, id, "/w/c", "/w/a", .directory);
        // The name between is not due before the rename it is told after.
        clock.advance(.fromMilliseconds(30));
        try b.promote(gpa, io);
        if (debounced) try expectEvents("", &b);
        clock.advance(.fromMilliseconds(30));
        try b.promote(gpa, io);
        b.arrange();
        // Under `settle` no rename waits, and each is told.
        try expectEvents(if (!debounced)
            "renamed /w/a < /w/a/b\nrenamed /w/c < /w/a\n"
        else if (removed)
            "renamed /w/c < /w/a/b\nremoved /w/a\n"
        else
            "renamed /w/c < /w/a/b\n", &b);
        try expect.equal(@as(usize, 0), b.held.count());
    };
}

test "a directory's rename that fails leaves where held renames came from as it was" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
        defer b.deinit(gpa);
        try b.pushRename(gpa, io, id, "/w/b", "/w/d/a", .file);
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        b.pushRename(failing.allocator(), io, id, "/w/e", "/w/d", .directory) catch |err| {
            try expect.equal(error.OutOfMemory, err);
            // `d` is there still, and so `d/a` is where the path came from.
            try b.pushRename(gpa, io, id, "/w/c", "/w/b", .file);
            clock.advance(.fromMilliseconds(100));
            try b.promote(gpa, io);
            b.arrange();
            try expectEvents("removed /w/b\nrenamed /w/c < /w/d/a\n", &b);
            continue;
        };
        try testing.expect(!failing.has_induced_failure);
        break;
    }
    try testing.expect(fail_index > 0);
}

test "any number of events is handed out in the order in which their changes happened" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    for ([_]Options{ .{}, .{ .debounce = .fromMilliseconds(50) } }) |options| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(options);
        defer b.deinit(gpa);
        const paths = 200;
        var name: [16]u8 = undefined;
        for (0..paths) |i| try b.push(gpa, io, id, try std.mem.print(&name, "/w/{d}", .{i}), .modified, .file);
        // Every third once more, from the last to the first.
        var i: usize = paths;
        while (i > 0) {
            i -= 1;
            if (i % 3 == 0) try b.push(gpa, io, id, try std.mem.print(&name, "/w/{d}", .{i}), .modified, .file);
        }
        clock.advance(.fromMilliseconds(100));
        try b.promote(gpa, io);
        b.arrange();
        try expect.equal(@as(usize, paths), b.events.items.len);
        var at: usize = 0;
        for (0..paths) |n| {
            if (n % 3 == 0) continue;
            try testing.expectEqualStrings(try std.mem.print(&name, "/w/{d}", .{n}), b.events.items[at].path);
            at += 1;
        }
        i = paths;
        while (i > 0) {
            i -= 1;
            if (i % 3 != 0) continue;
            try testing.expectEqualStrings(try std.mem.print(&name, "/w/{d}", .{i}), b.events.items[at].path);
            at += 1;
        }
        // Each is found where it stands now.
        for (b.events.items, 0..) |event, n| try expect.equal(@as(?u32, @intCast(n)), b.index.get(.{ .id = id, .path = event.path }));
    }
}

test "what a checkpoint keeps is in the order in which it would have been told" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    for ([_]Options{ .{}, .{ .debounce = .fromMilliseconds(50) } }) |options| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(options);
        defer b.deinit(gpa);
        try b.push(gpa, io, id, "/w/a", .modified, .file);
        try b.pushRename(gpa, io, id, "/w/a~", "/w/a", .file);
        try b.push(gpa, io, id, "/w/a", .created, .file);
        try b.deferChange(gpa, io, id, "/w/late", .created, null, .file);
        const changes = try b.capture(gpa, id, true);
        defer gpa.free(changes);
        try expect.equal(@as(usize, 3), changes.len);
        for (changes, [_][]const u8{ "/w/a~", "/w/a", "/w/late" }) |change, path| try testing.expectEqualStrings(path, change.path);
    }
}

test "what a checkpoint keeps of a path that is not watched says why" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    try b.unwatched(gpa, io, id, "/w/told", .{ .system = 5 }, .directory);
    try b.trouble(gpa, io, id, "/w/queued", .watch_limit, .directory);
    const changes = try b.capture(gpa, id, true);
    defer gpa.free(changes);
    try expect.equal(@as(usize, 2), changes.len);
    try expect.equal(@as(?Refusal, .{ .system = 5 }), changes[0].refusal);
    try expect.equal(@as(?Refusal, .watch_limit), changes[1].refusal);
}

test "a name a rename took away is counted against the ceiling" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    for ([_]Options{ .{ .max_events = 1 }, .{ .max_events = 1, .debounce = .fromMilliseconds(50) } }) |options| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(options);
        defer b.deinit(gpa);
        try b.pushRename(gpa, io, id, "/w/b", "/w/a", .file);
        try expect.equal(@as(usize, 0), b.dropped.count());
        try b.push(gpa, io, id, "/w/b", .removed, .file);
        try expect.equal(@as(usize, 1), b.events.items.len + b.held.count());
        // Not told by name, so told as a loss.
        try testing.expect(b.dropped.contains(id));
    }
}

test "a rename a refilter keeps only the source of is its removal" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const Query = struct {
        pub fn excludes(_: @This(), _: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return std.mem.endsWith(u8, subject, ".tmp");
        }
        pub fn prunes(q: @This(), root: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return q.excludes(root, subject);
        }
    };
    const Where = enum { ready, held, deferred };
    for ([_]Where{ .ready, .held, .deferred }) |where| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(if (where == .held) .{ .debounce = .fromMilliseconds(50) } else .{});
        defer b.deinit(gpa);
        if (where == .deferred)
            try b.deferChange(gpa, io, id, "/w/a.tmp", .renamed, "/w/a", .file)
        else
            try b.pushRename(gpa, io, id, "/w/a.tmp", "/w/a", .file);
        try b.refilter(gpa, id, "/w", Query{}, false);
        _ = try b.flush(gpa, io);
        clock.advance(.fromMilliseconds(100));
        try b.promote(gpa, io);
        try expectEvents("removed /w/a\n", &b);
    }
}

test "a refilter that drops some of many changes keeps the rest, each with its own verdict" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const other: WatchId = .fromRaw(1);
    const Query = struct {
        pub fn excludes(_: @This(), _: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return std.mem.endsWith(u8, subject, ".tmp");
        }
        pub fn prunes(q: @This(), root: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return q.excludes(root, subject);
        }
    };
    const Where = enum { ready, held, deferred };
    for ([_]Where{ .ready, .held, .deferred }) |where| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(if (where == .held) .{ .debounce = .fromMilliseconds(50) } else .{});
        defer b.deinit(gpa);
        const rounds = 50;
        for (0..rounds) |i| {
            var buffers: [6][24]u8 = undefined;
            const kept = try std.mem.print(&buffers[0], "/w/{d}", .{i});
            const dropped = try std.mem.print(&buffers[1], "/w/{d}.tmp", .{i});
            const in = try std.mem.print(&buffers[2], "/w/in{d}", .{i});
            const in_from = try std.mem.print(&buffers[3], "/w/in{d}.tmp", .{i});
            const out = try std.mem.print(&buffers[4], "/w/out{d}.tmp", .{i});
            const out_from = try std.mem.print(&buffers[5], "/w/out{d}", .{i});
            const Made = struct { WatchId, []const u8, Kind, ?[]const u8 };
            for ([_]Made{
                .{ id, dropped, .removed, null },
                .{ id, kept, .removed, null },
                .{ other, dropped, .removed, null },
                .{ id, in, .renamed, in_from },
                .{ id, out, .renamed, out_from },
            }) |made| {
                if (where == .deferred)
                    try b.deferChange(gpa, io, made[0], made[1], made[2], made[3], .file)
                else
                    try b.pushDetail(gpa, io, made[0], made[1], made[2], made[3], .file);
            }
        }
        try b.refilter(gpa, id, "/w", Query{}, false);
        _ = try b.flush(gpa, io);
        clock.advance(.fromMilliseconds(100));
        try b.promote(gpa, io);
        try expect.equal(@as(usize, 4 * rounds), b.events.items.len);
        for (0..rounds) |i| {
            var buffer: [24]u8 = undefined;
            const Left = struct { WatchId, Kind };
            for ([_]Left{ .{ id, .removed }, .{ other, .removed }, .{ id, .created }, .{ id, .removed } }, 0..) |left, n| {
                const name = switch (n) {
                    0 => try std.mem.print(&buffer, "/w/{d}", .{i}),
                    1 => try std.mem.print(&buffer, "/w/{d}.tmp", .{i}),
                    2 => try std.mem.print(&buffer, "/w/in{d}", .{i}),
                    else => try std.mem.print(&buffer, "/w/out{d}", .{i}),
                };
                const event = b.events.items[b.index.get(.{ .id = left[0], .path = name }).?];
                try expect.equal(left[1], event.kind);
                try testing.expect(event.from == null);
                try testing.expectEqualStrings(name, event.path);
            }
        }
        // And a watch let go of takes its own, wherever they stand.
        b.discard(gpa, id);
        try expect.equal(@as(usize, rounds), b.events.items.len);
        for (b.events.items) |event| try expect.equal(other, event.id);
    }
}

test "every event carries when it was seen" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);

    const before: Io.Timestamp = .now(io, .awake);
    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .created, .file);
    const after: Io.Timestamp = .now(io, .awake);

    const stamped = b.events.items[0].time;
    try testing.expect(stamped.nanoseconds >= before.nanoseconds);
    try testing.expect(stamped.nanoseconds <= after.nanoseconds);
}

test "a settling modification is held back until it is due" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .modified, .file);
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 0), b.events.items.len);
    try testing.expect(b.nextDueMs(io).? > 0);

    // The window passes on the test's clock, not on a wall clock that a
    // loaded machine stretches.
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.modified, b.events.items[0].kind);
    try expect.equal(@as(?u32, null), b.nextDueMs(io));
}

test "a wake before any held path is due looks at none of them" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
    defer b.deinit(gpa);
    const paths = 64;
    var name: [32]u8 = undefined;
    for (0..paths) |i| try b.push(gpa, io, .fromRaw(0), try std.mem.print(&name, "/watch/{d}", .{i}), .created, .file);

    clock.advance(.fromMilliseconds(20));
    var before = test_access.held_looked_at;
    for (0..100) |_| {
        try b.push(gpa, io, .fromRaw(0), "/watch/0", .modified, .file);
        try expect.equal(@as(?u32, 31), b.nextDueMs(io));
        try b.promote(gpa, io);
    }
    try expect.equal(@as(usize, 0), test_access.held_looked_at - before);
    try expect.equal(@as(usize, 0), b.events.items.len);

    // Due, all but the one that changed since are reported by one pass, and
    // the next is due when that one is.
    clock.advance(.fromMilliseconds(30));
    before = test_access.held_looked_at;
    try b.promote(gpa, io);
    try expect.equal(@as(usize, paths), test_access.held_looked_at - before);
    try expect.equal(@as(usize, paths - 1), b.events.items.len);
    try expect.equal(@as(?u32, 21), b.nextDueMs(io));
    clock.advance(.fromMilliseconds(20));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, paths), b.events.items.len);
    try expect.equal(@as(?u32, null), b.nextDueMs(io));
}

test "any run of changes under a hold is reported when it is due, and no later" {
    try shakedown.check(testing.allocator, {}, anyHolds, .{ .cases = 256 });
}

/// What is due is asked of every held path here, and of the bound in `promote`.
fn anyHolds(_: void, c: *shakedown.Case) !void {
    const s = c.source;
    const gpa = testing.allocator;
    const names = [_][]const u8{ "/watch/a", "/watch/b", "/watch/c", "/watch/d" };
    const id: WatchId = .fromRaw(0);
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    const Milliseconds = aegis.units.Duration(.millisecond, u32);
    const hold = Milliseconds.fromRaw(50).toIoDuration();
    var b = Batch.init(if (shakedown.gen.boolean(s)) .{ .debounce = hold } else .{ .settle = hold });
    defer b.deinit(gpa);
    var steps: usize = 0;
    while (steps < 60 and s.more(24)) : (steps += 1) {
        const name = shakedown.gen.oneOf(s, []const u8, &names);
        switch (shakedown.gen.intRange(s, u8, 0, 6)) {
            0, 1 => try b.push(gpa, io, id, name, .modified, .file),
            2 => try b.push(gpa, io, id, name, .removed, .file),
            3 => {
                const from = shakedown.gen.oneOf(s, []const u8, &names);
                if (!std.mem.eql(u8, from, name)) try b.pushRename(gpa, io, id, name, from, .file);
            },
            4 => b.keep(io, id, name),
            5 => clock.advance(Milliseconds.fromRaw(shakedown.gen.intRange(s, u32, 1, 60)).toIoDuration()),
            else => b.reset(gpa),
        }
        const now: Awake = .fromTimestamp(Io.Timestamp.now(io, .awake), .exact);
        for (b.held.values()) |*entry| try testing.expect(b.none_due_before.compare(entry.due(b.hold)) != .gt);
        try b.promote(gpa, io);
        for (b.held.values()) |*entry| try testing.expect(now.compare(entry.due(b.hold)) == .lt);
    }
}

test "a name event settles the question of the contents" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .modified, .file);
    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .removed, .file);
    try expect.equal(@as(usize, 0), b.held.count());
    try expect.equal(Kind.removed, b.events.items[0].kind);
}

test "loss notices bypass holding and displace held changes" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    for ([_]Options{
        .{ .debounce = .fromMilliseconds(50), .max_events = 1 },
        .{ .settle = .fromMilliseconds(50), .max_events = 1 },
    }) |options| {
        for ([_]Kind{ .overflow, .unwatched }) |kind| {
            var clock: shakedown.Clock = .init(testing.io, .{});
            const io = clock.io();
            var b = Batch.init(options);
            defer b.deinit(gpa);
            try b.push(gpa, io, id, "/watch", .modified, .file);
            try b.push(gpa, io, id, "/watch", kind, .file);
            try expect.equal(@as(usize, 1), b.events.items.len);
            try expect.equal(kind, b.events.items[0].kind);
            try expect.equal(@as(usize, 0), b.held.count());
            try expect.equal(@as(?u32, null), b.nextDueMs(io));

            // A later change in this delivery cannot escape into the
            // next poll as a claim that the answer was complete.
            try b.pushRename(gpa, io, id, "/watch", "/old", .file);
            try b.push(gpa, io, id, "/watch", .modified, .file);
            try expect.equal(kind, b.events.items[0].kind);
            try expect.equal(@as(?[]const u8, null), b.events.items[0].from);
            try expect.equal(@as(usize, 0), b.held.count());
        }
    }
}

test "loss notices keep their precedence in a debounced delivery" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const kinds = std.enums.values(Kind);
    for (kinds) |first| {
        for (kinds) |last| {
            if (first != .overflow and first != .unwatched and
                last != .overflow and last != .unwatched) continue;
            var clock: shakedown.Clock = .init(testing.io, .{});
            const io = clock.io();
            var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
            defer b.deinit(gpa);
            const now: Io.Timestamp = .now(io, .awake);
            // These are records ready for delivery, including promoted
            // changes and allocation recovery, which share this merge.
            try b.record(gpa, id, "/watch", first, if (first == .renamed) "/old" else null, .file, now, 1);
            try b.record(gpa, id, "/watch", last, if (last == .renamed) "/old" else null, .file, now, 2);
            const expected: Kind = if (first == .unwatched or last == .unwatched) .unwatched else .overflow;
            try expect.equal(expected, b.events.items[0].kind);
            try expect.equal(@as(?[]const u8, null), b.events.items[0].from);
        }
    }
}

test "debouncing holds ordinary kinds and reports the one seen last" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/tmp/a", .created, .file);
    try b.push(gpa, io, id, "/tmp/a", .modified, .file);
    try b.push(gpa, io, id, "/tmp/a", .removed, .file);
    try b.push(gpa, io, id, "/tmp/a", .modified, .file);
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 0), b.events.items.len);

    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);

    // One event for the path, and `modified` rather than the `removed`
    // that outranks it: a debounce reports the end state, which is the
    // whole difference from coalescing.
    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.modified, b.events.items[0].kind);
}

test "a change of attributes neither ends a hold nor replaces what is held" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const hold = Io.Duration.fromMilliseconds(50);
    for ([_]Options{ .{ .settle = hold }, .{ .debounce = hold } }) |options| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(options);
        defer b.deinit(gpa);
        // A write, and a change of mode while it is held.
        try b.push(gpa, io, id, "/w/a", .modified, .unknown);
        clock.advance(.fromMilliseconds(30));
        try b.push(gpa, io, id, "/w/a", .attributes, .file);
        try b.promote(gpa, io);
        try expectEvents("", &b);
        try expect.equal(@as(usize, 1), b.held.count());
        // The quiet is measured from the write.
        clock.advance(.fromMilliseconds(30));
        try b.promote(gpa, io);
        try expectEvents("modified /w/a\n", &b);
        try expect.equal(Target.file, b.events.items[0].target);
        // Nor does it take the place of one the window already tells.
        try b.push(gpa, io, id, "/w/a", .attributes, .file);
        clock.advance(.fromMilliseconds(100));
        try b.promote(gpa, io);
        try expectEvents("modified /w/a\n", &b);
    }
}

test "debounced attributes leave every other kind in place, and give way to each" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    for (std.enums.values(Kind)) |kind| {
        if (!holds(kind) or kind == .attributes) continue;
        for ([_]bool{ false, true }) |first| {
            var clock: shakedown.Clock = .init(testing.io, .{});
            const io = clock.io();
            var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
            defer b.deinit(gpa);
            const from: ?[]const u8 = if (kind == .renamed) "/w/from" else null;
            if (first) try b.push(gpa, io, id, "/w/a", .attributes, .file);
            try b.pushDetail(gpa, io, id, "/w/a", kind, from, .file);
            if (!first) try b.push(gpa, io, id, "/w/a", .attributes, .file);
            clock.advance(.fromMilliseconds(100));
            try b.promote(gpa, io);
            try expect.equal(@as(usize, 1), b.events.items.len);
            try expect.equal(kind, b.events.items[0].kind);
            try testing.expect((b.events.items[0].from != null) == (kind == .renamed));
        }
    }
}

test "a debounced rename keeps where it came from" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    try b.push(gpa, io, .fromRaw(0), "/tmp/new", .modified, .file);
    try b.pushRename(gpa, io, .fromRaw(0), "/tmp/new", "/tmp/old", .file);
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);

    try expect.equal(Kind.renamed, b.events.items[0].kind);
    try testing.expectEqualStrings("/tmp/old", b.events.items[0].from.?);
}

test "debouncing stamps an event with when the path first changed" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .created, .file);
    const first = b.held.values()[0].first.toTimestamp();
    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .modified, .file);
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);

    try expect.equal(first, b.events.items[0].time);
}

test "a push that is held still moves the revision" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    const before = b.revision;
    try b.push(gpa, io, .fromRaw(0), "/tmp/a", .created, .file);
    try testing.expect(b.revision > before);
    try expect.equal(@as(usize, 0), b.events.items.len);
}

test "a change the filter leaves out is noted for the links and ends the wait, and is no event" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const sep = std.Io.Dir.path.sep_str;
    const root = sep ++ "watch";
    var filter: CompiledFilter = try .compile(gpa, .{ .ignore = &.{"skipped"}, .only = &.{"**/*.txt"} });
    defer filter.deinit();
    const id: WatchId = .fromRaw(0);
    const before = b.revision;

    // A watch that follows no links has no use for it.
    try b.leaveOut(gpa, io, id, root ++ sep ++ "link", .created);
    try expect.equal(before, b.revision);
    try expect.equal(@as(usize, 0), b.notes.items.len);

    try b.noting.put(gpa, id, .{ .root = root, .filter = &filter });
    // Nothing is wanted below this one, so no link there is followed.
    try b.leaveOut(gpa, io, id, root ++ sep ++ "skipped" ++ sep ++ "link", .created);
    try expect.equal(before, b.revision);
    try expect.equal(@as(usize, 0), b.notes.items.len);

    try b.leaveOut(gpa, io, id, root ++ sep ++ "link", .created);
    try testing.expect(b.revision > before);
    try expect.equal(@as(usize, 0), b.events.items.len);
    var notes = b.takeNotes();
    defer notes.deinit(gpa);
    try expect.equal(@as(usize, 1), notes.items.items.len);
    try testing.expectEqualStrings(root ++ sep ++ "link", notes.items.items[0].path);
    try expect.equal(Kind.created, notes.items.items[0].kind);
}

test "discarding a watch takes its events and its held paths with it" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    const kept: WatchId = .fromRaw(1);
    const dropped: WatchId = .fromRaw(2);
    try b.push(gpa, io, kept, "/tmp/a", .created, .file);
    try b.push(gpa, io, dropped, "/tmp/b", .created, .file);
    try b.push(gpa, io, kept, "/tmp/c", .created, .file);
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 3), b.events.items.len);

    b.discard(gpa, dropped);
    try expect.equal(@as(usize, 2), b.events.items.len);
    try testing.expectEqualStrings("/tmp/a", b.events.items[0].path);
    try testing.expectEqualStrings("/tmp/c", b.events.items[1].path);

    // The index has to survive the removal: a later push on a path the
    // batch still holds must merge rather than appear twice.
    try b.push(gpa, io, kept, "/tmp/c", .removed, .file);
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 2), b.events.items.len);
    try expect.equal(Kind.removed, b.events.items[1].kind);

    // And what is still held for a discarded watch goes too.
    try b.push(gpa, io, dropped, "/tmp/d", .modified, .file);
    try expect.equal(@as(usize, 1), b.held.count());
    b.discard(gpa, dropped);
    try expect.equal(@as(usize, 0), b.held.count());
}

test "a held modification that is still growing is not reported yet" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = "one" });
    const target = try tmp.dir.realPathFileAlloc(io, "big.bin", gpa);
    defer gpa.free(target);

    var clock: shakedown.Clock = .init(io, .{});
    const at = clock.io();
    var b: Batch = .init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    try b.push(gpa, at, .fromRaw(0), target, .modified, .file);
    try expect.equal(@as(usize, 1), b.held.count());

    // The window closes, and the file is bigger than it was when it
    // opened: the writing is not over, whatever the clock says.
    tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = "one and two" }) catch unreachable;
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, at);
    try expect.equal(@as(usize, 0), b.events.items.len);
    try expect.equal(@as(usize, 1), b.held.count());

    // The window closes again with the file the size it was: now it is.
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, at);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.modified, b.events.items[0].kind);
}

test "a path kept by its backend is not due until a change to it, or until its pin lapses" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b: Batch = .init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);
    const subject = "/tmp/lookout-kept-no-such-file";

    // Kept on every look, it outlives any window, a stall included.
    try b.push(gpa, io, .fromRaw(0), subject, .modified, .file);
    const revision = b.revision;
    b.keep(io, .fromRaw(0), subject);
    try expect.equal(revision, b.revision);
    clock.advance(.fromMilliseconds(500));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 0), b.events.items.len);
    try testing.expect(b.nextDueMs(io).? > 50);

    // The change the backend pushes once it can say unpins it, and the
    // window runs from there: one event.
    try b.push(gpa, io, .fromRaw(0), subject, .modified, .file);
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 0), b.events.items.len);
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 1), b.events.items.len);

    // A pin lapses, whether or not the backend goes on asking for it: the
    // path is reported, not held for good.
    for ([_]bool{ false, true }) |asking| {
        b.reset(gpa);
        try b.push(gpa, io, .fromRaw(0), subject, .modified, .file);
        b.keep(io, .fromRaw(0), subject);
        for (0..9) |_| {
            clock.advance(.fromMilliseconds(1_000));
            if (asking) b.keep(io, .fromRaw(0), subject);
            try b.promote(gpa, io);
            try expect.equal(@as(usize, 0), b.events.items.len);
        }
        clock.advance(.fromMilliseconds(1_100));
        try b.promote(gpa, io);
        try expect.equal(@as(usize, 1), b.events.items.len);
    }
    // A path not held is left alone.
    b.keep(io, .fromRaw(0), "/tmp/lookout-never-held");
    try expect.equal(@as(usize, 0), b.held.count());
}

test "a path that cannot be measured is still reported when it goes quiet" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b: Batch = .init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    // Nothing is at this path, so there is no size to compare and the
    // quiet window is the whole of the answer.
    try b.push(gpa, io, .fromRaw(0), "/tmp/lookout-no-such-file", .modified, .file);
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 1), b.events.items.len);
}

test "the ceiling turns events away and says which watch lost them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b: Batch = .init(.{ .max_events = 2 });
    defer b.deinit(gpa);

    const id: WatchId = .fromRaw(3);
    try b.push(gpa, io, id, "/tmp/a", .created, .file);
    try b.push(gpa, io, id, "/tmp/b", .created, .file);
    try b.push(gpa, io, id, "/tmp/c", .created, .file);
    try expect.equal(@as(usize, 2), b.events.items.len);
    try expect.equal(@as(usize, 1), b.dropped.count());
    try expect.equal(id, b.dropped.keys()[0]);

    // A path the batch already holds still merges: the ceiling is on
    // how many paths are remembered, not on how much happens to them.
    try b.push(gpa, io, id, "/tmp/a", .removed, .file);
    try expect.equal(Kind.removed, b.events.items[0].kind);

    // And the two kinds that say the record is incomplete are never the
    // ones turned away, because they are the answer to the ceiling.
    try b.push(gpa, io, id, "/tmp/root", .overflow, .directory);
    try expect.equal(@as(usize, 3), b.events.items.len);
}

test "the ceiling includes paths held for debouncing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b: Batch = .init(.{ .max_events = 2, .debounce = .fromMilliseconds(50) });
    defer b.deinit(gpa);

    const id: WatchId = .fromRaw(3);
    try b.push(gpa, io, id, "/tmp/a", .created, .file);
    try b.push(gpa, io, id, "/tmp/b", .created, .file);
    try b.push(gpa, io, id, "/tmp/c", .created, .file);

    try expect.equal(@as(usize, 2), b.held.count());
    try expect.equal(@as(usize, 1), b.dropped.count());
    try expect.equal(id, b.dropped.keys()[0]);
}

test "no ceiling means no ceiling" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b: Batch = .init(.{ .max_events = 0 });
    defer b.deinit(gpa);
    for (0..64) |i| {
        var name: [32]u8 = undefined;
        try b.push(
            gpa,
            io,
            .fromRaw(0),
            std.mem.print(&name, "/tmp/f{d}", .{i}) catch unreachable,
            .created,
            .file,
        );
    }
    try expect.equal(@as(usize, 64), b.events.items.len);
    try expect.equal(@as(usize, 0), b.dropped.count());
}

test "an event says whether the path was a file or a directory" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b: Batch = .init(.{});
    defer b.deinit(gpa);

    try b.push(gpa, io, .fromRaw(0), "/tmp/d", .created, .directory);
    try expect.equal(lookout.Target.directory, b.events.items[0].target);

    // A backend that could not say does not overwrite one that could.
    try b.push(gpa, io, .fromRaw(0), "/tmp/d", .modified, .unknown);
    try expect.equal(lookout.Target.directory, b.events.items[0].target);

    // And one that could fills in for one that could not.
    try b.push(gpa, io, .fromRaw(0), "/tmp/e", .removed, .unknown);
    try expect.equal(lookout.Target.unknown, b.events.items[1].target);
    try b.push(gpa, io, .fromRaw(0), "/tmp/e", .removed, .file);
    try expect.equal(lookout.Target.file, b.events.items[1].target);
}

test "distinct canonical case spellings are distinct events" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b: Batch = .init(.{});
    defer b.deinit(gpa);

    try b.push(gpa, io, .fromRaw(0), "/tmp/Notes.txt", .modified, .file);
    try b.push(gpa, io, .fromRaw(0), "/tmp/notes.txt", .removed, .file);

    try expect.equal(@as(usize, 2), b.events.items.len);
}

test "a flush that fails part way leaves what it has not transferred, in order" {
    const gpa = testing.allocator;
    const io = testing.io;
    const changes = 40;
    var part_way = false;
    var allowed: usize = 0;
    while (true) : (allowed += 1) {
        var b = Batch.init(.{});
        defer b.deinit(gpa);
        var name: [32]u8 = undefined;
        for (0..changes) |i| try b.deferChange(gpa, io, .fromRaw(0), try std.mem.print(&name, "/tmp/{d}", .{i}), .removed, null, .file);
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = allowed });
        const whole = if (b.flush(failing.allocator(), io)) |_| true else |err| fail: {
            try expect.equal(error.OutOfMemory, err);
            break :fail false;
        };
        if (!whole) {
            const left = b.deferred.items.len;
            try testing.expect(left > 0);
            if (left < changes) part_way = true;
            // The ones left are the last, still in order.
            for (b.deferred.items, changes - left..) |change, i| try testing.expectEqualStrings(try std.mem.print(&name, "/tmp/{d}", .{i}), change.path);
            _ = try b.flush(gpa, io);
        }
        try expect.equal(@as(usize, 0), b.deferred.items.len);
        try expect.equal(changes, b.events.items.len);
        if (whole) break;
    }
    try testing.expect(part_way);
}

test "a failed batch flush leaves trouble queued for the retry" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    try b.trouble(gpa, io, .fromRaw(0), root, .watch_limit, .directory);
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try expect.failure(error.OutOfMemory, b.flush(failing.allocator(), io));
    try expect.equal(@as(usize, 1), b.deferred.items.len);
    _ = try b.flush(gpa, io);
    try expect.equal(@as(usize, 0), b.deferred.items.len);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.unwatched, b.events.items[0].kind);
    try expect.equal(@as(?Refusal, .watch_limit), b.events.items[0].refusal);
    try testing.expectEqualStrings(root, b.events.items[0].path);
}

test "a failed batch promotion leaves the rename held for the retry" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(1) });
    defer b.deinit(gpa);
    try b.pushRename(gpa, io, .fromRaw(0), root, "before", .directory);
    clock.advance(.fromSeconds(1));
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try expect.failure(error.OutOfMemory, b.promote(failing.allocator(), io));
    try expect.equal(@as(usize, 1), b.held.count());
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 0), b.held.count());
    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.renamed, b.events.items[0].kind);
    try testing.expectEqualStrings(root, b.events.items[0].path);
    try testing.expectEqualStrings("before", b.events.items[0].from.?);
}

test "a failed batch replacement leaves the settling event held" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .settle = .fromMilliseconds(1) });
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, root, .modified, .directory);
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try expect.failure(error.OutOfMemory, b.push(failing.allocator(), io, id, root, .created, .directory));
    try expect.equal(@as(usize, 1), b.held.count());
    try b.push(gpa, io, id, root, .created, .directory);
    try expect.equal(@as(usize, 0), b.held.count());
    try expect.equal(Kind.created, b.events.items[0].kind);
}

test "what settles of a renamed path settles under the new name, and is told after the rename" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/watch/old", .modified, .file);
    // What was held of the name it takes was of another file.
    try b.push(gpa, io, id, "/watch/new", .modified, .file);
    clock.advance(.fromMilliseconds(30));
    try b.pushRename(gpa, io, id, "/watch/new", "/watch/old", .file);
    try expectEvents("renamed /watch/new < /watch/old\n", &b);
    try expect.equal(@as(usize, 1), b.held.count());
    // Quiet since the write, which the rename is not.
    try expect.equal(@as(?u32, 21), b.nextDueMs(io));
    b.reset(gpa);
    clock.advance(.fromMilliseconds(20));
    try b.promote(gpa, io);
    try expectEvents("modified /watch/new\n", &b);
}

/// What a directory's rename is tried with: two paths held below it, one of
/// which was held at its new name as well, and one beside it.
const directory_holds = [_][]const u8{ "/w/d/x", "/w/d/s/y", "/w/dd", "/w/n/x" };

test "what is held below a renamed directory is told under its new name, whatever memory does" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const hold = Io.Duration.fromMilliseconds(50);
    const all: lookout.Kinds = .{};
    const split: lookout.Kinds = .{ .renamed = false };
    const Case = struct { options: Options, expected: []const []const u8 };
    const written = "modified /w/dd\nmodified /w/n/s/y\nmodified /w/n/x\n";
    for ([_]Case{
        .{ .options = .{ .settle = hold, .kinds = all }, .expected = &.{ "renamed /w/n < /w/d\n", written } },
        .{ .options = .{ .settle = hold, .kinds = split }, .expected = &.{ "created /w/n\nremoved /w/d\n", written } },
        .{ .options = .{ .debounce = hold, .kinds = all }, .expected = &.{ "", "modified /w/dd\nmodified /w/n/s/y\nmodified /w/n/x\nrenamed /w/n < /w/d\n" } },
        .{ .options = .{ .debounce = hold, .kinds = split }, .expected = &.{ "", "created /w/n\nmodified /w/dd\nmodified /w/n/s/y\nmodified /w/n/x\nremoved /w/d\n" } },
    }) |case| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var clock: shakedown.Clock = .init(testing.io, .{});
            const io = clock.io();
            var b = Batch.init(case.options);
            defer b.deinit(gpa);
            try b.placeRoot(gpa, id, "/w");
            for (directory_holds) |path| try b.push(gpa, io, id, path, .modified, .file);
            var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
            b.pushRename(failing.allocator(), io, id, "/w/n", "/w/d", .directory) catch |err| {
                try expect.equal(error.OutOfMemory, err);
                // Each is held under one name still, and none under two.
                try testing.expect(b.held.count() >= directory_holds.len);
                try testing.expect(b.held.contains(.{ .id = id, .path = "/w/d/x" }));
                try b.pushRename(gpa, io, id, "/w/n", "/w/d", .directory);
            };
            try expectSorted(case.expected[0], &b);
            b.reset(gpa);
            clock.advance(.fromMilliseconds(100));
            try b.promote(gpa, io);
            try expectSorted(case.expected[1], &b);
            try expect.equal(@as(usize, 0), b.held.count());
            if (!failing.has_induced_failure) break;
        }
        try testing.expect(fail_index > 0);
    }
}

test "what is held below a directory that comes to its parent's name is told of each path, equal names nested or not" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const hold = Io.Duration.fromMilliseconds(50);
    for ([_]bool{ false, true }) |removed| for ([_]bool{ false, true }) |debounced| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        const kinds: lookout.Kinds = .{ .removed = removed };
        var b = Batch.init(if (debounced) .{ .debounce = hold, .kinds = kinds } else .{ .settle = hold, .kinds = kinds });
        defer b.deinit(gpa);
        try b.placeRoot(gpa, id, "/w");
        // The first comes to the name the second is held under.
        try b.push(gpa, io, id, "/w/a/b/b/x", .modified, .file);
        try b.push(gpa, io, id, "/w/a/b/x", .modified, .file);
        try b.pushRename(gpa, io, id, "/w/a", "/w/a/b", .directory);
        try expect.equal(@as(usize, if (debounced) 3 else 2), b.held.count());
        clock.advance(.fromMilliseconds(100));
        try b.promote(gpa, io);
        try expectSorted("modified /w/a/b/x\nmodified /w/a/x\nrenamed /w/a < /w/a/b\n", &b);
        try expect.equal(@as(usize, 0), b.held.count());
    };
}

test "what is held of a renamed path is told under the new name where the rename and its halves are not asked for" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const hold = Io.Duration.fromMilliseconds(50);
    for ([_]bool{ false, true }) |removed| for ([_]bool{ false, true }) |created| for ([_]bool{ false, true }) |debounced| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        const kinds: lookout.Kinds = .{ .created = created, .removed = removed, .renamed = false };
        var b = Batch.init(if (debounced) .{ .debounce = hold, .kinds = kinds } else .{ .settle = hold, .kinds = kinds });
        defer b.deinit(gpa);
        try b.placeRoot(gpa, id, "/w");
        try b.push(gpa, io, id, "/w/a", .modified, .file);
        try b.pushRename(gpa, io, id, "/w/b", "/w/a", .file);
        clock.advance(.fromMilliseconds(100));
        try b.promote(gpa, io);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, if (created) "created /w/b\n" else "modified /w/b\n");
        if (removed) try out.appendSlice(gpa, "removed /w/a\n");
        try expectSorted(out.items, &b);
    };
}

test "a rename held below a renamed directory keeps where it came from, under the name that has now" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(50) });
    defer b.deinit(gpa);
    try b.pushRename(gpa, io, id, "/w/d/new", "/w/d/old", .file);
    try b.pushRename(gpa, io, id, "/w/d/in", "/w/out", .file);
    clock.advance(.fromMilliseconds(40));
    try b.pushRename(gpa, io, id, "/w/n", "/w/d", .directory);
    // None is due before the rename of the directory it is told in.
    clock.advance(.fromMilliseconds(40));
    try b.promote(gpa, io);
    try expectEvents("", &b);
    clock.advance(.fromMilliseconds(10));
    try b.promote(gpa, io);
    try expectSorted("renamed /w/n < /w/d\nrenamed /w/n/in < /w/out\nrenamed /w/n/new < /w/n/old\n", &b);
}

test "a debounced rename replaces its source within the same event ceiling" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .debounce = .fromMilliseconds(50), .max_events = 1 });
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/watch/old", .modified, .file);
    try b.deferChange(gpa, io, id, "/watch/new", .renamed, "/watch/old", .file);
    _ = try b.flush(gpa, io);
    try expect.equal(@as(usize, 0), b.dropped.count());
    try expect.equal(@as(usize, 1), b.held.count());
    try testing.expectEqualStrings("/watch/new", b.held.keys()[0].path);
    try testing.expectEqualStrings("/watch/old", b.held.values()[0].from.?);
}

test "a failed rename leaves its source hold available for retry" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/watch/old", .modified, .file);
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try expect.failure(error.OutOfMemory, b.pushRename(failing.allocator(), io, id, "/watch/new", "/watch/old", .file));
    try expect.equal(@as(usize, 1), b.held.count());
    try testing.expectEqualStrings("/watch/old", b.held.keys()[0].path);
    try expect.equal(@as(usize, 0), b.events.items.len);
    try b.pushRename(gpa, io, id, "/watch/new", "/watch/old", .file);
    try expect.equal(@as(usize, 1), b.held.count());
    try testing.expectEqualStrings("/watch/new", b.held.keys()[0].path);
}

test "a change below a followed link is its watch's, spelled under the link" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const sep = std.Io.Dir.path.sep_str;
    const logical = sep ++ "watch" ++ sep ++ "link";
    const physical = sep ++ "elsewhere" ++ sep ++ "target";
    var filter: CompiledFilter = try .compile(gpa, .{ .ignore = &.{"*.tmp"} });
    defer filter.deinit();
    const alias: Alias = .{
        .owner = .fromRaw(0),
        .root = sep ++ "watch",
        .filter = &filter,
        .physical = physical,
        .logical = logical,
    };
    const registration: WatchId = .fromRaw(9);
    try b.aliases.put(gpa, registration, &alias);
    try b.noting.put(gpa, alias.owner, .{ .root = alias.root, .filter = &filter });

    try b.push(gpa, io, registration, physical ++ sep ++ "a.txt", .created, .file);
    try b.push(gpa, io, registration, physical ++ sep ++ "skip.tmp", .created, .file);
    try b.pushRename(gpa, io, registration, physical ++ sep ++ "b.txt", physical ++ sep ++ "skip.tmp", .file);
    try b.push(gpa, io, registration, alias.physical, .attributes, .directory);
    try b.push(gpa, io, registration, alias.physical, .overflow, .directory);
    // Outside the target: not this registration's to report.
    try b.push(gpa, io, registration, sep ++ "elsewhere" ++ sep ++ "other", .created, .file);

    const expected = [_]struct { []const u8, Kind }{
        .{ logical ++ sep ++ "a.txt", .created },
        .{ logical ++ sep ++ "b.txt", .created },
        .{ alias.logical, .attributes },
        .{ alias.root, .overflow },
    };
    try expect.equal(expected.len, b.events.items.len);
    for (expected, b.events.items) |want, event| {
        try expect.equal(alias.owner, event.id);
        try testing.expectEqualStrings(want[0], event.path);
        try expect.equal(want[1], event.kind);
    }
    // The watcher reads the names back to look for links; the overflow
    // says it cannot know which names changed.
    var notes = b.takeNotes();
    defer notes.deinit(gpa);
    try expect.equal(@as(usize, 3), notes.items.items.len);
    try testing.expect(notes.lost);
    try testing.expectEqualStrings(logical ++ sep ++ "a.txt", notes.items.items[0].path);
}

test "a path below a followed link is kept as its watch's" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b: Batch = .init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);
    const sep = std.Io.Dir.path.sep_str;
    const physical = sep ++ "elsewhere" ++ sep ++ "target";
    const alias: Alias = .{
        .owner = .fromRaw(0),
        .root = sep ++ "watch",
        .filter = &CompiledFilter.none,
        .physical = physical,
        .logical = sep ++ "watch" ++ sep ++ "link",
    };
    const registration: WatchId = .fromRaw(9);
    try b.aliases.put(gpa, registration, &alias);

    try b.push(gpa, io, registration, physical ++ sep ++ "big", .modified, .file);
    b.keep(io, registration, physical ++ sep ++ "big");
    clock.advance(.fromMilliseconds(500));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 0), b.events.items.len);
    try b.push(gpa, io, registration, physical ++ sep ++ "big", .modified, .file);
    clock.advance(.fromMilliseconds(100));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try testing.expectEqualStrings(alias.logical ++ sep ++ "big", b.events.items[0].path);
}

test "a lost note is said to be lost, and the change is still recorded" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.noting.put(gpa, id, .{ .root = "/watch", .filter = &CompiledFilter.none });
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    b.note(failing.allocator(), id, "/watch/link", .created, null);
    try b.push(gpa, io, id, "/watch/link", .created, .file);
    try expect.equal(@as(usize, 1), b.events.items.len);
    var notes = b.takeNotes();
    defer notes.deinit(gpa);
    try testing.expect(notes.lost);
    try expect.equal(@as(usize, 0), notes.items.items.len);
}

test "filesystem identity refilters held events with each parent policy" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/w/sensitive/Foo", .created, .file);
    try b.push(gpa, io, id, "/w/folded/Foo", .created, .file);
    var filter: CompiledFilter = try .compile(gpa, .{ .ignore = &.{"foo"} });
    defer filter.deinit();
    const Query = struct {
        filter: *const CompiledFilter,
        pub const Self = @This();
        pub fn excludes(q: Self, root: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return q.filter.excludesPolicy(testing.io, .{ .case_sensitive = !std.mem.startsWith(u8, subject, "/w/folded/") }, root, subject);
        }
        pub fn prunes(q: Self, root: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return q.filter.prunesPolicy(testing.io, .{ .case_sensitive = !std.mem.startsWith(u8, subject, "/w/folded/") }, root, subject);
        }
    };
    try b.refilter(gpa, id, "/w", Query{ .filter = &filter }, false);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try testing.expectEqualStrings("/w/sensitive/Foo", b.events.items[0].path);
}

test "a refilter keeps the loss of a directory on the way to what it wants, and drops one it leaves out" {
    const gpa = testing.allocator;
    const io = testing.io;
    const id: WatchId = .fromRaw(0);
    const sep = std.Io.Dir.path.sep_str;
    const root = sep ++ "w";
    var filter: CompiledFilter = try .compile(gpa, .{ .only = &.{"src/deep/wanted"} });
    defer filter.deinit();
    const Query = struct {
        filter: *const CompiledFilter,
        pub const Self = @This();
        pub fn excludes(q: Self, top: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return q.filter.excludes(testing.io, top, subject);
        }
        pub fn prunes(q: Self, top: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return q.filter.prunes(testing.io, top, subject);
        }
    };
    // Handed to the batch by a wait, or by the refilter's own walk.
    for ([_]bool{ false, true }) |walked| {
        var b = Batch.init(.{});
        defer b.deinit(gpa);
        const Lost = struct { path: []const u8, target: Target };
        for ([_]Lost{
            .{ .path = root ++ sep ++ "src", .target = .directory },
            .{ .path = root ++ sep ++ "other", .target = .directory },
            .{ .path = root ++ sep ++ "src" ++ sep ++ "deep", .target = .file },
        }) |lost| {
            if (walked)
                try b.trouble(gpa, io, id, lost.path, .access_denied, lost.target)
            else
                try b.unwatched(gpa, io, id, lost.path, .access_denied, lost.target);
        }
        try b.refilter(gpa, id, root, Query{ .filter = &filter }, false);
        _ = try b.flush(gpa, io);
        try expect.equal(@as(usize, 1), b.events.items.len);
        try expect.equal(Kind.unwatched, b.events.items[0].kind);
        try testing.expectEqualStrings(root ++ sep ++ "src", b.events.items[0].path);
    }
}

test "normalized followed alias keeps explicit policy separate from unknown facts" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const sep = std.Io.Dir.path.sep_str;
    var filter: CompiledFilter = try .compilePolicy(gpa, .{ .ignore = &.{ "FOO", "[é]" } }, .{ .case_sensitive = false, .normalization = .nfc });
    defer filter.deinit();
    const alias: Alias = .{
        .owner = .fromRaw(0),
        .root = sep ++ "watch",
        .filter = &filter,
        .physical = sep ++ "elsewhere",
        .logical = sep ++ "watch" ++ sep ++ "link",
        .identity_override = .{ .case_sensitive = false, .normalization = .nfc },
    };
    const registration: WatchId = .fromRaw(9);
    try b.aliases.put(gpa, registration, &alias);
    try b.push(gpa, io, registration, sep ++ "elsewhere" ++ sep ++ "foo", .created, .file);
    try b.deferChange(gpa, io, registration, sep ++ "elsewhere" ++ sep ++ "e\u{301}", .created, null, .file);
    try b.push(gpa, io, registration, sep ++ "elsewhere" ++ sep ++ "e", .created, .file);
    _ = try b.flush(gpa, io);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try testing.expectEqualStrings(sep ++ "watch" ++ sep ++ "link" ++ sep ++ "e", b.events.items[0].path);
}

test "a run of changes below a followed link asks once how its directory compares names" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var filter: CompiledFilter = try .compilePolicy(gpa, .{ .ignore = &.{"skip"} }, .{});
    defer filter.deinit();
    const alias: Alias = .{ .owner = .fromRaw(0), .root = root, .filter = &filter, .physical = root, .logical = root };
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const registration: WatchId = .fromRaw(9);
    try b.aliases.put(gpa, registration, &alias);
    const before = identity.test_access.reads;
    for (0..50) |i| {
        var name: [16]u8 = undefined;
        const subject = try std.Io.Dir.path.join(gpa, &.{ root, try std.mem.print(&name, "{d}", .{i}) });
        defer gpa.free(subject);
        try b.push(gpa, io, registration, subject, .modified, .file);
    }
    try expect.equal(@as(usize, 1), identity.test_access.reads - before);
    try expect.equal(@as(usize, 50), b.events.items.len);
}

test "the loss of a followed link's directory is told where the filter wants only what is in it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const sep = std.Io.Dir.path.sep_str;
    var filter: CompiledFilter = try .compilePolicy(gpa, .{ .only = &.{"link/made/deep"}, .ignore = &.{"skip"} }, .{});
    defer filter.deinit();
    const alias: Alias = .{
        .owner = .fromRaw(0),
        .root = sep ++ "watch",
        .filter = &filter,
        .physical = sep ++ "elsewhere",
        .logical = sep ++ "watch" ++ sep ++ "link",
        .identity_override = .{},
    };
    const registration: WatchId = .fromRaw(9);
    try b.aliases.put(gpa, registration, &alias);
    // The link's own name is not wanted, and neither is what is ignored. A
    // file leads to nothing, so the loss of one not wanted is no hole.
    try b.push(gpa, io, registration, sep ++ "elsewhere", .attributes, .directory);
    try b.unwatched(gpa, io, registration, sep ++ "elsewhere" ++ sep ++ "made", .access_denied, .file);
    try b.unwatched(gpa, io, registration, sep ++ "elsewhere" ++ sep ++ "skip", .access_denied, .directory);
    try expect.equal(@as(usize, 0), b.events.items.len);

    // The first reason said of a path in a window is the one reported.
    try b.unwatched(gpa, io, registration, sep ++ "elsewhere", .watch_limit, .directory);
    try b.unwatched(gpa, io, registration, sep ++ "elsewhere", .gone, .directory);
    try b.trouble(gpa, io, registration, sep ++ "elsewhere" ++ sep ++ "made", .watch_limit, .directory);
    _ = try b.flush(gpa, io);
    try expect.equal(@as(usize, 2), b.events.items.len);
    for (b.events.items, [_][]const u8{ sep ++ "watch" ++ sep ++ "link", sep ++ "watch" ++ sep ++ "link" ++ sep ++ "made" }) |event, subject| {
        try expect.equal(alias.owner, event.id);
        try expect.equal(Kind.unwatched, event.kind);
        try expect.equal(@as(?Refusal, .watch_limit), event.refusal);
        try testing.expectEqualStrings(subject, event.path);
    }
}

test "unknown directory capability uses the current Io for deferred aliases" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const facts = identity.read(io, root);
    if (facts.case_sensitive == null or facts.case_sensitive.?) return error.SkipZigTest;
    const subject = try std.Io.Dir.path.join(gpa, &.{ root, "foo" });
    defer gpa.free(subject);
    var filter: CompiledFilter = try .compilePolicy(gpa, .{ .ignore = &.{"FOO"} }, facts.policy(null));
    defer filter.deinit();
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const alias: Alias = .{ .owner = .fromRaw(0), .root = root, .filter = &filter, .physical = root, .logical = root };
    const registration: WatchId = .fromRaw(9);
    try b.aliases.put(gpa, registration, &alias);
    try b.deferChange(gpa, io, registration, subject, .created, null, .file);
    try expect.equal(@as(usize, 0), b.deferred.items.len);
    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1 } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 },
    } });
    defer fio.deinit();
    // What was measured above holds until the next read of changes, which
    // begins with a flush.
    _ = try b.flush(gpa, io);
    try b.deferChange(gpa, fio.io(), registration, subject, .created, null, .file);
    _ = try b.flush(gpa, io);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try testing.expectEqualStrings(subject, b.events.items[0].path);
}

test "a batch says when a watch's own registration may be over, however the change is kept" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const id: WatchId = .fromRaw(1);
    for ([_]Options{ .{}, .{ .debounce = .fromMilliseconds(60_000) } }) |options| {
        for ([_]struct { Kind, []const u8, bool }{
            .{ .removed, "/w/build", true },
            .{ .renamed, "/w/build", true },
            .{ .overflow, "/w", true },
            .{ .unwatched, "/w/build", true },
            .{ .created, "/w/build", false },
            .{ .removed, "/w/build/out", false },
        }) |case| {
            var b: Batch = .init(options);
            defer b.deinit(gpa);
            try b.push(gpa, io, id, case[1], case[0], .directory);
            try expect.equal(case[2], b.endedFor(id, "/w/build"));
            try expect.equal(false, b.endedFor(.fromRaw(2), "/w/build"));
        }
    }
}

test "what exists is told at once, outranks what makes or writes it, and gives way to its going" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    for ([_]Options{ .{}, .{ .settle = .fromMilliseconds(50) }, .{ .debounce = .fromMilliseconds(50) } }) |options| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(options);
        defer b.deinit(gpa);
        for ([_][]const u8{ "/w/kept", "/w/gone", "/w/moved" }) |path| try b.deferChange(gpa, io, id, path, .existing, null, .file);
        try testing.expect(try b.flush(gpa, io));
        try testing.expect(!b.changedHere(id, "/w/kept"));

        for ([_]Kind{ .created, .modified, .attributes, .closed }) |kind| try b.push(gpa, io, id, "/w/kept", kind, .file);
        try b.push(gpa, io, id, "/w/gone", .removed, .file);
        try b.pushRename(gpa, io, id, "/w/moved", "/w/before", .file);
        try expectEvents("existing /w/kept\nremoved /w/gone\nrenamed /w/moved < /w/before\n", &b);
        // Nothing of it is held back, and what was merged is not forgotten.
        try expect.equal(@as(usize, 0), b.held.count());
        try testing.expect(b.changedHere(id, "/w/kept"));
        try testing.expect(!try b.flush(gpa, io));
    }
}

test "what exists replaces a change told before it and no loss" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/w/back", .removed, .file);
    try b.pushRename(gpa, io, id, "/w/moved", "/w/before", .file);
    try b.push(gpa, io, id, "/w/hole", .unwatched, .directory);
    for ([_][]const u8{ "/w/back", "/w/moved", "/w/hole" }) |path| try b.push(gpa, io, id, path, .existing, .file);
    // The name a rename took away is gone whatever is told of the new one.
    try expectEvents("existing /w/back\nexisting /w/moved\nunwatched /w/hole\nremoved /w/before\n", &b);
    try testing.expect(b.changedHere(id, "/w/back"));
}

test "a list longer than the ceiling comes over several windows, and what follows it after" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .max_events = 2 });
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    for ([_][]const u8{ "/w", "/w/a", "/w/b" }) |path| try b.deferChange(gpa, io, id, path, .existing, null, .file);
    try b.trouble(gpa, io, id, "/w/b", .gone, .file);

    try testing.expect(try b.flush(gpa, io));
    try testing.expect(b.full());
    try expectEvents("existing /w\nexisting /w/a\n", &b);
    try expect.equal(@as(usize, 2), b.deferred.items.len);
    try expect.equal(@as(usize, 0), b.dropped.count());
    // The same window has room for no more of it.
    try testing.expect(!try b.flush(gpa, io));

    b.reset(gpa);
    try testing.expect(try b.flush(gpa, io));
    try expectEvents("unwatched /w/b\n", &b);
    try expect.equal(@as(usize, 0), b.deferred.items.len);
}

test "a kind left out never outranks one chosen, and a rename left out is what it is made of" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const cases = [_]struct { lookout.Kinds, []const u8 }{
        .{ .{}, "created /w/a\nrenamed /w/new < /w/old\nremoved /w/b\nremoved /w\n" },
        .{ .{ .created = false }, "modified /w/a\nrenamed /w/new < /w/old\nremoved /w/b\nremoved /w\n" },
        .{ .{ .renamed = false }, "created /w/a\nremoved /w/old\ncreated /w/new\nremoved /w/b\nremoved /w\n" },
        .{ .{ .renamed = false, .removed = false }, "created /w/a\ncreated /w/new\nmodified /w/b\nremoved /w\n" },
        // The end of the watch is told whatever was chosen.
        .{ .{ .created = false, .modified = false, .removed = false, .renamed = false, .attributes = false }, "removed /w\n" },
    };
    for (cases) |case| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(.{ .kinds = case[0] });
        defer b.deinit(gpa);
        try b.placeRoot(gpa, id, "/w");
        try b.push(gpa, io, id, "/w/a", .modified, .file);
        try b.push(gpa, io, id, "/w/a", .created, .file);
        try b.pushRename(gpa, io, id, "/w/new", "/w/old", .file);
        try b.push(gpa, io, id, "/w/b", .modified, .file);
        const before = b.revision;
        try b.push(gpa, io, id, "/w/b", .removed, .file);
        // A wait ends for a change that is dropped as well.
        try testing.expect(b.revision != before);
        try b.push(gpa, io, id, "/w", .removed, .directory);
        try expectEvents(case[1], &b);
    }
}

test "a rename left out that says no more than that the path left is a removal" {
    const gpa = testing.allocator;
    const id: WatchId = .fromRaw(0);
    const cases = [_]struct { lookout.Kinds, []const u8 }{
        .{ .{ .renamed = false }, "removed /w/link\n" },
        .{ .{ .renamed = false, .removed = false }, "" },
    };
    for (cases) |case| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        var b = Batch.init(.{ .kinds = case[0] });
        defer b.deinit(gpa);
        try b.placeRoot(gpa, id, "/w");
        // What a directory a followed link leads to is told as when it moves.
        try b.push(gpa, clock.io(), id, "/w/link", .renamed, .directory);
        try expectEvents(case[1], &b);
    }
}

test "what no choice covers is told, and what the watcher keeps for itself is kept" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .kinds = .{ .created = false, .modified = false, .removed = false, .renamed = false, .attributes = false } });
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.placeRoot(gpa, id, "/w");
    try b.push(gpa, io, id, "/w/there", .existing, .file);
    try b.push(gpa, io, id, "/w/hole", .unwatched, .directory);
    try b.push(gpa, io, id, "/w/" ++ lookout.sync_prefix ++ "1-0", .created, .file);
    try b.push(gpa, io, id, "/w/a", .created, .file);
    // Parked on an ancestor under an id that is no watch's.
    try b.push(gpa, io, .fromRaw(1), "/w/next", .created, .directory);
    try b.push(gpa, io, id, "/w", .overflow, .directory);
    try expectEvents("existing /w/there\nunwatched /w/hole\ncreated /w/.lookout-sync-1-0\ncreated /w/next\noverflow /w\n", &b);
}

test "a refilter keeps no half of a rename of a kind that was not chosen" {
    const gpa = testing.allocator;
    const Without = struct {
        name: []const u8,

        pub fn excludes(w: @This(), _: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return std.mem.eql(u8, subject, w.name);
        }
        pub fn prunes(w: @This(), root: []const u8, subject: []const u8) CompiledFilter.QueryError!bool {
            return w.excludes(root, subject);
        }
    };
    const id: WatchId = .fromRaw(0);
    for ([_][]const u8{ "/w/new", "/w/old" }) |name| {
        var clock: shakedown.Clock = .init(testing.io, .{});
        const io = clock.io();
        var b = Batch.init(.{ .kinds = .{ .created = false, .removed = false } });
        defer b.deinit(gpa);
        try b.placeRoot(gpa, id, "/w");
        try b.pushRename(gpa, io, id, "/w/new", "/w/old", .file);
        try b.refilter(gpa, id, "/w", Without{ .name = name }, false);
        _ = try b.flush(gpa, io);
        try expect.equal(@as(usize, 0), b.events.items.len);
    }
}
