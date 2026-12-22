//! The volume a device-relative stream uses: stable identity, current device
//! number and the prefix translating its paths into the caller's namespace;
//! and how it spells an entry found under another spelling.

const std = @import("std");
const format = @import("../../Checkpoint/format.zig");
const path = @import("../../path.zig");
const CoreServices = @import("CoreServices.zig");
const Volume = @This();

device: i32,
prefix: []u8,
identity: ?format.Identity,

pub fn read(cs: *const CoreServices, gpa: std.mem.Allocator, root: []const u8) !Volume {
    const name = try gpa.dupeSentinel(u8, root, 0);
    defer gpa.free(name);
    var attrs: AttrList = .{ .common = 0x2, .volume = 0x80001000 }; // DEVID, VOL_INFO | MOUNTPOINT
    var mount: Mount = undefined;
    // getattrlist(2) writes the attribute buffer where it answers 0
    if (getattrlist(name, &attrs, &mount, @sizeOf(Mount), 0) != 0) return error.Unexpected;
    const start: usize = @intCast(@as(i64, @offsetOf(Mount, "offset")) + mount.offset);
    if (mount.path_len == 0 or start + mount.path_len > @sizeOf(Mount)) return error.Unexpected;
    const mounted = std.mem.asBytes(&mount)[start..][0 .. mount.path_len - 1];
    // APFS's Data volume is also visible through firmlinks in the root
    // namespace. FSEvents still names those entries relative to that volume.
    const prefix = if (path.within(mounted, root)) mounted else if (std.mem.eql(u8, mounted, "/System/Volumes/Data")) "/" else return error.Unexpected;
    return .{ .device = mount.device, .prefix = try gpa.dupe(u8, prefix), .identity = readIdentity(cs, name, mount.device) };
}

pub fn deinit(v: *Volume, gpa: std.mem.Allocator) void {
    gpa.free(v.prefix);
    v.* = undefined;
}

pub fn relative(v: Volume, absolute: []const u8) []const u8 {
    const tail = absolute[v.prefix.len..];
    return std.mem.trimStart(u8, tail, "/");
}

pub fn readIdentity(cs: *const CoreServices, name: [*:0]const u8, device: i32) ?format.Identity {
    var attrs: AttrList = .{ .volume = 0x80040000 }; // VOL_INFO | UUID
    var volume: extern struct { len: u32, uuid: [16]u8 } = undefined;
    // getattrlist(2) writes the attribute buffer where it answers 0
    if (getattrlist(name, &attrs, &volume, @sizeOf(@TypeOf(volume)), 0) != 0) return null;
    const log = cs.FSEventsCopyUUIDForDevice(device) orelse return null;
    defer cs.CFRelease(log);
    return .{ .volume = std.fmt.bytesToHex(volume.uuid, .lower), .log = std.fmt.bytesToHex(cs.CFUUIDGetUUIDBytes(log).bytes, .lower) };
}

/// The device `name` is on, or null when nothing is there. An error is the
/// system not saying, and no answer about either.
pub fn deviceOf(name: [*:0]const u8) error{Unexpected}!?i32 {
    var attrs: AttrList = .{ .common = 0x2 }; // DEVID
    var result: extern struct { len: u32, device: i32 } = undefined;
    // getattrlist(2) writes the attribute buffer where it answers 0
    if (getattrlist(name, &attrs, &result, @sizeOf(@TypeOf(result)), 0) != 0) return switch (std.c.errno(-1)) {
        .NOENT, .NOTDIR => null,
        else => error.Unexpected,
    };
    return result.device;
}

/// The name `subject`'s directory holds it under, in `buffer`. A volume that
/// takes a name in any case finds an entry under each spelling and keeps
/// one. A link is not followed. Null when the system does not say.
pub fn entryName(subject: []const u8, buffer: *EntryName) ?[]const u8 {
    var storage: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    if (subject.len >= storage.len) return null;
    @memcpy(storage[0..subject.len], subject);
    storage[subject.len] = 0;
    var attrs: AttrList = .{ .common = 0x1 }; // NAME
    // getattrlist(2) writes the attribute buffer where it answers 0
    if (getattrlist(storage[0..subject.len :0], &attrs, buffer, @sizeOf(EntryName), fsopt_nofollow) != 0) return null;
    const start: usize = @intCast(@as(i64, @offsetOf(EntryName, "offset")) + buffer.offset);
    if (buffer.name_len == 0 or start + buffer.name_len > @sizeOf(EntryName)) return null;
    return std.mem.asBytes(buffer)[start..][0 .. buffer.name_len - 1];
}

/// What `entryName` reads into: a name is at most 255 characters of UTF-8.
pub const EntryName = extern struct {
    len: u32,
    offset: i32,
    name_len: u32,
    storage: [1024]u8,
};

const fsopt_nofollow: c_ulong = 0x1;

pub fn matches(a: format.Identity, b: format.Identity) bool {
    return std.mem.eql(u8, &a.volume, &b.volume) and std.mem.eql(u8, &a.log, &b.log);
}

const AttrList = extern struct {
    count: u16 = 5,
    reserved: u16 = 0,
    common: u32 = 0,
    volume: u32 = 0,
    directory: u32 = 0,
    file: u32 = 0,
    fork: u32 = 0,
};
const Mount = extern struct {
    len: u32,
    device: i32,
    offset: i32,
    path_len: u32,
    storage: [1024]u8,
};
// libc's getattrlist, declared as the system documents it, called only from this file
extern "c" fn getattrlist([*:0]const u8, *AttrList, *anyopaque, usize, c_ulong) c_int;
