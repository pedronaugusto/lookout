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
//! until the path has been quiet, and then reports the kind seen last.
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
/// The events of the current window, in the order their paths were first
/// touched. Every `path` and every `from` is owned by this batch.
events: std.ArrayList(Event),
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
/// The most events one window may hold, or zero for no ceiling. See
/// `@import("options.zig").Options.max_events`. A plain count and not an
/// aegis `Limit`, whose zero is a limit of nothing: here zero is the
/// option's "no ceiling" (a design reason).
limit: usize,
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
/// going there.
noting: std.array_hash_map.Auto(WatchId, void) = .empty,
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
/// Counts every push, whether it produced an event or was held back.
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

/// A change produced before the next poll can take ownership of it.
const Deferred = struct {
    id: WatchId,
    /// Absolute path, owned here.
    path: []u8,
    target: Target,
    kind: Kind,
    from: ?[]u8,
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

    fn keeps(alias: *const Alias, io: Io, subject: []const u8) CompiledFilter.QueryError!bool {
        if (alias.filter.isEmpty()) return true;
        const parent = std.Io.Dir.path.dirname(subject) orelse alias.root;
        const policy = alias.identity_override orelse identity.read(io, parent).policy(null);
        return !try alias.filter.excludesPolicy(io, policy, alias.root, subject);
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
    /// What happened. Under `debounce` this is the kind seen last.
    kind: Kind,
    /// Where a paired rename came from, owned here.
    from: ?[]u8,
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
    /// The backend said at its last look that it cannot yet tell whether
    /// the path stopped changing (`keep`): not due until a change to it is
    /// pushed, or `pin_limit` has passed with no `keep`.
    pinned: bool = false,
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
        .deferred = .empty,
        .dropped = .empty,
        .revision = 0,
    };
}

/// Releases the events, their paths, and anything still held.
pub fn deinit(b: *Batch, gpa: Allocator) void {
    b.reset(gpa);
    b.events.deinit(gpa);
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
    var notes = b.takeNotes();
    notes.deinit(gpa);
    b.* = undefined;
}

/// Drops every event of the previous window. This is what invalidates the
/// slice the previous `poll` returned.
pub fn reset(b: *Batch, gpa: Allocator) void {
    for (b.events.items) |event| {
        gpa.free(event.path);
        if (event.from) |from| gpa.free(from);
    }
    b.events.clearRetainingCapacity();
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
    const source = if (kind == .renamed and from != null and !path_cmp.eql(subject, from.?)) from else null;
    const replaced_hold: usize = if (source) |path| @intFromBool(b.held.contains(.{ .id = id, .path = path })) else 0;
    try b.pushAtPath(gpa, io, id, subject, kind, from, target, replaced_hold);
    // Only a successfully recorded destination ends the source's hold.
    // This applies to native renames and restored deferred changes alike.
    if (source) |path| b.release(gpa, id, path);
}

/// Records a change to the directory a followed link leads to as the
/// change it is to the watch the link is in: spelled under the link, and
/// kept or dropped by that watch's filter, a rename half outside it being
/// what it is everywhere else. See `pairsRenames`.
fn pushAliased(b: *Batch, gpa: Allocator, io: Io, alias: *const Alias, subject: []const u8, kind: Kind, from: ?[]const u8, target: Target) PushError!void {
    if (kind == .overflow) return b.pushDetail(gpa, io, alias.owner, alias.root, .overflow, null, .directory);
    const here = try alias.spellAlloc(gpa, subject) orelse return;
    defer gpa.free(here);
    const there = if (from) |source| try alias.spellAlloc(gpa, source) else null;
    defer if (there) |spelled| gpa.free(spelled);
    // An ignore file changed is a change to the rules, kept or not.
    alias.filter.noticeEvent(alias.root, here);
    if (there) |spelled| alias.filter.noticeEvent(alias.root, spelled);
    const keeps = try alias.keeps(io, here);
    if (kind == .renamed and there != null) {
        const keeps_from = try alias.keeps(io, there.?);
        if (keeps and keeps_from) return b.pushDetail(gpa, io, alias.owner, here, .renamed, there, target);
        if (keeps) return b.pushDetail(gpa, io, alias.owner, here, .created, null, target);
        if (keeps_from) return b.pushDetail(gpa, io, alias.owner, there.?, .removed, null, target);
        return;
    }
    if (keeps) try b.pushDetail(gpa, io, alias.owner, here, kind, null, target);
}

