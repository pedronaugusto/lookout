//! The symbolic links one recursive watch follows, and the directories
//! they lead to. See `@import("options.zig").AddOptions.follow_symlinks`.
//!
//! A followed link is a registration of its own, on the directory the
//! link leads to, made with whatever backend the watcher uses for any
//! other path. `Batch` spells what that registration reports under the
//! link and records it as the watch's, so no backend knows that links
//! exist; this is what decides which ones are followed.
//!
//! That decision is by identity -- device and inode, or volume and file
//! id -- and the identities are kept here and nowhere else: the root's,
//! and each followed link's target. A link is not followed into a
//! directory the watch already reaches, nor into one that holds such a
//! directory, so a cycle is never walked and no directory is reported
//! under two names by one watch.

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const assert = aegis.assert.invariant;
const Io = std.Io;

const Batch = @import("Batch.zig");
const Filter = @import("Filter.zig");
const CompiledFilter = @import("CompiledFilter.zig");
const airlock = @import("airlock");
const names = @import("identity.zig");
const path_cmp = @import("path.zig");
const PathTree = @import("path/tree.zig").PathTree;
const refusal = @import("refusal.zig");
const types = @import("types.zig");
const walk = @import("walk.zig");
const builtin = @import("builtin");
const Identity = airlock.FileId;
const WatchId = types.WatchId;

/// What `Links` asks of the watcher that owns it: an id for, and a
/// registration on, each directory a followed link leads to. Spelled out
/// here rather than taken as a type of the watcher's, so that the
/// watcher can answer with functions of its own that nobody else can
/// call: issuing an id and registering under it outside `add` would break
/// what every id promises. The watcher embeds it, and its functions find
/// the watcher from the `Host` they are given with `@fieldParentPtr`.
pub const Host = struct {
    issue_fn: *const fn (host: *Host) IssueError!WatchId,
    /// Registers the link's target under the link's id.
    register_fn: *const fn (io: Io, host: *Host, link: *Link) RegisterError!void,
    unregister_fn: *const fn (io: Io, host: *Host, id: WatchId) void,

    /// The watcher has no id left to give. The link is a hole in the
    /// watch, as one past `max` is.
    pub const IssueError = error{IdExhausted};

    fn issue(h: *Host) IssueError!WatchId {
        return h.issue_fn(h);
    }

    /// `Ended` is a hole in the watch, and the link is reported
    /// `Kind.unwatched` for `Link.refusal`, which `register_fn` sets first.
    /// `Refused` passes: the link is looked at again.
    pub const RegisterError = Allocator.Error || Io.Cancelable || error{ Ended, Refused };

    fn register(h: *Host, io: Io, link: *Link) RegisterError!void {
        return h.register_fn(io, h, link);
    }

    fn unregister(h: *Host, io: Io, id: WatchId) void {
        h.unregister_fn(io, h, id);
    }
};

const Links = @This();

gpa: Allocator,
identity_override: ?names.Policy,
/// The watch the links are in.
owner: WatchId,
/// Its root, canonical. Owned.
root: []u8,
/// Its filter, copied: a link it prunes is not followed, and the
/// registrations on links' targets ask it of every path below them.
filter: CompiledFilter,
/// `AddOptions.max_followed_links`: the most links followed at once.
limit: aegis.bounded.Limit(usize),
/// What the root is. Null until it can be read, and nothing is followed
/// before that: no link could be shown not to lead back.
identity: ?Identity,
followed: std.ArrayList(*Link) = .empty,
/// Links seen and not followed: they lead to no directory, or to one the
/// watch reaches another way. Each is looked at again when it changes,
/// and all of them whenever a followed link is let go. By directory, so that
/// a change costs a lookup and the links at and below its name.
idle: PathTree(void) = .empty,
/// A change went unread, or reading one failed half way: every link is
/// looked at again on the next `settle`.
stale: bool = false,
/// The system would not have a link, or where it leads, looked at for the
/// moment, and the caller was told. See `postpone`.
owed: bool = false,
/// How many times the followed links were looked at again (`recheck`).
round: u64 = 0,

