//! How many entries each watched directory holds, against
//! `lookout.Watcher.Options.max_dir_entries`.
//!
//! The backends that compare directory listings know when a directory is
//! past the budget because the listing itself is truncated -- see
//! `Snapshot.truncated`. The backends the kernel names entries for do
//! not list anything, so for them the count is kept here: seeded once by
//! reading the directory, moved by the creations and removals the kernel
//! reports, and read again when the system says it lost some of them.
//!
//! It exists so that the signal a caller handles is the same one on
//! every platform. It is counted per directory and not per watch: a
//! recursive watch over twenty directories of three hundred entries is
//! twenty directories inside a budget of a thousand, not one of six
//! thousand past it.

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const WatchId = @import("types.zig").WatchId;
const path = @import("path.zig");
const PathTree = @import("path/tree.zig").PathTree;

const Budget = @This();

gpa: Allocator,
/// Mirrors `lookout.Watcher.Options.max_dir_entries`: a directory holding
/// more entries than this is past the budget, and one holding exactly this
/// many is not.
limit: aegis.bounded.Limit(usize),
/// The entries of each directory the backend has been told about, by
/// name: a set, so that a creation reported twice, or a removal of a
/// name never counted, moves nothing. Names owned here, compared as the file
/// system compares them. By directory, so that one that has gone takes what
/// was below it along and no other directory is looked at.
counts: PathTree(Remembered),
/// The directories the walk under way started counting, and so the only
/// ones whose entries it adds. Keys are the paths `counts` holds. See `begin`.
walking: path.Set(void),

/// One directory's entries, by name.
pub const Names = path.Set(void);

const Remembered = struct {
    names: Names = .empty,
    complete: bool = true,
    /// The watches that were told that the directory is past the budget, and
    /// not yet that it is within it again. See `owes`.
    told: std.ArrayList(WatchId) = .empty,

    fn deinit(r: *Remembered, gpa: Allocator) void {
        freeNames(gpa, &r.names);
        r.told.deinit(gpa);
    }

    /// Takes a whole listing for what was counted.
    fn renew(r: *Remembered, gpa: Allocator, names: Names) void {
        freeNames(gpa, &r.names);
        r.names = names;
        r.complete = true;
    }

    fn unsay(r: *Remembered, id: WatchId) void {
        const at = std.mem.findScalar(WatchId, r.told.items, id) orelse return;
        _ = r.told.swapRemove(at);
    }
};

/// What happened to a directory's entry count.
pub const Move = enum { appeared, vanished, unchanged };

/// Where a directory stands against the budget. `unknown` where it cannot be
/// listed, so that what it holds is not known.
pub const Standing = enum { within, past, unknown };

pub fn init(gpa: Allocator, max: usize) Budget {
    return .{ .gpa = gpa, .limit = .init(max), .counts = .empty, .walking = .empty };
}

pub fn deinit(b: *Budget) void {
    var all = b.counts.all();
    while (all.next()) |counted| counted.value.?.deinit(b.gpa);
    b.counts.deinit(b.gpa);
    b.walking.deinit(b.gpa);
    b.* = undefined;
}

/// How many entries `dir` is counted as holding, when it is counted.
pub fn count(b: *const Budget, dir: []const u8) ?usize {
    const names = b.counts.getPtr(dir) orelse return null;
    return names.names.count();
}

/// Counts what `dir` holds now, so that a directory that is already too
/// big says so at the first sign of life rather than after the budget's
/// worth of changes.
///
/// A directory already counted is read again and its count replaced, as
/// `begin` counts it again from a walk: what another watch left may be
/// only what it heard. A failed read retains the old names as uncertain.
pub fn seed(b: *Budget, io: Io, dir: []const u8) Allocator.Error!void {
    var names = namesIn(b.gpa, io, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Incomplete => {
            if (b.counts.getPtr(dir)) |remembered| {
                remembered.complete = false;
                return;
            }
            _ = try b.counts.put(b.gpa, dir, .{ .complete = false });
            return;
        },
    };
    errdefer freeNames(b.gpa, &names);
    if (b.counts.getPtr(dir)) |remembered| return remembered.renew(b.gpa, names);
    _ = try b.counts.put(b.gpa, dir, .{ .names = names });
}