/// Notes a change for the watcher to look for links in. Allocation
/// failure loses the note and says so: the change itself is still
/// recorded, and the watcher looks at every link instead.
fn note(b: *Batch, gpa: Allocator, id: WatchId, subject: []const u8, kind: Kind, from: ?[]const u8) void {
    switch (kind) {
        .closed, .unwatched => return,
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
    const recorded_loss = if (b.index.get(.{ .id = id, .path = subject })) |i|
        isLoss(b.events.items[i].kind)
    else
        false;
    if (!isLoss(kind) and !recorded_loss and b.hold.compare(.fromRaw(0)) == .gt and (b.hold_all or kind == .modified)) {
        if (b.held.getPtr(.{ .id = id, .path = subject })) |entry| {
            entry.last = at;
            entry.pinned = false;
            if (kind == .modified) entry.size = sizeOf(io, subject);
            entry.target = target;
            // Under `debounce` the window reports what happened last,
            // which is the end state; under `settle` only `modified`
            // is ever held, so there is nothing to replace.
            if (b.hold_all) {
                const owned_from = if (from) |source| try gpa.dupe(u8, source) else null;
                if (entry.from) |stale| gpa.free(stale);
                entry.from = owned_from;
                entry.kind = kind;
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
        });
        return;
    }
    // Anything else that happens to a path ends the question of whether
    // its contents have stopped changing: the name has been created,
    // removed or moved since.
    try b.record(gpa, id, subject, kind, from, target, now);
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
        .created, .modified, .attributes, .closed => false,
    };
}

/// Drops held-back state belonging to `id` without touching events already
/// returned to the caller.
pub fn discardFuture(b: *Batch, gpa: Allocator, id: WatchId) void {
    _ = b.dropped.swapRemove(id);
    var t: usize = 0;
    while (t < b.deferred.items.len) {
        if (b.deferred.items[t].id != id) {
            t += 1;
            continue;
        }
        const removed = b.deferred.orderedRemove(t);
        gpa.free(removed.path);
        if (removed.from) |from| gpa.free(from);
    }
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
        try verdicts.append(gpa, try judge(filter, root, pending.path, pending.kind, pending.from));
    }
    for (b.held.keys(), b.held.values()) |key, entry| {
        if (key.id != id) continue;
        try verdicts.append(gpa, try judge(filter, root, key.path, entry.kind, entry.from));
    }
    if (!handed_out) for (b.events.items) |event| {
        if (event.id != id) continue;
        try verdicts.append(gpa, try judge(filter, root, event.path, event.kind, event.from));
    };

    var next: usize = 0;
    var t: usize = 0;
    while (t < b.deferred.items.len) {
        const pending = b.deferred.items[t];
        if (pending.id != id) {
            t += 1;
            continue;
        }
        const verdict = verdicts.items[next];
        next += 1;
        if (verdict == .drop) {
            const removed = b.deferred.orderedRemove(t);
            gpa.free(removed.path);
            if (removed.from) |from| gpa.free(from);
            continue;
        }
        if (verdict == .created) {
            gpa.free(pending.from.?);
            b.deferred.items[t].from = null;
            b.deferred.items[t].kind = .created;
        }
        t += 1;
    }
    var h: usize = 0;
    while (h < b.held.count()) {
        const key = b.held.keys()[h];
        const entry = b.held.values()[h];
        if (key.id != id) {
            h += 1;
            continue;
        }
        const verdict = verdicts.items[next];
        next += 1;
        if (verdict == .drop) {
            // Removed in place, not swapped: the verdicts are in key order.
            b.held.orderedRemoveAt(h);
            gpa.free(key.path);
            if (entry.from) |from| gpa.free(from);
            continue;
        }
        if (verdict == .created) {
            gpa.free(entry.from.?);
            b.held.values()[h].from = null;
            b.held.values()[h].kind = .created;
        }
        h += 1;
    }
    if (handed_out) return;
    var removed = false;
    var i: usize = 0;
    while (i < b.events.items.len) {
        const event = &b.events.items[i];
        if (event.id != id) {
            i += 1;
            continue;
        }
        const verdict = verdicts.items[next];
        next += 1;
        if (verdict == .drop) {
            const gone = b.events.orderedRemove(i);
            gpa.free(gone.path);
            if (gone.from) |from| gpa.free(from);
            removed = true;
            continue;
        }
        if (verdict == .created) {
            gpa.free(event.from.?);
            event.from = null;
            event.kind = .created;
        }
        i += 1;
    }
    if (removed) b.rebuildIndex();
}