/// One followed link. Heap-allocated and never moved: the batch holds its
/// alias, and its registration's filter holds the link.
pub const Link = struct {
    links: *const Links,
    /// The registration on the target, issued by the watcher.
    id: WatchId,
    /// The link, spelled as the watch reaches it. Owned.
    path: []u8,
    /// Where it leads, canonical. Owned.
    target: []u8,
    /// What it leads to, when it was followed.
    identity: Identity,
    alias: Batch.Alias,
    /// The last `recheck` that is done with it, having followed it, or having
    /// found it to lead where it was followed to or not to be asked about.
    seen: u64,
    /// Why its target could not be registered. See `Host.RegisterError`.
    refusal: ?refusal.Refusal = null,
    /// The predicate `filter` hands the registration, answered by `admits`.
    allowing: Filter.Allow = .{ .allowFn = admits },

    /// The filter the registration on the target is made with: the
    /// watch's own, asked of each path as it is spelled under the link.
    /// It answers whether a directory is worth walking into, the weaker
    /// of the two questions; what is reported is decided when the change
    /// is spelled, by the watch's filter. See `CompiledFilter.prunes`.
    /// The depth is what is left of the watch's below the link.
    pub fn filter(link: *const Link) Filter {
        const l = link.links;
        const left = if (l.filter.max_depth) |most| most -| (path_cmp.depth(l.root, link.path) orelse 0) else null;
        return .{ .allow = &link.allowing, .max_depth = left };
    }

    fn admits(allow: *const Filter.Allow, subject: []const u8) bool {
        const link: *const Link = @alignCast(@fieldParentPtr("allowing", allow));
        var buffer: [4096]u8 = undefined;
        // Too long to spell here: let it through, the report decides.
        const spelled = link.alias.spell(&buffer, subject) orelse return true;
        const l = link.links;
        // Patterns only: this predicate has no `Io` to read ignore files
        // with, and cannot fail. They still decide what is reported.
        if (l.identity_override != null or l.filter.case != null) return !l.filter.prunesWithoutReading(l.filter.policy, l.root, spelled);
        // This pure callback has no directory facts. Admit a directory
        // possible under either case policy; reporting applies its actual
        // parent policy using the current operation's Io.
        var sensitive = l.filter.policy;
        sensitive.case_sensitive = true;
        var folded = sensitive;
        folded.case_sensitive = false;
        return !(l.filter.prunesWithoutReading(sensitive, l.root, spelled) and l.filter.prunesWithoutReading(folded, l.root, spelled));
    }
};

/// What following links fails with. What the file system refuses is not in
/// it: that is the watch's to hear, and no other's. See `postpone`.
pub const Error = Allocator.Error || CompiledFilter.QueryError;

/// What one look at a link, or at where it leads, fails with: `Refused` when
/// the system would not have it looked at for the moment.
const LookError = Error || error{Refused};

/// Returns when `err` says that what was looked at is not there to look at:
/// gone, a step on the way not a directory, not this process's to read, a
/// loop of links, a name too long. See `@import("refusal.zig")`.
fn absent(err: anyerror) LookError!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => if (!refusal.lasts(err)) return error.Refused,
    }
}

/// Has every link looked at again later, one having been refused for the
/// moment. `overflow` says so of the watch, once for as long as it goes on:
/// what is under the link may change unseen until then.
fn postpone(l: *Links, io: Io, batch: *Batch) Batch.PushError!void {
    l.stale = true;
    if (l.owed) return;
    try batch.deferChange(l.gpa, io, l.owner, l.root, .overflow, null, .directory);
    l.owed = true;
}

fn prunes(l: *const Links, io: Io, subject: []const u8) CompiledFilter.QueryError!bool {
    var last: names.Last = .{};
    return l.prunesIn(io, &last, subject);
}

/// `prunes`, of one of many: `last` keeps how the directory they are in
/// compares names from one to the next.
fn prunesIn(l: *const Links, io: Io, last: *names.Last, subject: []const u8) CompiledFilter.QueryError!bool {
    if (l.filter.isEmpty()) return false;
    const parent = std.Io.Dir.path.dirname(subject) orelse l.root;
    return l.filter.prunesPolicy(io, last.policy(io, parent, l.identity_override), l.root, subject);
}

/// The links of the watch `owner`, of which none are followed yet. Null
/// when the root is not there to read.
pub fn create(gpa: Allocator, io: Io, owner: WatchId, root: []const u8, filter: Filter, policy: names.Policy, identity_override: ?names.Policy, max: usize) Error!?*Links {
    const identity: ?Identity = if (identityOf(io, root)) |read| read orelse return null else |err| switch (err) {
        error.Refused => null,
        else => |e| return e,
    };
    const l = try gpa.create(Links);
    errdefer gpa.destroy(l);
    const owned = try gpa.dupe(u8, root);
    errdefer gpa.free(owned);
    l.* = .{
        .gpa = gpa,
        .identity_override = identity_override,
        .owner = owner,
        .root = owned,
        .filter = try CompiledFilter.recompile(gpa, filter, policy),
        .limit = .init(max),
        .identity = identity,
    };
    return l;
}

/// Lets go of every followed link through `host`, and frees the set.
pub fn destroy(l: *Links, io: Io, host: *Host) void {
    while (l.followed.items.len != 0) l.unfollow(io, host, l.followed.items[l.followed.items.len - 1]);
    l.followed.deinit(l.gpa);
    l.idle.deinit(l.gpa);
    l.filter.deinit();
    l.gpa.free(l.root);
    l.gpa.destroy(l);
}

/// What `consider` found at a path.
pub const Verdict = union(enum) {
    /// A link to a directory the watch does not reach yet: where it leads,
    /// canonical and the caller's, and what that is.
    follow: struct { target: []u8, identity: Identity },
    /// Not a link.
    none,
    /// A link that leads to no directory, or nowhere.
    idle,
    /// A link already followed.
    followed: *Link,
    /// A link to a directory the watch reaches another way.
    reached,
    /// A link past `max`.
    full,
};

