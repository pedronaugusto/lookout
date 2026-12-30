//! Filesystem name capabilities, measured on each root or directory.
//! Unknown facts preserve exact spelling. Matching policy is caller data;
//! node and event keys retain the canonical spelling returned by the kernel.
const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");

pub const Policy = struct {
    case_sensitive: bool = true,
    normalization: Normalization = .exact,
    pub const Normalization = enum { exact, nfc };
};
pub const Capabilities = struct {
    case_sensitive: ?bool = null,
    normalization: ?Policy.Normalization = null,
    pub fn policy(c: Capabilities, explicit: ?Policy) Policy {
        return explicit orelse .{ .case_sensitive = c.case_sensitive orelse true, .normalization = c.normalization orelse .exact };
    }
};

/// How many times this thread's tests have had a file system asked.
pub const test_access = if (builtin.is_test) struct {
    pub threadlocal var reads: usize = 0;
} else struct {};

/// The policy of the directory asked about last, so that a run of changes in
/// one directory measures it once and not once a change: on Linux a
/// measurement is up to five system calls.
///
/// What it holds is true of the directory when it was measured. Whoever
/// keeps one calls `forget` where a directory may be another since: at the
/// start of each read of changes, and at a change to a directory.
pub const Last = struct {
    buffer: [longest]u8 = undefined,
    len: ?usize = null,
    facts: Capabilities = .{},

    /// A longer path is measured each time.
    const longest = 4096;

    /// What `read` says of `path`, or `explicit`, which needs no measurement.
    pub fn policy(last: *Last, io: std.Io, path: []const u8, explicit: ?Policy) Policy {
        if (explicit) |given| return given;
        if (last.len) |len| {
            if (std.mem.eql(u8, last.buffer[0..len], path)) return last.facts.policy(null);
        }
        last.len = null;
        const facts = read(io, path);
        if (path.len <= longest) {
            @memcpy(last.buffer[0..path.len], path);
            last.len = path.len;
            last.facts = facts;
        }
        return facts.policy(null);
    }

    pub fn forget(last: *Last) void {
        last.len = null;
    }
};

/// What `path`'s filesystem says about its names; unknown where it says
/// nothing or cannot be asked. A cancel that lands in the asking is put
/// back for the caller's next cancellation point: nothing is established,
/// and the cancel is not lost.
pub fn read(io: std.Io, path: []const u8) Capabilities {
    if (builtin.is_test) test_access.reads += 1;
    if (builtin.target.os.tag.isDarwin()) {
        var name_buffer: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
        const name = nativeName(path, &name_buffer) orelse return .{};
        const Attr = extern struct { count: u16 = 5, reserved: u16 = 0, common: u32 = 0, volume: u32 = 0x80020000, directory: u32 = 0, file: u32 = 0, fork: u32 = 0 };
        var attrs: Attr = .{};
        const Result = extern struct { len: u32, capabilities: [4]u32, valid: [4]u32 };
        var result: Result = undefined;
        // getattrlist(2) writes the attribute buffer where it answers 0; its length is checked too
        if (getattrlist(name, &attrs, &result, @sizeOf(Result), 0) != 0 or result.len != @sizeOf(Result)) return .{};
        return .{ .case_sensitive = if (result.valid[0] & 0x100 != 0) result.capabilities[0] & 0x100 != 0 else null };
    }
    if (builtin.target.os.tag == .windows) {
        const measured = directoryPath(io, path);
        const directory = std.Io.Dir.cwd().openDir(io, measured, .{}) catch |err| return unmeasured(io, err);
        defer directory.close(io);
        var flags: u32 = undefined;
        if (GetFileInformationByHandleEx(directory.handle, 23, &flags, @sizeOf(u32)) == .FALSE) return .{};
        // The directory case flag establishes no normalization capability.
        return .{ .case_sensitive = flags & 1 != 0 };
    }
    if (builtin.target.os.tag == .linux) {
        var name_buffer: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
        const name = nativeName(path, &name_buffer) orelse return .{};
        var storage: [256]usize = undefined;
        // statfs(2) writes its structure where it succeeds
        const rc = std.os.linux.syscall2(.statfs, @intFromPtr(name.ptr), @intFromPtr(&storage)); // safe: the syscall borrows the terminated name and aligned writable statfs buffer
        if (std.os.linux.errno(rc) != .SUCCESS) return .{};
        switch (storage[0]) {
            0xef53, 0xf2f52010 => {
                const dir = std.Io.Dir.cwd().openDir(io, directoryPath(io, path), .{}) catch |err| return unmeasured(io, err);
                defer dir.close(io);
                var flags: c_long = 0;
                const request: usize = if (@sizeOf(c_long) == 8) 0x80086601 else 0x80046601;
                const query = std.os.linux.syscall3(.ioctl, @intCast(dir.handle), request, @intFromPtr(&flags)); // safe: GETFLAGS writes one native long into flags while the directory handle is open
                if (std.os.linux.errno(query) != .SUCCESS) return .{};
                return .{ .case_sensitive = flags & 0x40000000 == 0, .normalization = if (flags & 0x40000000 == 0) .exact else null };
            },
            // A filesystem type alone does not establish its naming flags.
            else => return .{},
        }
    }
    return .{};
}
fn nativeName(path: []const u8, buffer: *[std.Io.Dir.max_path_bytes + 1]u8) ?[:0]const u8 {
    if (path.len >= buffer.len) return null;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    return buffer[0..path.len :0];
}