/// What a refilter does with one change: drop it, keep it, or keep a
/// rename whose source the filter now excludes as the creation it is.
const Verdict = enum(u8) { keep, drop, created };

fn judge(filter: anytype, root: []const u8, subject: []const u8, kind: Kind, from: ?[]const u8) CompiledFilter.QueryError!Verdict {
    if (try filter.excludes(root, subject)) return .drop;
    if (kind == .renamed and from != null and try filter.excludes(root, from.?)) return .created;
    return .keep;
}

fn discardEvents(b: *Batch, gpa: Allocator, id: WatchId) void {
    var removed = false;
    var i: usize = 0;
    while (i < b.events.items.len) {
        if (b.events.items[i].id != id) {
            i += 1;
            continue;
        }
        const event = b.events.orderedRemove(i);
        gpa.free(event.path);
        if (event.from) |from| gpa.free(from);
        removed = true;
    }
    if (removed) {
        // The index is a position per path, so removing from the middle
        // of the list means rebuilding it. The capacity is still there.
        b.rebuildIndex();
    }
}

/// Takes out of the window every event `context.discards` names, before
/// it is handed out: the history's own files (`ChangeLog.sync`).
pub fn discardWhere(b: *Batch, gpa: Allocator, context: anytype) void {
    var removed = false;
    var i: usize = 0;
    while (i < b.events.items.len) {
        if (!context.discards(b.events.items[i])) {
            i += 1;
            continue;
        }
        const event = b.events.orderedRemove(i);
        gpa.free(event.path);
        if (event.from) |from| gpa.free(from);
        removed = true;
    }
    if (removed) b.rebuildIndex();
}

fn rebuildIndex(b: *Batch) void {
    b.index.clearRetainingCapacity();
    for (b.events.items, 0..) |event, at| {
        b.index.putAssumeCapacity(.{ .id = event.id, .path = event.path }, @intCast(at));
    }
    assert(b.index.count() == b.events.items.len, "b.index.count() == b.events.items.len");
}

/// Records that `subject` could not be watched, for the next `poll` to
/// report as `lookout.Kind.unwatched`. The path is copied.
pub fn trouble(
    b: *Batch,
    gpa: Allocator,
    io: Io,
    id: WatchId,
    subject: []const u8,
    target: Target,
) PushError!void {
    try b.deferChange(gpa, io, id, subject, .unwatched, null, target);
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
        if (!try alias.keeps(io, here)) return;
        return b.deferChange(gpa, io, alias.owner, here, kind, there, target);
    }
    const owned = try gpa.dupe(u8, subject);
    errdefer gpa.free(owned);
    const owned_from = if (from) |source| try gpa.dupe(u8, source) else null;
    errdefer if (owned_from) |source| gpa.free(source);
    try b.deferred.append(gpa, .{ .id = id, .path = owned, .target = target, .kind = kind, .from = owned_from });
    b.revision += 1;
}

/// Transfers deferred changes after poll has reset the previous delivery.
/// A failed transfer keeps the source for retry.
pub fn flush(b: *Batch, gpa: Allocator, io: Io) PushError!void {
    while (b.deferred.items.len != 0) {
        const t = b.deferred.items[0];
        try b.pushDetail(gpa, io, t.id, t.path, t.kind, t.from, t.target);
        _ = b.deferred.orderedRemove(0);
        gpa.free(t.path);
        if (t.from) |from| gpa.free(from);
    }
}