/// Whether the link at `subject` leads somewhere this watch should follow.
fn consider(l: *const Links, io: Io, subject: []const u8) LookError!Verdict {
    const named = Io.Dir.cwd().statFile(io, subject, .{ .follow_symlinks = false }) catch |err| {
        try absent(err);
        return .none;
    };
    if (named.kind != .sym_link) return .none;
    if (l.find(subject)) |link| return .{ .followed = link };
    const real = names.canonical(l.gpa, io, subject) catch |err| {
        // Leads nowhere, or nowhere this process may look.
        try absent(err);
        return .idle;
    };
    defer l.gpa.free(real);
    const reached = Io.Dir.cwd().statFile(io, real, .{}) catch |err| {
        try absent(err);
        return .idle;
    };
    if (reached.kind != .directory) return .idle;
    const identity = (try identityOf(io, real)) orelse return .idle;
    if (try l.reaches(io, real, identity)) return .reached;
    if (l.full()) return .full;
    return .{ .follow = .{ .target = try l.gpa.dupe(u8, real), .identity = identity } };
}

/// Whether following one more link would pass the limit.
fn full(l: *const Links) bool {
    l.limit.check(l.followed.items.len + 1) catch return true;
    return false;
}

/// Whether the watch reaches the directory `target`, which is `identity`,
/// already: it is the root or a followed link's target, it is below one
/// of them, or it holds one of them -- a link back to an ancestor.
fn reaches(l: *const Links, io: Io, target: []const u8, identity: Identity) LookError!bool {
    if (l.holds(identity)) return true;
    var above = std.Io.Dir.path.dirname(target);
    while (above) |dir| : (above = std.Io.Dir.path.dirname(dir)) {
        if (l.holds((try identityOf(io, dir)) orelse continue)) return true;
    }
    if (try isAbove(io, identity, l.root)) return true;
    for (l.followed.items) |link| if (try isAbove(io, identity, link.target)) return true;
    return false;
}

/// Whether `identity` is the root's or a followed link target's.
fn holds(l: *const Links, identity: Identity) bool {
    if (l.identity) |own| if (own.eql(identity)) return true;
    for (l.followed.items) |link| if (link.identity.eql(identity)) return true;
    return false;
}

/// The identity of what `path` names, symbolic links followed: device and
/// inode, or volume and file id. Null when it is not there to read.
fn identityOf(io: Io, path: []const u8) LookError!?Identity {
    return Identity.ofPath(io, Io.Dir.cwd(), path, .{}) catch |err| {
        try absent(err);
        return null;
    };
}

/// Whether the directory that is `identity` is a proper ancestor of `inner`.
fn isAbove(io: Io, identity: Identity, inner: []const u8) LookError!bool {
    var above = std.Io.Dir.path.dirname(inner);
    while (above) |dir| : (above = std.Io.Dir.path.dirname(dir)) {
        const there = (try identityOf(io, dir)) orelse continue;
        if (there.eql(identity)) return true;
    }
    return false;
}

/// The followed link at `subject`.
pub fn find(l: *const Links, subject: []const u8) ?*Link {
    for (l.followed.items) |link| if (path_cmp.eql(link.path, subject)) return link;
    return null;
}

/// Follows every link below `dir` that leads somewhere new, and every
/// link below the directories those lead to. `dir` is spelled as the
/// watch reaches it.
pub fn followBelow(l: *Links, io: Io, host: *Host, batch: *Batch, dir: []const u8) Error!void {
    if (!try l.rooted(io, batch)) return;
    var found: std.ArrayList([]u8) = .empty;
    defer {
        for (found.items) |item| l.gpa.free(item);
        found.deinit(l.gpa);
    }
    try l.discover(io, batch, dir, &found);
    var i: usize = 0;
    while (i < found.items.len) : (i += 1) {
        const link = try l.follow(io, host, batch, found.items[i]) orelse continue;
        try l.discover(io, batch, link.path, &found);
    }
}

/// Whether the root's identity is known, reading it if it was not.
fn rooted(l: *Links, io: Io, batch: *Batch) Error!bool {
    if (l.identity != null) return true;
    l.identity = identityOf(io, l.root) catch |err| switch (err) {
        error.Refused => {
            try l.postpone(io, batch);
            return false;
        },
        else => |e| return e,
    };
    return l.identity != null;
}

/// Appends every link below `dir` to `found`, leaving out what the filter
/// prunes. Links are listed, not walked through: `followBelow` decides
/// which to go into.
fn discover(l: *Links, io: Io, batch: *Batch, dir: []const u8, found: *std.ArrayList([]u8)) Error!void {
    const Finding = struct {
        l: *Links,
        found: *std.ArrayList([]u8),
        io: Io,
        batch: *Batch,
        /// The entries of one directory come one after another.
        last: *names.Last,

        const Self = @This();

        fn visit(f: Self, entry: walk.Entry) walk.Ended!walk.Step {
            if (try f.l.prunesIn(f.io, f.last, entry.path)) return .over;
            switch (entry.kind) {
                .directory => return if (f.l.filter.ends(f.l.root, entry.path)) .over else .into,
                .sym_link => {
                    const owned = try f.l.gpa.dupe(u8, entry.path);
                    errdefer f.l.gpa.free(owned);
                    try f.found.append(f.l.gpa, owned);
                    return .over;
                },
                else => return .over,
            }
        }

        /// One that is not ours to list holds nothing to follow. One refused
        /// for the moment is listed again later.
        fn hole(f: Self, _: []const u8, refused: walk.Refused) walk.Ended!void {
            if (!refusal.lasts(refused)) try f.l.postpone(f.io, f.batch);
        }
    };
    var last: names.Last = .{};
    try walk.treeWithHoles(Finding, false, Finding.visit, Finding.hole, l.gpa, io, dir, .{ .l = l, .found = found, .io = io, .batch = batch, .last = &last });
}

