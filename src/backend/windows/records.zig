//! The chain of `FILE_NOTIFY_INFORMATION`, or of
//! `FILE_NOTIFY_EXTENDED_INFORMATION`, one completed read leaves in the
//! buffer, decoded.
//!
//! A record is a header of numbers and then `FileNameLength` bytes of UTF-16
//! name. The two layouts differ in the header alone (`Layout`).
//! `NextEntryOffset` counts from the start of the record to the
//! start of the next one, and zero ends the chain. Nothing in the layout
//! is aligned for the reader: the offset need not be even, so a name is
//! read as bytes and realigned rather than pointed at as `u16`.
//!
//! It lives in a file of its own, compiled on every target rather than
//! only on Windows, because a walk over bytes somebody else wrote is a
//! parser. It is fuzzed in src/testing/fuzz_test.zig, and a decoder that exists
//! only on Windows can only be fuzzed there -- which, for a backend
//! whose host is a CI runner, would be nowhere a change is written.

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Kind = std.Io.File.Kind;
const assert = aegis.assert.invariant;

/// How the kernel was asked to write a record's header. Both begin with
/// `NextEntryOffset` and `Action`, and end with `FileNameLength`, which the
/// name follows.
pub const Layout = enum {
    /// `FILE_NOTIFY_INFORMATION`: those three and nothing else.
    plain,
    /// `FILE_NOTIFY_EXTENDED_INFORMATION`, as winnt.h lays it out: between the
    /// second and the last, four times, two sizes, `FileAttributes`,
    /// `ReparsePointTag`, and the entry's and its directory's `FileId`.
    extended,

    /// The size of the header, so the least a record takes.
    pub fn headerLen(layout: Layout) usize {
        return switch (layout) {
            .plain => 3 * @sizeOf(u32),
            .extended => tag_at + @sizeOf(u32) + 2 * @sizeOf(i64) + @sizeOf(u32),
        };
    }

    /// Where `FileNameLength` is.
    fn nameLenAt(layout: Layout) usize {
        return layout.headerLen() - @sizeOf(u32);
    }
};

/// Where an extended record has `FileAttributes` and `ReparsePointTag`.
const attributes_at = 2 * @sizeOf(u32) + 6 * @sizeOf(i64);
const tag_at = attributes_at + @sizeOf(u32);

comptime {
    const Extended = std.os.windows.FILE.NOTIFY.EXTENDED_INFORMATION;
    assert(attributes_at == @offsetOf(Extended, "FileAttributes"), "attributes_at is FileAttributes");
    assert(tag_at == @offsetOf(Extended, "u"), "tag_at is ReparsePointTag");
    assert(Layout.extended.nameLenAt() == @offsetOf(Extended, "FileNameLength"), "nameLenAt is FileNameLength");
    assert(Layout.extended.headerLen() == @offsetOf(Extended, "FileName"), "the name follows its length");
}

/// The bits of `FileAttributes` and `ReparsePointTag` that say what an entry
/// is, as winnt.h spells them.
pub const Bits = struct {
    pub const directory: u32 = 0x10;
    pub const reparse_point: u32 = 0x400;
    /// A tag with this bit stands for another entry, as a symbolic link or a
    /// junction does (`IsReparseTagNameSurrogate`).
    pub const name_surrogate: u32 = 0x2000_0000;
};

/// The `FILE_ACTION_*` numbers a record carries, as winnt.h spells them.
pub const Action = struct {
    pub const added: u32 = 1;
    pub const removed: u32 = 2;
    pub const modified: u32 = 3;
    pub const renamed_old_name: u32 = 4;
    pub const renamed_new_name: u32 = 5;
};

