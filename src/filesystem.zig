//! The filesystem fact behind automatic per-watch backend selection.
const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const aegis = @import("aegis");
const stamp = @import("stamp.zig");

/// Native notifications on network and FUSE mounts may miss external writes.
/// Unknown means the OS query failed or this target has no type query.
pub const Kind = enum { local, network, fuse, unknown };

pub const Source = *const fn (std.mem.Allocator, std.Io, []const u8) Kind;
pub const test_access = if (builtin.is_test) struct {
    pub threadlocal var source: ?Source = null;
} else struct {};

pub fn read(gpa: std.mem.Allocator, io: std.Io, path: []const u8) Kind {
    if (builtin.is_test) if (test_access.source) |source| return source(gpa, io, path);
    if (builtin.target.os.tag == .windows) return readWindows(gpa, io, path);
    if (builtin.target.os.tag == .dragonfly) {
        const name = gpa.dupeSentinel(u8, path, 0) catch return .unknown;
        defer gpa.free(name);
        var stat: DragonflyStatfs = undefined;
        if (dragonfly.statfs(name, &stat) != 0) return .unknown;
        return named(std.mem.sliceTo(&stat.name, 0), stat.flags & 0x1000 != 0);
    }
    if (builtin.target.os.tag == .linux) {
        const name = gpa.dupeSentinel(u8, path, 0) catch return .unknown;
        defer gpa.free(name);
        // statfs writes a native-word structure; its first word is f_type.
        // This storage exceeds every Linux ABI's statfs structure.
        var storage: [64]usize = undefined;
        // statfs(2) writes its structure, the first word f_type, where it succeeds
        const rc = std.os.linux.syscall2(.statfs, @intFromPtr(name.ptr), @intFromPtr(&storage)); // safe: the syscall borrows the terminated name and writable aligned statfs storage
        if (std.os.linux.errno(rc) != .SUCCESS) return .unknown;
        return linuxType(storage[0]);
    }
    if (mount != void) {
        const name = gpa.dupeSentinel(u8, path, 0) catch return .unknown;
        defer gpa.free(name);
        var stat: mount.Stat = undefined;
        // libc's statfs writes the structure where it answers 0
        if (mount.stat(name, &stat) != 0) return .unknown;
        return named(std.mem.sliceTo(&stat.type_name, 0), stat.flags & mount.local != 0);
    }
    return .unknown;
}

/// How coarse the times the filesystem holding `path` stamps on a file
/// are: a change can carry a time up to this much before
/// the moment it was made. Measured on APFS: its stamps are nanoseconds
/// and never trail the system's real-time clock. HFS+ keeps seconds and
/// FAT two of them, so any other or an unknown filesystem is taken at two
/// seconds. Only Apple targets ask: their FSEvents backend is the one that
/// compares a file's times with the moment its stream started.
pub fn stampGrain(gpa: std.mem.Allocator, path: []const u8) stamp.Span {
    const coarse = aegis.units.Duration(.second, i64).fromRaw(2).convert(.nanosecond, i96, .exact);
    if (comptime !builtin.target.os.tag.isDarwin()) return coarse;
    const name = gpa.dupeSentinel(u8, path, 0) catch return coarse;
    defer gpa.free(name);
    var stat: mount.Stat = undefined;
    // libc's statfs writes the structure where it answers 0
    if (mount.stat(name, &stat) != 0) return coarse;
    if (std.mem.eql(u8, std.mem.sliceTo(&stat.type_name, 0), "apfs")) return .fromRaw(0);
    return coarse;
}