/// Follows the link at `subject` if it leads somewhere the watch does
/// not reach yet, registering its target through `host`. Returns the
/// link, or the one already followed there.
///
/// A link past `max`, or one whose target the system refuses to watch,
/// is a hole in the watch and is reported `Kind.unwatched`. A link that
/// leads to no directory, or to one the watch reaches another way, is
/// remembered as idle. One refused for the moment is put off: `postpone`.
pub fn follow(l: *Links, io: Io, host: *Host, batch: *Batch, subject: []const u8) Error!?*Link {
    if (l.filter.ends(l.root, subject) or try l.prunes(io, subject)) return null;
    if (!try l.rooted(io, batch)) return null;
    const verdict = l.consider(io, subject) catch |err| switch (err) {
        error.Refused => {
            try l.postpone(io, batch);
            return null;
        },
        else => |e| return e,
    };
    switch (verdict) {
        .none => return null,
        .followed => |link| return link,
        .idle, .reached => {
            try l.remember(subject);
            return null;
        },
        .full => {
            try batch.trouble(l.gpa, io, l.owner, subject, .link_limit, .directory);
            return null;
        },
        .follow => |found| {
            const id = host.issue() catch {
                l.gpa.free(found.target);
                try batch.trouble(l.gpa, io, l.owner, subject, .ids_exhausted, .directory);
                return null;
            };
            const link = try l.adopt(subject, found.target, found.identity, id);
            host.register(io, link) catch |err| {
                const why = link.refusal;
                l.forget(link);
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return error.Canceled,
                    error.Refused => try l.postpone(io, batch),
                    error.Ended => try batch.trouble(l.gpa, io, l.owner, subject, why orelse .{ .system = null }, .directory),
                }
                return null;
            };
            return link;
        },
    }
}

/// Makes the record of a link about to be followed, taking `target`.
fn adopt(l: *Links, subject: []const u8, target: []u8, identity: Identity, id: WatchId) Allocator.Error!*Link {
    // `consider` says `full` at the ceiling, so a link adopted is within it.
    assert(!l.full(), "!l.full()");
    errdefer l.gpa.free(target);
    try l.followed.ensureUnusedCapacity(l.gpa, 1);
    const link = try l.gpa.create(Link);
    errdefer l.gpa.destroy(link);
    const owned = try l.gpa.dupe(u8, subject);
    link.* = .{
        .links = l,
        .id = id,
        .path = owned,
        .target = target,
        .identity = identity,
        .seen = l.round,
        .alias = .{ .identity_override = l.identity_override, .owner = l.owner, .root = l.root, .filter = &l.filter, .physical = target, .logical = owned },
    };
    l.followed.appendAssumeCapacity(link);
    return link;
}

/// Drops the record of a link that was never registered, or no longer is.
fn forget(l: *Links, link: *Link) void {
    for (l.followed.items, 0..) |held, i| {
        if (held != link) continue;
        _ = l.followed.orderedRemove(i);
        break;
    }
    l.gpa.free(link.path);
    l.gpa.free(link.target);
    l.gpa.destroy(link);
}

/// Lets go of `link` and of every link followed below it.
fn unfollow(l: *Links, io: Io, host: *Host, link: *Link) void {
    var i: usize = l.followed.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= l.followed.items.len) continue;
        const below = l.followed.items[i];
        if (below == link or !path_cmp.within(link.path, below.path)) continue;
        host.unregister(io, below.id);
        l.forget(below);
    }
    host.unregister(io, link.id);
    l.forget(link);
}

fn remember(l: *Links, subject: []const u8) Allocator.Error!void {
    if (l.isIdle(subject)) return;
    _ = try l.idle.put(l.gpa, subject, {});
}

fn isIdle(l: *const Links, subject: []const u8) bool {
    return l.idle.get(subject) != null;
}

/// Forgets the idle links at `subject`, or at and below it.
fn wake(l: *Links, subject: []const u8, below: bool) void {
    if (!below) {
        if (l.idle.get(subject)) |node| l.idle.remove(l.gpa, node);
        return;
    }
    var gone = l.idle.below(subject);
    while (gone.next()) |node| l.idle.remove(l.gpa, node);
}

/// Whether a followed link still leads where it was followed to, and is
/// still something the watch is about. One that cannot be asked for the
/// moment is taken to, and looked at again later.
fn stands(l: *Links, io: Io, batch: *Batch, link: *const Link) Error!bool {
    if (l.filter.ends(l.root, link.path) or try l.prunes(io, link.path)) return false;
    return leadsBack(io, link) catch |err| switch (err) {
        error.Refused => {
            try l.postpone(io, batch);
            return true;
        },
        else => |e| return e,
    };
}