/// One record of the chain.
pub const Record = struct {
    /// Which of the `FILE_ACTION_*` numbers the kernel used.
    action: u32,
    /// The name, as the kernel wrote it: UTF-16 code units in
    /// little-endian bytes, relative to the watched directory and
    /// already spelled with backslashes. A slice of the buffer, and not
    /// necessarily aligned for `u16`, which is what `wtf8Alloc` is for.
    name: []const u8,
    /// `FileAttributes`, or zero where the layout has none or the file system
    /// gave none: an entry with no attribute of its own has
    /// `FILE_ATTRIBUTE_NORMAL`.
    attributes: u32 = 0,
    /// `ReparsePointTag`, which means something with `Bits.reparse_point`.
    tag: u32 = 0,

    /// What the entry is, or was before it was removed, as a `stat` of it would
    /// say: a link to a directory is no directory. Null where the record does
    /// not say.
    pub fn kind(r: Record) ?Kind {
        if (r.attributes == 0) return null;
        if (r.attributes & Bits.reparse_point != 0 and r.tag & Bits.name_surrogate != 0) return .sym_link;
        return if (r.attributes & Bits.directory != 0) .directory else .file;
    }

    /// The name as WTF-8, allocated. The copy is what realigns it.
    pub fn wtf8Alloc(r: Record, gpa: Allocator) Allocator.Error![]u8 {
        const units = try gpa.alloc(u16, r.name.len / 2);
        defer gpa.free(units);
        @memcpy(std.mem.sliceAsBytes(units), r.name);
        return std.unicode.wtf16LeToWtf8Alloc(gpa, units);
    }
};

pub const Error = error{
    /// A record, or the name inside one, runs past the end of what the
    /// read transferred.
    TruncatedRecord,
    /// `FileNameLength` is not a whole number of UTF-16 code units, so
    /// the name the record claims to hold cannot be read as one.
    OddNameLength,
    /// `NextEntryOffset` points inside the record it follows rather
    /// than past it, which is a chain with no end to walk to.
    OverlappingRecords,
};

/// Walks the chain.
pub const Iterator = struct {
    bytes: []const u8,
    layout: Layout,
    offset: usize,
    done: bool,

    /// The next record, or `null` at the end of the chain.
    pub fn next(it: *Iterator) Error!?Record {
        if (it.done) return null;
        const rest = it.bytes[it.offset..];
        if (rest.len == 0) return null;
        const header_len = it.layout.headerLen();
        if (rest.len < header_len) return error.TruncatedRecord;

        const next_offset = std.mem.readInt(u32, rest[0..4], .little);
        const action = std.mem.readInt(u32, rest[4..8], .little);
        const name_len = std.mem.readInt(u32, rest[it.layout.nameLenAt()..][0..4], .little);
        if (name_len % 2 != 0) return error.OddNameLength;
        if (name_len > rest.len - header_len) return error.TruncatedRecord;

        const record: Record = .{
            .action = action,
            .name = rest[header_len..][0..name_len],
            .attributes = if (it.layout == .extended) std.mem.readInt(u32, rest[attributes_at..][0..4], .little) else 0,
            .tag = if (it.layout == .extended) std.mem.readInt(u32, rest[tag_at..][0..4], .little) else 0,
        };
        if (next_offset == 0) {
            it.done = true;
            return record;
        }
        if (next_offset < header_len + name_len) return error.OverlappingRecords;
        // Equal is short too: the chain says another record starts where
        // the read ends.
        if (next_offset >= rest.len) return error.TruncatedRecord;
        it.offset += next_offset;
        // A chain that goes on goes on inside the read.
        assert(it.offset < it.bytes.len, "it.offset < it.bytes.len");
        return record;
    }
};

/// Walks the records of `bytes`, written in `layout`.
pub fn iterate(bytes: []const u8, layout: Layout) Iterator {
    return .{ .bytes = bytes, .layout = layout, .offset = 0, .done = false };
}

/// What the records after a `removed` say about the name it gave up.
pub const Arrival = union(enum) {
    /// The record that moves an entry onto a name: an `added`, or the
    /// `renamed_new_name` of a rename. Whether that name is the removed
    /// one is the caller's to compare.
    moved: Record,
    /// No move comes next.
    none,
    /// The chain ends before it could say: the removal was its last
    /// record, or an old name was with no new name after it. The rest is
    /// in the next read.
    unsaid,
};

