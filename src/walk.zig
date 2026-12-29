//! Walking a tree that somebody else made.
//!
//! Several places need the same walk: the Apple and the Linux backend taking
//! in a tree at `add` and one that has just appeared, the links to follow,
//! and what a path waited for already holds as it comes. Each has to get the
//! same two things right -- a frontier rather than recursion, because the
//! depth of a tree an unrelated process created is not this library's to
//! bound, and a directory that vanishes or is not ours to read being skipped
//! rather than failing the walk. A caller that has to know what the walk could
//! not look into asks for its holes: `treeWithHoles`.
//!
//! The backends that compare directory listings do not use this. They
//! already hold a listing of every directory and descend through it, so
//! walking with a second listing would cost a pass over the tree that
//! their own snapshots have already paid for.

const std = @import("std");
const aegis = @import("aegis");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = aegis.assert.invariant;
const Io = std.Io;
const stamp = @import("stamp.zig");
const bulk = @import("bulk.zig");
const shakedown = @import("shakedown");

/// The metadata `treeWithMeta` reads with each name: what a later `lstat`
/// of the same unchanged entry returns.
pub const Meta = struct {
    inode: Io.File.INode,
    size: u64,
    mtime: stamp.Stamp,
    ctime: stamp.Stamp,
    kind: Io.File.Kind,

    pub fn of(stat: Io.File.Stat) Meta {
        return .{ .inode = stat.inode, .size = stat.size, .mtime = stamp.of(stat.mtime), .ctime = stamp.of(stat.ctime), .kind = stat.kind };
    }
};

/// One entry the walk found.
pub const Entry = struct {
    /// The directory being listed, absolute.
    dir: []const u8,
    /// The entry's name inside it.
    name: []const u8,
    /// What the entry is: as the listing says, or, on a file system whose
    /// listings do not, as a look at it did. `.unknown` where that is not
    /// ours to take.
    kind: Io.File.Kind,
    /// The entry's absolute path. Owned by the walk and valid only for
    /// the duration of the call; copy anything kept.
    path: []const u8,
    /// The entry's metadata, from `treeWithMeta` only. Null when it was not
    /// asked for or could not be read with the listing.
    meta: ?Meta = null,
};

/// What to do with an entry the walk found.
pub const Step = enum {
    /// Leave it alone. A directory answered with this is not descended
    /// into, and nothing below it is visited.
    over,
    /// Descend into it, when it is a directory.
    into,
};

/// Lists `root` and everything the visitor steps into, breadth first.
///
/// `visit`, a `fn (Context, Entry) E!Step`, is called once per entry and
/// says whether to go in; the walk returns its errors, `E`, as they are,
/// beside its own. The root itself is not visited: the caller already has
/// it, and what it wants done with it differs from one to the next.
///
/// A directory that cannot be opened is skipped rather than failing the
/// walk: it has gone again, or it is not ours to read, and either way
/// its parent has already reported what it could.
pub fn tree(
    comptime Context: type,
    comptime visit: anytype,
    gpa: Allocator,
    io: Io,
    root: []const u8,
    context: Context,
) !void {
    return whole(Context, false, visit, gpa, io, root, context);
}

/// `tree`, with each entry's metadata read as the directory is listed.
///
/// On Apple systems one `getattrlistbulk` call returns the names and
/// metadata of many entries, without a lookup or `lstat` per entry: in a
/// 50,000-file tree, about half the time of a listing and an `lstat` each.
/// Elsewhere each entry is `lstat`ed.
pub fn treeWithMeta(
    comptime Context: type,
    comptime visit: anytype,
    gpa: Allocator,
    io: Io,
    root: []const u8,
    context: Context,
) !void {
    return whole(Context, true, visit, gpa, io, root, context);
}

/// What ends a `treeWithHoles`, its visitor's failures among it.
pub const Ended = error{ OutOfMemory, Canceled };

/// What the system refuses to have a directory listed with, or an entry of
/// it looked at where the listing does not say what it is.
pub const Refused = Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.Dir.StatFileError;