fn leadsBack(io: Io, link: *const Link) LookError!bool {
    const named = Io.Dir.cwd().statFile(io, link.path, .{ .follow_symlinks = false }) catch |err| {
        try absent(err);
        return false;
    };
    if (named.kind != .sym_link) return false;
    const now = (try identityOf(io, link.path)) orelse return false;
    return now.eql(link.identity);
}

/// Looks again at the followed links at `subject`, or at and below it:
/// one that is gone, or leads somewhere else now, is let go with what it
/// led to, and followed again where it leads now. Whether any went.
///
/// Each link is asked where it leads once, and one followed here not again:
/// a link that is changed for as long as this goes on does not keep it going.
/// Where it leads by the end is told by a change that is still to be read,
/// which has it looked at then.
fn recheck(l: *Links, io: Io, host: *Host, batch: *Batch, subject: []const u8, below: bool) Error!bool {
    var went = false;
    l.round += 1;
    var i: usize = 0;
    while (i < l.followed.items.len) {
        const link = l.followed.items[i];
        const named = if (below) path_cmp.within(subject, link.path) else path_cmp.eql(subject, link.path);
        if (!named or link.seen == l.round or try l.stands(io, batch, link)) {
            link.seen = l.round;
            i += 1;
            continue;
        }
        const spelled = try l.gpa.dupe(u8, link.path);
        defer l.gpa.free(spelled);
        l.unfollow(io, host, link);
        went = true;
        // A link changed to lead somewhere else is followed there.
        if (try l.follow(io, host, batch, spelled)) |again| try l.followBelow(io, host, batch, again.path);
        // The list shrank by an unknown number of entries below this one, and
        // may have grown by links that need no look.
        i = 0;
    }
    return went;
}

/// Follows, where they can be now, the idle links.
fn retry(l: *Links, io: Io, host: *Host, batch: *Batch) Error!void {
    var waited = l.idle;
    l.idle = .empty;
    defer waited.deinit(l.gpa);
    var each = waited.all();
    while (each.next()) |node| {
        if (try l.follow(io, host, batch, node.path)) |link| try l.followBelow(io, host, batch, link.path);
    }
}

/// Follows what changed under the watch since the last time: links that
/// appeared, links that changed or went, and directories that arrived
/// with links in them. `notes` may hold other watches' notes, which are
/// passed over. What was refused in passing is looked at again when it is
/// `due`, and what changed meanwhile is followed as it comes.
pub fn settle(l: *Links, io: Io, host: *Host, batch: *Batch, notes: []const Batch.Note, due: bool) Error!void {
    errdefer l.stale = true;
    if (l.stale and (due or !l.owed)) return l.refresh(io, host, batch);
    var went = false;
    // Borrows the notes' paths.
    var walked: path_cmp.Set(void) = .empty;
    defer walked.deinit(l.gpa);
    for (notes) |item| {
        if (item.id != l.owner or l.covered(&walked, item.path)) continue;
        if (try l.noted(io, host, batch, item, &walked)) went = true;
    }
    if (went) try l.retry(io, host, batch);
}

/// Looks at every link again: the ones followed, the idle ones, and
/// every link anywhere under the root.
///
/// One that finds nothing refused any more says `overflow` again: nothing
/// told what changed under a link that was not followed.
pub fn refresh(l: *Links, io: Io, host: *Host, batch: *Batch) Error!void {
    errdefer l.stale = true;
    l.stale = false;
    _ = try l.recheck(io, host, batch, l.root, true);
    try l.retry(io, host, batch);
    try l.followBelow(io, host, batch, l.root);
    if (l.stale or !l.owed) return;
    try batch.deferChange(l.gpa, io, l.owner, l.root, .overflow, null, .directory);
    l.owed = false;
}

/// Whether `subject` is one of the directories `walked` or below one. Every
/// link there was looked at after the change that is noted of it.
fn covered(l: *const Links, walked: *const path_cmp.Set(void), subject: []const u8) bool {
    if (walked.count() == 0) return false;
    var at: ?[]const u8 = subject;
    while (at) |dir| : (at = std.Io.Dir.path.dirname(dir)) {
        if (walked.contains(dir)) return true;
        if (dir.len <= l.root.len) return false;
    }
    return false;
}

/// What one change means for the links. Whether a followed link went. A
/// directory all of whose links were looked at for it is put in `walked`.
fn noted(l: *Links, io: Io, host: *Host, batch: *Batch, item: Batch.Note, walked: *path_cmp.Set(void)) Error!bool {
    switch (item.kind) {
        // Retargeting a link in place shows as a change to its metadata
        // on the backends that compare listings.
        .modified, .attributes => {
            if (l.find(item.path) != null) return l.recheck(io, host, batch, item.path, false);
            if (!l.isIdle(item.path)) return false;
            l.wake(item.path, false);
            if (try l.follow(io, host, batch, item.path)) |link| try l.followBelow(io, host, batch, link.path);
            return false;
        },
        // A name that went may be back already: FSEvents can report a
        // link replaced in one breath as removed while the new one stands.
        .removed, .created, .renamed => {
            l.wake(item.path, true);
            const went = try l.recheck(io, host, batch, item.path, true);
            const named = Io.Dir.cwd().statFile(io, item.path, .{ .follow_symlinks = false }) catch |err| {
                absent(err) catch |refused| switch (refused) {
                    error.Refused => try l.postpone(io, batch),
                    else => |e| return e,
                };
                return went;
            };
            switch (named.kind) {
                .sym_link => {
                    const link = try l.follow(io, host, batch, item.path) orelse return went;
                    try l.followBelow(io, host, batch, link.path);
                },
                .directory => try l.followBelow(io, host, batch, item.path),
                else => return went,
            }
            try walked.put(l.gpa, item.path, {});
            return went;
        },
        .closed, .existing, .overflow, .unwatched => return false,
    }
}

