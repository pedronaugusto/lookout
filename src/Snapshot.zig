//! What one watched directory looked like the last time it was scanned.
//!
//! `kqueue` says that a directory changed but not how, and the `poll`
//! backend is not told anything at all, so both learn what happened by
//! listing the directory and comparing it against the listing they kept.
//! `inotify` is told the name by the kernel and does not use this.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const aegis = @import("aegis");
const intake = @import("intake.zig");
const Stamp = stamp.Stamp;
const stamp = @import("stamp.zig");

const lookout = @import("types.zig");
const Kind = lookout.Kind;

const Snapshot = @This();

/// One remembered directory entry, keyed by name. Keys are owned by the
/// snapshot.
entries: std.array_hash_map.String(Meta),
/// Set when the directory held more entries than the last scan was allowed
/// to track: what is remembered is then not all that was there, and neither
/// that comparison nor the next is known to be complete.
truncated: bool,
/// Polling checks content when timestamps can still hide a write.
check_contents: bool = false,
/// The largest file whose content is checked however old its timestamps are:
/// `@import("options.zig").Options.poll_contents`.
always_to: Size = .fromRaw(0),

/// The size of a file.
const Size = aegis.units.Bytes(u64);

/// The metadata a scan compares. Deliberately small: a rescan of a large
/// directory touches one of these per entry.
pub const Meta = struct {
    /// Size in bytes. Compared for `Kind.modified`.
    size: u64,
    /// Modification time. Compared for `Kind.modified`.
    mtime: Stamp,
    /// Status-change time. Compared for `Kind.attributes` when the
    /// contents look unchanged.
    ctime: Stamp,
    /// What kind of file-system object the entry is. A name that changes
    /// kind is reported as `Kind.created`: the object at that path is a
    /// different one.
    file_kind: Io.File.Kind,
    /// The timestamps share or follow the snapshot's filesystem tick.
    racy: bool = false,
    /// Content remembered for a racy entry, or for one checked on every scan,
    /// or null if it cannot be read within the cap. A null hash never proves a
    /// racy entry unchanged.
    content_hash: ?u64 = null,
    /// Which object the name led to, or null where nobody read it: a saved
    /// baseline keeps none.
    inode: ?Io.File.INode = null,

    /// Whether the name leads to another object of the same kind than it
    /// did. Unknown on either side is no.
    pub fn replacedBy(old: Meta, next: Meta) bool {
        const was = old.inode orelse return false;
        const now = next.inode orelse return false;
        return was != now;
    }

    /// Compares content before trusting unchanged timestamps, including
    /// the last scan before a racy entry becomes old enough to trust.
    ///
    /// Where either side has no hash (past `content_hash_cap`, or
    /// unreadable) nothing can be compared, and the entry is taken as
    /// modified once, on the scan where it leaves the racy window: that
    /// covers any write the window hid. Not on every scan in between, which
    /// reported an untouched file over the cap `modified` until its
    /// timestamps aged (8078 times in 3.3 s, for one write of 1.25 MiB).
    pub fn contentChanged(old: Meta, next: Meta) bool {
        if (old.content_hash) |was| if (next.content_hash) |now| return was != now;
        return old.racy and !next.racy;
    }

    /// A racy entry whose content cannot be compared: until it leaves the
    /// racy window, nothing says whether it changed. A path `settle` holds
    /// stays held while its entry is uncertain (`Batch.keep`), so the
    /// report as it leaves the window merges into the same event.
    pub fn uncertain(m: Meta) bool {
        return m.racy and m.content_hash == null;
    }
};

/// Hash at most 1 MiB per racy entry per scan, using an 8 KiB stack buffer.
/// Larger or unreadable racy entries conservatively report modification.
pub const content_hash_cap = 1024 * 1024;

/// What of a listing's entries has its content read: `Snapshot.check_contents`
/// and `Snapshot.always_to`.
pub const Reading = struct {
    racy: bool = false,
    always_to: Size = .fromRaw(0),
};

