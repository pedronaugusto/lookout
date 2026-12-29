//! What one FSEvents delivery says, and which of its records are the
//! two halves of one rename.
//!
//! The system hands a delivery to a thread lookout does not own, which
//! may not allocate and may not run lookout's logic, so it copies each
//! path and its flags into a flat buffer -- `fsevents.Sink` -- and the
//! polling thread reads the buffer back. Both ends of that are here:
//! `encode` writes a record, `Iterator` walks them, and `Halves`
//! answers which two of them are one rename.
//!
//! It lives in a file of its own, compiled on every target rather than
//! only on Apple ones, because a walk over bytes and a matching over
//! records are both parsers. They are fuzzed in src/testing/fuzz_test.zig, and
//! a decoder that exists only on macOS can only be fuzzed there.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = aegis.assert.invariant;

const lookout = @import("../../types.zig");
const path_cmp = @import("../../path.zig");
const aegis = @import("aegis");
const Target = lookout.Target;
const WatchId = lookout.WatchId;

/// The flags FSEvents sets on a record.
///
/// Apple spells these `kFSEventStreamEventFlagItemRenamed` and so on;
/// the values are the ones in `FSEvents.h`. They are not a sequence of
/// things that happened: the system keeps them per path and does not
/// clear them, so a file created an hour ago and written now still
/// arrives with `item_created` set beside `item_modified`.
pub const flag = struct {
    pub const must_scan_sub_dirs: u32 = 0x0000_0001;
    pub const user_dropped: u32 = 0x0000_0002;
    pub const kernel_dropped: u32 = 0x0000_0004;
    pub const history_done: u32 = 0x0000_0010;
    pub const mount: u32 = 0x0000_0040;
    pub const unmount: u32 = 0x0000_0080;
    pub const root_changed: u32 = 0x0000_0020;
    pub const item_created: u32 = 0x0000_0100;
    pub const item_removed: u32 = 0x0000_0200;
    pub const item_inode_meta_mod: u32 = 0x0000_0400;
    pub const item_renamed: u32 = 0x0000_0800;
    pub const item_modified: u32 = 0x0000_1000;
    pub const item_finder_info_mod: u32 = 0x0000_2000;
    pub const item_change_owner: u32 = 0x0000_4000;
    pub const item_xattr_mod: u32 = 0x0000_8000;
    pub const item_is_file: u32 = 0x0001_0000;
    pub const item_is_dir: u32 = 0x0002_0000;
    pub const item_is_symlink: u32 = 0x0004_0000;
};

/// Watch id, flags, path length and the system's event id. The path
/// follows. Read back with unaligned loads, because the path lengths do
/// not align.
pub const header_len = 20;

comptime {
    // The id, the flags and the path length are 32 bits, the event 64.
    assert(header_len == 3 * @sizeOf(u32) + @sizeOf(u64), "header_len == 3 * @sizeOf(u32) + @sizeOf(u64)");
}

/// One delivered change.
pub const Record = struct {
    id: WatchId,
    flags: u32,
    /// The system's own number for this change.
    event: u64,
    /// Absolute path, a slice of the buffer the record was read from.
    path: []const u8,

    pub fn target(r: Record) Target {
        return if (r.flags & flag.item_is_dir != 0) .directory else .file;
    }

    /// Whether what is at the path is there and is no directory, as far as
    /// the flags can say. They add up over whatever had the name: with a
    /// removal, half a rename or two kinds among them they do not say it.
    pub fn isFile(r: Record) bool {
        const doubtful = flag.item_is_dir | flag.item_removed | flag.item_renamed;
        return r.flags & (flag.item_is_file | flag.item_is_symlink) != 0 and r.flags & doubtful == 0;
    }

    pub fn renamed(r: Record) bool {
        return r.flags & flag.item_renamed != 0;
    }
};

pub const Error = error{
    /// The buffer ends part-way through a record: a delivery the
    /// polling thread read while the delivery thread was still writing
    /// it, or a path whose length outlives its bytes.
    TruncatedRecord,
};