/// Replaces the filter the links are judged by. The registrations keep
/// asking it; the caller refilters them and then refreshes.
pub fn refilter(l: *Links, next: Filter) Allocator.Error!void {
    const replacement = try CompiledFilter.recompile(l.gpa, next, l.filter.policy);
    l.filter.deinit();
    l.filter = replacement;
}

test "a link is followed only into a directory the watch does not reach" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/sub");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/plain", .data = "x" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const root = try std.Io.Dir.path.join(gpa, &.{ base, "root" });
    defer gpa.free(root);

    const Case = struct { link: []const u8, target: []const u8, verdict: std.meta.Tag(Verdict) };
    const cases = [_]Case{
        .{ .link = "back", .target = "root", .verdict = .reached },
        .{ .link = "inside", .target = "root/sub", .verdict = .reached },
        .{ .link = "above", .target = ".", .verdict = .reached },
        .{ .link = "out", .target = "outside", .verdict = .follow },
        .{ .link = "to-file", .target = "file", .verdict = .idle },
        .{ .link = "dangling", .target = "missing", .verdict = .idle },
    };
    for (cases) |case| {
        const target = try std.Io.Dir.path.join(gpa, &.{ base, case.target });
        defer gpa.free(target);
        const at = try std.Io.Dir.path.join(gpa, &.{ "root", case.link });
        defer gpa.free(at);
        tmp.dir.symLink(io, target, at, .{ .is_directory = case.verdict != .idle }) catch |err| {
            // Windows asks for a privilege to make a symbolic link.
            if (builtin.target.os.tag == .windows) return error.SkipZigTest;
            return err;
        };
    }

    // Nothing is followed here, so nothing is registered or let go.
    const Idle = struct {
        fn issue(_: *Host) Host.IssueError!WatchId {
            unreachable;
        }
        fn register(_: Io, _: *Host, _: *Link) Host.RegisterError!void {
            unreachable;
        }
        fn unregister(_: Io, _: *Host, _: WatchId) void {}
    };
    var idle: Host = .{ .issue_fn = Idle.issue, .register_fn = Idle.register, .unregister_fn = Idle.unregister };
    const l = (try create(gpa, io, .fromRaw(0), root, .none, .{}, null, 64)) orelse return error.SkipZigTest;
    defer l.destroy(io, &idle);
    for (cases) |case| {
        const subject = try std.Io.Dir.path.join(gpa, &.{ root, case.link });
        defer gpa.free(subject);
        const verdict = try l.consider(io, subject);
        defer if (verdict == .follow) gpa.free(verdict.follow.target);
        try expect.equal(case.verdict, std.meta.activeTag(verdict));
    }
    const plain = try std.Io.Dir.path.join(gpa, &.{ root, "plain" });
    defer gpa.free(plain);
    try expect.equal(Verdict.none, try l.consider(io, plain));

    // Past the most a watch follows, the one link that would be followed is not.
    l.limit = .init(0);
    const out = try std.Io.Dir.path.join(gpa, &.{ root, "out" });
    defer gpa.free(out);
    try expect.equal(Verdict.full, try l.consider(io, out));
}

test "a directory that cannot be listed hides no link outside it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const shakedown = @import("shakedown");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A level at a time, so `shut` is listed before `open/deep` is.
    try tmp.dir.createDirPath(io, "root/shut");
    try tmp.dir.createDirPath(io, "root/open/deep");
    try tmp.dir.createDirPath(io, "outside");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const root = try std.Io.Dir.path.join(gpa, &.{ base, "root" });
    defer gpa.free(root);
    const shut = try std.Io.Dir.path.join(gpa, &.{ root, "shut" });
    defer gpa.free(shut);
    const target = try std.Io.Dir.path.join(gpa, &.{ base, "outside" });
    defer gpa.free(target);
    const at = try std.Io.Dir.path.join(gpa, &.{ "root", "open", "deep", "link" });
    defer gpa.free(at);
    tmp.dir.symLink(io, target, at, .{ .is_directory = true }) catch |err| {
        // Windows asks for a privilege to make a symbolic link.
        if (builtin.target.os.tag == .windows) return error.SkipZigTest;
        return err;
    };
    const Idle = struct {
        fn issue(_: *Host) Host.IssueError!WatchId {
            unreachable;
        }
        fn register(_: Io, _: *Host, _: *Link) Host.RegisterError!void {
            unreachable;
        }
        fn unregister(_: Io, _: *Host, _: WatchId) void {}
    };
    var idle: Host = .{ .issue_fn = Idle.issue, .register_fn = Idle.register, .unregister_fn = Idle.unregister };
    for ([_]anyerror{ error.NameTooLong, error.SystemResources }) |failure| {
        const l = (try create(gpa, io, .fromRaw(0), root, .none, .{}, null, 64)) orelse return error.SkipZigTest;
        defer l.destroy(io, &idle);
        var batch: Batch = .init(.{});
        defer batch.deinit(gpa);
        const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .exact = shut } } },
            .fault = .{ .fail = failure },
            .times = 0,
        }} });
        defer fio.deinit();
        var found: std.ArrayList([]u8) = .empty;
        defer {
            for (found.items) |item| gpa.free(item);
            found.deinit(gpa);
        }
        try l.discover(fio.io(), &batch, root, &found);
        try expect.equal(@as(usize, 1), found.items.len);
        // Refused for the moment, it is looked into again.
        try expect.equal(failure == error.SystemResources, l.stale);
    }
}