// Use a conservative two-second tick on every platform: FAT modification
// times have that resolution, and the stat API exposes no filesystem tick.
// Finer filesystems may need extra hashes, but never miss a same-tick write.
const timestamp_tick: stamp.Span = aegis.units.Duration(.second, i64).fromRaw(2).convert(.nanosecond, i96, .exact);

/// Captures metadata and, for polling, content while its timestamp is racy.
/// `taken` is sampled before stat so a scan crossing a tick stays racy.
/// A filesystem stamps times from a coarser clock than the one `taken` is
/// read from (a kernel tick of milliseconds behind it), so a write after
/// the scan can be stamped in the tick before `taken`'s: that tick counts
/// as racy too. `before` is what the last scan took of the same name.
pub fn capture(io: Io, dir: Io.Dir, path: []const u8, stat: Io.File.Stat, taken: Stamp, reading: Reading, before: ?Meta) Io.Cancelable!Meta {
    const tick = taken.floor(timestamp_tick).saturatingSub(timestamp_tick);
    const racy = reading.racy and stat.kind != .directory and
        (stamp.of(stat.mtime).floor(timestamp_tick).compare(tick) != .lt or
            stamp.of(stat.ctime).floor(timestamp_tick).compare(tick) != .lt);
    const always = stat.kind == .file and stat.size > 0 and
        Size.fromRaw(stat.size).compare(reading.always_to) != .gt;
    const aging = racy or if (before) |old| old.racy else false;
    const within_cap = Size.fromRaw(stat.size).compare(.fromRaw(content_hash_cap)) != .gt;
    var hash: ?u64 = if (always or (aging and within_cap)) try hashContent(io, dir, path, stat) else null;
    // One that cannot be read just now, held shut by whoever writes it, is
    // compared with what it last held once it can be.
    if (always and hash == null and !racy) if (before) |old| {
        if (!old.racy and old.size == stat.size and old.mtime.eql(stamp.of(stat.mtime))) hash = old.content_hash;
    };
    return .{
        .size = stat.size,
        .mtime = stamp.of(stat.mtime),
        .ctime = stamp.of(stat.ctime),
        .file_kind = stat.kind,
        .racy = racy,
        .content_hash = hash,
        .inode = stat.inode,
    };
}