/// `tree`, for a caller that answers for everything below `root`: a
/// directory that is there and cannot be listed, for whatever reason, is a
/// hole in the walk and not the end of it. `hole` is told which and why,
/// once, and the walk goes on without it and without what it had found below
/// it.
///
/// The path is the walk's, valid for the duration of the call. `root` can be
/// a hole too, and the walk is then over. `with_meta` is whether each entry's
/// metadata is read with the listing, as `treeWithMeta` does.
pub fn treeWithHoles(
    comptime Context: type,
    comptime with_meta: bool,
    comptime visit: fn (Context, Entry) Ended!Step,
    comptime hole: fn (Context, []const u8, Refused) Ended!void,
    gpa: Allocator,
    io: Io,
    root: []const u8,
    context: Context,
) Ended!void {
    var walker = try Walker.init(gpa, root);
    defer walker.deinit(gpa);
    walker.skips_unreadable = false;
    while (!walker.done()) {
        if (walker.step(Context, with_meta, visit, gpa, io, context)) |_| {} else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => |refused| {
                try hole(context, walker.frontier.items[walker.next], refused);
                walker.abandon(gpa);
            },
        }
    }
}

fn whole(
    comptime Context: type,
    comptime with_meta: bool,
    comptime visit: anytype,
    gpa: Allocator,
    io: Io,
    root: []const u8,
    context: Context,
) !void {
    var walker = try Walker.init(gpa, root);
    defer walker.deinit(gpa);
    while (try walker.step(Context, with_meta, visit, gpa, io, context)) {}
}