// libc's getattrlist, declared as the system documents it, called only from this file
extern "c" fn getattrlist([*:0]const u8, *const anyopaque, *anyopaque, usize, c_ulong) c_int;
// kernel32's GetFileInformationByHandleEx, declared as the system documents it, called only from this file
extern "kernel32" fn GetFileInformationByHandleEx(std.os.windows.HANDLE, c_int, *anyopaque, u32) callconv(.winapi) std.os.windows.BOOL;

test "unknown filesystem facts keep exact policy and explicit override independent" {
    const unknown: Capabilities = .{};
    try expect.equal(Policy{}, unknown.policy(null));
    try expect.equal(Policy{ .case_sensitive = false, .normalization = .nfc }, unknown.policy(.{ .case_sensitive = false, .normalization = .nfc }));
    try expect.equal(@as(?bool, null), unknown.case_sensitive);
}

test "a directory asked about again is measured once, until it is forgotten or another is asked about" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    const here = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(here);
    const above = std.Io.Dir.path.dirname(here).?;
    var last: Last = .{};
    const before = test_access.reads;
    const given: Policy = .{ .case_sensitive = false, .normalization = .nfc };
    try expect.equal(given, last.policy(io, here, given));
    try expect.equal(@as(usize, 0), test_access.reads - before);
    for (0..3) |_| try expect.equal(read(io, here).policy(null), last.policy(io, here, null));
    try expect.equal(@as(usize, 3 + 1), test_access.reads - before);
    _ = last.policy(io, above, null);
    _ = last.policy(io, here, null);
    last.forget();
    _ = last.policy(io, here, null);
    _ = last.policy(io, here, null);
    try expect.equal(@as(usize, 3 + 1 + 3), test_access.reads - before);
    // One too long to keep is measured each time, and is not taken for the last.
    const long: [Last.longest + 1]u8 = @splat('a');
    for (0..2) |_| _ = last.policy(io, &long, null);
    try expect.equal(@as(usize, 3 + 1 + 3 + 2), test_access.reads - before);
}

pub const CanonicalError = std.Io.Dir.RealPathFileAllocError;
/// Resolve links and obtain the kernel spelling, without Unicode rewriting.
pub fn canonical(gpa: std.mem.Allocator, io: std.Io, requested: []const u8) CanonicalError![]u8 {
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io, requested, gpa);
    defer gpa.free(real);
    if (builtin.target.os.tag.isDarwin()) {
        // Opened to be asked its name and nothing else, and without waiting:
        // `Io` has no such open, and its own waits for a named pipe's writer.
        const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .EVTONLY = true, .NONBLOCK = true, .CLOEXEC = true };
        const held = std.posix.openat(std.posix.AT.FDCWD, real, flags, 0) catch return gpa.dupe(u8, real);
        defer _ = std.c.close(held);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = @splat(0);
        if (std.c.fcntl(held, std.c.F.GETPATH, &buffer) != 0) return gpa.dupe(u8, real);
        const spelling = std.mem.sliceTo(&buffer, 0);
        return gpa.dupe(u8, spelling);
    }
    return gpa.dupe(u8, real);
}