/// What the records `rest` has still to walk say about a removal just
/// before them. See `Arrival`.
///
/// A rename that replaces an entry is written by the kernel as the
/// replaced entry's `removed` and then the rename's own records:
/// `renamed_old_name` and `renamed_new_name` when the entry came from
/// the directory the read is on, `added` alone when it came from another.
/// The rename's records may be in the next read rather than this one, so
/// the same question is asked of a next read from its start, which is
/// why a new name with no old name before it is a move too. `rest` is a
/// copy, so the caller's walk is where it was, and a chain that cannot be
/// followed is no move: the caller's own walk comes to the same fault and
/// says so.
pub fn arrival(rest: Iterator) Arrival {
    var it = rest;
    const first = (it.next() catch return .none) orelse return .unsaid;
    if (first.action == Action.added or first.action == Action.renamed_new_name) {
        return .{ .moved = first };
    }
    if (first.action != Action.renamed_old_name) return .none;
    const second = (it.next() catch return .none) orelse return .unsaid;
    return if (second.action == Action.renamed_new_name) .{ .moved = second } else .none;
}

/// Writes one record the way the kernel writes it, and answers how many
/// bytes that took. The inverse of `Iterator.next`, for the tests below
/// and for the fuzz properties.
///
/// `last` ends the chain, which is what a zero `NextEntryOffset` means. What
/// lookout does not read of an extended header is zero.
pub fn encode(out: []u8, layout: Layout, record: Record, last: bool) usize {
    const name = record.name;
    const header_len = layout.headerLen();
    const len = header_len + name.len;
    // A name is UTF-16 code units, which `Iterator.next` insists on.
    assert(out.len >= len, "out.len >= len");
    assert(name.len % 2 == 0, "name.len % 2 == 0");
    @memset(out[0..header_len], 0);
    std.mem.writeInt(u32, out[0..4], if (last) 0 else @intCast(len), .little);
    std.mem.writeInt(u32, out[4..8], record.action, .little);
    if (layout == .extended) {
        std.mem.writeInt(u32, out[attributes_at..][0..4], record.attributes, .little);
        std.mem.writeInt(u32, out[tag_at..][0..4], record.tag, .little);
    }
    std.mem.writeInt(u32, out[layout.nameLenAt()..][0..4], @intCast(name.len), .little);
    @memcpy(out[header_len..][0..name.len], name);
    return len;
}

const testing = std.testing;
const expect = @import("shakedown").expect;

const plain_len = Layout.plain.headerLen();

/// "a.txt" and "b.txt" as the kernel spells them.
const a_txt = std.mem.sliceAsBytes(&[_]u16{ 'a', '.', 't', 'x', 't' });
const b_txt = std.mem.sliceAsBytes(&[_]u16{ 'b', '.', 't', 'x', 't' });

test "a read that transferred nothing is an empty chain" {
    // What `ReadDirectoryChangesW` leaves when its buffer overflowed:
    // "the entire contents of the buffer are discarded, the
    // lpBytesReturned parameter contains zero". The backend reads the
    // zero as `lookout.Kind.overflow` before it decodes anything; the
    // decoder's part is to make nothing of nothing, not an error.
    var it = iterate(&.{}, .plain);
    try expect.equal(@as(?Record, null), try it.next());
    try expect.equal(@as(?Record, null), try it.next());
}

test "a chain of two records ends at the zero offset" {
    var buffer: [128]u8 = undefined;
    var len: usize = 0;
    len += encode(buffer[len..], .plain, .{ .action = 1, .name = a_txt }, false);
    len += encode(buffer[len..], .plain, .{ .action = 2, .name = b_txt }, true);

    var it = iterate(buffer[0..len], .plain);
    const first = (try it.next()).?;
    try expect.equal(@as(u32, 1), first.action);
    const name = try first.wtf8Alloc(testing.allocator);
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("a.txt", name);

    const second = (try it.next()).?;
    try expect.equal(@as(u32, 2), second.action);
    try expect.equal(@as(?Record, null), try it.next());
}