/// A walk taken one directory at a time, for a caller that spreads it
/// over time and keeps working while it is under way. `tree` and
/// `treeWithMeta` are one run to its end.
///
/// The order is breadth first, the same as theirs, and a directory the
/// visitor steps into is listed by a later `step`, not at once. What the
/// walk has not listed yet can still change before it does, and `ahead`
/// is how a caller tells a path the walk is still to reach from one it
/// has passed.
pub const Walker = struct {
    /// The directories stepped into, in the order they are listed; those
    /// before `next` are done and already freed. Owned.
    frontier: std.ArrayList([]u8) = .empty,
    next: usize = 0,
    /// The directories from `next` on, by path, to answer `ahead`. Keys
    /// borrow `frontier`.
    unlisted: std.StringHashMapUnmanaged(void) = .empty,
    /// The directories `postpone` put off, which no `step` lists until
    /// `relist` asks for them. They are `unlisted` too. Owned.
    postponed: std.ArrayList([]u8) = .empty,
    /// Whether a directory that is not ours to read is passed over, or
    /// fails the `step` that was to list it.
    skips_unreadable: bool = true,

    /// A walk of `root`, which its first `step` lists.
    pub fn init(gpa: Allocator, root: []const u8) Allocator.Error!Walker {
        var w: Walker = .{};
        errdefer w.deinit(gpa);
        try w.enqueue(gpa, try gpa.dupe(u8, root));
        return w;
    }

    pub fn deinit(w: *Walker, gpa: Allocator) void {
        for (w.frontier.items[w.next..]) |item| gpa.free(item);
        w.frontier.deinit(gpa);
        for (w.postponed.items) |item| gpa.free(item);
        w.postponed.deinit(gpa);
        w.unlisted.deinit(gpa);
        w.* = undefined;
    }

    /// Whether every directory the walk stepped into has been listed, or
    /// put off.
    pub fn done(w: *const Walker) bool {
        return w.next == w.frontier.items.len;
    }

    /// Whether the directory `path` is in, or one above it, is still to
    /// be listed, so that the walk has not yet seen what is there and will
    /// see it as it is when it does. A path outside the walk is not ahead
    /// of it, and neither is the root.
    pub fn ahead(w: *const Walker, path: []const u8) bool {
        if (w.unlisted.count() == 0) return false;
        var dir = std.Io.Dir.path.dirname(path);
        while (dir) |d| : (dir = std.Io.Dir.path.dirname(d)) {
            if (w.unlisted.contains(d)) return true;
        }
        return false;
    }

    /// After `from` was renamed to `to`: what the walk was still to list
    /// under the old name it lists under the new one, where it is now, and
    /// what it was to list under the new name has gone with whatever the
    /// rename replaced.
    pub fn rename(w: *Walker, gpa: Allocator, from: []const u8, to: []const u8) Allocator.Error!void {
        w.drop(gpa, &w.frontier, w.next, to);
        w.drop(gpa, &w.postponed, 0, to);
        for ([_][][]u8{ w.frontier.items[w.next..], w.postponed.items }) |waiting| {
            for (waiting) |*item| {
                if (!under(from, item.*)) continue;
                const moved = try std.mem.concat(gpa, u8, &.{ to, item.*[from.len..] });
                errdefer gpa.free(moved);
                try w.unlisted.ensureUnusedCapacity(gpa, 1);
                aegis.assert.invariant(w.unlisted.remove(item.*), "w.unlisted.remove(item.*)");
                w.unlisted.putAssumeCapacityNoClobber(moved, {});
                gpa.free(item.*);
                item.* = moved;
            }
        }
    }

    /// Takes out of `list`, from `first` on, what is at `dir` or below it.
    fn drop(w: *Walker, gpa: Allocator, list: *std.ArrayList([]u8), first: usize, dir: []const u8) void {
        var i = first;
        while (i < list.items.len) {
            const item = list.items[i];
            if (!under(dir, item)) {
                i += 1;
                continue;
            }
            aegis.assert.invariant(w.unlisted.remove(item), "w.unlisted.remove(item)");
            gpa.free(list.orderedRemove(i));
        }
    }

    /// Lists `dir` too, unless the walk already has it to list.
    pub fn add(w: *Walker, gpa: Allocator, dir: []const u8) Allocator.Error!void {
        if (w.unlisted.contains(dir)) return;
        try w.enqueue(gpa, try gpa.dupe(u8, dir));
    }

    /// Lists `dir` from the start, whatever of it was listed or still to be.
    /// On failure the walk is as it was.
    pub fn again(w: *Walker, gpa: Allocator, dir: []const u8) Allocator.Error!void {
        const owned = try gpa.dupe(u8, dir);
        errdefer gpa.free(owned);
        try w.frontier.ensureUnusedCapacity(gpa, 1);
        try w.unlisted.ensureUnusedCapacity(gpa, 1);
        w.drop(gpa, &w.frontier, w.next, dir);
        w.drop(gpa, &w.postponed, 0, dir);
        w.unlisted.putAssumeCapacityNoClobber(owned, {});
        w.frontier.appendAssumeCapacity(owned);
    }

    /// Gives up on the directory the next `step` would list, and on what
    /// the walk was still to list below it. After a `step` that failed.
    pub fn abandon(w: *Walker, gpa: Allocator) void {
        const current = w.frontier.items[w.next];
        w.drop(gpa, &w.frontier, w.next + 1, current);
        aegis.assert.invariant(w.unlisted.remove(current), "w.unlisted.remove(current)");
        gpa.free(current);
        w.next += 1;
    }

    /// Puts off the directory the next `step` would list, after a `step`
    /// that the system refused only for the moment. The walk goes on with
    /// the rest, and what is in the directory stays `ahead` of it.
    pub fn postpone(w: *Walker, gpa: Allocator) Allocator.Error!void {
        try w.postponed.append(gpa, w.frontier.items[w.next]);
        w.next += 1;
    }

    /// `add`, of a directory that was just refused: it is put off.
    pub fn addPostponed(w: *Walker, gpa: Allocator, dir: []const u8) Allocator.Error!void {
        if (w.unlisted.contains(dir)) return;
        const owned = try gpa.dupe(u8, dir);
        errdefer gpa.free(owned);
        try w.postponed.ensureUnusedCapacity(gpa, 1);
        try w.unlisted.put(gpa, owned, {});
        w.postponed.appendAssumeCapacity(owned);
    }

    /// Has the next steps list what was put off.
    pub fn relist(w: *Walker, gpa: Allocator) Allocator.Error!void {
        try w.frontier.appendSlice(gpa, w.postponed.items);
        w.postponed.clearRetainingCapacity();
    }

    /// Whether `path` is `dir` or below it.
    fn under(dir: []const u8, path: []const u8) bool {
        if (!std.mem.startsWith(u8, path, dir)) return false;
        return path.len == dir.len or std.Io.Dir.path.isSep(path[dir.len]);
    }

    /// Lists the next directory, calling `visit` for each entry in it, and
    /// answers whether there is more to list after it.
    ///
    /// An error from `visit` or an allocation leaves the walk where it was
    /// in the order, with what this directory held partly visited: a
    /// caller that goes on after one lists it again from the start.
    pub fn step(
        w: *Walker,
        comptime Context: type,
        comptime with_meta: bool,
        comptime visit: anytype,
        gpa: Allocator,
        io: Io,
        context: Context,
    ) !bool {
        if (w.done()) return false;
        const current = w.frontier.items[w.next];
        listing: {
            var dir = Io.Dir.openDirAbsolute(io, current, .{ .iterate = true }) catch |err| switch (err) {
                // Gone again: skipped, as the header says.
                error.FileNotFound, error.NotDir => break :listing,
                error.AccessDenied, error.PermissionDenied => |e| if (w.skips_unreadable) break :listing else return e,
                else => |e| return e,
            };
            defer dir.close(io);
            var it = if (with_meta and builtin.target.os.tag.isDarwin()) Bulk.init(dir) else dir.iterate();
            while (try it.next(io)) |listed| {
                const child = try std.Io.Dir.path.join(gpa, &.{ current, listed.name });
                var kept = false;
                defer if (!kept) gpa.free(child);

                const meta: ?Meta = if (!with_meta)
                    null
                else if (@TypeOf(listed) == Bulk.Listed)
                    listed.meta
                else if (dir.statFile(io, listed.name, .{ .follow_symlinks = false })) |stat| .of(stat) else |err| switch (err) {
                    // Gone since the listing, or not ours to read: no metadata.
                    error.FileNotFound, error.AccessDenied, error.PermissionDenied => null,
                    else => |e| return e,
                };
                const kind = if (listed.kind != .unknown)
                    listed.kind
                else if (meta) |read|
                    read.kind
                else if (dir.statFile(io, listed.name, .{ .follow_symlinks = false })) |stat|
                    stat.kind
                else |err| switch (err) {
                    // Gone since the listing.
                    error.FileNotFound => continue,
                    error.AccessDenied, error.PermissionDenied => .unknown,
                    else => |e| return e,
                };
                const step_into = try visit(context, .{
                    .dir = current,
                    .name = listed.name,
                    .kind = kind,
                    .path = child,
                    .meta = meta,
                });
                if (step_into == .into and kind == .directory and !w.unlisted.contains(child)) {
                    kept = true;
                    try w.enqueue(gpa, child);
                }
            }
        }
        aegis.assert.invariant(w.unlisted.remove(current), "w.unlisted.remove(current)");
        gpa.free(current);
        w.next += 1;
        // What is done is dropped from the front once it is most of the
        // list, so a long walk holds what it has still to list and not
        // everything it has listed.
        if (w.next >= 64 and w.next * 2 >= w.frontier.items.len) {
            const left = w.frontier.items.len - w.next;
            @memmove(w.frontier.items[0..left], w.frontier.items[w.next..]);
            w.frontier.shrinkRetainingCapacity(left);
            w.next = 0;
        }
        return !w.done();
    }

    /// Takes `path`, owned, as the last directory to list.
    fn enqueue(w: *Walker, gpa: Allocator, path: []u8) Allocator.Error!void {
        errdefer gpa.free(path);
        try w.frontier.ensureUnusedCapacity(gpa, 1);
        try w.unlisted.put(gpa, path, {});
        w.frontier.appendAssumeCapacity(path);
    }
};