/// Walks the records of one drained buffer.
pub const Iterator = struct {
    bytes: []const u8,
    offset: usize,

    /// The next record, or `null` at the end of the buffer.
    pub fn next(it: *Iterator) Error!?Record {
        const rest = it.bytes[it.offset..];
        if (rest.len == 0) return null;
        if (rest.len < header_len) return error.TruncatedRecord;

        const len = std.mem.readInt(u32, rest[8..12], .little);
        if (len > rest.len - header_len) return error.TruncatedRecord;

        it.offset += header_len + len;
        assert(it.offset <= it.bytes.len, "it.offset <= it.bytes.len");
        return .{
            .id = .fromBytes(rest[0..4].*, .little),
            .flags = std.mem.readInt(u32, rest[4..8], .little),
            .event = std.mem.readInt(u64, rest[12..20], .little),
            .path = rest[header_len..][0..len],
        };
    }
};

pub fn iterate(bytes: []const u8) Iterator {
    return .{ .bytes = bytes, .offset = 0 };
}

/// How many bytes `encode` needs for `path`.
pub fn encodedLen(path: []const u8) usize {
    return header_len + path.len;
}

/// Writes one record into `out`, which must hold `encodedLen(path)`
/// bytes. Called from the system's delivery thread, so it allocates
/// nothing and can fail in no way.
pub fn encode(out: []u8, id: WatchId, flags: u32, event: u64, path: []const u8) usize {
    assert(out.len >= encodedLen(path), "out.len >= encodedLen(path)");
    encodeHeader(out, id, flags, event, path.len);
    @memcpy(out[header_len..][0..path.len], path);
    return encodedLen(path);
}

/// Encodes a volume-relative path with its absolute mount prefix. Both
/// pieces are borrowed and the output is written once, without allocating.
pub fn encodeVolumePath(out: []u8, id: WatchId, flags: u32, event: u64, prefix: []const u8, relative: []const u8) usize {
    const separator: usize = @intFromBool(relative.len != 0 or prefix.len == 0);
    const length = encodedVolumePathLen(prefix, relative);
    assert(out.len >= length, "out.len >= length");
    encodeHeader(out, id, flags, event, length - header_len);
    @memcpy(out[header_len..][0..prefix.len], prefix);
    if (separator != 0) out[header_len + prefix.len] = '/';
    @memcpy(out[header_len + prefix.len + separator ..][0..relative.len], relative);
    return length;
}

/// The complete record length, including the separator only where needed.
pub fn encodedVolumePathLen(prefix: []const u8, relative: []const u8) usize {
    return header_len + prefix.len + relative.len + @intFromBool(relative.len != 0 or prefix.len == 0);
}

fn encodeHeader(out: []u8, id: WatchId, flags: u32, event: u64, length: usize) void {
    // `Iterator.next` reads the length back as 32 bits.
    assert(length <= std.math.maxInt(u32), "length <= std.math.maxInt(u32)");
    out[0..4].* = id.toBytes(.little);
    std.mem.writeInt(u32, out[4..8], flags, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(length), .little);
    std.mem.writeInt(u64, out[12..20], event, .little);
}

/// Whether `a` and `b` are the two halves of one rename.
///
/// A rename arrives as two `item_renamed` records naming one inode at
/// two paths, and exactly one of the two resolves: the inode moved, so
/// the name it came from is not there and the name it went to is. The one
/// rename both names of which resolve is that of a name to another spelling
/// of itself: `respelled`. When both resolve otherwise or neither does --
/// the file was renamed and then deleted, or renamed in from outside the
/// watch -- the two are not a pair and neither is guessed at. Nor are the
/// two a pair when what is at the one name is known not to be what was at
/// the other: one file moved out of the watch and another moved in leave
/// the same two records.
///
/// `ctx` answers five questions: `wanted(id, path)`, whether a path is
/// inside that watch's scope, `exists(path)`, whether the file system has it
/// now, `object(path)`, which object that is, `was(id, path)`, which was last
/// seen there, each null when nothing says, and `respells(old, new)`, whether
/// what is found at both is one object and the entry its directory spells
/// `new`. Of one path `exists` and `object` answer the same for a whole
/// delivery. Scope and not the watch's filter: a name the
/// filter excludes is still the other half of a rename, and which half the
/// caller hears about is decided on the pair.
///
/// Symmetric: every test it makes is made of both records. A cancel while
/// asking is the caller's, not an answer.
pub fn pairs(a: Record, b: Record, ctx: anytype) Io.Cancelable!bool {
    if (!isHalf(a, ctx)) return false;
    return pairsKnowing(a, try ctx.exists(a.path) orelse return false, b, ctx);
}