/// The absolute path of something that is not there: canonical as far as it
/// exists, and taken as written past that, because a name that does not
/// exist has no symbolic links to resolve.
pub fn absent(gpa: std.mem.Allocator, io: std.Io, requested: []const u8) CanonicalError![]u8 {
    const lexical = lexical: {
        if (std.Io.Dir.path.isAbsolute(requested)) break :lexical try std.Io.Dir.path.resolveAlloc(gpa, &.{requested});
        const here = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
        defer gpa.free(here);
        break :lexical try std.Io.Dir.path.resolveAlloc(gpa, &.{ here, requested });
    };
    errdefer gpa.free(lexical);

    const present = (try existingPrefix(io, lexical)) orelse return lexical;
    const real = canonical(gpa, io, present) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return lexical,
    };
    defer gpa.free(real);

    var rest = lexical[present.len..];
    while (rest.len != 0 and std.Io.Dir.path.isSep(rest[0])) rest = rest[1..];
    const joined = if (rest.len == 0)
        try gpa.dupe(u8, real)
    else
        try std.Io.Dir.path.join(gpa, &.{ real, rest });
    gpa.free(lexical);
    return joined;
}

/// The longest prefix of `path` that is there, as a slice of it.
pub fn existingPrefix(io: std.Io, path: []const u8) std.Io.Cancelable!?[]const u8 {
    var candidate = path;
    while (true) {
        if (try exists(io, candidate)) return candidate;
        candidate = std.Io.Dir.path.dirname(candidate) orelse return null;
    }
}

/// What `path`, one a caller gave, leads to. `access` is asked first: it has an error for a name longer than the file
/// system's names may be, and std's stat has not. On Windows it is the other way about.
pub fn look(io: std.Io, path: []const u8) (std.Io.Dir.AccessError || std.Io.Dir.StatFileError)!std.Io.File.Stat {
    const cwd = std.Io.Dir.cwd();
    if (builtin.target.os.tag != .windows) try cwd.access(io, path, .{});
    return cwd.statFile(io, path, .{});
}

/// Whether `path` is there. Whatever stops a look at it is its absence, but
/// a cancel, which is the caller's.
pub fn exists(io: std.Io, path: []const u8) std.Io.Cancelable!bool {
    _ = look(io, path) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

/// Nothing established by a look that failed with `err`.
fn unmeasured(io: std.Io, err: std.Io.Dir.OpenError) Capabilities {
    if (err == error.Canceled) io.recancel();
    return .{};
}

fn directoryPath(io: std.Io, path: []const u8) []const u8 {
    const stat = look(io, path) catch |err| {
        if (err == error.Canceled) io.recancel();
        return path;
    };
    return if (stat.kind == .directory) path else std.Io.Dir.path.dirname(path) orelse path;
}

test "a name longer than any is not there, and is not asked of a call that has no error for it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    const here = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(here);
    const past: [256]u8 = @splat('n');
    const long = try std.Io.Dir.path.join(gpa, &.{ here, &past });
    defer gpa.free(long);
    // The call that has none would be a cancel: see `look`.
    const windows = builtin.target.os.tag == .windows;
    const faults = try @import("shakedown").FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = if (windows) .dirAccess else .dirStatFile, .n = 1 } }, .fault = .cancel }} });
    defer faults.deinit();
    try std.testing.expect(!try exists(faults.io(), long));
    // One that is there is asked of the stat in the end, and of nothing else
    // on Windows.
    if (windows) try std.testing.expect(try exists(faults.io(), here)) else try std.testing.expectError(error.Canceled, exists(faults.io(), here));
    try std.testing.expectEqualStrings(here, (try existingPrefix(io, long)).?);
}