/// A directory listed by `getattrlistbulk`, many entries per call.
const Bulk = struct {
    fd: std.posix.fd_t,
    buffer: [16 * 1024]u8 align(8) = undefined,
    /// Entries left in the buffer, and where the next one starts.
    left: usize = 0,
    at: usize = 0,

    const Listed = struct { name: []const u8, kind: Io.File.Kind, meta: ?Meta };

    /// What each entry carries, in the order the buffer holds it.
    const name = 0x0000_0001;
    const objtype = 0x0000_0008;
    const modtime = 0x0000_0400;
    const chgtime = 0x0000_0800;
    const fileid = 0x0200_0000;
    const err = 0x2000_0000;
    const returned = 0x8000_0000;
    const dir_datalength = 0x0000_0020;
    const file_datalength = 0x0000_0200;
    const meta_common = objtype | modtime | chgtime | fileid;

    fn init(dir: Io.Dir) Bulk {
        return .{ .fd = dir.handle };
    }

    fn next(b: *Bulk, _: Io) error{Unexpected}!?Listed {
        while (b.left == 0) {
            var attrs: bulk.AttrList = .{
                .common = returned | err | name | meta_common,
                .directory = dir_datalength,
                .file = file_datalength,
            };
            const count = bulk.list(b.fd, &attrs, &b.buffer);
            if (count == 0) return null;
            if (count < 0) return error.Unexpected;
            b.left = @intCast(count);
            b.at = 0;
        }
        b.left -= 1;
        const start = b.at;
        const length = b.read(u32, start);
        if (length < 4 or start + length > b.buffer.len) return error.Unexpected;
        b.at = start + length;
        var field = start + 4;
        const set = [5]u32{ b.read(u32, field), b.read(u32, field + 4), b.read(u32, field + 8), b.read(u32, field + 12), b.read(u32, field + 16) };
        field += 20;
        var failed = false;
        if (set[0] & err != 0) {
            failed = b.read(u32, field) != 0;
            field += 4;
        }
        if (set[0] & name == 0) return error.Unexpected;
        const name_offset = b.read(i32, field);
        const name_length = b.read(u32, field + 4);
        const name_start: usize = @intCast(@as(isize, @intCast(field)) + name_offset);
        if (name_length == 0 or name_start + name_length > b.at) return error.Unexpected;
        const entry_name = b.buffer[name_start..][0 .. name_length - 1];
        field += 8;
        if (set[0] & objtype == 0) return error.Unexpected;
        const kind = kindOf(b.read(u32, field));
        field += 4;
        if (failed or set[0] & meta_common != meta_common) return .{ .name = entry_name, .kind = kind, .meta = null };
        const mtime = b.time(field);
        const ctime = b.time(field + 16);
        const inode = b.read(u64, field + 32);
        field += 40;
        const sized = if (kind == .directory) set[2] & dir_datalength != 0 else set[3] & file_datalength != 0;
        if (!sized) return .{ .name = entry_name, .kind = kind, .meta = null };
        const size = b.read(i64, field);
        return .{ .name = entry_name, .kind = kind, .meta = .{
            .inode = inode,
            .size = @bitCast(size),
            .mtime = mtime,
            .ctime = ctime,
            .kind = kind,
        } };
    }

    /// Fields are packed at four-byte alignment.
    fn read(b: *const Bulk, comptime T: type, at: usize) T {
        return std.mem.readInt(T, b.buffer[at..][0..@sizeOf(T)], builtin.target.cpu.arch.endian());
    }

    fn time(b: *const Bulk, at: usize) stamp.Stamp {
        return stamp.ofTimespec(b.read(i64, at), b.read(i64, at + 8));
    }

    fn kindOf(vtype: u32) Io.File.Kind {
        return switch (vtype) {
            1 => .file,
            2 => .directory,
            3 => .block_device,
            4 => .character_device,
            5 => .sym_link,
            6 => .unix_domain_socket,
            7 => .named_pipe,
            else => .unknown,
        };
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;

test "a walk visits every entry it is let into, and nothing below one it is not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "keep/deeper");
    try tmp.dir.createDirPath(io, "skip/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "keep/deeper/a.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "skip/deeper/b.txt", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Seen = struct {
        gpa: Allocator,
        names: std.ArrayList([]u8),

        const Self = @This();

        fn visit(s: *Self, entry: Entry) !Step {
            try s.names.append(s.gpa, try s.gpa.dupe(u8, entry.name));
            if (std.mem.eql(u8, entry.name, "skip")) return .over;
            return .into;
        }
        fn holds(s: *const Self, name: []const u8) bool {
            for (s.names.items) |seen| {
                if (std.mem.eql(u8, seen, name)) return true;
            }
            return false;
        }
    };
    var seen: Seen = .{ .gpa = gpa, .names = .empty };
    defer {
        for (seen.names.items) |name| gpa.free(name);
        seen.names.deinit(gpa);
    }

    try tree(*Seen, Seen.visit, gpa, io, root, &seen);
    try testing.expect(seen.holds("keep"));
    try testing.expect(seen.holds("deeper"));
    try testing.expect(seen.holds("a.txt"));
    try testing.expect(seen.holds("skip"));
    // `skip` was visited and refused, so nothing inside it was.
    try testing.expect(!seen.holds("b.txt"));
}

test "a walk of an empty or unreadable tree visits nothing and does not fail" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Count = struct {
        seen: usize = 0,
        const Self = @This();

        fn visit(c: *Self, _: Entry) !Step {
            c.seen += 1;
            return .into;
        }
    };
    var count: Count = .{};
    try tree(*Count, Count.visit, gpa, io, root, &count);
    try expect.equal(@as(usize, 0), count.seen);

    const absent = try std.Io.Dir.path.join(gpa, &.{ root, "not-there" });
    defer gpa.free(absent);
    try tree(*Count, Count.visit, gpa, io, absent, &count);
    try expect.equal(@as(usize, 0), count.seen);
}

test "a walk fails with its visitor's own errors, as they are, never anyerror" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const Stopping = struct {
        fn visit(_: void, _: Entry) error{Stopped}!Step {
            return error.Stopped;
        }
    };
    const Failed = @typeInfo(@TypeOf(tree(void, Stopping.visit, gpa, io, root, {}))).error_union.error_set;
    const named = comptime for (@typeInfo(Failed).error_set.error_names orelse &.{}) |name| {
        if (std.mem.eql(u8, name, "Stopped")) break true;
    } else false;
    try testing.expect(named);
    try expect.failure(error.Stopped, tree(void, Stopping.visit, gpa, io, root, {}));
}