/// Whether `r` can be half of a rename its watch is told of. Nothing is
/// asked of the file system about a record that cannot.
fn isHalf(r: Record, ctx: anytype) bool {
    return r.renamed() and ctx.wanted(r.id, r.path);
}

/// `pairs`, for a caller that already knows `a` to be a half, and whether it
/// is there.
fn pairsKnowing(a: Record, there: bool, b: Record, ctx: anytype) Io.Cancelable!bool {
    if (a.id != b.id) return false;
    if (path_cmp.eql(a.path, b.path)) return false;
    if (!isHalf(b, ctx)) return false;
    const other = try ctx.exists(b.path) orelse return false;
    if (there and other) return try respelled(a, b, ctx) or try respelled(b, a, ctx);
    if (there == other) return false;
    return if (there) same(a.id, b.path, a.path, ctx) else same(a.id, a.path, b.path, ctx);
}

/// Whether the object at `there` may be the one that was at `gone`. A record
/// carries no identity, so what was last seen there answers; with nothing
/// known on either side, it may.
fn same(id: WatchId, gone: []const u8, there: []const u8, ctx: anytype) Io.Cancelable!bool {
    const was = ctx.was(id, gone) orelse return true;
    const now = try ctx.object(there) orelse return true;
    return was == now;
}

/// Whether `old` and `new`, both found, are a rename that changed how a name
/// is spelled and nothing else. A volume that takes a name in any case finds
/// the one entry under both spellings, and its directory holds the new one.
///
/// The system names the old spelling first. A file renamed onto an entry
/// under another spelling of its name is also told under that spelling, but
/// the entry keeps the one it had, and that was named before.
fn respelled(old: Record, new: Record, ctx: anytype) Io.Cancelable!bool {
    if (old.event > new.event) return false;
    if (!try ctx.respells(old.path, new.path)) return false;
    return same(old.id, old.path, new.path, ctx);
}

/// Whether `half` is the name a rename went to, `other` being the half it
/// pairs with. Null when the file system would not say.
pub fn arrived(half: Record, other: Record, ctx: anytype) Io.Cancelable!?bool {
    const there = try ctx.exists(half.path) orelse return null;
    if (!there) return false;
    return !try respelled(half, other, ctx);
}