/// Borrows paths into a newly allocated list; Checkpoint copies them before
/// the list is released. Batch alone decides what has not been handed out.
pub fn capture(b: *const Batch, gpa: Allocator, id: WatchId, include_ready: bool) Allocator.Error![]checkpoint_format.Change {
    var changes: std.ArrayList(checkpoint_format.Change) = .empty;
    errdefer changes.deinit(gpa);
    if (include_ready) for (b.events.items) |event| {
        if (event.id == id) try changes.append(gpa, .{ .path = event.path, .kind = event.kind, .from = event.from, .target = event.target });
    };
    for (b.held.keys(), b.held.values()) |key, held| {
        if (key.id == id) try changes.append(gpa, .{ .path = key.path, .kind = held.kind, .from = held.from, .target = held.target });
    }
    for (b.deferred.items) |change| {
        if (change.id == id) try changes.append(gpa, .{ .path = change.path, .kind = change.kind, .from = change.from, .target = change.target });
    }
    return changes.toOwnedSlice(gpa);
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

    var i: usize = 0;
    while (i < b.held.count()) {
        const entry = b.held.values()[i];
        if (entry.last.saturatingDurationTo(now).compare(if (entry.pinned) pin_limit else b.hold) == .lt) {
            i += 1;
            continue;
        }
        if (entry.size) |before| {
            const subject = b.held.keys()[i].path;
            if (sizeOf(io, subject)) |after| {
                if (after != before) {
                    b.held.values()[i].size = after;
                    b.held.values()[i].last = now;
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
        );
        b.held.swapRemoveAt(i);
        gpa.free(subject);
        if (entry.from) |from| gpa.free(from);
    }
}

/// How long a pin outlives the last `keep`: past the poll backend's racy
/// window (two two-second ticks), so a backend that stops looking at a
/// path (a refilter, a removed node) never holds it for good.
const pin_limit: Span = aegis.units.Duration(.second, u32).fromRaw(10).convert(.nanosecond, i96, .exact);

/// Keeps a held path held until a change to it is pushed: not due however
/// long it is quiet, its window starting again from now. Nothing is
/// recorded and `revision` does not move. For a backend that cannot yet
/// say whether a path it reported has stopped changing (the poll backend's
/// racy entry past the hash cap, `Snapshot.Meta.uncertain`), which pushes a
/// change once it can say: that change merges into the same event. A
/// path not held is left alone.
pub fn keep(b: *Batch, io: Io, id: WatchId, subject: []const u8) void {
    const entry = b.held.getPtr(.{ .id = id, .path = subject }) orelse return;
    entry.last = .fromTimestamp(Io.Timestamp.now(io, .awake), .exact);
    entry.pinned = true;
}

/// How long until the earliest held path is due, or `null` when none is.
/// `lookout.Watcher.poll` uses it to wake in time rather than sleep
/// through a deadline it set itself.
pub fn nextDueMs(b: *const Batch, io: Io) ?u32 {
    if (b.held.count() == 0) return null;
    const now: Awake = .fromTimestamp(Io.Timestamp.now(io, .awake), .exact);
    var soonest: Span = .fromRaw(std.math.maxInt(i96));
    for (b.held.values()) |entry| {
        const window = if (entry.pinned) pin_limit else b.hold;
        const remaining = window.saturatingSub(entry.last.saturatingDurationTo(now));
        if (remaining.compare(soonest) == .lt) soonest = remaining;
    }
    if (soonest.compare(.fromRaw(0)) != .gt) return 0;
    // A millisecond past the whole ones left, as a wait that ends on the
    // due time cannot end before it.
    const ms: aegis.units.Duration(.millisecond, i96) = soonest.convert(.millisecond, i96, .down).saturatingAdd(.fromRaw(1));
    const whole = ms.convert(.millisecond, u32, .exact) catch return std.math.maxInt(u32);
    return whole.raw();
}

/// Drops whatever is held for `path`, because something has happened to
/// it that answers the question the hold was waiting on.
fn release(b: *Batch, gpa: Allocator, id: WatchId, subject: []const u8) void {
    const entry = b.held.fetchSwapRemove(.{ .id = id, .path = subject }) orelse return;
    gpa.free(entry.key.path);
    if (entry.value.from) |from| gpa.free(from);
}

/// Puts one change into the batch, merging it with whatever this window
/// already holds for the same path.
fn record(
    b: *Batch,
    gpa: Allocator,
    id: WatchId,
    subject: []const u8,
    kind: Kind,
    from: ?[]const u8,
    target: Target,
    time: Io.Timestamp,
) Allocator.Error!void {
    if (b.index.get(.{ .id = id, .path = subject })) |i| {
        const existing = &b.events.items[i];
        // The index names the event recorded for this watch and path.
        assert(existing.id == id, "existing.id == id");
        if (existing.target == .unknown) existing.target = target;
        if (b.hold_all and !isLoss(kind) and !isLoss(existing.kind)) {
            // Debouncing already decided what the window says: the kind
            // seen last, and the rename it came with or none at all.
            const owned_from = if (from) |source| try gpa.dupe(u8, source) else null;
            if (existing.from) |stale| gpa.free(stale);
            existing.from = owned_from;
            existing.kind = kind;
            return;
        }
        if (rank(kind) > rank(existing.kind)) existing.kind = kind;
        if (existing.kind != .renamed) {
            if (existing.from) |stale| gpa.free(stale);
            existing.from = null;
            return;
        }
        if (from) |source| {
            if (existing.from == null) {
                existing.from = try gpa.dupe(u8, source);
            }
        }
        return;
    }

    // Past the ceiling the batch stops holding names. The two kinds that
    // say the record is incomplete are exactly what a caller needs then,
    // so they are never the ones turned away.
    if (b.limit != 0 and b.events.items.len >= b.limit and !isLoss(kind)) {
        try b.dropped.put(gpa, id, {});
        return;
    }

    const owned_path = try gpa.dupe(u8, subject);
    errdefer gpa.free(owned_path);
    const owned_from = if (from) |source| try gpa.dupe(u8, source) else null;
    errdefer if (owned_from) |f| gpa.free(f);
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
    assert(b.index.count() == b.events.items.len, "b.index.count() == b.events.items.len");
}

fn isLoss(kind: Kind) bool {
    return kind == .overflow or kind == .unwatched;
}

/// How much a kind outranks another when two land on one path in one
/// window. The order is documented on `lookout.Kind`: a stronger statement
/// about the path wins, and loss notices win over every ordinary change.
fn rank(kind: Kind) u3 {
    return switch (kind) {
        .attributes => 0,
        .modified => 1,
        // A write that has finished says more about the path than a
        // write in progress, and less than the name appearing or going.
        .closed => 2,
        .created => 3,
        .renamed => 4,
        .removed => 5,
        .overflow => 6,
        // "Look again" is beaten by "looking again is the only way you
        // will ever hear about this path".
        .unwatched => 7,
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

test "a stronger non-rename clears an earlier rename source" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);

    const id: WatchId = .fromRaw(0);
    try b.pushRename(gpa, io, id, "/tmp/new", "/tmp/old", .file);
    try b.push(gpa, io, id, "/tmp/new", .removed, .file);

    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.removed, b.events.items[0].kind);
    try expect.equal(@as(?[]const u8, null), b.events.items[0].from);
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
            try b.record(gpa, id, "/watch", first, if (first == .renamed) "/old" else null, .file, now);
            try b.record(gpa, id, "/watch", last, if (last == .renamed) "/old" else null, .file, now);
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

    // A pin no `keep` renews lapses: the path is reported, not held for good.
    b.reset(gpa);
    try b.push(gpa, io, .fromRaw(0), subject, .modified, .file);
    b.keep(io, .fromRaw(0), subject);
    clock.advance(.fromMilliseconds(9_000));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 0), b.events.items.len);
    clock.advance(.fromMilliseconds(1_100));
    try b.promote(gpa, io);
    try expect.equal(@as(usize, 1), b.events.items.len);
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
    try b.trouble(gpa, io, .fromRaw(0), root, .directory);
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try expect.failure(error.OutOfMemory, b.flush(failing.allocator(), io));
    try expect.equal(@as(usize, 1), b.deferred.items.len);
    try b.flush(gpa, io);
    try expect.equal(@as(usize, 0), b.deferred.items.len);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.unwatched, b.events.items[0].kind);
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