/// Starts accounting for a directory a tree walk is about to list.
/// `found` adds the entries from that same walk, avoiding a second
/// listing solely to establish the budget, and `end` closes the walk.
///
/// A directory already counted is counted again from what the walk finds:
/// the count is a set of names, so a second watch walking a folder another
/// holds counts each entry once, and the walk is the truth of what is
/// there. A watch parked on a folder for one name in it lets every other
/// change there go by, and the count it left is only what it heard.
pub fn begin(b: *Budget, dir: []const u8) Allocator.Error!void {
    try b.walking.ensureUnusedCapacity(b.gpa, 1);
    if (b.counts.get(dir)) |counted| {
        const remembered = &counted.value.?;
        for (remembered.names.keys()) |name| b.gpa.free(name);
        remembered.names.clearRetainingCapacity();
        remembered.complete = true;
        b.walking.putAssumeCapacity(counted.path, {});
        return;
    }
    const counted = try b.counts.put(b.gpa, dir, .{});
    b.walking.putAssumeCapacity(counted.path, {});
}

/// Accounts for one entry, `name`, an existing tree walk found in `dir`.
pub fn found(b: *Budget, dir: []const u8, name: []const u8) Allocator.Error!void {
    if (!b.walking.contains(dir)) return;
    const names = b.counts.getPtr(dir) orelse return;
    try addName(b.gpa, &names.names, name);
}

/// Closes the walk `begin` opened: what it counted is the count now.
pub fn end(b: *Budget) void {
    b.walking.clearRetainingCapacity();
}

/// Says that the walk could not list the whole of `dir`: what it counted of
/// it is not the count, and the next change there reads it from disk.
pub fn partial(b: *Budget, dir: []const u8) void {
    if (!b.walking.contains(dir)) return;
    if (b.counts.getPtr(dir)) |remembered| remembered.complete = false;
}

/// Closes a walk that ended before its end: which of the directories it
/// began it had listed whole is not known, so all are `partial`.
pub fn abandon(b: *Budget) void {
    for (b.walking.keys()) |dir| b.partial(dir);
    b.end();
}

/// Records what happened to the entry `name` of `dir` and answers how the
/// directory stands against the budget now. A directory nothing has been
/// said about yet is counted first, from disk, where the change already
/// is. Which watches are to be told is `owes`'s to say.
///
/// A name that appears is counted once however often it is reported,
/// and one that goes is uncounted only if it was counted: the count is
/// the folder's, whichever watch hears of the change, and whether or not
/// one heard of it before -- a watch parked on a folder for one name in
/// it, which lets every other change there go by, leaves the count as
/// true as any other.
pub fn note(b: *Budget, io: Io, dir: []const u8, name: []const u8, move: Move) Allocator.Error!Standing {
    if (b.counts.getPtr(dir)) |remembered| {
        if (!remembered.complete) {
            const fresh = namesIn(b.gpa, io, dir) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Incomplete => return .unknown,
            };
            remembered.renew(b.gpa, fresh);
            // The scan already includes this change.
            return b.standing(fresh.count());
        }
        const names = &remembered.names;
        switch (move) {
            .appeared => try addName(b.gpa, names, name),
            .vanished => if (names.fetchSwapRemove(name)) |kv| b.gpa.free(kv.key),
            .unchanged => {},
        }
        return b.standing(names.count());
    }

    // Publish only a complete listing. Until the counts take it, this scope
    // owns every entry name.
    var names = namesIn(b.gpa, io, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Incomplete => return .unknown,
    };
    errdefer freeNames(b.gpa, &names);
    _ = try b.counts.put(b.gpa, dir, .{ .names = names });
    return b.standing(names.count());
}

fn standing(b: *const Budget, entries: usize) Standing {
    b.limit.check(entries) catch return .past;
    return .within;
}

/// Whether the watch `id` is to be told how `dir` stands: once when it is
/// past the budget, once when it is within it again, and at each change for as
/// long as it cannot be listed. A watch taken on a directory that is past the
/// budget already is told at the first change there. `said` records that it
/// was, for which the room is made here.
pub fn owes(b: *Budget, dir: []const u8, id: WatchId, stands: Standing) Allocator.Error!bool {
    const remembered = b.counts.getPtr(dir) orelse return stands != .within;
    const told = std.mem.findScalar(WatchId, remembered.told.items, id) != null;
    switch (stands) {
        .unknown => return true,
        .within => return told,
        .past => {
            if (told) return false;
            try remembered.told.ensureUnusedCapacity(b.gpa, 1);
            return true;
        },
    }
}