/// The halves of renames in one delivery, kept by what each can be the other
/// half of: by whether its name is there, and, where it is, by the object
/// there. A file moved out of the watch or into it leaves a half with no
/// partner, and held against every half after it, ten thousand of them cost
/// fifty million questions.
pub const Halves = struct {
    records: []const Record,
    /// Which records a pairing has already spoken for. The caller strikes
    /// them off.
    used: []const bool,
    /// The half after each in the list it is in, or `none`: of its watch's
    /// that are there or are gone, and of its watch's with its object.
    beside: []u32,
    alike: []u32,
    groups: std.AutoHashMapUnmanaged(Group, u32) = .empty,
    objects: std.AutoHashMapUnmanaged(Object, u32) = .empty,

    const none = std.math.maxInt(u32);
    const Group = struct { id: WatchId, there: bool };
    const Object = struct { id: WatchId, object: ?Io.File.INode };

    /// Asks `ctx` about each half in `records`, once. Both slices are
    /// borrowed.
    pub fn init(gpa: Allocator, records: []const Record, used: []const bool, ctx: anytype) (Allocator.Error || Io.Cancelable)!Halves {
        assert(used.len == records.len, "used.len == records.len");
        // A record takes twenty bytes of a buffer of at most 64 MiB.
        assert(records.len < none, "records.len < none");
        const beside = try gpa.alloc(u32, records.len);
        errdefer gpa.free(beside);
        const alike = try gpa.alloc(u32, records.len);
        errdefer gpa.free(alike);
        var h: Halves = .{ .records = records, .used = used, .beside = beside, .alike = alike };
        errdefer h.groups.deinit(gpa);
        errdefer h.objects.deinit(gpa);
        // From the last, so that each list runs in the delivery's order.
        var at = records.len;
        while (at > 0) {
            at -= 1;
            const record = records[at];
            if (!isHalf(record, ctx)) continue;
            const there = try ctx.exists(record.path) orelse continue;
            const group = try h.groups.getOrPut(gpa, .{ .id = record.id, .there = there });
            beside[at] = if (group.found_existing) group.value_ptr.* else none;
            group.value_ptr.* = @intCast(at);
            if (!there) continue;
            const object = try h.objects.getOrPut(gpa, .{ .id = record.id, .object = try ctx.object(record.path) });
            alike[at] = if (object.found_existing) object.value_ptr.* else none;
            object.value_ptr.* = @intCast(at);
        }
        return h;
    }

    pub fn deinit(h: *Halves, gpa: Allocator) void {
        h.groups.deinit(gpa);
        h.objects.deinit(gpa);
        gpa.free(h.beside);
        gpa.free(h.alike);
        h.* = undefined;
    }

    /// Where the other half of `subject` is, at or after `from`, if it is
    /// there at all: the first that `pairs` with it and is not spoken for.
    /// Asked from the start of a delivery to its end: `from` never goes back.
    ///
    /// Anywhere in the delivery and not only next door: FSEvents can name
    /// the directory the two names are in between them.
    pub fn partnerOf(h: *Halves, subject: Record, from: usize, ctx: anytype) Io.Cancelable!?usize {
        assert(from <= h.records.len, "from <= h.records.len");
        if (!isHalf(subject, ctx)) return null;
        const there = try ctx.exists(subject.path) orelse return null;
        // A name that is gone went to one that is there, with the object it
        // had. One that is there came from one that is gone, or from
        // another spelling of itself.
        if (!there) return h.withObject(ctx.was(subject.id, subject.path), subject, there, from, ctx);
        return earlier(
            try h.firstOf(h.groups.getPtr(.{ .id = subject.id, .there = false }), h.beside, subject, there, from, ctx),
            try h.withObject(try ctx.object(subject.path), subject, there, from, ctx),
        );
    }

    /// The partner among the halves that are there and may be `object`.
    fn withObject(h: *Halves, object: ?Io.File.INode, subject: Record, there: bool, from: usize, ctx: anytype) Io.Cancelable!?usize {
        const id = subject.id;
        const known = object orelse
            return h.firstOf(h.groups.getPtr(.{ .id = id, .there = true }), h.beside, subject, there, from, ctx);
        return earlier(
            try h.firstOf(h.objects.getPtr(.{ .id = id, .object = known }), h.alike, subject, there, from, ctx),
            try h.firstOf(h.objects.getPtr(.{ .id = id, .object = null }), h.alike, subject, there, from, ctx),
        );
    }

    /// The first partner in one list. Its front, spoken for or behind
    /// `from`, is let go of, so that nothing is passed over twice.
    fn firstOf(h: *const Halves, front: ?*u32, after: []const u32, subject: Record, there: bool, from: usize, ctx: anytype) Io.Cancelable!?usize {
        const first = front orelse return null;
        while (first.* != none and (first.* < from or h.used[first.*])) first.* = after[first.*];
        var at = first.*;
        while (at != none) : (at = after[at]) {
            if (h.used[at]) continue;
            if (try pairsKnowing(subject, there, h.records[at], ctx)) return at;
        }
        return null;
    }

    fn earlier(a: ?usize, b: ?usize) ?usize {
        return @min(a orelse return b, b orelse return a);
    }
};