test "a walk with metadata reads what lstat reads, across listing batches" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "dir/file", .data = "contents" });
    if (builtin.target.os.tag != .windows) try tmp.dir.symLink(io, "file", "dir/link", .{});
    // Long names so one directory takes several bulk listings.
    var name_buffer: [200]u8 = undefined;
    for (0..300) |i| {
        const name = try std.mem.print(&name_buffer, "{d:0>3}{s}", .{ i, &@as([190]u8, @splat('n')) });
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name[0 .. i % name.len] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Check = struct {
        seen: usize = 0,
        const Self = @This();

        fn visit(c: *Self, entry: Entry) !Step {
            c.seen += 1;
            const stat = try Io.Dir.cwd().statFile(testing.io, entry.path, .{ .follow_symlinks = false });
            try expect.equal(stat.kind, entry.kind);
            try expect.equal(Meta.of(stat), entry.meta.?);
            return .into;
        }
    };
    var check: Check = .{};
    try treeWithMeta(*Check, Check.visit, gpa, io, root, &check);
    const links: usize = if (builtin.target.os.tag == .windows) 0 else 1;
    try expect.equal(300 + 2 + links, check.seen);
}

test "a failed walk frontier allocation releases its root" {
    const Visitor = struct {
        fn visit(_: void, _: Entry) !Step {
            return .over;
        }
    };
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try expect.failure(error.OutOfMemory, tree(void, Visitor.visit, failing.allocator(), testing.io, "/unused", {}));
    try expect.equal(failing.allocated_bytes, failing.freed_bytes);
}