test "a name read from an odd offset is still a name" {
    // `NextEntryOffset` is not required to be even, so the second
    // record's name can start on an odd byte. Reading it as `u16`
    // where it lies is what a decoder must not do.
    var buffer: [128]u8 = undefined;
    std.mem.writeInt(u32, buffer[0..4], plain_len + 1, .little);
    std.mem.writeInt(u32, buffer[4..8], 1, .little);
    std.mem.writeInt(u32, buffer[8..12], 0, .little);
    buffer[12] = 0;
    const len = plain_len + 1 + encode(buffer[plain_len + 1 ..], .plain, .{ .action = 2, .name = b_txt }, true);

    var it = iterate(buffer[0..len], .plain);
    _ = (try it.next()).?;
    const second = (try it.next()).?;
    const name = try second.wtf8Alloc(testing.allocator);
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("b.txt", name);
}

test "a name that runs past the end of the read is a named error" {
    var buffer: [128]u8 = undefined;
    const len = encode(&buffer, .plain, .{ .action = 1, .name = a_txt }, true);

    var it = iterate(buffer[0 .. len - 2], .plain);
    try expect.failure(error.TruncatedRecord, it.next());
}

test "half a code unit is a named error" {
    var buffer: [128]u8 = undefined;
    _ = encode(&buffer, .plain, .{ .action = 1, .name = a_txt }, true);
    std.mem.writeInt(u32, buffer[8..12], 9, .little);

    var it = iterate(buffer[0 .. plain_len + 10], .plain);
    try expect.failure(error.OddNameLength, it.next());
}

test "an offset that points back into the record is a named error" {
    var buffer: [128]u8 = undefined;
    const len = encode(&buffer, .plain, .{ .action = 1, .name = a_txt }, false);
    std.mem.writeInt(u32, buffer[0..4], 4, .little);

    var it = iterate(buffer[0..len], .plain);
    try expect.failure(error.OverlappingRecords, it.next());
}

test "an offset that points past the read is a named error" {
    var buffer: [128]u8 = undefined;
    const len = encode(&buffer, .plain, .{ .action = 1, .name = a_txt }, false);
    std.mem.writeInt(u32, buffer[0..4], 4096, .little);

    var it = iterate(buffer[0..len], .plain);
    try expect.failure(error.TruncatedRecord, it.next());
}

test "the move that follows a removal is found, and nothing else is" {
    var bytes: [256]u8 align(4) = undefined;
    const Said = std.meta.Tag(Arrival);
    const Case = struct { actions: []const u32, said: Said, arrives: ?u32 = null };
    const cases = [_]Case{
        // Renamed over `a.txt` from `b.txt` in the same directory.
        .{ .actions = &.{ Action.removed, Action.renamed_old_name, Action.renamed_new_name }, .said = .moved, .arrives = Action.renamed_new_name },
        // Moved over `a.txt` from another directory.
        .{ .actions = &.{ Action.removed, Action.added }, .said = .moved, .arrives = Action.added },
        // The new name first, as a next read that the old name did not
        // fit in before begins.
        .{ .actions = &.{ Action.removed, Action.renamed_new_name }, .said = .moved, .arrives = Action.renamed_new_name },
        // A removal and then something else.
        .{ .actions = &.{ Action.removed, Action.modified }, .said = .none },
        .{ .actions = &.{ Action.removed, Action.renamed_old_name, Action.removed }, .said = .none },
        // The chain ends before it says.
        .{ .actions = &.{Action.removed}, .said = .unsaid },
        .{ .actions = &.{ Action.removed, Action.renamed_old_name }, .said = .unsaid },
    };
    for (cases) |case| {
        var len: usize = 0;
        for (case.actions, 0..) |action, i| {
            const name = if (action == Action.renamed_old_name) b_txt else a_txt;
            len += encode(bytes[len..], .plain, .{ .action = action, .name = name }, i == case.actions.len - 1);
        }
        var it = iterate(bytes[0..len], .plain);
        const removal = (try it.next()).?;
        try expect.equal(Action.removed, removal.action);
        const found = arrival(it);
        try expect.equal(case.said, std.meta.activeTag(found));
        if (found == .moved) {
            try expect.equal(case.arrives.?, found.moved.action);
            try expect.equalSlices(u8, a_txt, found.moved.name);
        }
        // The caller's walk is untouched.
        const after: ?u32 = if (case.actions.len > 1) case.actions[1] else null;
        try expect.equal(after, if (try it.next()) |r| r.action else null);
    }

    // A chain that breaks after the removal is no move.
    var len = encode(&bytes, .plain, .{ .action = Action.removed, .name = a_txt }, false);
    len += encode(bytes[len..], .plain, .{ .action = Action.added, .name = a_txt }, false);
    var it = iterate(bytes[0..len], .plain);
    _ = try it.next();
    try expect.equal(Arrival.none, arrival(it));
}