/// The content's hash, or null where it cannot be had, which the snapshot
/// takes as modified. A cancel is the caller's, not an answer about the file.
fn hashContent(io: Io, dir: Io.Dir, path: []const u8, stat: Io.File.Stat) Io.Cancelable!?u64 {
    // Never open a special file or follow a symlink to hash its target.
    if (stat.kind != .file) return null;
    var file = dir.openFile(io, path, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    defer file.close(io);
    var hash = std.hash.Wyhash.init(0);
    var buffer: [8192]u8 = undefined;
    var offset: u64 = 0;
    while (offset < stat.size) {
        const count: usize = @intCast(@min(buffer.len, stat.size - offset));
        const n = intake.readPositionalAll(file, io, buffer[0..count], offset) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        if (n != count) return null;
        hash.update(buffer[0..n]);
        offset += n;
    }
    return hash.final();
}

/// One difference between the remembered listing and the current one. The
/// caller owns `name` and must free it with the same allocator it passed
/// to `refresh`.
pub const Change = struct {
    /// Entry name, not a path: join it with the directory to spell the
    /// event.
    name: []u8,
    /// What happened to it.
    kind: Kind,
    /// What the entry is now, or was before it was removed. Lets a
    /// recursive watch notice a new subdirectory.
    file_kind: Io.File.Kind,
    /// The entry is another object than the one remembered, of the same
    /// kind: what was held for the old one says nothing about it. Only a
    /// `modified` or an `attributes` carries it.
    replaced: bool = false,
};

/// Errors a scan can return.
pub const RefreshError = Allocator.Error || Io.Dir.Iterator.Error || Io.Dir.StatFileError;

/// A snapshot of nothing, which makes the first `refresh` report every
/// entry as `Kind.created`. A caller that only wants changes from now on
/// runs one `refresh` and discards its changes.
pub const empty: Snapshot = .{ .entries = .empty, .truncated = false };

/// Releases the remembered listing.
pub fn deinit(s: *Snapshot, gpa: Allocator) void {
    for (s.entries.keys()) |name| gpa.free(name);
    s.entries.deinit(gpa);
    s.* = undefined;
}

/// Lists `dir`, appends how it differs from the remembered listing to
/// `changes`, and remembers the new listing.
///
/// At most `max_entries` entries are tracked. A directory with more sets
/// `truncated`, which the caller reports as `Kind.overflow`, because
/// changes past the limit cannot be seen. Entries remembered that a truncated
/// scan did not come to are kept until a complete listing can be compared.
///
/// On error the snapshot is left as it was, so a scan that fails halfway —
/// the directory was deleted under it — does not turn the next successful
/// scan into a flood of false `created` events.
pub fn refresh(
    s: *Snapshot,
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    max_entries: usize,
    changes: *std.ArrayList(Change),
) Snapshot.RefreshError!void {
    var next = try s.prepare(gpa, io, dir, max_entries, changes);
    s.accept(gpa, &next);
}

/// Prepares a listing and its changes without advancing the baseline.
/// The caller owns the result until every change has been accounted for.
pub fn prepare(s: *const Snapshot, gpa: Allocator, io: Io, dir: Io.Dir, max_entries: usize, changes: *std.ArrayList(Change)) Snapshot.RefreshError!Snapshot {
    var next = try s.readListing(gpa, io, dir, max_entries);
    errdefer next.deinit(gpa);
    // Room for what `accept` moves into a listing cut short.
    if (next.truncated) try next.entries.ensureUnusedCapacity(gpa, s.entries.count());
    try next.compare(gpa, s, changes);
    return next;
}

/// Publishes a prepared listing without allocation. A truncated listing
/// reports only what it read, and that is remembered as it was read, so that
/// the next one does not report it again. The names it did not come to stay
/// remembered as they were: their absence from it says nothing.
pub fn accept(s: *Snapshot, gpa: Allocator, next: *Snapshot) void {
    if (next.truncated) {
        const most = next.mostKept();
        var rest = s.entries;
        s.entries = .empty;
        defer rest.deinit(gpa);
        for (rest.keys(), rest.values()) |name, meta| {
            if (next.entries.count() >= most or next.entries.contains(name))
                gpa.free(name)
            else
                next.entries.putAssumeCapacity(name, meta);
        }
    }
    s.deinit(gpa);
    s.* = next.*;
    next.* = undefined;
}

/// How many entries are remembered of a directory whose listing was cut
/// short, those it did not come to included. In a directory where names come
/// and go the ones gone cannot be told from those, and would add up; past
/// this the ones longest not listed are forgotten, and one of them listed
/// again is taken for new.
fn mostKept(listed: *const Snapshot) usize {
    return @max(2 * listed.entries.count(), kept_least);
}

/// `mostKept` where a listing's budget is small: the default budget.
const kept_least = 4096;

/// Takes `name` out of the listing, so that the next one finds it new.
pub fn forget(s: *Snapshot, gpa: Allocator, name: []const u8) void {
    const entry = s.entries.fetchSwapRemove(name) orelse return;
    gpa.free(entry.key);
}

/// Reads a listing without advancing the snapshot it will be compared to.
/// If it is truncated, keeps the remembered entries it did not come to, as
/// `accept` does: an omitted name is not evidence of a removal. The caller
/// owns the result.
pub fn read(before: *const Snapshot, gpa: Allocator, io: Io, dir: Io.Dir, max_entries: usize) Snapshot.RefreshError!Snapshot {
    var next = try before.readListing(gpa, io, dir, max_entries);
    errdefer next.deinit(gpa);
    if (next.truncated) {
        const most = next.mostKept();
        for (before.entries.keys(), before.entries.values()) |name, meta| {
            if (next.entries.count() >= most) break;
            if (next.entries.contains(name)) continue;
            const owned = try gpa.dupe(u8, name);
            errdefer gpa.free(owned);
            try next.entries.put(gpa, owned, meta);
        }
    }
    return next;
}

fn readListing(before: *const Snapshot, gpa: Allocator, io: Io, dir: Io.Dir, max_entries: usize) RefreshError!Snapshot {
    var next: Snapshot = .empty;
    next.check_contents = before.check_contents;
    next.always_to = before.always_to;
    errdefer next.deinit(gpa);
    const taken = stamp.now(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (next.entries.count() >= max_entries) {
            next.truncated = true;
            break;
        }
        // An entry can be gone between the listing and the stat; that is a
        // removal the next scan reports, not an error.
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        const reading: Reading = .{ .racy = next.check_contents, .always_to = next.always_to };
        const meta = try capture(io, dir, entry.name, stat, taken, reading, before.entries.get(entry.name));
        // A name removed and made again while the directory is read may be
        // listed twice: the later look is the truer one.
        if (next.entries.getPtr(entry.name)) |seen| {
            seen.* = meta;
            continue;
        }
        const name = try gpa.dupe(u8, entry.name);
        errdefer gpa.free(name);
        try next.entries.put(gpa, name, meta);
    }
    // A listing holds at most its budget, and is cut short only there.
    aegis.assert.invariant(next.entries.count() <= max_entries, "a listing holds at most its budget");
    aegis.assert.invariant(!next.truncated or next.entries.count() == max_entries, "a listing is cut short only at its budget");
    return next;
}

/// Appends the differences without changing either listing. On error,
/// nothing is appended and the caller can retry against the same pair.
///
/// A directory that is another one now is a difference of its own: its
/// times need not say so, and what is below it is not what was. A file's
/// size, times or contents say it, so for one the inode alone does not:
/// some network and user-space file systems give an untouched file a new
/// number when they forget it.
pub fn compare(s: *const Snapshot, gpa: Allocator, before: *const Snapshot, changes: *std.ArrayList(Change)) Allocator.Error!void {
    const start = changes.items.len;
    errdefer {
        for (changes.items[start..]) |change| gpa.free(change.name);
        changes.shrinkRetainingCapacity(start);
    }

    for (s.entries.keys(), s.entries.values()) |name, meta| {
        const old = before.entries.get(name) orelse {
            try append(gpa, changes, name, .created, meta.file_kind);
            continue;
        };
        const replaced = old.replacedBy(meta);
        if (old.file_kind != meta.file_kind) {
            try append(gpa, changes, name, .created, meta.file_kind);
            continue;
        } else if (old.size != meta.size or !old.mtime.eql(meta.mtime) or old.contentChanged(meta) or
            (replaced and meta.file_kind == .directory))
        {
            try append(gpa, changes, name, .modified, meta.file_kind);
        } else if (!old.ctime.eql(meta.ctime)) {
            try append(gpa, changes, name, .attributes, meta.file_kind);
        } else continue;
        changes.items[changes.items.len - 1].replaced = replaced;
    }
    if (s.truncated) return;
    for (before.entries.keys(), before.entries.values()) |name, meta| {
        if (s.entries.contains(name)) continue;
        try append(gpa, changes, name, .removed, meta.file_kind);
    }
}

fn append(
    gpa: Allocator,
    changes: *std.ArrayList(Change),
    name: []const u8,
    kind: Kind,
    file_kind: Io.File.Kind,
) Allocator.Error!void {
    const owned = try gpa.dupe(u8, name);
    errdefer gpa.free(owned);
    try changes.append(gpa, .{ .name = owned, .kind = kind, .file_kind = file_kind });
}

/// Frees the names of a change list and empties it.
pub fn freeChanges(gpa: Allocator, changes: *std.ArrayList(Change)) void {
    for (changes.items) |change| gpa.free(change.name);
    changes.clearRetainingCapacity();
}

const shakedown = @import("shakedown");

test "racy content checks stop reading at the cap and after timestamps age" {
    const testing = std.testing;
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "file", .{ .read = true });
    defer file.close(io);
    try file.setLength(io, content_hash_cap);
    var stat = try file.stat(io);
    stat.mtime.nanoseconds = 2 * std.time.ns_per_s;
    stat.ctime.nanoseconds = 0;
    const taken: Stamp = .fromRaw(3 * std.time.ns_per_s + 500 * std.time.ns_per_ms);
    const before = try capture(io, tmp.dir, "file", stat, taken, .{ .racy = true }, null);
    try testing.expect(before.racy);
    try testing.expect(before.content_hash != null);
    try testing.expect(fio.count(.fileReadPositional) > 0);

    // A scan in the next tick still finds it racy: the filesystem's clock
    // trails the one the scan reads, and stamps a write after the scan in
    // the tick before.
    const next_tick = try capture(io, tmp.dir, "file", stat, .fromRaw(4 * std.time.ns_per_s + 5 * std.time.ns_per_ms), .{ .racy = true }, before);
    try testing.expect(next_tick.racy);

    // Even an entry aging on this scan needs its final content comparison.
    const aged = try capture(io, tmp.dir, "file", stat, .fromRaw(6 * std.time.ns_per_s), .{ .racy = true }, next_tick);
    try testing.expect(!aged.racy);
    try testing.expect(!before.contentChanged(aged));
    const reads = fio.count(.fileReadPositional);
    const quiet = try capture(io, tmp.dir, "file", stat, .fromRaw(6 * std.time.ns_per_s), .{ .racy = true }, aged);
    try testing.expect(!quiet.racy);
    try expect.equal(reads, fio.count(.fileReadPositional));

    try file.setLength(io, content_hash_cap + 1);
    stat.size = content_hash_cap + 1;
    const large = try capture(io, tmp.dir, "file", stat, taken, .{ .racy = true }, null);
    try testing.expect(large.racy);
    try testing.expect(large.content_hash == null);
    try testing.expect(large.uncertain());
    // Past the cap nothing is compared while the entry is racy, and it is
    // taken as modified once, as it ages.
    try testing.expect(!large.contentChanged(large));
    const large_aged = try capture(io, tmp.dir, "file", stat, .fromRaw(6 * std.time.ns_per_s), .{ .racy = true }, large);
    try testing.expect(!large_aged.racy);
    try testing.expect(large.contentChanged(large_aged));
    try testing.expect(!large_aged.contentChanged(large_aged));
    try expect.equal(reads, fio.count(.fileReadPositional));

    stat.size = content_hash_cap;
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 }});
    const unreadable = try capture(io, tmp.dir, "file", stat, taken, .{ .racy = true }, null);
    try testing.expect(unreadable.racy);
    try testing.expect(unreadable.content_hash == null);
    try testing.expect(unreadable.uncertain());
    // As past the cap: an unreadable racy entry is taken as modified as it
    // ages, not while it is racy.
    try testing.expect(!before.contentChanged(unreadable));
    try testing.expect(unreadable.contentChanged(aged));
    // A cancel is the caller's, not a modification: before, it read as one.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = error.Canceled } }});
    try expect.failure(error.Canceled, capture(io, tmp.dir, "file", stat, taken, .{ .racy = true }, null));
    try fio.setPlan(&.{});

    // Equality, ctime alone, the tick before and future times all stay
    // conservative; a tick older than the one before the scan's permits the
    // metadata-only comparison.
    stat.mtime.nanoseconds = 0;
    stat.ctime.nanoseconds = 2 * std.time.ns_per_s;
    try testing.expect((try capture(io, tmp.dir, "file", stat, taken, .{ .racy = true }, null)).racy);
    stat.ctime.nanoseconds = 8 * std.time.ns_per_s;
    try testing.expect((try capture(io, tmp.dir, "file", stat, taken, .{ .racy = true }, null)).racy);
    stat.ctime.nanoseconds = 0;
    try testing.expect((try capture(io, tmp.dir, "file", stat, .fromRaw(0), .{ .racy = true }, null)).racy);
    try testing.expect((try capture(io, tmp.dir, "file", stat, taken, .{ .racy = true }, null)).racy);
    try testing.expect(!(try capture(io, tmp.dir, "file", stat, .fromRaw(4 * std.time.ns_per_s), .{ .racy = true }, null)).racy);
}