test "a walker lists one directory a step, and says what it has yet to reach" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/c.txt", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const in_b = try std.Io.Dir.path.join(gpa, &.{ root, "a", "b", "c.txt" });
    defer gpa.free(in_b);
    const in_a = try std.Io.Dir.path.join(gpa, &.{ root, "a", "b" });
    defer gpa.free(in_a);

    const Count = struct {
        seen: usize = 0,
        fn visit(c: *@This(), _: Entry) !Step {
            c.seen += 1;
            return .into;
        }
    };
    var count: Count = .{};
    var walker = try Walker.init(gpa, root);
    defer walker.deinit(gpa);
    try testing.expect(walker.ahead(in_a));
    try testing.expect(!walker.ahead(root));
    try testing.expect(try walker.step(*Count, false, Count.visit, gpa, io, &count));
    try expect.equal(@as(usize, 1), count.seen);
    // The root is listed and `a` is not: what is in `a` is ahead.
    try testing.expect(walker.ahead(in_a));
    try testing.expect(try walker.step(*Count, false, Count.visit, gpa, io, &count));
    try testing.expect(!walker.ahead(in_a));
    try testing.expect(walker.ahead(in_b));
    try testing.expect(!try walker.step(*Count, false, Count.visit, gpa, io, &count));
    try expect.equal(@as(usize, 3), count.seen);
    try testing.expect(walker.done());
    try testing.expect(!walker.ahead(in_b));
}