/// The BSD mount query, declared by hand: lookout compiles no C, and std
/// declares none of it. Each `Stat` is the system header's structure field
/// for field, under shorter names for the two fields read.
pub const mount = switch (builtin.target.os.tag) {
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => struct {
        /// `struct statfs` with 64-bit inodes, the only layout on arm64.
        pub const Stat = extern struct {
            block_size: u32,
            io_size: i32,
            counts: [5]u64,
            fsid: [2]i32,
            owner: u32,
            type: u32,
            flags: u32,
            subtype: u32,
            type_name: [16]u8,
            mounted_on: [1024]u8,
            mounted_from: [1024]u8,
            flags_ext: u32,
            reserved: [7]u32,
        };
        const local = 0x1000; // MNT_LOCAL
        // x86_64 keeps the 32-bit inode layout under the plain name.
        const stat = if (builtin.target.cpu.arch == .x86_64) externs.@"statfs$INODE64" else externs.statfs;
        const fsstat = if (builtin.target.cpu.arch == .x86_64) externs.@"getfsstat$INODE64" else externs.getfsstat;
        /// What the kernel has in memory: no volume is asked.
        const no_wait = 2; // MNT_NOWAIT

        /// How many volumes are mounted, or null when the system does not say.
        pub fn count() ?usize {
            return std.math.cast(usize, fsstat(null, 0, no_wait));
        }

        /// The mount table, as much of it as `into` holds, or null when the
        /// system does not say.
        pub fn list(into: []Stat) ?[]Stat {
            const size = std.math.cast(c_int, into.len * @sizeOf(Stat)) orelse return null;
            // getfsstat(2) writes as many structures as it answers
            return into[0 .. std.math.cast(usize, fsstat(into.ptr, size, no_wait)) orelse return null];
        }

        const externs = struct {
            // libc's statfs, declared as the system documents it, called only from this file
            extern "c" fn statfs(path: [*:0]const u8, buf: *Stat) c_int;
            // libc's statfs$INODE64, declared as the system documents it, called only from this file
            extern "c" fn @"statfs$INODE64"(path: [*:0]const u8, buf: *Stat) c_int;
            // libc's getfsstat, declared as the system documents it, called only from this file
            extern "c" fn getfsstat(buf: ?[*]Stat, size: c_int, flags: c_int) c_int;
            // libc's getfsstat$INODE64, declared as the system documents it, called only from this file
            extern "c" fn @"getfsstat$INODE64"(buf: ?[*]Stat, size: c_int, flags: c_int) c_int;
        };
    },
    .freebsd => struct {
        /// `struct statfs` as of STATFS_VERSION 0x20140518.
        const Stat = extern struct {
            version: u32,
            type: u32,
            flags: u64,
            sizes: [2]u64,
            counts: [5]u64,
            io_counts: [4]u64,
            vnodes: u32,
            spare0: u32,
            spare: [9]u64,
            name_max: u32,
            owner: u32,
            fsid: [2]i32,
            char_spare: [80]u8,
            type_name: [16]u8,
            mounted_from: [1024]u8,
            mounted_on: [1024]u8,
        };
        const local = 0x1000; // MNT_LOCAL
        const stat = externs.statfs;
        const externs = struct {
            // libc's statfs, declared as the system documents it, called only from this file
            extern "c" fn statfs(path: [*:0]const u8, buf: *Stat) c_int;
        };
    },
    .openbsd => struct {
        const Stat = extern struct {
            flags: u32,
            block_size: u32,
            io_size: u32,
            counts: [6]u64,
            io_counts: [4]u64,
            fsid: [2]i32,
            name_max: u32,
            owner: u32,
            ctime: u64,
            type_name: [16]u8,
            mounted_on: [90]u8,
            mounted_from: [90]u8,
            mounted_spec: [90]u8,
            /// `union mount_info`, whose largest member is its 160-byte
            /// `__align`.
            mount_info: extern union { bytes: [160]u8, alignment: u64 },
        };
        const local = 0x1000; // MNT_LOCAL
        const stat = externs.statfs;
        const externs = struct {
            // libc's statfs, declared as the system documents it, called only from this file
            extern "c" fn statfs(path: [*:0]const u8, buf: *Stat) c_int;
        };
    },
    .netbsd => struct {
        /// `struct statvfs` of NetBSD 10, the one `__statvfs90` fills.
        const Stat = extern struct {
            flags: c_ulong,
            sizes: [3]c_ulong,
            counts: [8]u64,
            io_counts: [4]u64,
            fsidx: [2]i32,
            fsid: c_ulong,
            name_max: c_ulong,
            owner: u32,
            spare: [4]u64,
            type_name: [32]u8,
            mounted_on: [1024]u8,
            mounted_from: [1024]u8,
            mounted_label: [1024]u8,
        };
        const local = 0x1000; // ST_LOCAL
        // The header renames statvfs; the plain name is the old ABI.
        const stat = externs.__statvfs90;
        const externs = struct {
            // libc's __statvfs90, declared as the system documents it, called only from this file
            extern "c" fn __statvfs90(path: [*:0]const u8, buf: *Stat) c_int;
        };
    },
    else => void,
};

fn linuxType(number: usize) Kind {
    return switch (number) {
        0x65735546 => .fuse,
        // NFS, the SMB clients, Coda, the AFS clients, NCP and 9p.
        0x6969, 0x517B, 0xff534d42, 0xfe534d42, 0x73757245, 0x5346414f, 0x6B414653, 0x564c, 0x01021997 => .network,
        // Ceph, Lustre, GPFS, OCFS2, GFS2 and OrangeFS, which other machines
        // write to, and the folders a VirtualBox or VMware host shares.
        0x00c36400, 0x0bd00bd0, 0x47504653, 0x7461636f, 0x01161970, 0x20030528, 0x786f4256, 0xbacbacbc => .network,
        else => .local,
    };
}

fn named(name: []const u8, local: bool) Kind {
    if (std.mem.find(u8, name, "fuse") != null or std.mem.find(u8, name, "puffs") != null) return .fuse;
    // FreeBSD's 9p client marks its mounts local, and a directory's vnode
    // there lasts only while the server's version of it (QEMU: its time in
    // seconds) matches: a lookup after a change in a new second makes
    // another, and kqueue's notes stay on the one a watch holds.
    if (std.mem.eql(u8, name, "p9fs")) return .network;
    return if (local) .local else .network;
}

