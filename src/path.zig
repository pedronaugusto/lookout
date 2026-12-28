//! Canonical kernel spelling comparisons. No Unicode equivalence is
//! inferred here: directory listings and native events already name entries.
const std = @import("std");
const builtin = @import("builtin");

/// The separators a path can be spelled with. Windows takes either;
/// everywhere else a backslash is an ordinary character in a name.
pub const separators: []const u8 = if (builtin.target.os.tag == .windows) "\\/" else "/";

/// How many paths this thread's tests have had read: one for each comparison
/// and each hash here, and for each node a `PathTree` walk looks at. A test
/// of what something costs counts these, since a clock would not repeat.
pub const test_access = if (builtin.is_test) struct {
    pub threadlocal var looks: usize = 0;
} else struct {};

/// Counts one path looked at, in a test, and is nothing anywhere else.
pub fn look() void {
    if (builtin.is_test) test_access.looks += 1;
}

pub fn isSep(c: u8) bool {
    return std.mem.findScalar(u8, separators, c) != null;
}

/// Whether two paths name the same thing.
pub fn eql(a: []const u8, b: []const u8) bool {
    look();
    return std.mem.eql(u8, a, b);
}

/// The part of `path` below `root`: empty when the two name the same
/// path, and `null` when `path` is not under `root` at all.
///
/// Both arguments have canonical kernel spelling; the suffix borrows `path`.
pub fn relative(root: []const u8, path: []const u8) ?[]const u8 {
    look();
    if (!std.mem.startsWith(u8, path, root)) return null;
    var rest = path[root.len..];
    if (rest.len == 0) return rest;
    if ((root.len == 0 or !isSep(root[root.len - 1])) and !isSep(rest[0])) return null;
    while (rest.len != 0 and isSep(rest[0])) rest = rest[1..];
    return rest;
}

/// How many components below `root` `path` is, 0 for `root` itself, or null when
/// it is not under it.
pub fn depth(root: []const u8, path: []const u8) ?usize {
    var components = std.mem.tokenizeAny(u8, relative(root, path) orelse return null, separators);
    var count: usize = 0;
    while (components.next()) |_| count += 1;
    return count;
}

/// Whether `path` is `root` or something under it.
pub fn within(root: []const u8, path: []const u8) bool {
    return relative(root, path) != null;
}

/// The directory `path` is in, or null when nothing is above it. Every
/// directory `within` has `path` under is reached by asking again of the
/// answer: a root spelled with its separator (`C:\`, `\\server\share\`) is
/// under the same root spelled without.
pub fn above(path: []const u8) ?[]const u8 {
    if (std.Io.Dir.path.dirname(path)) |dir| return dir;
    const bare = std.mem.trimEnd(u8, path, separators);
    return if (bare.len == 0 or bare.len == path.len) null else bare;
}

/// A hash of the canonical kernel spelling, so that two paths `eql` calls equal
/// land in one bucket.
pub fn hash(p: []const u8) u64 {
    look();
    return std.hash.Wyhash.hash(0, p);
}

/// `hash` of a path held by one of several owners -- a watch, say -- so
/// that the same path under two owners lands in two buckets. The one
/// mixing every map keyed by owner and path uses.
pub fn hashOwned(owner: u64, p: []const u8) u64 {
    return hash(p) ^ (owner *% 0x9e3779b97f4a7c15);
}

/// The two above under names a hash-map context can reach past its own
/// `hash` and `eql`.
const same = eql;
const digest = hash;

/// The context a hash map of paths is keyed with.
pub const MapContext = struct {
    pub fn hash(_: MapContext, key: []const u8) u64 {
        return digest(key);
    }
    pub fn eql(_: MapContext, a: []const u8, b: []const u8) bool {
        return same(a, b);
    }
};

/// The context an array hash map of paths is keyed with.
pub const ArrayMapContext = struct {
    pub fn hash(_: ArrayMapContext, key: []const u8) u32 {
        return @truncate(digest(key));
    }
    pub fn eql(_: ArrayMapContext, a: []const u8, b: []const u8, _: usize) bool {
        return same(a, b);
    }
};