test "a paired rename ends the source path's settling hold" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{ .settle = .fromMilliseconds(50) });
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.push(gpa, io, id, "/watch/old", .modified, .file);
    try b.pushRename(gpa, io, id, "/watch/new", "/watch/old", .file);
    try expect.equal(@as(usize, 0), b.held.count());
    try expect.equal(@as(usize, 1), b.events.items.len);
    try expect.equal(Kind.renamed, b.events.items[0].kind);
    try testing.expectEqualStrings("/watch/old", b.events.items[0].from.?);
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
    try b.flush(gpa, io);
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
    try expect.equal(@as(usize, 0), b.held.count());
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
    try b.noting.put(gpa, alias.owner, {});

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

test "a lost note is said to be lost, and the change is still recorded" {
    const gpa = testing.allocator;
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var b = Batch.init(.{});
    defer b.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try b.noting.put(gpa, id, {});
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
    };
    try b.refilter(gpa, id, "/w", Query{ .filter = &filter }, false);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try testing.expectEqualStrings("/w/sensitive/Foo", b.events.items[0].path);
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
    try b.flush(gpa, io);
    try expect.equal(@as(usize, 1), b.events.items.len);
    try testing.expectEqualStrings(sep ++ "watch" ++ sep ++ "link" ++ sep ++ "e", b.events.items[0].path);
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
    try b.deferChange(gpa, fio.io(), registration, subject, .created, null, .file);
    try b.flush(gpa, io);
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