test "a directory not ours to read is skipped; a cancel, or a listing that fails, ends the walk with it" {
    const gpa = testing.allocator;
    const fio = try shakedown.FaultIo.init(gpa, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "a/b");
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);

    const Count = struct {
        seen: usize = 0,
        fn visit(c: *@This(), _: Entry) !Step {
            c.seen += 1;
            return .into;
        }
    };
    // `a` refused: skipped, and `b` in it never reached.
    var count: Count = .{};
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 2 } }, .fault = .{ .fail = error.AccessDenied } }});
    try tree(*Count, Count.visit, gpa, io, root, &count);
    try expect.equal(@as(usize, 1), count.seen);
    // Before, a cancel there was a walk that ended early and said nothing.
    count = .{};
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 2 } }, .fault = .{ .fail = error.Canceled } }});
    try expect.failure(error.Canceled, tree(*Count, Count.visit, gpa, io, root, &count));
    count = .{};
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirRead, .n = 1 } }, .fault = .{ .fail = error.Canceled } }});
    try expect.failure(error.Canceled, tree(*Count, Count.visit, gpa, io, root, &count));
    try expect.equal(@as(usize, 0), count.seen);
}

test "a walk with holes says which directory it could not list, and lists the rest" {
    const gpa = testing.allocator;
    const fio = try shakedown.FaultIo.init(gpa, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "shut/below/deep");
    try tmp.dir.createDirPath(testing.io, "open/below/deep");
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    const shut = try std.Io.Dir.path.join(gpa, &.{ root, "shut" });
    defer gpa.free(shut);

    const Holes = struct {
        lost: []const u8,
        why: Refused,
        seen: usize = 0,
        holes: usize = 0,

        fn visit(h: *@This(), _: Entry) Ended!Step {
            h.seen += 1;
            return .into;
        }

        fn hole(h: *@This(), dir: []const u8, refused: Refused) Ended!void {
            if (std.mem.eql(u8, dir, h.lost) and refused == h.why) h.holes += 1;
        }
    };
    const opening: shakedown.FaultIo.IoPlan.At = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .suffix = "shut" } } };
    // After the one entry in it was read: what the walk had still to list
    // below goes with it.
    const reading: shakedown.FaultIo.IoPlan.At = .{ .nth = .{ .call = .dirRead, .n = 2, .path = .{ .suffix = "shut" } } };
    inline for (.{ error.AccessDenied, error.SystemResources }) |failure| {
        for ([_]shakedown.FaultIo.IoPlan.At{ opening, reading }, [_]usize{ 4, 5 }) |at, seen| {
            try fio.setPlan(&.{.{ .at = at, .fault = .{ .fail = failure }, .times = 0 }});
            var holes: Holes = .{ .lost = shut, .why = failure };
            try treeWithHoles(*Holes, false, Holes.visit, Holes.hole, gpa, io, root, &holes);
            try expect.equal(@as(usize, 1), holes.holes);
            // `shut`, and everything in `open`; `shut/below` where it was read.
            try expect.equal(seen, holes.seen);
        }
    }
    // The root is one like any other, and the end of the walk.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1 } }, .fault = .{ .fail = error.SystemResources } }});
    var holes: Holes = .{ .lost = root, .why = error.SystemResources };
    try treeWithHoles(*Holes, false, Holes.visit, Holes.hole, gpa, io, root, &holes);
    try expect.equal(@as(usize, 1), holes.holes);
    try expect.equal(@as(usize, 0), holes.seen);
    // A cancel is no answer about a directory.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 2 } }, .fault = .{ .fail = error.Canceled } }});
    try expect.failure(error.Canceled, treeWithHoles(*Holes, false, Holes.visit, Holes.hole, gpa, io, root, &holes));
}

test "a walker follows a rename of what it has yet to list, and drops what the rename replaced" {
    const gpa = testing.allocator;
    var walker = try Walker.init(gpa, "/w");
    defer walker.deinit(gpa);
    try walker.add(gpa, "/w/a");
    try walker.add(gpa, "/w/a/b");
    try walker.add(gpa, "/w/ab");
    try walker.add(gpa, "/w/z/old");
    try walker.add(gpa, "/w/a");
    try expect.equal(@as(usize, 5), walker.frontier.items.len);
    try walker.rename(gpa, "/w/a", "/w/z");
    try expect.equal(@as(usize, 4), walker.frontier.items.len);
    try testing.expectEqualStrings("/w/z", walker.frontier.items[1]);
    try testing.expectEqualStrings("/w/z/b", walker.frontier.items[2]);
    // A sibling whose name only starts the same is not moved.
    try testing.expectEqualStrings("/w/ab", walker.frontier.items[3]);
    try testing.expect(walker.ahead("/w/z/b/file"));
    try testing.expect(!walker.ahead("/elsewhere/file"));
}