test "an extended record says what its entry is, and where its fields are" {
    // `FILE_NOTIFY_EXTENDED_INFORMATION` (winnt.h) by its offsets, two records.
    var buffer: [256]u8 = @splat(0xaa);
    const len = 84 + a_txt.len;
    std.mem.writeInt(u32, buffer[0..4], 96, .little);
    std.mem.writeInt(u32, buffer[4..8], Action.removed, .little);
    std.mem.writeInt(u32, buffer[56..60], Bits.directory, .little);
    std.mem.writeInt(u32, buffer[80..84], a_txt.len, .little);
    @memcpy(buffer[84..len], a_txt);
    const second = buffer[96..];
    std.mem.writeInt(u32, second[0..4], 0, .little);
    std.mem.writeInt(u32, second[4..8], Action.added, .little);
    std.mem.writeInt(u32, second[56..60], 0x20, .little);
    std.mem.writeInt(u32, second[80..84], b_txt.len, .little);
    @memcpy(second[84..][0..b_txt.len], b_txt);

    var it = iterate(buffer[0 .. 96 + 84 + b_txt.len], .extended);
    const gone = (try it.next()).?;
    try expect.equal(Action.removed, gone.action);
    try expect.equalSlices(u8, a_txt, gone.name);
    try expect.equal(@as(?Kind, .directory), gone.kind());
    const made = (try it.next()).?;
    try expect.equal(Action.added, made.action);
    try expect.equalSlices(u8, b_txt, made.name);
    try expect.equal(@as(?Kind, .file), made.kind());
    try expect.equal(@as(?Record, null), try it.next());

    // A header cut short, and a name past the end of the read.
    var cut = iterate(buffer[96..][0..83], .extended);
    try expect.failure(error.TruncatedRecord, cut.next());
    cut = iterate(buffer[96..][0 .. 84 + b_txt.len - 2], .extended);
    try expect.failure(error.TruncatedRecord, cut.next());
}

test "a record's attributes say what a stat would, or nothing" {
    const cases = [_]struct { u32, u32, ?Kind }{
        .{ 0, 0, null },
        .{ 0x80, 0, .file }, // FILE_ATTRIBUTE_NORMAL
        .{ Bits.directory, 0, .directory },
        .{ Bits.directory | Bits.reparse_point, 0xA000_000C, .sym_link }, // IO_REPARSE_TAG_SYMLINK
        .{ Bits.directory | Bits.reparse_point, 0xA000_0003, .sym_link }, // IO_REPARSE_TAG_MOUNT_POINT
        .{ Bits.directory | Bits.reparse_point, 0x9000_001A, .directory }, // IO_REPARSE_TAG_CLOUD
        // Without the attribute the field is the size of extended attributes.
        .{ Bits.directory, 0xA000_000C, .directory },
        .{ 0x20 | Bits.reparse_point, 0xA000_000C, .sym_link },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const wrote = encode(&buffer, .extended, .{ .action = Action.removed, .name = a_txt, .attributes = case[0], .tag = case[1] }, true);
        var it = iterate(buffer[0..wrote], .extended);
        const read = (try it.next()).?;
        try expect.equal(case[0], read.attributes);
        try expect.equal(case[2], read.kind());
    }
    // The plain layout says nothing.
    var buffer: [64]u8 = undefined;
    var it = iterate(buffer[0..encode(&buffer, .plain, .{ .action = Action.removed, .name = a_txt }, true)], .plain);
    try expect.equal(@as(?Kind, null), (try it.next()).?.kind());
}