/// The half of a rename that carries from one delivery to the next.
pub const Half = struct {
    id: WatchId,
    /// Absolute path. `Pairing` does not own it: the buffer the half
    /// was read from is emptied before its partner arrives, so the
    /// caller keeps a copy of its own and frees it when the half comes
    /// back.
    path: []u8,
    flags: u32,
    event: u64,

    pub fn record(h: Half) Record {
        return .{ .id = h.id, .flags = h.flags, .event = h.event, .path = h.path };
    }
};

/// The one rename half a delivery may leave behind.
///
/// FSEvents puts both halves in one delivery, but "one delivery" is
/// about the system's queue and not about the buffer lookout reads it
/// into: a burst long enough splits a pair across two. Deciding at the
/// end of a delivery turns one `renamed` into a removal and a creation
/// on a backend that says it pairs them, so the decision waits.
pub const Pairing = struct {
    /// What the last delivery left, if it left anything.
    held: ?Half = null,

    /// A half taken back, and where its partner was.
    pub const Taken = struct {
        half: Half,
        /// Where in the delivery the partner was, or `null` when it was
        /// not there at all: the path was renamed out of the watch, or
        /// renamed and then deleted, and the half is on its own.
        partner: ?usize,
    };

    /// Takes the held half back, with the partner this delivery brought
    /// for it, and strikes that partner off. `null` when nothing was
    /// held.
    ///
    /// The half comes back either way, because the caller has it to
    /// report and its path to free. A cancel while looking leaves the half
    /// held and nothing struck off.
    pub fn take(p: *Pairing, halves: *Halves, used: []bool, ctx: anytype) Io.Cancelable!?Taken {
        const half = p.held orelse return null;
        assert(halves.used.ptr == used.ptr, "halves.used.ptr == used.ptr");
        const partner = try halves.partnerOf(half.record(), 0, ctx);
        p.held = null;
        const at = partner orelse return .{ .half = half, .partner = null };
        used[at] = true;
        return .{ .half = half, .partner = at };
    }

    /// Carries `half` to the next delivery, and gives back whatever was
    /// already carried -- which has waited as long as it is going to.
    pub fn carry(p: *Pairing, half: Half) ?Half {
        const stale = p.held;
        p.held = half;
        return stale;
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;

/// A file system and a scope, answered from a list.
const Fake = struct {
    present: []const []const u8,
    /// The paths whose object is known to be at none of `present`.
    elsewhere: []const []const u8 = &.{},
    /// Spellings that are no entry's own, each before the one that is.
    respellings: []const [2][]const u8 = &.{},
    /// Whether every question is canceled.
    canceled: bool = false,
    /// Counts what `exists` was asked.
    looks: ?*usize = null,

    fn wanted(_: Fake, _: WatchId, subject: []const u8) bool {
        return !std.mem.startsWith(u8, subject, "!");
    }

    fn exists(f: Fake, subject: []const u8) Io.Cancelable!?bool {
        if (f.canceled) return error.Canceled;
        if (f.looks) |looks| looks.* += 1;
        for (f.present) |p| if (std.mem.eql(u8, p, subject)) return true;
        return false;
    }

    /// Every object there is the one.
    fn object(_: Fake, _: []const u8) Io.Cancelable!?Io.File.INode {
        return 1;
    }

    fn was(f: Fake, _: WatchId, gone: []const u8) ?Io.File.INode {
        for (f.elsewhere) |p| if (std.mem.eql(u8, p, gone)) return 2;
        return null;
    }

    fn respells(f: Fake, old: []const u8, new: []const u8) Io.Cancelable!bool {
        for (f.respellings) |pair| if (std.mem.eql(u8, pair[0], old) and std.mem.eql(u8, pair[1], new)) return true;
        return false;
    }
};

/// The partner of one half of `records`, none of them spoken for.
fn partnerIn(records: []const Record, subject: Record, from: usize, ctx: anytype) !?usize {
    const used = try testing.allocator.alloc(bool, records.len);
    defer testing.allocator.free(used);
    @memset(used, false);
    var halves: Halves = try .init(testing.allocator, records, used, ctx);
    defer halves.deinit(testing.allocator);
    return halves.partnerOf(subject, from, ctx);
}

fn made(id: u32, flags: u32, path: []const u8) Record {
    return .{ .id = .fromRaw(id), .flags = flags, .event = 0, .path = path };
}

test "a buffer of two records" {
    var buffer: [256]u8 = undefined;
    var len: usize = 0;
    len += encode(buffer[len..], .fromRaw(1), flag.item_created, 9, "/a/one");
    len += encode(buffer[len..], .fromRaw(2), flag.item_is_dir, 10, "/a/two");

    var it = iterate(buffer[0..len]);
    const first = (try it.next()).?;
    try expect.equal(@as(u64, 9), first.event);
    try testing.expectEqualStrings("/a/one", first.path);
    try expect.equal(Target.file, first.target());
    const second = (try it.next()).?;
    try expect.equal(Target.directory, second.target());
    try expect.equal(@as(?Record, null), try it.next());
}

test "a path that runs past the end of the buffer is a named error" {
    var buffer: [256]u8 = undefined;
    const len = encode(&buffer, .fromRaw(1), 0, 0, "/a/one");

    var it = iterate(buffer[0 .. len - 2]);
    try expect.failure(error.TruncatedRecord, it.next());
}

test "a half pairs with the name its own object went to, and with no other" {
    const fake: Fake = .{ .present = &.{ "/a/in", "/a/new" }, .elsewhere = &.{"/a/out"} };
    const out = made(1, flag.item_renamed, "/a/out");
    const in = made(1, flag.item_renamed, "/a/in");
    const old = made(1, flag.item_renamed, "/a/old");
    try testing.expect(!try pairs(out, in, fake));
    try testing.expect(!try pairs(in, out, fake));
    const delivered = [_]Record{ out, in, old };
    try expect.equal(@as(?usize, null), try partnerIn(&delivered, out, 1, fake));
    try expect.equal(@as(?usize, 2), try partnerIn(&delivered, in, 2, fake));
}

test "the halves of a rename are the two that disagree about existing" {
    const fake: Fake = .{ .present = &.{"/a/new"} };
    const old = made(1, flag.item_renamed, "/a/old");
    const new = made(1, flag.item_renamed, "/a/new");

    try testing.expect(try pairs(old, new, fake));
    try testing.expect(try pairs(new, old, fake));

    // Both gone: renamed and then deleted, and there is nothing to pair.
    const gone = made(1, flag.item_renamed, "/a/gone");
    try testing.expect(!try pairs(old, gone, fake));
    // A different watch's record is not this watch's other half.
    try testing.expect(!try pairs(made(2, flag.item_renamed, "/a/new"), old, fake));
    // Neither is a record that is not a rename at all.
    try testing.expect(!try pairs(made(1, flag.item_created, "/a/new"), old, fake));
}

test "a name renamed to another spelling of itself pairs, though both are found" {
    const old: Record = .{ .id = .fromRaw(1), .flags = flag.item_renamed, .event = 1, .path = "/a/readme" };
    const new: Record = .{ .id = .fromRaw(1), .flags = flag.item_renamed, .event = 2, .path = "/a/README" };
    const folding: Fake = .{ .present = &.{ "/a/readme", "/a/README" }, .respellings = &.{.{ "/a/readme", "/a/README" }} };
    try testing.expect(try pairs(old, new, folding));
    try testing.expect(try pairs(new, old, folding));
    try expect.equal(@as(?usize, 1), try partnerIn(&.{ old, new }, old, 1, folding));
    try expect.equal(@as(?bool, true), try arrived(new, old, folding));
    try expect.equal(@as(?bool, false), try arrived(old, new, folding));

    // Two entries, of two files or of one with two links, are no rename.
    var other = folding;
    other.respellings = &.{};
    try testing.expect(!try pairs(old, new, other));
    // Nor are one file moved out and another moved in under its name.
    other = folding;
    other.elsewhere = &.{"/a/readme"};
    try testing.expect(!try pairs(old, new, other));
    // Nor is the other spelling named second: something was renamed onto the
    // entry under it.
    var onto = old;
    onto.event = 3;
    try testing.expect(!try pairs(onto, new, folding));
    try testing.expect(!try pairs(new, onto, folding));
}

test "the file system is asked only about halves of renames in scope" {
    var looks: usize = 0;
    const fake: Fake = .{ .present = &.{"/a/new"}, .looks = &looks };
    const new = made(1, flag.item_renamed, "/a/new");
    const written = made(1, flag.item_modified, "/a/written");
    const outside = made(1, flag.item_renamed, "!/outside");
    const delivered = [_]Record{ written, outside, new };
    for ([_]Record{ written, outside }) |record| {
        try expect.equal(@as(?usize, null), try partnerIn(delivered[0..2], record, 0, fake));
        try testing.expect(!try pairs(record, new, fake));
    }
    try expect.equal(@as(usize, 0), looks);
    // The half itself, as one of the delivery's and as the one asked about,
    // and neither of the two beside it.
    try expect.equal(@as(?usize, null), try partnerIn(&delivered, new, 0, fake));
    try expect.equal(@as(usize, 2), looks);
}

/// A move of as many files out of the watch, or into it: each its own object,
/// known by its path, and every question counted.
const Moved = struct {
    there: bool,
    asked: *usize,

    fn wanted(_: Moved, _: WatchId, _: []const u8) bool {
        return true;
    }

    fn exists(m: Moved, _: []const u8) Io.Cancelable!?bool {
        m.asked.* += 1;
        return m.there;
    }

    fn object(m: Moved, path: []const u8) Io.Cancelable!?Io.File.INode {
        m.asked.* += 1;
        return @intCast(std.hash.Wyhash.hash(0, path) & 0xffff_ffff);
    }

    fn was(m: Moved, _: WatchId, path: []const u8) ?Io.File.INode {
        m.asked.* += 1;
        return if (m.there) null else @intCast(std.hash.Wyhash.hash(0, path) & 0xffff_ffff);
    }

    fn respells(m: Moved, _: []const u8, _: []const u8) Io.Cancelable!bool {
        m.asked.* += 1;
        return false;
    }
};

test "four times as many files moved out, or in, ask four times as much" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |there| {
        var asked: [2]usize = .{ 0, 0 };
        for ([_]usize{ 250, 1000 }, &asked) |files, *count| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const delivered = try arena.allocator().alloc(Record, files);
            for (delivered, 0..) |*record, i| record.* = made(1, flag.item_renamed, try arena.allocator().print("/a/{d}", .{i}));
            const used = try arena.allocator().alloc(bool, files);
            @memset(used, false);
            const moved: Moved = .{ .there = there, .asked = count };
            var halves: Halves = try .init(gpa, delivered, used, moved);
            defer halves.deinit(gpa);
            for (delivered, 1..) |record, from| try expect.equal(@as(?usize, null), try halves.partnerOf(record, from, moved));
        }
        try testing.expect(asked[0] > 0);
        try testing.expect(asked[1] <= 4 * asked[0]);
    }
}