test "a file checked on every scan is read up to the size asked, and one held shut is compared when it opens" {
    const testing = std.testing;
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "one" });
    var stat = try tmp.dir.statFile(io, "file", .{});
    stat.mtime.nanoseconds = 0;
    stat.ctime.nanoseconds = 0;
    const taken: Stamp = .fromRaw(60 * std.time.ns_per_s);
    const reading: Reading = .{ .racy = true, .always_to = .fromRaw(3) };
    const first = try capture(io, tmp.dir, "file", stat, taken, reading, null);
    try testing.expect(!first.racy and first.content_hash != null);
    try testing.expect(!first.contentChanged(try capture(io, tmp.dir, "file", stat, taken, reading, first)));

    // Unreadable for a scan, and rewritten meanwhile.
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "two" });
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 }});
    const shut = try capture(io, tmp.dir, "file", stat, taken, reading, first);
    try testing.expect(!first.contentChanged(shut));
    try fio.setPlan(&.{});
    const second = try capture(io, tmp.dir, "file", stat, taken, reading, shut);
    try testing.expect(shut.contentChanged(second));
    try testing.expect(!second.contentChanged(second));

    // One byte past the size asked is left to its times.
    const reads = fio.count(.fileReadPositional);
    const past = try capture(io, tmp.dir, "file", stat, taken, .{ .racy = true, .always_to = .fromRaw(2) }, null);
    try testing.expect(past.content_hash == null);
    try expect.equal(reads, fio.count(.fileReadPositional));
}