/// Records that the watch `id` was told what `owes` said it was to be.
pub fn said(b: *Budget, dir: []const u8, id: WatchId, stands: Standing) void {
    const remembered = b.counts.getPtr(dir) orelse return;
    switch (stands) {
        .unknown => {},
        .past => remembered.told.appendAssumeCapacity(id),
        .within => remembered.unsay(id),
    }
}

/// Drops `dir` and every directory under it, for a subtree that has gone.
/// `dir` may be the path of what is dropped.
pub fn forget(b: *Budget, dir: []const u8) void {
    var below = b.counts.below(dir);
    while (below.next()) |gone| b.drop(gone);
}

/// Forgets what the watch `id`, which has been removed, was told of `dir` and
/// every directory under it that is still counted.
pub fn leave(b: *Budget, dir: []const u8, id: WatchId) void {
    var below = b.counts.below(dir);
    while (below.next()) |held| held.value.?.unsay(id);
}

/// Drops the counts of `dir` and every directory under it that no watch
/// left counts, for a watch that has been removed. `counted(context,
/// counted_dir)` says whether another watch still counts one.
///
/// A folder another watch still reaches keeps its count. Dropping it,
/// as `forget` does, had the next change there count the folder again
/// from disk -- which by then held entries whose changes were still on
/// their way.
pub fn release(
    b: *Budget,
    comptime Context: type,
    comptime counted: fn (Context, []const u8) bool,
    dir: []const u8,
    context: Context,
) void {
    var below = b.counts.below(dir);
    while (below.next()) |held| {
        if (!counted(context, held.path)) b.drop(held);
    }
}

fn drop(b: *Budget, gone: *PathTree(Remembered).Node) void {
    _ = b.walking.swapRemove(gone.path);
    gone.value.?.deinit(b.gpa);
    b.counts.remove(b.gpa, gone);
}

/// For a test: the count of `dir` as a lost read would leave it, `real`
/// names forgotten and `made_up` names that are not on disk in their
/// place (a NUL is in no real name). A directory not counted is left
/// alone.
pub fn misread(b: *Budget, dir: []const u8, forget_real: bool, made_up: usize) Allocator.Error!void {
    const remembered = b.counts.getPtr(dir) orelse return;
    const names = &remembered.names;
    var i: usize = 0;
    while (i < names.count()) {
        const name = names.keys()[i];
        if (forget_real or std.mem.findScalar(u8, name, 0) != null) {
            b.gpa.free(name);
            names.swapRemoveAt(i);
        } else i += 1;
    }
    const prefix = "\x00made-up ";
    var buf: [32]u8 = undefined;
    comptime aegis.assert.invariant(prefix.len + std.fmt.count("{d}", .{std.math.maxInt(usize)}) <= buf.len, "prefix.len + std.fmt.count(\"{d}\", .{std.math.maxInt(usize)}) <= buf.len");
    for (0..made_up) |k| {
        const name = std.mem.print(&buf, prefix ++ "{d}", .{k}) catch aegis.assert.never("the assertion above sizes the buffer for the prefix and any usize");
        try addName(b.gpa, names, name);
    }
}

/// Reads again from disk the entries of every directory `stale(context,
/// dir)` names, for a read that was lost.
///
/// The entries are kept by the changes a watch is told about, so a read
/// the system lost -- a queue that overflowed, a buffer it could not
/// hold, a stream it lost track of -- leaves them short of, or past, what
/// the directory holds. Reading the directory again is the one way back
/// to what it holds. A change made after the loss and before this read,
/// and read after it, finds its name already there, or already gone, and
/// moves nothing. A failed read keeps the entries it had and marks them
/// uncertain; the next change retries the read and reports overflow
/// until a complete listing establishes the budget again.
pub fn reread(
    b: *Budget,
    comptime Context: type,
    comptime stale: fn (Context, []const u8) bool,
    io: Io,
    context: Context,
) void {
    var all = b.counts.all();
    while (all.next()) |counted| {
        if (!stale(context, counted.path)) continue;
        const remembered = &counted.value.?;
        const fresh = namesIn(b.gpa, io, counted.path) catch {
            remembered.complete = false;
            continue;
        };
        remembered.renew(b.gpa, fresh);
    }
}