test "a walker lists a directory again from the start, whatever it had yet to list there" {
    const gpa = testing.allocator;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var walker = try Walker.init(gpa, "/w");
        defer walker.deinit(gpa);
        for ([_][]const u8{ "/w/a", "/w/a/b", "/w/ab" }) |dir| try walker.add(gpa, dir);
        try walker.addPostponed(gpa, "/w/a/shut");
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        const made = walker.again(failing.allocator(), "/w/a");
        // Nothing of it is lost where the memory was not there.
        try testing.expect(walker.ahead("/w/a/b/file") and walker.ahead("/w/ab/file"));
        if (made) |_| {} else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(@as(usize, 1), walker.postponed.items.len);
            continue;
        }
        try expect.equal(@as(usize, 0), walker.postponed.items.len);
        const wanted = [_][]const u8{ "/w", "/w/ab", "/w/a" };
        try expect.equal(wanted.len, walker.frontier.items.len);
        for (wanted, walker.frontier.items) |dir, listed| try testing.expectEqualStrings(dir, listed);
        try expect.equal(wanted.len, walker.unlisted.count());
        return;
    }
}

test "a directory put off is ahead of the walk until it is listed, by the name it has then" {
    const gpa = testing.allocator;
    const fio = try shakedown.FaultIo.init(gpa, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "shut/below");
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    const shut = try std.Io.Dir.path.join(gpa, &.{ root, "shut" });
    defer gpa.free(shut);
    const moved = try std.Io.Dir.path.join(gpa, &.{ root, "moved" });
    defer gpa.free(moved);
    const inside = try std.Io.Dir.path.join(gpa, &.{ moved, "below" });
    defer gpa.free(inside);

    const Count = struct {
        seen: usize = 0,
        fn visit(c: *@This(), _: Entry) !Step {
            c.seen += 1;
            return .into;
        }
    };
    var count: Count = .{};
    var walker = try Walker.init(gpa, root);
    defer walker.deinit(gpa);
    try testing.expect(try walker.step(*Count, false, Count.visit, gpa, io, &count));
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1 } }, .fault = .{ .fail = error.SystemResources } }});
    try expect.failure(error.SystemResources, walker.step(*Count, false, Count.visit, gpa, io, &count));
    try walker.postpone(gpa);
    try testing.expect(walker.done());
    // Put off already, it is not put off twice.
    try walker.addPostponed(gpa, shut);
    try expect.equal(@as(usize, 1), walker.postponed.items.len);

    try tmp.dir.rename("shut", tmp.dir, "moved", testing.io);
    try walker.rename(gpa, shut, moved);
    try testing.expect(walker.ahead(inside));
    try walker.relist(gpa);
    while (try walker.step(*Count, false, Count.visit, gpa, io, &count)) {}
    try expect.equal(@as(usize, 2), count.seen);
    try testing.expect(!walker.ahead(inside));
}

pub const test_access = if (builtin.is_test) struct {
    /// An `Io` whose directory listings do not say what an entry is, as
    /// those of a file system made without entry types: `L.init(base, .{})`,
    /// then `io()`.
    pub const Untyped = struct {
        /// A layer's state has to have a size.
        unused: u8 = 0,

        pub const L = shakedown.Layer(@This(), .{ .dirRead = readUntyped });

        fn readUntyped(userdata: ?*anyopaque, reader: *Io.Dir.Reader, entries: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
            const n = try reader.read(L.of(userdata).base, entries);
            for (entries[0..n]) |*entry| entry.kind = .unknown;
            return n;
        }
    };
} else struct {};

test "a listing that does not say what an entry is has it looked at" {
    const gpa = testing.allocator;
    var untyped: test_access.Untyped.L = .init(testing.io, .{});
    const io = untyped.io();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/file", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);

    const Kinds = struct {
        sub: ?Io.File.Kind = null,
        file: ?Io.File.Kind = null,

        fn visit(k: *@This(), entry: Entry) !Step {
            if (std.mem.eql(u8, entry.name, "sub")) k.sub = entry.kind else k.file = entry.kind;
            return .into;
        }
    };
    var kinds: Kinds = .{};
    try tree(*Kinds, Kinds.visit, gpa, io, root, &kinds);
    try expect.equal(@as(?Io.File.Kind, .directory), kinds.sub);
    try expect.equal(@as(?Io.File.Kind, .file), kinds.file);
}