/// A set of paths, compared as the file system compares them.
pub fn Set(comptime V: type) type {
    return std.array_hash_map.Custom([]const u8, V, ArrayMapContext, true);
}

/// `path`, absolute and as the kernel spells it, in the form in which Windows
/// takes a name of any length: without the prefix, its own calls refuse one of
/// 260 characters or more as a path that is not there. One already in that
/// form, or a device's, stays. The caller owns the result.
pub fn verbatim(gpa: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    if (std.mem.startsWith(u8, path, "\\\\?\\") or std.mem.startsWith(u8, path, "\\\\.\\")) return gpa.dupe(u8, path);
    // A share: `\\server\share` is `\\?\UNC\server\share`.
    if (std.mem.startsWith(u8, path, "\\\\")) return std.mem.concat(gpa, u8, &.{ "\\\\?\\UNC\\", path[2..] });
    return std.mem.concat(gpa, u8, &.{ "\\\\?\\", path });
}

test "a Windows path is put in the form that takes any length once" {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "C:\\a\\b", "\\\\?\\C:\\a\\b" },
        .{ "\\\\server\\share\\a", "\\\\?\\UNC\\server\\share\\a" },
        .{ "\\\\?\\C:\\a", "\\\\?\\C:\\a" },
        .{ "\\\\.\\pipe", "\\\\.\\pipe" },
    }) |pair| {
        const got = try verbatim(gpa, pair[0]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(pair[1], got);
    }
}

test "canonical kernel paths retain case composition invalid bytes and boundaries" {
    const testing = std.testing;
    try testing.expect(!eql("/w/A", "/w/a"));
    try testing.expect(!eql("/w/café", "/w/cafe\u{301}"));
    const broken = "/w/\xff\xfe";
    try testing.expect(eql(broken, broken));
    try testing.expect(!eql(broken, "/w/\xff\xfd"));
    try testing.expectEqualStrings("\xff\xfe", relative("/w", broken).?);
    try testing.expectEqualStrings("", relative("/w", "/w").?);
    try testing.expectEqualStrings("a/b", relative("/w", "/w/a/b").?);
    try testing.expect(relative("/w", "/wider/a") == null);
    try testing.expectEqualStrings("tmp/a", relative("/", "/tmp/a").?);
    if (builtin.target.os.tag == .windows) {
        try testing.expectEqualStrings("tmp\\a", relative("C:\\", "C:\\tmp\\a").?);
    }
}

test "the directories above a path are the ones it is within" {
    const testing = std.testing;
    const paths: []const []const u8 = if (builtin.target.os.tag == .windows)
        &.{ "C:\\", "C:\\a", "C:\\a\\b", "C:\\ab", "\\\\h\\s", "\\\\h\\s\\", "\\\\h\\s\\a", "\\\\h\\s\\a\\b", "\\\\h\\so\\a" }
    else
        &.{ "/", "/a", "/ab", "/a/b", "/a/b/c", "/a/bc", "/\xff", "/\xff/x" };
    for (paths) |path| {
        for (paths) |root| {
            var at: ?[]const u8 = path;
            const reached = while (at) |dir| : (at = above(dir)) {
                if (eql(dir, root)) break true;
            } else false;
            try testing.expect(reached == within(root, path));
        }
    }
    try testing.expect(above("/") == null);
    try testing.expect(above("name") == null);
}

test "a depth counts the components below a root" {
    const s = std.Io.Dir.path.sep_str;
    try std.testing.expectEqual(@as(?usize, 0), depth(s ++ "w", s ++ "w"));
    try std.testing.expectEqual(@as(?usize, 1), depth(s ++ "w", s ++ "w" ++ s ++ "a"));
    try std.testing.expectEqual(@as(?usize, 2), depth(s ++ "w", s ++ "w" ++ s ++ "a" ++ s ++ "b"));
    try std.testing.expectEqual(@as(?usize, 1), depth(s, s ++ "a"));
    try std.testing.expectEqual(@as(?usize, null), depth(s ++ "w", s ++ "wa"));
}