/// Whether the count of `dir` rests on what `loser` reads, on a backend
/// that hands every watch its own copy of each change: `loser` reaches
/// `dir`, and no watch with a lower id reaches it and keeps every entry
/// in it. That one's copy of each change there is the one `counter`
/// counts, and a read `loser` lost took nothing from it -- reading such
/// a count again would only count a second time the changes that watch
/// has still to read.
///
/// `watches` is a slice of anything with an `id` field, a `reach()`
/// returning `?Reach` (`null` for a watch that reaches no directory),
/// and a `filter` whose `isEmpty()` says it keeps every entry. `loser`
/// is one of them.
pub fn restsOn(watches: anytype, loser: anytype, dir: []const u8) bool {
    const reach = loser.reach() orelse return false;
    if (!reach.covers(dir)) return false;
    for (watches) |other| {
        if (rank(other.id) >= rank(loser.id)) continue;
        const other_reach = other.reach() orelse continue;
        if (other_reach.covers(dir) and other.filter.isEmpty()) return false;
    }
    return true;
}

/// How far one watch's own reads reach, on a backend that hands every
/// watch its own copy of each change: Windows, where each watch posts its
/// reads on a directory handle of its own, however many other handles
/// are open on the same directory.
pub const Reach = struct {
    /// The directory the reads are posted on.
    dir: []const u8,
    /// Whether they are told about everything below `dir` as well.
    recursive: bool,

    /// Whether a change to an entry of `dir` reaches this watch.
    pub fn covers(r: Reach, dir: []const u8) bool {
        return if (r.recursive) path.within(r.dir, dir) else path.eql(r.dir, dir);
    }
};

/// Of several watches that each read their own copy of one change, the
/// one whose copy is counted.
///
/// Counting every copy counts one entry once per watch that reads it, so
/// a folder two watches share reaches its budget at half its size -- and
/// the budget is the folder's, not the watches'. The copy that counts is
/// the one read by the lowest id of the watches that `reads` says the
/// change reached and kept: a choice each copy can make alone, without
/// knowing whether the others have been read yet, so the change is
/// counted once whatever order the copies are read in.
///
/// `Item` is anything with an `id` field, an integer or an enum.
/// `reads(context, watch)` answers for one of `watches`.
pub fn counter(
    comptime Item: type,
    comptime Context: type,
    comptime reads: fn (Context, Item) bool,
    watches: []const Item,
    context: Context,
) ?Item {
    var first: ?Item = null;
    for (watches) |watch| {
        if (!reads(context, watch)) continue;
        if (first) |so_far| {
            if (rank(watch.id) >= rank(so_far.id)) continue;
        }
        first = watch;
    }
    return first;
}

fn rank(id: anytype) u64 {
    return switch (@typeInfo(@TypeOf(id))) {
        .@"enum" => id.raw(),
        else => id,
    };
}

/// A complete directory listing. A partial read owns no published count.
fn namesIn(gpa: Allocator, io: Io, dir_path: []const u8) (Allocator.Error || error{Incomplete})!Names {
    var names: Names = .empty;
    errdefer freeNames(gpa, &names);
    var dir = Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return error.Incomplete;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return error.Incomplete) |entry| try addName(gpa, &names, entry.name);
    return names;
}

fn addName(gpa: Allocator, names: *Names, name: []const u8) Allocator.Error!void {
    const gop = try names.getOrPut(gpa, name);
    if (gop.found_existing) return;
    gop.key_ptr.* = gpa.dupe(u8, name) catch |err| {
        _ = names.swapRemove(name);
        return err;
    };
}

fn freeNames(gpa: Allocator, names: *Names) void {
    for (names.keys()) |name| gpa.free(name);
    names.deinit(gpa);
}

const testing = std.testing;
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");

test "a failed first budget count leaves no directory for the retry" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "entry", .data = "x" });

    // Exercise the map, directory path, listing and entry-name allocations.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var budget: Budget = .init(failing.allocator(), 8);
        defer budget.deinit();
        if (budget.note(testing.io, root, "entry", .appeared)) |_| {
            try expect.equal(@as(usize, 1), budget.count(root).?);
            break;
        } else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(@as(usize, 0), budget.counts.count());
            failing.fail_index = std.math.maxInt(usize);
            try expect.equal(Standing.within, try budget.note(testing.io, root, "entry", .appeared));
            try expect.equal(@as(usize, 1), budget.count(root).?);
        }
    }
}