test "first refresh reports every entry, second reports the difference" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(gpa);
    var changes: std.ArrayList(Snapshot.Change) = .empty;
    defer {
        freeChanges(gpa, &changes);
        changes.deinit(gpa);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    try snapshot.refresh(gpa, io, tmp.dir, 128, &changes);
    try expect.equal(@as(usize, 1), changes.items.len);
    try std.testing.expectEqualStrings("a.txt", changes.items[0].name);
    try expect.equal(Kind.created, changes.items[0].kind);

    freeChanges(gpa, &changes);
    try snapshot.refresh(gpa, io, tmp.dir, 128, &changes);
    try expect.equal(@as(usize, 0), changes.items.len);

    freeChanges(gpa, &changes);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one and two" });
    try snapshot.refresh(gpa, io, tmp.dir, 128, &changes);
    try expect.equal(@as(usize, 1), changes.items.len);
    try expect.equal(Kind.modified, changes.items[0].kind);

    freeChanges(gpa, &changes);
    try tmp.dir.deleteFile(io, "a.txt");
    try snapshot.refresh(gpa, io, tmp.dir, 128, &changes);
    try expect.equal(@as(usize, 1), changes.items.len);
    try expect.equal(Kind.removed, changes.items[0].kind);
}

test "a directory over the limit is tracked up to it and marked truncated" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    for (0..8) |i| {
        var name: [16]u8 = undefined;
        try tmp.dir.writeFile(io, .{
            .sub_path = std.mem.print(&name, "f{d}", .{i}) catch unreachable,
            .data = "x",
        });
    }

    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(gpa);
    var changes: std.ArrayList(Snapshot.Change) = .empty;
    defer {
        freeChanges(gpa, &changes);
        changes.deinit(gpa);
    }

    try snapshot.refresh(gpa, io, tmp.dir, 3, &changes);
    try std.testing.expect(snapshot.truncated);
    try expect.equal(@as(usize, 3), changes.items.len);
}