test "looking for links asks once of each directory how it compares names" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    for (0..40) |i| {
        var buffer: [16]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&buffer, "{d}", .{i}), .data = "" });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&buffer, "sub/{d}", .{i}), .data = "" });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const Idle = struct {
        fn issue(_: *Host) Host.IssueError!WatchId {
            unreachable;
        }
        fn register(_: Io, _: *Host, _: *Link) Host.RegisterError!void {
            unreachable;
        }
        fn unregister(_: Io, _: *Host, _: WatchId) void {}
    };
    var idle: Host = .{ .issue_fn = Idle.issue, .register_fn = Idle.register, .unregister_fn = Idle.unregister };
    const l = (try create(gpa, io, .fromRaw(0), root, .{ .ignore = &.{"skip"} }, .{}, null, 64)) orelse return error.SkipZigTest;
    defer l.destroy(io, &idle);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    var found: std.ArrayList([]u8) = .empty;
    defer found.deinit(gpa);
    const before = names.test_access.reads;
    try l.discover(io, &batch, root, &found);
    try expect.equal(@as(usize, 2), names.test_access.reads - before);
    try expect.equal(@as(usize, 0), found.items.len);
}

test "a tree that appears is looked through once for links, however many of its directories are noted" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const shakedown = @import("shakedown");
    const sep = std.Io.Dir.path.sep_str;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b/c/d/e");
    try tmp.dir.createDirPath(io, "ab");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const Idle = struct {
        fn issue(_: *Host) Host.IssueError!WatchId {
            unreachable;
        }
        fn register(_: Io, _: *Host, _: *Link) Host.RegisterError!void {
            unreachable;
        }
        fn unregister(_: Io, _: *Host, _: WatchId) void {}
    };
    var idle: Host = .{ .issue_fn = Idle.issue, .register_fn = Idle.register, .unregister_fn = Idle.unregister };
    const l = (try create(gpa, io, .fromRaw(0), root, .none, .{}, null, 64)) orelse return error.SkipZigTest;
    defer l.destroy(io, &idle);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);

    const made = [_][]const u8{ "a", "a" ++ sep ++ "b", "a" ++ sep ++ "b" ++ sep ++ "c", "a" ++ sep ++ "b" ++ sep ++ "c" ++ sep ++ "d", "ab" };
    var notes: std.ArrayList(Batch.Note) = .empty;
    defer {
        for (notes.items) |item| gpa.free(item.path);
        notes.deinit(gpa);
    }
    for (made) |name| {
        try notes.ensureUnusedCapacity(gpa, 1);
        notes.appendAssumeCapacity(.{ .id = l.owner, .path = try std.Io.Dir.path.join(gpa, &.{ root, name }), .kind = .created });
    }
    const fio = try shakedown.FaultIo.init(gpa, io, .{});
    defer fio.deinit();
    try l.settle(fio.io(), &idle, &batch, notes.items, false);
    // Each of the six directories, one time.
    try expect.equal(@as(u64, 6), fio.count(.dirOpenDir));
}