fn readWindows(gpa: std.mem.Allocator, io: std.Io, path: []const u8) Kind {
    const w = std.os.windows;
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, path) catch return .unknown;
    defer gpa.free(wide);
    // One unit past what GetVolumePathNameW may fill stays a terminator, so
    // the buffer is a terminated string whatever it wrote.
    var volume: [32767:0]u16 = undefined;
    // GetVolumePathNameW writes the volume's path, NUL-terminated, where it answers TRUE
    if (GetVolumePathNameW(wide, &volume, volume.len) == .FALSE) return .unknown;
    const drive = GetDriveTypeW(&volume);
    if (drive == 0 or drive == 1) return .unknown;
    if (drive == 4 or std.mem.startsWith(u8, path, "\\\\")) return .network;
    // A redirector or mounted remote device need not have a UNC spelling.
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return .unknown;
    defer file.close(io);
    var status: w.IO_STATUS_BLOCK = undefined;
    var device: w.FILE.FS_DEVICE_INFORMATION = undefined;
    // NtQueryVolumeInformationFile writes the status block and the device information where it answers SUCCESS
    const result = w.ntdll.NtQueryVolumeInformationFile(file.handle, &status, &device, @sizeOf(@TypeOf(device)), .Device);
    if (result != .SUCCESS) return .unknown;
    if (device.Characteristics & 0x10 != 0) return .network; // FILE_REMOTE_DEVICE
    var attributes: extern struct { flags: u32, max_component: i32, name_bytes: u32, name: [128]u16 } = undefined;
    // NtQueryVolumeInformationFile writes the status block and the attributes where it answers SUCCESS
    if (w.ntdll.NtQueryVolumeInformationFile(file.handle, &status, &attributes, @sizeOf(@TypeOf(attributes)), .Attribute) == .SUCCESS) {
        if (attributes.name_bytes <= @sizeOf(@TypeOf(attributes.name)) and attributes.name_bytes % 2 == 0) {
            var utf8: [512]u8 = undefined;
            const n = std.unicode.utf16LeToUtf8(&utf8, attributes.name[0 .. attributes.name_bytes / 2]) catch return .unknown;
            const fs_name = utf8[0..n];
            if (std.ascii.eqlIgnoreCase(fs_name, "FUSE") or std.ascii.eqlIgnoreCase(fs_name, "WinFsp")) return .fuse;
        }
    }
    return .local;
}

// DragonFly's stable statfs ABI; Zig ships no DragonFly C headers.
const DragonflyStatfs = extern struct {
    counts: [8]c_long,
    fsid: [2]i32,
    owner: u32,
    fs_type: c_int,
    flags: c_int,
    sync_writes: c_long,
    async_writes: c_long,
    name: [16]u8,
    mounted_on: [80]u8,
    sync_reads: c_long,
    async_reads: c_long,
    spare1: c_short,
    mounted_from: [80]u8,
    spare2: c_short,
    spare: [2]c_long,
};
const dragonfly = struct {
    // libc's statfs, declared as the system documents it, called only from this file
    extern "c" fn statfs([*:0]const u8, *DragonflyStatfs) c_int;
};

// kernel32's GetVolumePathNameW, declared as the system documents it, called only from this file
extern "kernel32" fn GetVolumePathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) std.os.windows.BOOL;
// kernel32's GetDriveTypeW, declared as the system documents it, called only from this file
extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;

test "filesystem types select network and FUSE without misclassifying tmpfs" {
    try expect.equal(Kind.fuse, linuxType(0x65735546));
    try expect.equal(Kind.network, linuxType(0x6969));
    try expect.equal(Kind.network, linuxType(0xff534d42));
    try expect.equal(Kind.local, linuxType(0x01021994)); // tmpfs
    try expect.equal(Kind.local, named("apfs", true));
    try expect.equal(Kind.network, named("nfs", false));
    try expect.equal(Kind.fuse, named("osxfuse", true));
    // FreeBSD's 9p client marks its mounts local.
    try expect.equal(Kind.network, named("p9fs", true));
}

test "a real scratch filesystem is local on each supported host" {
    if (!(builtin.target.os.tag.isDarwin() or builtin.target.os.tag == .linux or builtin.target.os.tag == .windows or builtin.target.os.tag == .freebsd or builtin.target.os.tag == .netbsd or builtin.target.os.tag == .openbsd or builtin.target.os.tag == .dragonfly)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    try expect.equal(Kind.local, read(gpa, std.testing.io, root));
}

test "procfs is local while the legacy network filesystem types require polling" {
    try expect.equal(Kind.local, linuxType(0x9fa0));
    try expect.equal(Kind.network, linuxType(0x564c));
    try expect.equal(Kind.network, linuxType(0x6B414653));
}

test "a filesystem another machine writes to is polled, whichever protocol it speaks" {
    for ([_]usize{ 0x00c36400, 0x0bd00bd0, 0x47504653, 0x7461636f, 0x01161970, 0x20030528, 0x786f4256, 0xbacbacbc }) |number|
        try expect.equal(Kind.network, linuxType(number));
}