test "a half waits for the delivery that brings its partner" {
    const fake: Fake = .{ .present = &.{"/a/new"} };
    var pairing: Pairing = .{};

    var old: [6]u8 = "/a/old".*;
    try expect.equal(@as(?Half, null), pairing.carry(.{
        .id = .fromRaw(1),
        .path = &old,
        .flags = flag.item_renamed,
        .event = 1,
    }));

    const records: []const Record = &.{made(1, flag.item_renamed, "/a/new")};
    var used = [_]bool{false};
    var halves: Halves = try .init(testing.allocator, records, &used, fake);
    defer halves.deinit(testing.allocator);
    const taken = (try pairing.take(&halves, &used, fake)).?;
    try expect.equal(@as(?usize, 0), taken.partner);
    try testing.expect(used[0]);
    try expect.equal(@as(?Half, null), pairing.held);
    try expect.equal(@as(?Pairing.Taken, null), try pairing.take(&halves, &used, fake));
}

test "a cancel while looking for a held half's partner leaves it held" {
    var pairing: Pairing = .{};
    var old: [6]u8 = "/a/old".*;
    _ = pairing.carry(.{ .id = .fromRaw(1), .path = &old, .flags = flag.item_renamed, .event = 1 });

    const records: []const Record = &.{made(1, flag.item_renamed, "/a/new")};
    var used = [_]bool{false};
    const canceled: Fake = .{ .present = &.{"/a/new"}, .canceled = true };
    var halves: Halves = try .init(testing.allocator, records, &used, Fake{ .present = &.{"/a/new"} });
    defer halves.deinit(testing.allocator);
    try expect.failure(error.Canceled, Halves.init(testing.allocator, records, &used, canceled));
    try expect.failure(error.Canceled, pairing.take(&halves, &used, canceled));
    try testing.expectEqualStrings("/a/old", pairing.held.?.path);
    try testing.expect(!used[0]);
    try expect.failure(error.Canceled, pairs(made(1, flag.item_renamed, "/a/old"), records[0], Fake{ .present = &.{}, .canceled = true }));
}