test "a truncated refresh keeps the last listing for later comparison" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "kept", .data = "one" });
    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(gpa);
    var changes: std.ArrayList(Change) = .empty;
    defer {
        freeChanges(gpa, &changes);
        changes.deinit(gpa);
    }
    try snapshot.refresh(gpa, io, tmp.dir, 1, &changes);
    freeChanges(gpa, &changes);
    try snapshot.refresh(gpa, io, tmp.dir, 0, &changes);
    try std.testing.expect(snapshot.truncated);
    try expect.equal(@as(usize, 0), changes.items.len);
    try std.testing.expect(snapshot.entries.contains("kept"));
    try tmp.dir.deleteFile(io, "kept");
    try snapshot.refresh(gpa, io, tmp.dir, 1, &changes);
    try expect.equal(@as(usize, 1), changes.items.len);
    try expect.equal(Kind.removed, changes.items[0].kind);
}

test "a truncated refresh reports a change once and remembers what it read" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "one" });
    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(gpa);
    var changes: std.ArrayList(Change) = .empty;
    defer {
        freeChanges(gpa, &changes);
        changes.deinit(gpa);
    }
    try snapshot.refresh(gpa, io, tmp.dir, 2, &changes);
    freeChanges(gpa, &changes);

    // Past the budget: which two of the three are listed is the file
    // system's, and at least one of them is changed or new.
    try tmp.dir.writeFile(io, .{ .sub_path = "c", .data = "one" });
    for ([_][]const u8{ "a", "b" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "one and two" });
    try snapshot.refresh(gpa, io, tmp.dir, 2, &changes);
    try std.testing.expect(snapshot.truncated);
    try expect.equal(@as(usize, 2), changes.items.len);
    freeChanges(gpa, &changes);
    try snapshot.refresh(gpa, io, tmp.dir, 2, &changes);
    try expect.equal(@as(usize, 0), changes.items.len);
    for ([_][]const u8{ "a", "b" }) |name| try std.testing.expect(snapshot.entries.contains(name));

    // A whole listing finds the one not listed, once, and then what goes.
    try snapshot.refresh(gpa, io, tmp.dir, 3, &changes);
    try std.testing.expect(!snapshot.truncated);
    try expect.equal(@as(usize, 1), changes.items.len);
    freeChanges(gpa, &changes);
    try tmp.dir.deleteFile(io, "a");
    try snapshot.refresh(gpa, io, tmp.dir, 3, &changes);
    try expect.equal(@as(usize, 1), changes.items.len);
    try expect.equal(Kind.removed, changes.items[0].kind);
}