test "a directory is counted once and then kept current" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "x" });

    var b: Budget = .init(gpa, 3);
    defer b.deinit();

    try b.seed(io, root);
    try expect.equal(@as(usize, 2), b.count(root).?);
    try expect.equal(Standing.within, try b.note(io, root, "c.txt", .appeared));
    try expect.equal(Standing.past, try b.note(io, root, "d.txt", .appeared));
    try expect.equal(Standing.within, try b.note(io, root, "d.txt", .vanished));
}

test "each directory has its own budget" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "one");
    try tmp.dir.createDirPath(io, "two");

    const one = try std.Io.Dir.path.join(gpa, &.{ root, "one" });
    defer gpa.free(one);
    const two = try std.Io.Dir.path.join(gpa, &.{ root, "two" });
    defer gpa.free(two);

    var b: Budget = .init(gpa, 2);
    defer b.deinit();

    // The first mention of a directory counts what is in it, because the
    // change being reported is already on disk by then.
    try b.seed(io, one);
    try b.seed(io, two);
    try expect.equal(Standing.within, try b.note(io, one, "a", .appeared));
    try expect.equal(Standing.within, try b.note(io, one, "b", .appeared));
    try expect.equal(Standing.past, try b.note(io, one, "c", .appeared));
    // The other directory has spent nothing of its own.
    try expect.equal(Standing.within, try b.note(io, two, "a", .appeared));

    b.forget(root);
    try expect.equal(@as(usize, 0), b.counts.count());
}

test "a watch removed leaves the counts another watch still holds" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "kept");
    try tmp.dir.createDirPath(io, "gone");
    const kept = try std.Io.Dir.path.join(gpa, &.{ root, "kept" });
    defer gpa.free(kept);
    const gone = try std.Io.Dir.path.join(gpa, &.{ root, "gone" });
    defer gpa.free(gone);

    var b: Budget = .init(gpa, 8);
    defer b.deinit();
    try b.seed(io, root);
    try b.seed(io, kept);
    try b.seed(io, gone);
    // A count that differs from what is on disk, so that a count read
    // again from disk would show.
    _ = try b.note(io, kept, "counted", .appeared);

    const Left = struct {
        dir: []const u8,
        const Self = @This();

        fn counts(left: Self, counted_dir: []const u8) bool {
            return path.eql(left.dir, counted_dir);
        }
    };
    b.release(Left, Left.counts, root, Left{ .dir = kept });
    try expect.equal(@as(usize, 1), b.counts.count());
    try expect.equal(@as(usize, 1), b.count(kept).?);
}

test "a lost read has its counts read again from disk, and only those" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "lost");
    try tmp.dir.createDirPath(io, "kept");
    const lost = try std.Io.Dir.path.join(gpa, &.{ root, "lost" });
    defer gpa.free(lost);
    const kept = try std.Io.Dir.path.join(gpa, &.{ root, "kept" });
    defer gpa.free(kept);

    var b: Budget = .init(gpa, 2);
    defer b.deinit();
    try b.seed(io, lost);
    try b.seed(io, kept);
    // Three entries each, which neither count was told about.
    for ([_][]const u8{ "lost/a", "lost/b", "lost/c", "kept/a", "kept/b", "kept/c" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }

    const Lost = struct {
        dir: []const u8,
        const Self = @This();

        fn stale(l: Self, dir: []const u8) bool {
            return path.eql(l.dir, dir);
        }
    };
    b.reread(Lost, Lost.stale, io, Lost{ .dir = lost });
    try expect.equal(@as(usize, 3), b.count(lost).?);
    try expect.equal(@as(usize, 0), b.count(kept).?);
    // And the next change is measured against what is there.
    try expect.equal(Standing.past, try b.note(io, lost, "d", .appeared));
}