test "a link that changes as often as it is followed is followed once by each look" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const root = try std.Io.Dir.path.join(gpa, &.{ base, "root" });
    defer gpa.free(root);
    const subject = try std.Io.Dir.path.join(gpa, &.{ root, "link" });
    defer gpa.free(subject);

    // Its target is another as soon as a registration on the last one stands.
    const Restless = struct {
        host: Host = .{ .issue_fn = issue, .register_fn = register, .unregister_fn = unregister },
        dir: Io.Dir,
        base: []const u8,
        issued: u32 = 1,
        /// How often it still changes, so that a look with no end has one.
        changes: usize = 0,
        now: usize = 0,
        made: bool = false,

        const Self = @This();
        const targets = [_][]const u8{ "one", "two" };

        fn of(h: *Host) *Self {
            return @alignCast(@fieldParentPtr("host", h));
        }
        fn lead(s: *Self) !void {
            s.now = 1 - s.now;
            const target = try std.Io.Dir.path.join(testing.allocator, &.{ s.base, targets[s.now] });
            defer testing.allocator.free(target);
            // A link to a directory is a directory to Windows, which removes
            // it as one. The first time there is none.
            if (s.made) {
                if (builtin.target.os.tag == .windows) try s.dir.deleteDir(testing.io, "root/link") else try s.dir.deleteFile(testing.io, "root/link");
            }
            try s.dir.symLink(testing.io, target, "root/link", .{ .is_directory = true });
            s.made = true;
        }

        fn issue(h: *Host) Host.IssueError!WatchId {
            of(h).issued += 1;
            return .fromRaw(of(h).issued);
        }
        fn register(_: Io, h: *Host, _: *Link) Host.RegisterError!void {
            const s = of(h);
            if (s.changes == 0) return;
            s.changes -= 1;
            s.lead() catch return error.Refused;
        }
        fn unregister(_: Io, _: *Host, _: WatchId) void {}
    };
    for (Restless.targets) |name| try tmp.dir.createDirPath(io, name);
    var restless: Restless = .{ .dir = tmp.dir, .base = base };
    restless.lead() catch |err| {
        // Windows asks for a privilege to make a symbolic link.
        if (builtin.target.os.tag == .windows) return error.SkipZigTest;
        return err;
    };
    const l = (try create(gpa, io, .fromRaw(0), root, .none, .{}, null, 64)) orelse return error.SkipZigTest;
    defer l.destroy(io, &restless.host);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    try l.followBelow(io, &restless.host, &batch, root);
    try expect.equal(@as(usize, 1), l.followed.items.len);

    try restless.lead();
    restless.changes = 8;
    try testing.expect(try l.recheck(io, &restless.host, &batch, subject, false));
    try expect.equal(@as(usize, 7), restless.changes);
    // The change made meanwhile is noted, and has it looked at again.
    restless.changes = 0;
    try testing.expect(try l.recheck(io, &restless.host, &batch, subject, false));
    try testing.expectEqualStrings(Restless.targets[restless.now], std.Io.Dir.path.basename(l.followed.items[0].target));
    try testing.expect(!try l.recheck(io, &restless.host, &batch, subject, false));
}

test "a link that is not followed costs the same to find among many as among few" {
    const sep = std.Io.Dir.path.sep_str;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const Unused = struct {
        fn issue(_: *Host) Host.IssueError!WatchId {
            unreachable;
        }
        fn register(_: Io, _: *Host, _: *Link) Host.RegisterError!void {
            unreachable;
        }
        fn unregister(_: Io, _: *Host, _: WatchId) void {}
    };
    var unused: Host = .{ .issue_fn = Unused.issue, .register_fn = Unused.register, .unregister_fn = Unused.unregister };

    var cost: [2]usize = undefined;
    for ([_]usize{ 16, 256 }, &cost) |links, *looks| {
        const l = (try create(gpa, io, .fromRaw(0), root, .none, .{}, null, 64)) orelse return error.SkipZigTest;
        defer l.destroy(io, &unused);
        for (0..links) |i| {
            const subject = try gpa.print("{s}" ++ sep ++ "d{d}" ++ sep ++ "link", .{ root, i });
            defer gpa.free(subject);
            for (0..2) |_| try l.remember(subject);
        }
        try expect.equal(links, l.idle.count());
        const paths = .{
            .file = try std.Io.Dir.path.join(gpa, &.{ root, "file" }),
            .link = try std.Io.Dir.path.join(gpa, &.{ root, "d1", "link" }),
            .dir = try std.Io.Dir.path.join(gpa, &.{ root, "d2" }),
        };
        defer inline for (.{ paths.file, paths.link, paths.dir }) |path| gpa.free(path);

        const before = path_cmp.test_access.looks;
        try std.testing.expect(!l.isIdle(paths.file) and l.isIdle(paths.link));
        l.wake(paths.file, true);
        l.wake(paths.dir, false);
        try expect.equal(links, l.idle.count());
        // A link by its own name, and one by that of the directory it is in.
        l.wake(paths.link, false);
        try expect.equal(links - 1, l.idle.count());
        l.wake(paths.dir, true);
        try expect.equal(links - 2, l.idle.count());
        looks.* = path_cmp.test_access.looks - before;
        try std.testing.expect(l.idle.sound());
    }
    // A hash that lands beside another costs a comparison or two.
    try std.testing.expect(cost[1] <= 2 * cost[0]);
}

test "one directory has one identity by every name, and another has its own" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "one/inner");
    try tmp.dir.createDirPath(io, "two");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const one = try std.Io.Dir.path.join(gpa, &.{ root, "one" });
    defer gpa.free(one);
    const again = try std.Io.Dir.path.join(gpa, &.{ root, "one", "inner", ".." });
    defer gpa.free(again);
    const two = try std.Io.Dir.path.join(gpa, &.{ root, "two" });
    defer gpa.free(two);
    const missing = try std.Io.Dir.path.join(gpa, &.{ root, "missing" });
    defer gpa.free(missing);

    const first = (try identityOf(io, one)).?;
    try std.testing.expect(first.eql((try identityOf(io, again)).?));
    try std.testing.expect(!first.eql((try identityOf(io, two)).?));
    try std.testing.expect(try identityOf(io, missing) == null);
}