test "what is remembered of a directory always past its budget does not add up" {
    const gpa = std.testing.allocator;
    var remembered: Snapshot = .empty;
    defer remembered.deinit(gpa);
    const meta: Meta = .{ .size = 0, .mtime = .fromRaw(0), .ctime = .fromRaw(0), .file_kind = .file };
    const listed = 512;
    for (0..3 * kept_least / listed) |round| {
        var next: Snapshot = .empty;
        errdefer next.deinit(gpa);
        next.truncated = true;
        for (0..listed) |i| {
            var name: [24]u8 = undefined;
            const owned = try gpa.dupe(u8, try std.mem.print(&name, "f{d}-{d}", .{ round, i }));
            errdefer gpa.free(owned);
            try next.entries.put(gpa, owned, meta);
        }
        try next.entries.ensureUnusedCapacity(gpa, remembered.entries.count());
        remembered.accept(gpa, &next);
        try std.testing.expect(remembered.entries.count() <= kept_least);
    }
    try expect.equal(@as(usize, kept_least), remembered.entries.count());
}

test "a name listed twice is one entry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "twice", .data = "x" });
    // The directory read once more after its end, as if the name had come back.
    const Again = struct {
        ends: usize = 0,

        const L = shakedown.Layer(@This(), .{ .dirRead = readAgain });

        fn readAgain(userdata: ?*anyopaque, reader: *Io.Dir.Reader, entries: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
            const l = L.of(userdata);
            const n = try reader.read(l.base, entries);
            if (reader.state != .finished or l.state.ends != 0) return n;
            l.state.ends += 1;
            reader.reset();
            return n;
        }
    };
    var again: Again.L = .init(io, .{});
    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(gpa);
    var changes: std.ArrayList(Change) = .empty;
    defer {
        freeChanges(gpa, &changes);
        changes.deinit(gpa);
    }
    try snapshot.refresh(gpa, again.io(), tmp.dir, 8, &changes);
    try expect.equal(@as(usize, 1), again.state.ends);
    try expect.equal(@as(usize, 1), changes.items.len);
    try expect.equal(@as(usize, 1), snapshot.entries.count());
}
