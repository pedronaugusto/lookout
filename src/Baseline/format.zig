//! Portable baseline storage. The checksum is checked before JSON is read.
const std = @import("std");
const strand = @import("strand");
const assert = aegis.assert.invariant;
const builtin = @import("builtin");
const Snapshot = @import("../Snapshot.zig");
const identity = @import("../identity.zig");
const sweep = @import("sweep");
const path = @import("../path.zig");
const aegis = @import("aegis");

pub const State = struct {
    platform: []const u8,
    root: []const u8,
    recursive: bool,
    max_dir_entries: usize,
    ignore: []const []const u8,
    only: []const []const u8,
    dirs: []const Directory,
    case: ?sweep.Case = null,
    normalization: ?identity.Policy.Normalization = null,
    policy: identity.Policy = .{},
    identity_override: ?identity.Policy = null,
    max_depth: ?usize = null,
    /// A root and a name are bytes the system gave: text when they are UTF-8.
    pub const strand = .{ .fields = .{ .root = .{ .as = .text_or_bytes }, .ignore = .{ .as = .text_or_bytes }, .only = .{ .as = .text_or_bytes } } };
};
pub const Directory = struct {
    path: []const u8,
    truncated: bool,
    check_contents: bool,
    entries: []const Entry,
    policy: identity.Policy = .{},
    pub const strand = .{ .fields = .{ .path = .{ .as = .text_or_bytes } } };
};
/// An entry's metadata as the file holds it: `Snapshot.Meta`, with its
/// times the integers of nanoseconds since the epoch they are.
pub const Meta = struct {
    size: u64,
    mtime_ns: i96,
    ctime_ns: i96,
    file_kind: std.Io.File.Kind,
    racy: bool = false,
    content_hash: ?u64 = null,

    /// `meta` as the file holds it.
    pub fn of(meta: Snapshot.Meta) Meta {
        return .{ .size = meta.size, .mtime_ns = meta.mtime.raw(), .ctime_ns = meta.ctime.raw(), .file_kind = meta.file_kind, .racy = meta.racy, .content_hash = meta.content_hash };
    }

    /// The metadata the file holds, as a snapshot keeps it.
    pub fn snapshot(m: Meta) Snapshot.Meta {
        return .{ .size = m.size, .mtime = .fromRaw(m.mtime_ns), .ctime = .fromRaw(m.ctime_ns), .file_kind = m.file_kind, .racy = m.racy, .content_hash = m.content_hash };
    }
};

pub const Entry = struct {
    name: []const u8,
    meta: Meta,
    pub const strand = .{ .fields = .{ .name = .{ .as = .text_or_bytes } } };
};
pub const ParseError = error{ OutOfMemory, InvalidBaseline, UnsupportedBaselineVersion, ForeignBaseline };
const magic = "LOOKBASE";
/// The layout `encode` writes and `parse` reads: the magic, the version,
/// then the checksum of the JSON after them.
const version: u32 = 2;
const version_at = magic.len;
const digest_at = version_at + @sizeOf(u32);
const Sha256 = std.crypto.hash.sha2.Sha256;
const header_size = 44;

comptime {
    assert(header_size == digest_at + Sha256.digest_length, "header_size == digest_at + Sha256.digest_length");
}
pub const platform = @tagName(builtin.target.os.tag);
/// The largest file `parse` takes, and so the largest `encode` makes.
pub const file_limit = 256 * 1024 * 1024;

/// `BaselineTooLarge` is a tree whose names pass `file_limit`.
pub const EncodeError = std.mem.Allocator.Error || error{BaselineTooLarge};

pub fn encode(gpa: std.mem.Allocator, state: State) EncodeError![]u8 {
    return encodeWithin(gpa, state, file_limit);
}

fn encodeWithin(gpa: std.mem.Allocator, state: State, limit: usize) EncodeError![]u8 {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    strand.json.write(&text.writer, state, .{ .limits = .sized(std.math.maxInt(usize)) }) catch |err| return switch (err) {
        error.WriteFailed, error.OutOfMemory => error.OutOfMemory,
        // unreachable: names and patterns are text or bytes, within limits as large as memory
        else => unreachable,
    };
    const payload = text.written();
    if (payload.len > limit - header_size) return error.BaselineTooLarge;
    const bytes = try gpa.alloc(u8, header_size + payload.len);
    @memcpy(bytes[0..version_at], magic);
    std.mem.writeInt(u32, bytes[version_at..digest_at], version, .little);
    Sha256.hash(payload, bytes[digest_at..header_size], .{});
    @memcpy(bytes[header_size..], payload);
    return bytes;
}

pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) ParseError!strand.json.Parsed(State) {
    if (bytes.len < header_size or bytes.len > file_limit or !std.mem.eql(u8, bytes[0..version_at], magic)) return error.InvalidBaseline;
    if (std.mem.readInt(u32, bytes[version_at..digest_at], .little) != version) return error.UnsupportedBaselineVersion;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes[header_size..], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[digest_at..header_size])) return error.InvalidBaseline;
    // A baseline is bounded by its file: every name in it is spelled there.
    var parsed = strand.json.parseOwned(State, gpa, bytes[header_size..], .{ .limits = .sized(bytes.len) }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidBaseline,
    };
    errdefer parsed.deinit();
    const state = parsed.value;
    if (!std.mem.eql(u8, state.platform, @tagName(builtin.target.os.tag))) return error.ForeignBaseline;
    if (!std.Io.Dir.path.isAbsolute(state.root) or !safePath(state.root)) return error.InvalidBaseline;
    var dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer dirs.deinit(gpa);
    for (state.dirs) |dir| {
        const rel = path.relative(state.root, dir.path) orelse return error.InvalidBaseline;
        if ((!state.recursive and rel.len != 0) or !safePath(rel)) return error.InvalidBaseline;
        const found = try dirs.getOrPut(gpa, dir.path);
        if (found.found_existing) return error.InvalidBaseline;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(gpa);
        for (dir.entries) |entry| {
            if (entry.name.len == 0 or !safePath(entry.name) or std.mem.findAny(u8, entry.name, path.separators) != null) return error.InvalidBaseline;
            const named = try names.getOrPut(gpa, entry.name);
            if (named.found_existing) return error.InvalidBaseline;
        }
    }
    if (state.dirs.len != 0 and !dirs.contains(state.root)) return error.InvalidBaseline;
    return parsed;
}

fn safePath(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, 0) != null) return false;
    var it = std.mem.tokenizeAny(u8, text, path.separators);
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

test "a baseline as large as a file may be is written, and one past it is refused by name" {
    const gpa = std.testing.allocator;
    const expect = @import("shakedown").expect;
    const root = if (builtin.target.os.tag == .windows) "C:\\tree" else "/tree";
    const state: State = .{ .platform = platform, .root = root, .recursive = false, .max_dir_entries = 4096, .ignore = &.{}, .only = &.{}, .dirs = &.{} };
    const bytes = try encode(gpa, state);
    defer gpa.free(bytes);
    const most = try encodeWithin(gpa, state, bytes.len);
    defer gpa.free(most);
    try std.testing.expectEqualSlices(u8, bytes, most);
    try expect.failure(error.BaselineTooLarge, encodeWithin(gpa, state, bytes.len - 1));
}