test "a half whose partner never comes is given back alone" {
    const fake: Fake = .{ .present = &.{} };
    var pairing: Pairing = .{};

    var old: [6]u8 = "/a/old".*;
    _ = pairing.carry(.{ .id = .fromRaw(1), .path = &old, .flags = flag.item_renamed, .event = 1 });

    const records: []const Record = &.{made(1, flag.item_modified, "/a/other")};
    var used = [_]bool{false};
    var halves: Halves = try .init(testing.allocator, records, &used, fake);
    defer halves.deinit(testing.allocator);
    const taken = (try pairing.take(&halves, &used, fake)).?;
    try expect.equal(@as(?usize, null), taken.partner);
    try testing.expectEqualStrings("/a/old", taken.half.path);
}

test "volume-relative records retain their absolute namespace and event identity" {
    var bytes: [256]u8 = undefined;
    const id: WatchId = .fromRaw(7);
    for ([_]struct { prefix: []const u8, tail: []const u8, absolute: []const u8 }{
        .{ .prefix = "", .tail = "Users/watch/file", .absolute = "/Users/watch/file" },
        .{ .prefix = "/Volumes/Data", .tail = "watch/file", .absolute = "/Volumes/Data/watch/file" },
        .{ .prefix = "/Volumes/Data", .tail = "", .absolute = "/Volumes/Data" },
    }) |case| {
        const len = encodeVolumePath(&bytes, id, flag.item_modified, 42, case.prefix, case.tail);
        var it = iterate(bytes[0..len]);
        const record = (try it.next()).?;
        try std.testing.expectEqualStrings(case.absolute, record.path);
        try expect.equal(id, record.id);
        try expect.equal(@as(u64, 42), record.event);
        try expect.equal(flag.item_modified, record.flags);
        try expect.equal(@as(?Record, null), try it.next());
    }
}

test "volume-root records preserve the canonical root spelling" {
    var bytes: [128]u8 = undefined;
    const id: WatchId = .fromRaw(0);
    for ([_][]const u8{ "", "/Volumes/Data" }) |prefix| {
        const len = encodeVolumePath(&bytes, id, flag.item_created, 1, prefix, "");
        var it = iterate(bytes[0..len]);
        try std.testing.expectEqualStrings(if (prefix.len == 0) "/" else prefix, (try it.next()).?.path);
    }
}

test "flags name a file only where nothing among them says it may be gone, or a directory" {
    const file = flag.item_is_file;
    for ([_]u32{ file, file | flag.item_created, flag.item_is_symlink, file | flag.item_modified }) |flags|
        try std.testing.expect((Record{ .id = .fromRaw(0), .flags = flags, .event = 0, .path = "/a" }).isFile());
    for ([_]u32{ 0, flag.item_modified, flag.item_is_dir, file | flag.item_is_dir, file | flag.item_removed, file | flag.item_renamed }) |flags|
        try std.testing.expect(!(Record{ .id = .fromRaw(0), .flags = flags, .event = 0, .path = "/a" }).isFile());
}