test "a count rests on the lowest watch that keeps every entry" {
    const Keeps = struct {
        all: bool,
        const Self = @This();

        fn isEmpty(k: Self) bool {
            return k.all;
        }
    };
    const Watch = struct {
        id: u32,
        within: ?Reach,
        filter: Keeps,
        const Self = @This();

        fn reach(w: Self) ?Reach {
            return w.within;
        }
    };
    const file: Watch = .{ .id = 0, .within = null, .filter = .{ .all = true } };
    const filtered: Watch = .{ .id = 1, .within = .{ .dir = "/w", .recursive = true }, .filter = .{ .all = false } };
    const folder: Watch = .{ .id = 2, .within = .{ .dir = "/w/sub", .recursive = false }, .filter = .{ .all = true } };
    const tree: Watch = .{ .id = 3, .within = .{ .dir = "/w", .recursive = true }, .filter = .{ .all = true } };
    const watches = [_]Watch{ tree, folder, file, filtered };

    // A watch on a file reaches no directory, and keeps no count.
    try testing.expect(!restsOn(&watches, file, "/w"));
    // A filtered watch may be the one that counted some entries.
    try testing.expect(restsOn(&watches, filtered, "/w/sub"));
    // Nothing below it keeps every entry of `/w/sub` before it.
    try testing.expect(restsOn(&watches, folder, "/w/sub"));
    // `folder` keeps every entry of `/w/sub` and has the lower id.
    try testing.expect(!restsOn(&watches, tree, "/w/sub"));
    // `/w` is `tree`'s: `filtered`, before it, keeps only some.
    try testing.expect(restsOn(&watches, tree, "/w"));
    // Not a directory it reaches.
    try testing.expect(!restsOn(&watches, folder, "/w"));
}

test "an existing walk seeds a directory without listing it again" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var b: Budget = .init(gpa, 2);
    defer b.deinit();

    try b.begin(root);
    try b.found(root, "a");
    try b.found(root, "b");
    b.end();
    try expect.equal(@as(usize, 2), b.count(root).?);
    try expect.equal(Standing.past, try b.note(io, root, "c", .appeared));
}

test "what a walk did not list whole is read from disk at the next change" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);

    for ([_]enum { hole, stopped }{ .hole, .stopped }) |how| {
        var b = Budget.init(gpa, 2);
        defer b.deinit();
        try b.begin(dir);
        try b.found(dir, "a");
        switch (how) {
            .hole => {
                b.partial(dir);
                b.end();
            },
            .stopped => b.abandon(),
        }
        try expect.equal(@as(usize, 0), b.walking.count());
        try expect.equal(Standing.past, try b.note(io, dir, "a", .unchanged));
        try expect.equal(@as(?usize, 3), b.count(dir));
    }
}

test "a second walk of a directory already counted adds nothing" {
    // Two watches taken on one folder each walk it. The folder has two
    // entries, not four.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const sub = try std.Io.Dir.path.join(gpa, &.{ root, "sub" });
    defer gpa.free(sub);

    var b: Budget = .init(gpa, 3);
    defer b.deinit();

    try b.begin(root);
    try b.found(root, "a");
    try b.found(root, "sub");
    b.end();

    // The second walk also meets a directory nobody counted yet, and
    // that one it does count.
    try b.begin(root);
    try b.found(root, "a");
    try b.begin(sub);
    try b.found(root, "sub");
    try b.found(sub, "x");
    b.end();

    try expect.equal(@as(usize, 2), b.count(root).?);
    try expect.equal(@as(usize, 1), b.count(sub).?);
    try expect.equal(Standing.within, try b.note(io, root, "b", .appeared));
    try expect.equal(Standing.past, try b.note(io, root, "c", .appeared));
}

test "a change every watch reads its own copy of is counted once" {
    // Three watches over one folder, the way Windows sees them: one on
    // the folder's parent, recursive; one on the folder itself; and one
    // parked in the folder waiting for `later`, which keeps nothing
    // else. Each reads its own copy of every change it reaches. Each
    // copy is offered to the budget in turn, in every order, and the
    // folder is to be counted once per entry however they are read.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(parent);
    try tmp.dir.createDirPath(io, "folder");
    const folder = try std.Io.Dir.path.join(gpa, &.{ parent, "folder" });
    defer gpa.free(folder);

    const Watch = struct {
        id: u32,
        reach: Reach,
        /// The one name this watch keeps, or `null` for every name.
        only: ?[]const u8,
    };
    const Copy = struct {
        dir: []const u8,
        name: []const u8,

        const Self = @This();

        fn reads(copy: Self, watch: *const Watch) bool {
            if (!watch.reach.covers(copy.dir)) return false;
            const only = watch.only orelse return true;
            return std.mem.eql(u8, only, copy.name);
        }
    };
    const watches = [_]Watch{
        .{ .id = 2, .reach = .{ .dir = folder, .recursive = false }, .only = "later" },
        .{ .id = 0, .reach = .{ .dir = parent, .recursive = true }, .only = null },
        .{ .id = 1, .reach = .{ .dir = folder, .recursive = false }, .only = null },
    };
    var pointers: [watches.len]*const Watch = undefined;
    for (&pointers, &watches) |*p, *watch| p.* = watch;

    const orders = [_][3]usize{ .{ 0, 1, 2 }, .{ 2, 1, 0 }, .{ 1, 2, 0 } };
    for (orders) |order| {
        var b: Budget = .init(gpa, 3);
        defer b.deinit();
        try b.seed(io, folder);

        // Three entries: at the budget and not past it, whichever watch
        // reads its copy first. `later` reaches all three watches.
        var passed = false;
        for ([_][]const u8{ "a", "later", "b" }) |name| {
            const copy: Copy = .{ .dir = folder, .name = name };
            for (order) |i| {
                const watch = pointers[i];
                if (!copy.reads(watch)) continue;
                if (counter(*const Watch, Copy, Copy.reads, &pointers, copy) != watch) continue;
                if (try b.note(io, folder, name, .appeared) != .within) passed = true;
            }
        }
        try testing.expect(!passed);
        try expect.equal(@as(usize, 3), b.count(folder).?);

        // The fourth is past it, and is counted once too.
        const copy: Copy = .{ .dir = folder, .name = "c" };
        var counted: usize = 0;
        for (order) |i| {
            const watch = pointers[i];
            if (!copy.reads(watch)) continue;
            if (counter(*const Watch, Copy, Copy.reads, &pointers, copy) != watch) continue;
            counted += 1;
            try expect.equal(Standing.past, try b.note(io, folder, "c", .appeared));
        }
        try expect.equal(@as(usize, 1), counted);
        try expect.equal(@as(usize, 4), b.count(folder).?);
    }
}

test "a change is counted by the lowest id it reached and was kept by" {
    const Watch = struct { id: u32, reach: Reach, keeps: bool };
    const Change = struct {
        dir: []const u8,

        const Self = @This();

        fn reads(change: Self, watch: Watch) bool {
            return watch.reach.covers(change.dir) and watch.keeps;
        }
    };
    const watches = [_]Watch{
        // Reaches everything below `/w`, but keeps none of it.
        .{ .id = 0, .reach = .{ .dir = "/w", .recursive = true }, .keeps = false },
        // Not recursive: only the entries of `/w` itself are its.
        .{ .id = 1, .reach = .{ .dir = "/w", .recursive = false }, .keeps = true },
        .{ .id = 3, .reach = .{ .dir = "/w/subway", .recursive = true }, .keeps = true },
        .{ .id = 2, .reach = .{ .dir = "/w/sub", .recursive = true }, .keeps = true },
    };
    try expect.equal(@as(u32, 1), counter(Watch, Change, Change.reads, &watches, Change{ .dir = "/w" }).?.id);
    try expect.equal(@as(u32, 2), counter(Watch, Change, Change.reads, &watches, Change{ .dir = "/w/sub" }).?.id);
    try expect.equal(@as(u32, 2), counter(Watch, Change, Change.reads, &watches, Change{ .dir = "/w/sub/deep" }).?.id);
    // A folder whose name starts the same way is not below `/w/sub`.
    try expect.equal(@as(u32, 3), counter(Watch, Change, Change.reads, &watches, Change{ .dir = "/w/subway/x" }).?.id);
    try testing.expect(counter(Watch, Change, Change.reads, &watches, Change{ .dir = "/elsewhere" }) == null);
}

test "a name reported twice is one entry, and one never counted goes without taking another with it" {
    // The count a parked watch left behind, or a change heard again after
    // a lost read, is the folder's as it is on disk.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "x" });

    var b: Budget = .init(gpa, 2);
    defer b.deinit();
    try b.seed(io, root);
    try expect.equal(@as(usize, 1), b.count(root).?);
    // `a` was on disk when the folder was counted: its creation, heard
    // late, is already in
    try expect.equal(Standing.within, try b.note(io, root, "a", .appeared));
    try expect.equal(@as(usize, 1), b.count(root).?);
    // a removal of a name never counted takes nothing
    try expect.equal(Standing.within, try b.note(io, root, "never", .vanished));
    try expect.equal(@as(usize, 1), b.count(root).?);
    try expect.equal(Standing.within, try b.note(io, root, "b", .appeared));
    try expect.equal(Standing.within, try b.note(io, root, "b", .appeared));
    try expect.equal(Standing.past, try b.note(io, root, "c", .appeared));
    try expect.equal(Standing.within, try b.note(io, root, "c", .vanished));
    try expect.equal(Standing.within, try b.note(io, root, "c", .vanished));
    try expect.equal(@as(usize, 2), b.count(root).?);
}

test "a failed budget reread keeps its names and reports uncertainty until complete" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var budget: Budget = .init(gpa, 2);
    defer budget.deinit();
    try budget.seed(io, root);
    try tmp.dir.writeFile(io, .{ .sub_path = "three", .data = "x" });
    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirRead, .n = 1 } },
        .fault = .{ .fail = error.AccessDenied },
        .times = 0,
    }} });
    defer fio.deinit();
    const failing = fio.io();
    budget.reread(void, struct {
        fn stale(_: void, _: []const u8) bool {
            return true;
        }
    }.stale, failing, {});
    try expect.equal(@as(usize, 2), budget.count(root).?);
    try expect.equal(Standing.unknown, try budget.note(failing, root, "three", .unchanged));
    try expect.equal(@as(usize, 2), budget.count(root).?);
    try expect.equal(Standing.past, try budget.note(io, root, "three", .appeared));
    try expect.equal(@as(usize, 3), budget.count(root).?);
}

test "each watch is told once that a directory is past the budget, and once that it is within it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const first: WatchId = .fromRaw(1);
    const second: WatchId = .fromRaw(2);
    var b: Budget = .init(gpa, 1);
    defer b.deinit();
    try b.seed(io, root);

    const Step = struct { name: []const u8, move: Move, watch: WatchId, stands: Standing, told: bool };
    for ([_]Step{
        .{ .name = "a", .move = .appeared, .watch = first, .stands = .within, .told = false },
        .{ .name = "b", .move = .appeared, .watch = first, .stands = .past, .told = true },
        .{ .name = "c", .move = .appeared, .watch = first, .stands = .past, .told = false },
        .{ .name = "a", .move = .unchanged, .watch = first, .stands = .past, .told = false },
        // Taken on the directory later.
        .{ .name = "a", .move = .unchanged, .watch = second, .stands = .past, .told = true },
        .{ .name = "c", .move = .vanished, .watch = second, .stands = .past, .told = false },
        .{ .name = "b", .move = .vanished, .watch = first, .stands = .within, .told = true },
        .{ .name = "a", .move = .unchanged, .watch = first, .stands = .within, .told = false },
        .{ .name = "a", .move = .unchanged, .watch = second, .stands = .within, .told = true },
        .{ .name = "b", .move = .appeared, .watch = second, .stands = .past, .told = true },
    }) |step| {
        const stands = try b.note(io, root, step.name, step.move);
        try expect.equal(step.stands, stands);
        const owed = try b.owes(root, step.watch, stands);
        try expect.equal(step.told, owed);
        // One that could not be told still is to be.
        try expect.equal(owed, try b.owes(root, step.watch, stands));
        if (owed) b.said(root, step.watch, stands);
    }
    // Counted again it stands as it did, and says nothing new.
    try b.begin(root);
    try b.found(root, "a");
    try b.found(root, "b");
    b.end();
    try testing.expect(!try b.owes(root, second, .past));
    b.leave(root, second);
    try expect.equal(@as(usize, 0), b.counts.getPtr(root).?.told.items.len);
}

test "a directory that has gone is forgotten at the cost of what was below it" {
    const gpa = testing.allocator;
    const Held = struct {
        fn never(_: void, _: []const u8) bool {
            return false;
        }
    };
    var costs: [2][2]usize = undefined;
    for (&costs, [_]usize{ 16, 256 }) |*cost, beside| {
        var b: Budget = .init(gpa, 8);
        defer b.deinit();
        var buf: [64]u8 = undefined;
        for (0..beside) |i| try b.begin(try std.mem.print(&buf, "/w/beside/{d}", .{i}));
        for ([_][]const u8{ "/w/gone", "/w/gone/a", "/w/gone/a/b", "/w/let", "/w/let/go" }) |dir| try b.begin(dir);
        b.end();

        const before = path.test_access.looks;
        b.forget("/w/gone");
        const between = path.test_access.looks;
        b.release(void, Held.never, "/w/let", {});
        cost.* = .{ between - before, path.test_access.looks - between };
        try expect.equal(beside, b.counts.count());
    }
    try expect.equalSlices(usize, &costs[0], &costs[1]);
}
