//! The Windows backend: `NtNotifyChangeDirectoryFile` (what
//! `ReadDirectoryChangesW` calls), held through reactor.
//!
//! One directory handle per watch, opened for overlapped I/O. Each watch
//! keeps one read outstanding, a `reactor.kernel.Overlapped` that signals
//! the watcher's `changes` wake when it ends; when it completes, the buffer
//! holds a chain of `FILE_NOTIFY_INFORMATION` records naming what changed,
//! and the read is posted again. Recursion is a flag on the call, so a tree
//! costs one handle rather than one per directory. A poll waits on two
//! wakes, `changes` and the watcher's own, whatever the number of watches,
//! so it is a cancelation point and holds no thread on a runtime; nothing
//! is canceled at its timeout, so no read's records are lost to one.
//!
//! Three things follow from that shape:
//!
//! * `lookout.Watcher.fd` is `null` here: the reads' end is an event, not
//!   a descriptor, so a program on Windows drives the watcher by calling
//!   `poll`.
//! * The kernel buffers changes between reads, and says so by completing
//!   a read with zero bytes when it could not. That becomes
//!   `lookout.Kind.overflow`.
//! * The handle is opened with `FILE_SHARE_DELETE` so that watching a
//!   directory does not stop anyone from deleting it.
//!
//! It compiles for `x86_64-windows-gnu` and `x86_64-windows-msvc` from any
//! host; the shared suite in src/testing/suite_test.zig is what runs it on
//! a Windows one.

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const assert = aegis.assert.invariant;
const Io = std.Io;
const windows = std.os.windows;
const reactor = @import("reactor");

const lookout = @import("../types.zig");
const Batch = @import("../Batch.zig");
const Budget = @import("../Budget.zig");
const identity = @import("../identity.zig");
const CompiledFilter = @import("../CompiledFilter.zig");
const buffer = @import("../buffer.zig");
const path_cmp = @import("../path.zig");
const refusal = @import("../refusal.zig");
const records = @import("windows/records.zig");
const timing = @import("../timing.zig");
const trace = @import("../trace.zig");
const walk = @import("../walk.zig");
const Options = @import("../options.zig").Options;
const contract = @import("../watch_contract.zig");
const aegis = @import("aegis");
const AddOptions = @import("../options.zig").AddOptions;
const Target = lookout.Target;
const WatchId = lookout.WatchId;

const Windows = @This();

gpa: Allocator,
/// Signaled by every watch's read when it ends; a poll waits on it.
changes: reactor.Wake,
watches: std.array_hash_map.Auto(WatchId, *Watch),
/// The place in `watches` after the one whose read was last taken, where the
/// next look begins: a watch whose reads end as fast as they are posted would
/// otherwise keep the ones behind it from ever being taken.
turn: usize = 0,
/// Watches whose handle is closed but whose buffer the kernel may not
/// have finished with. An intrusive list so retiring a watch cannot fail
/// for want of an allocation while overlapped I/O still references it.
retiring: ?*Watch,
/// How many entries each watched directory holds, against
/// `@import("../options.zig").Options.max_dir_entries`.
budget: Budget,
/// The name policy of the directory a filter was last asked in. Forgotten
/// when a read's records begin, and when the renames a wait still holds are
/// told, for the wait since the last read may have been long. A record about
/// a directory needs no forgetting here: a read's records were all written
/// before it ended, so what one of them did to a directory was done before
/// the directory is asked.
names: identity.Last = .{},
/// `@import("../options.zig").Options.buffer_bytes`, clamped and rounded to what
/// `ReadDirectoryChangesW` will take. See `bounds`.
buffer_len: usize,
/// What every read asks for. See `base_changes`.
changes_asked: u32,
/// The call that has the kernel say what each entry is, where this system has
/// it. See `Watch.extended`.
extended: ?*const c.NotifyEx = null,

/// What `@import("../options.zig").Options.buffer_bytes` may ask for here.
///
/// The floor is 4 KiB; a record with a long relative name can exceed it
/// and require an overflow notice and a rescan. The ceiling is a size
/// past which the call is a bad idea
/// rather than a refusal: the buffer is non-paged pool while a read is
/// outstanding, one per watch. The default is twice what a network share will
/// take, which a watch on one comes down to: an extended record is 72 bytes
/// longer than a plain one, which about doubles one with a name of usual length.
const bounds: buffer.Bounds = .{
    .min = .fromRaw(4 * 1024),
    .max = .fromRaw(16 * 1024 * 1024),
    .default = .fromRaw(128 * 1024),
};

/// What a share will take when it refuses the size the caller asked for.
/// `ReadDirectoryChangesW` on a remote directory fails with
/// `ERROR_INVALID_PARAMETER` for a buffer over 64 KiB rather than
/// clamping it, so a caller who raised the size for a local disk and
/// then pointed the watcher at a share would otherwise get a watch that
/// died without an event and without an error.
const share_buffer_len = 64 * 1024;

/// What the kernel is asked to report of names and writes, whatever the caller
/// chose: names are what the count of a directory is kept by, and a write to
/// an ignore file is a change to the rules.
const base_changes: u32 = c.file_notify_change_file_name | c.file_notify_change_dir_name |
    c.file_notify_change_size | c.file_notify_change_last_write | c.file_notify_change_creation;

/// What is asked for beside it where changes of metadata are chosen. They
/// arrive as `modified`, like a write.
const metadata_changes: u32 = c.file_notify_change_attributes | c.file_notify_change_security;

/// One watch: one directory handle with one read outstanding.
///
/// Heap-allocated and never moved, because the kernel writes into
/// `buffer` and `request` for as long as a read is pending.
pub const Watch = struct {
    id: WatchId,
    /// The path the caller named, absolute and canonical, in WTF-8.
    root: []u8,
    /// Identity of `root` at add time, used to detect a renamed root even
    /// if another entry is created under its old name.
    root_inode: Io.File.INode,
    /// The directory the read is posted on: `root`, or its parent when
    /// the caller named a file.
    handle: windows.HANDLE,
    /// Set when the caller named a file: only this name, relative to the
    /// directory the handle is on, is the watch.
    only: ?[]u8,
    /// What `root` was when the watch was added, and when it was last
    /// seen to appear. A plain record carries an action and a name and no
    /// attributes, so the root's own removal cannot be asked what it was; this
    /// is the answer kept from before.
    root_target: Target,
    recursive: bool,
    /// `@import("../options.zig").AddOptions.filter`, copied.
    ///
    /// `ReadDirectoryChangesW` recurses in the kernel and cannot be told
    /// to leave a directory out, so here the filter drops the events
    /// rather than saving the work -- see `lookout.prunesIgnored`.
    filter: CompiledFilter,
    identity_override: ?identity.Policy = null,
    /// The read outstanding, which signals `changes` when it ends.
    request: reactor.kernel.Overlapped,
    /// Where the kernel writes the change records. Owned by the watch,
    /// and not released until its outstanding read has completed, which
    /// is why `remove` retires a watch rather than freeing it.
    buffer: []align(@alignOf(u64)) u8,
    /// The call the reads are posted with where they ask for extended records,
    /// which say what each entry is, and so what a removed one was. Null posts
    /// them for the plain ones: the system has no such call, or the file system
    /// refused it. See `arm`.
    extended: ?*const c.NotifyEx = null,
    /// The old name of a rename whose new name has not arrived yet.
    ///
    /// Held across completions rather than dropped at the end of each
    /// one: a burst of renames long enough to fill the buffer puts one
    /// pair either side of a read, and deciding at the end of the read
    /// turns one `renamed` into a removal and a creation on a backend
    /// that says it pairs them. `flushRenames` is what lets it go.
    pending_rename: ?[]u8,
    /// What the record of `pending_rename` said it was.
    pending_target: Target = .unknown,
    /// A wanted name whose removal was the last thing a read said, held
    /// for the next read to decide. See `reportRemoval`.
    ///
    /// The kernel completes a read as soon as there is one record for
    /// it, so the replaced entry's removal can end one read and the
    /// rename that replaced it open the next. Reported at once, the
    /// removal and the creation fall into one window where the removal
    /// outranks it. Held rather than reported, the next read says which
    /// it was, and `collect` gives that read a short grace to come.
    held_removal: ?[]u8,
    /// What the record of `held_removal` said it was.
    held_target: Target = .unknown,
    /// What the reads ask for: the backend's `changes_asked`.
    changes: u32 = base_changes | metadata_changes,
    /// How much of the buffer the kernel is willing to take. Lowered
    /// once, to `share_buffer_len`, if the size asked for is refused.
    accepted_len: usize,
    retiring_next: ?*Watch,
    /// Taking a read that ended does not release its buffer. Keep it until
    /// reporting and posting the next read have both succeeded.
    completion: ?Completion = null,
    reported: bool = false,
    cursor: ?records.Iterator = null,
    /// The next read was refused in passing, and the caller was told. The
    /// completion before it is kept, for `retry` to finish.
    unarmed: bool = false,
    /// The code the last read that would not start was refused with, when
    /// lookout has no name for it. See `rearm`.
    refused: ?u32 = null,
    /// Whether the root's name still leads to `handle` could not be asked
    /// for the moment, and the caller was told. `retry` asks.
    unasked: bool = false,

    /// The target of a path this watch has just lost, of which the record said
    /// `said`. A watch on a file only ever reports its root, whose type it
    /// remembers.
    fn goneTarget(watch: *const Watch, said: Target) Target {
        return if (watch.only != null) watch.root_target else said;
    }

    /// How the kernel writes the records of the read outstanding.
    fn layout(watch: *const Watch) records.Layout {
        return if (watch.extended != null) .extended else .plain;
    }

    /// Goes on with plain records where `status` is a file system saying that
    /// it does not write the extended ones. False when they were not asked for,
    /// or it says something else.
    fn refusesExtended(watch: *Watch, status: windows.NTSTATUS) bool {
        if (watch.extended == null) return false;
        switch (status) {
            .INVALID_PARAMETER, .INVALID_INFO_CLASS, .INVALID_DEVICE_REQUEST, .NOT_SUPPORTED, .NOT_IMPLEMENTED => {},
            else => return false,
        }
        watch.extended = null;
        return true;
    }

    /// Whether the read taken ended in a way the watch goes on after, with what
    /// changed since it was posted unknown. The system cancels what a thread
    /// has outstanding when the thread ends, though the directory and the watch
    /// go on, and a file system may refuse the extended records as late as
    /// here. The refusal is kept as such a cancel: the same completion is asked
    /// again where dealing with it failed, and by then nothing extended is.
    fn cutShort(watch: *Watch) bool {
        const kept = &watch.completion.?;
        const status = kept.failure orelse return false;
        if (watch.refusesExtended(status)) kept.failure = .CANCELLED;
        return kept.failure.? == .CANCELLED;
    }

    /// Ends the hold on the completion that was reported, the next read
    /// posted. A read that ended at once has left its own in the place of that
    /// one, which is the next to report.
    fn postedNext(watch: *Watch) void {
        if (watch.request.outstanding) watch.completion = null;
        watch.reported = false;
        watch.cursor = null;
        watch.unarmed = false;
    }

    /// The directory the reads are posted on: `root`, or its parent
    /// for a watch on a file.
    fn dir(watch: *const Watch) []const u8 {
        return if (watch.only == null) watch.root else std.Io.Dir.path.dirname(watch.root) orelse watch.root;
    }

    /// The directories whose entries this watch reports, and so whose
    /// entry budget it keeps; `null` for a watch on a file.
    ///
    /// A watch on a file reads its folder only to see the file. It is
    /// told nothing about the folder's other entries, so it cannot keep
    /// the folder's count, and on no other backend is a file watch told
    /// when its folder is past the budget. Counting the folder through
    /// it moved the count only when the file came or went, and that
    /// count outlived the folder's own watch.
    pub fn reach(watch: *const Watch) ?Budget.Reach {
        if (watch.only != null) return null;
        return .{ .dir = watch.root, .recursive = watch.recursive };
    }

    /// Keeps what the root was last seen to be, so that a file watch
    /// whose root is replaced by a directory of the same name reports
    /// the next removal as what actually left.
    fn noteRoot(watch: *Watch, target: Target) void {
        if (watch.only != null and target != .unknown) watch.root_target = target;
    }
};

/// Makes the wake the reads signal.
pub fn init(gpa: Allocator, io: Io, options: Options) contract.InitError!Windows {
    const changes = reactor.Wake.init(io) catch return error.SystemResources;
    return .{
        .gpa = gpa,
        .changes = changes,
        .watches = .empty,
        .retiring = null,
        .budget = .init(gpa, options.max_dir_entries),
        .buffer_len = buffer.clamp(options.buffer_bytes, bounds).raw(),
        .changes_asked = if (options.kinds.attributes) base_changes | metadata_changes else base_changes,
        .extended = extendedCall(),
    };
}

/// `NtNotifyChangeDirectoryFileEx`, or null on a system from before it: Windows
/// 10 1709. Looked up, since a program that links to what its system does not
/// have does not start.
fn extendedCall() ?*const c.NotifyEx {
    const ntdll = windows.ntdll;
    var module: windows.PVOID = undefined;
    if (ntdll.LdrGetDllHandle(null, null, &.init(std.unicode.wtf8ToWtf16LeStringLiteral("ntdll.dll")), &module) != .SUCCESS) return null;
    var found: windows.PVOID = undefined;
    if (ntdll.LdrGetProcedureAddress(module, &.init("NtNotifyChangeDirectoryFileEx"), 0, &found) != .SUCCESS) return null;
    // safe: ntdll's own address for the function `c.NotifyEx` declares
    return @ptrCast(@alignCast(found));
}

/// Ends every read, waits for the kernel to let go of each buffer, and
/// closes every directory handle.
pub fn deinit(w: *Windows, io: Io) void {
    for (w.watches.values()) |watch| {
        if (watch.request.outstanding) watch.request.cancel();
        watch.retiring_next = w.retiring;
        w.retiring = watch;
    }
    w.watches.deinit(w.gpa);
    w.budget.deinit();
    // A canceled read ends at once; its buffer is the kernel's until then.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    while (w.retiring != null) {
        w.retireEnded();
        if (w.retiring == null) break;
        w.changes.wait(io, .none) catch aegis.assert.never("an unbounded wait under blocked cancelation has neither a timeout nor a cancel");
    }
    w.changes.deinit(io);
    w.* = undefined;
}

/// No descriptor: the reads' end is an event, which is not something a
/// `poll` loop can take, so a Windows program drives the watcher by
/// calling `lookout.Watcher.poll`.
pub fn fd(w: *const Windows) ?std.posix.fd_t {
    _ = w;
    return null;
}

/// How many directory handles this backend holds: one per watch, because
/// recursion is a flag on the read rather than a handle per directory.
/// See `lookout.Watcher.Stats`.
pub fn registrationCount(w: *const Windows) usize {
    return w.watches.count();
}

/// Registers `abs_path`, a copy of which the backend keeps.
pub fn add(
    w: *Windows,
    io: Io,
    id: WatchId,
    abs_path: []const u8,
    options: AddOptions,
    batch: *Batch,
) contract.AddError!void {
    const stat = try Io.Dir.cwd().statFile(io, abs_path, .{});
    const is_dir = stat.kind == .directory;

    // `ReadDirectoryChangesW` reads directories, so a watch on a file is
    // a read on its parent filtered down to the one name.
    const dir_path = if (is_dir) abs_path else std.Io.Dir.path.dirname(abs_path) orelse abs_path;
    const only: ?[]u8 = if (is_dir) null else try w.gpa.dupe(u8, std.Io.Dir.path.basename(abs_path));
    errdefer if (only) |name| w.gpa.free(name);

    const watch = try w.gpa.create(Watch);
    errdefer w.gpa.destroy(watch);
    const root = try w.gpa.dupe(u8, abs_path);
    errdefer w.gpa.free(root);

    const handle = try open(w.gpa, dir_path);
    errdefer windows.CloseHandle(handle);

    var filter = try CompiledFilter.compilePolicy(w.gpa, options.filter, identity.read(io, abs_path).policy(options.identity));
    errdefer filter.deinit();

    const bytes = try w.gpa.alignedAlloc(u8, .of(u64), w.buffer_len);
    errdefer w.gpa.free(bytes);

    watch.* = .{
        .id = id,
        .root = root,
        .identity_override = options.identity,
        .root_inode = stat.inode,
        .handle = handle,
        .request = .signaling(w.changes.handle().?),
        .only = only,
        .root_target = .of(stat.kind),
        .recursive = options.recursive and is_dir,
        .filter = filter,
        .buffer = bytes,
        .pending_rename = null,
        .held_removal = null,
        .extended = w.extended,
        .changes = w.changes_asked,
        .accepted_len = w.buffer_len,
        .retiring_next = null,
    };
    if (is_dir) try w.budget.seed(io, dir_path);

    try w.watches.put(w.gpa, id, watch);
    errdefer _ = w.watches.swapRemove(id);
    try w.arm(watch);
    if (options.existing and is_dir) {
        // The kernel writes into the buffer until the read has ended.
        errdefer w.disarm(io, watch);
        try w.tellPresent(io, watch, batch);
    }
}

/// Ends the read `arm` posted, for a watch that is not to be after all.
fn disarm(w: *Windows, io: Io, watch: *Watch) void {
    if (!watch.request.outstanding) return;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    watch.request.cancel();
    while (!watch.request.ended()) {
        w.changes.wait(io, .none) catch aegis.assert.never("an unbounded wait under blocked cancelation has neither a timeout nor a cancel");
    }
    _ = watch.request.take();
}

/// Tells each entry the watch covers as existing. The read is posted before
/// the first directory is listed: whatever is made, changed or removed after
/// that has a record, whether or not this saw it.
fn tellPresent(w: *Windows, io: Io, watch: *const Watch, batch: *Batch) contract.AddError!void {
    const Telling = struct {
        w: *Windows,
        io: Io,
        watch: *const Watch,
        batch: *Batch,

        const Self = @This();

        fn hole(t: Self, dir: []const u8, refused: walk.Refused) walk.Ended!void {
            // The watch reports what happens in it all the same: what is
            // not known is what it holds, which is what an overflow says.
            // One that is gone, or is not ours to list, holds nothing for us.
            if (refusal.lasts(refused)) return;
            trace.log("windows not listed dir={s} err={t}", .{ dir, refused });
            try t.batch.deferChange(t.w.gpa, t.io, t.watch.id, t.watch.root, .overflow, null, .directory);
        }

        fn visit(t: Self, entry: walk.Entry) walk.Ended!walk.Step {
            if (try t.w.wants(t.io, t.watch, entry.path))
                try t.batch.deferChange(t.w.gpa, t.io, t.watch.id, entry.path, .existing, null, .of(entry.kind));
            if (entry.kind != .directory or !t.watch.recursive) return .over;
            const filter = &t.watch.filter;
            if (filter.isEmpty()) return .into;
            if (filter.ends(t.watch.root, entry.path)) return .over;
            const policy = t.w.names.policy(t.io, entry.dir, t.watch.identity_override);
            return if (try filter.prunesPolicy(t.io, policy, t.watch.root, entry.path)) .over else .into;
        }
    };
    w.names.forget();
    try walk.treeWithHoles(Telling, false, Telling.visit, Telling.hole, w.gpa, io, watch.root, .{ .w = w, .io = io, .watch = watch, .batch = batch });
}

/// Takes back a watch's outstanding read and holds a completion that read
/// nothing in its place, as the kernel's is when its buffer overflowed:
/// the one overflow a test can order. Tests only.
pub fn overflowForTest(w: *Windows, io: Io, id: WatchId) !void {
    (try w.takeBackForTest(io, id)).completion = .{ .transferred = 0, .failure = null };
}

/// Takes back a watch's outstanding read, for a completion of the test's own
/// in its place. What changes until then the kernel keeps for the read posted
/// after that one is reported. Tests only.
pub fn takeBackForTest(w: *Windows, io: Io, id: WatchId) !*Watch {
    const watch = w.watches.get(id).?;
    watch.request.cancel();
    while (!watch.request.ended()) try w.changes.wait(io, .{ .duration = .{ .raw = aegis.units.Duration(.second, u32).fromRaw(10).toIoDuration(), .clock = .awake } });
    _ = watch.request.take();
    return watch;
}

/// Opens a directory for overlapped change notification.
fn open(gpa: Allocator, path: []const u8) contract.AddError!windows.HANDLE {
    const long = try path_cmp.verbatim(gpa, path);
    defer gpa.free(long);
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, long) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidWtf8 => return error.BadPathName,
    };
    defer gpa.free(wide);

    const handle = c.CreateFileW(
        wide.ptr,
        c.file_list_directory,
        // FILE_SHARE_DELETE is the one that matters: without it, watching
        // a directory would stop anyone else from deleting or renaming
        // it, which is not what a watcher is for.
        c.file_share_read | c.file_share_write | c.file_share_delete,
        null,
        c.open_existing,
        c.file_flag_backup_semantics | c.file_flag_overlapped,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        .TOO_MANY_OPEN_FILES => error.ProcessFdQuotaExceeded,
        else => error.Unexpected,
    };
    return handle;
}

/// Posts the outstanding read for a watch. Every completion re-posts,
/// because a change that arrives while no read is outstanding is a change
/// the kernel has to buffer. A read that ends at once is kept as the
/// watch's completion, which the next `take` reports.
fn arm(w: *Windows, watch: *Watch) contract.AddError!void {
    watch.refused = null;
    // The kernel is offered at most the buffer it writes into.
    assert(watch.accepted_len <= watch.buffer.len, "watch.accepted_len <= watch.buffer.len");
    const ended = watch.request.start(notify, watch.handle, watch) orelse return;
    switch (severity(ended.u.Status)) {
        .success, .warning => watch.completion = .of(ended),
        .failure => {
            const status = ended.u.Status;
            if (watch.refusesExtended(status)) return w.arm(watch);
            return switch (status) {
                .NO_MEMORY, .INSUFFICIENT_RESOURCES => error.SystemResources,
                .ACCESS_DENIED => error.AccessDenied,
                // A remote directory refuses a buffer over 64 KiB outright
                // rather than clamping it. Coming down to what a share takes is
                // the difference between a smaller buffer and a dead watch. It
                // says no more than that something was wrong, so the extended
                // records are asked for once more at that size.
                .INVALID_PARAMETER => {
                    if (watch.accepted_len <= share_buffer_len) return unnamed(watch, status);
                    watch.accepted_len = share_buffer_len;
                    watch.extended = w.extended;
                    return w.arm(watch);
                },
                else => unnamed(watch, status),
            };
        },
    }
}

/// Keeps `status`, which has no error of its own, for the caller to be told.
fn unnamed(watch: *Watch, status: windows.NTSTATUS) error{Unexpected} {
    watch.refused = @backingInt(status);
    return error.Unexpected;
}

/// The read `arm` posts, as reactor starts it.
fn notify(watch: *Watch, iosb: *windows.IO_STATUS_BLOCK, completion: reactor.kernel.Completion) windows.NTSTATUS {
    if (watch.extended) |extended| return extended(
        watch.handle,
        completion.event,
        null,
        completion.context,
        iosb,
        watch.buffer.ptr,
        @intCast(watch.accepted_len),
        watch.changes,
        if (watch.recursive) .TRUE else .FALSE,
        c.directory_notify_extended_information,
    );
    return c.NtNotifyChangeDirectoryFile(
        watch.handle,
        completion.event,
        null,
        completion.context,
        iosb,
        watch.buffer.ptr,
        @intCast(watch.accepted_len),
        watch.changes,
        if (watch.recursive) .TRUE else .FALSE,
    );
}

const Severity = enum { success, warning, failure };

/// An `NTSTATUS`'s severity, its top two bits; an informational status is
/// a success.
fn severity(status: windows.NTSTATUS) Severity {
    return switch (@backingInt(status) >> 30) {
        0b00, 0b01 => .success,
        0b10 => .warning,
        else => .failure,
    };
}

/// Stops watching `id`.
pub fn remove(w: *Windows, io: Io, id: WatchId) void {
    _ = io; // Every backend takes it; this one closes nothing through it.
    const entry = w.watches.fetchSwapRemove(id) orelse return;
    const watch = entry.value;
    w.budget.release(*const Windows, stillCounted, watch.root, w);
    w.budget.leave(watch.root, id);
    // A retained completion has already ended the kernel's ownership.
    if (!watch.request.outstanding) {
        windows.CloseHandle(watch.handle);
        w.free(watch);
        return;
    }
    // The buffer outlives the read until the canceled read has ended,
    // which a later wait sees.
    watch.request.cancel();
    watch.retiring_next = w.retiring;
    w.retiring = watch;
}

/// Replaces the delivery filter; the kernel's recursive read stays armed.
pub fn refilter(w: *Windows, io: Io, id: WatchId, next: lookout.Filter, batch: *Batch) contract.RefilterError!void {
    _ = io; // Every backend takes it; this one reads nothing through it.
    _ = batch;
    const watch = w.watches.get(id) orelse return error.UnknownWatch;
    const replacement = try CompiledFilter.compilePolicy(w.gpa, next, watch.filter.policy);
    var previous = watch.filter;
    watch.filter = replacement;
    previous.deinit();
}

/// Whether a watch still held reads the entries of `dir`, so that its
/// count outlives the watch being removed. See `Budget.release`.
fn stillCounted(w: *const Windows, dir: []const u8) bool {
    for (w.watches.values()) |watch| {
        const reach = watch.reach() orelse continue;
        if (reach.covers(dir)) return true;
    }
    return false;
}

/// Frees every retiring watch whose canceled read has ended.
fn retireEnded(w: *Windows) void {
    var link = &w.retiring;
    while (link.*) |watch| {
        if (watch.request.outstanding and !watch.request.ended()) {
            link = &watch.retiring_next;
            continue;
        }
        if (watch.request.outstanding) _ = watch.request.take();
        link.* = watch.retiring_next;
        windows.CloseHandle(watch.handle);
        w.free(watch);
    }
}

fn free(w: *Windows, watch: *Watch) void {
    w.gpa.free(watch.buffer);
    w.gpa.free(watch.root);
    watch.filter.deinit();
    if (watch.only) |name| w.gpa.free(name);
    if (watch.pending_rename) |name| w.gpa.free(name);
    if (watch.held_removal) |name| w.gpa.free(name);
    w.gpa.destroy(watch);
}

/// Waits until a read produces something `batch` did not already hold,
/// `wakeup` is signaled, or `timeout` runs out.
pub fn wait(w: *Windows, io: Io, batch: *Batch, wakeup: *reactor.Wake, timeout: Io.Timeout) contract.PollError!void {
    // A read that ended is reported and re-armed before the next is
    // looked at, so nothing in here is a place to stop (see
    // `Watcher.poll`) but the wait itself, which loses nothing to a
    // cancel: the reads stay outstanding, and what ended stays ended.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try w.collect(io, batch, wakeup, timeout.toDeadline(io), protection);
    // Whatever is still held when the wait is over never found its other
    // half: the path moved somewhere this watch cannot see it. A removal
    // is resolved first, being the older of the two.
    try w.resolveRemovals(io, batch);
    try w.flushRenames(io, batch);
}

/// Reports every held old name whose new name never came as a removal.
/// An old name the watch does not want was held only so that its new
/// name could be told apart from a rename in, and is not reported.
fn flushRenames(w: *Windows, io: Io, batch: *Batch) contract.PollError!void {
    w.names.forget();
    for (w.watches.values()) |watch| {
        const old = watch.pending_rename orelse continue;
        if (try w.wants(io, watch, old)) {
            try batch.push(w.gpa, io, watch.id, old, .removed, watch.goneTarget(watch.pending_target));
        } else try batch.leaveOut(w.gpa, io, watch.id, old, .removed);
        watch.pending_rename = null;
        w.gpa.free(old);
    }
}

fn collect(w: *Windows, io: Io, batch: *Batch, wakeup: *reactor.Wake, until: Io.Timeout, protection: Io.CancelProtection) contract.PollError!void {
    const before = batch.revision;
    var patience: timing.Patience = .{};

    while (true) {
        // A timeout already run out still takes one look at the reads.
        switch (try w.take(io, batch, wakeup, until, protection)) {
            .woken => return,
            .quiet => return,
            .taken => {},
        }
        // A removal or an old name that ended its read is worth waiting a
        // moment for: the rename that replaced the entry, or the new name, is
        // on its way in the next one, and deciding now would report the name
        // gone while a file stands there, or one rename as a removal and a
        // creation. See `Watch.held_removal` and `Watch.pending_rename`.
        var round: usize = 0;
        while (w.holdsName() and round < grace_rounds) : (round += 1) {
            const grace = timing.within(grace_ms);
            switch (try w.take(io, batch, wakeup, grace.toDeadline(io), protection)) {
                .taken => {},
                .quiet => break,
                // Consumed by the wait that saw it, so it ends this one too.
                .woken => return,
            }
        }
        // A removal no move followed within the grace is decided now,
        // not when the next change happens to come, which a wait with no
        // deadline could make never.
        try w.resolveRemovals(io, batch);
        if (batch.revision != before) return;
        if (try patience.over(io, wakeup, until, protection)) return;
    }
}

/// How long a removal or an old name that ended its read is held for the
/// next read, and how many reads in a row. See `Watch.held_removal` and
/// `Watch.pending_rename`.
///
/// Paid only when a read ends on one. The kernel writes the rename that
/// replaced an entry in the same call as the removal, and the new name in the
/// same call as the old, so what is missing is already buffered, or completes the read posted next, within
/// microseconds of the first: the grace is for the thread to be
/// scheduled, not for anything to happen.
const grace_ms = 25;
const grace_rounds = 4;

const Taken = enum {
    /// A read that ended was taken and dealt with.
    taken,
    /// `until` passed with no read ended.
    quiet,
    /// `wakeup` was set.
    woken,
};

/// What a read ended with, kept from when it was taken until the watch
/// has reported it and posted the next.
const Completion = struct {
    transferred: u32,
    /// The status, when the read failed.
    failure: ?windows.NTSTATUS,

    fn of(ended: windows.IO_STATUS_BLOCK) Completion {
        return .{
            .transferred = @intCast(ended.Information),
            .failure = if (severity(ended.u.Status) == .success) null else ended.u.Status,
        };
    }
};

/// Takes one read that ended, waiting until `until` for one, and turns it
/// into events. The wait is on `changes`, which every read signals, and
/// on `wakeup`; only the wait is a cancelation point, as `protection`, the
/// caller's, says.
fn take(w: *Windows, io: Io, batch: *Batch, wakeup: *reactor.Wake, until: Io.Timeout, protection: Io.CancelProtection) contract.PollError!Taken {
    while (true) {
        w.retireEnded();
        // A completion already taken is ready whether or not one ended since.
        const count = w.watches.count();
        for (0..count) |step| {
            const at = (w.turn + step) % count;
            const watch = w.watches.values()[at];
            // `retry` finishes that one.
            if (watch.unarmed) continue;
            if (watch.completion == null and watch.request.ended()) watch.completion = .of(watch.request.take());
            if (watch.completion != null) {
                try w.complete(io, watch, batch);
                // A watch that ended gave its place to another.
                w.turn = if (w.watches.count() == count) at + 1 else at;
                return .taken;
            }
        }
        const blocked = io.swapCancelProtection(protection);
        defer _ = io.swapCancelProtection(blocked);
        const ready = reactor.waitAny(io, &.{ .{ .wake = &w.changes }, .{ .wake = wakeup } }, until) catch |err| return switch (err) {
            error.Timeout => .quiet,
            error.Canceled => error.Canceled,
            error.Unsupported => unreachable, // unreachable: reactor waits on a wake on every `Io`
            error.Unexpected => error.Unexpected,
        };
        if (ready == 1) return .woken;
    }
}

/// Finishes a retained completion before its buffer can be overwritten.
fn complete(w: *Windows, io: Io, watch: *Watch, batch: *Batch) contract.PollError!void {
    const id = watch.id;
    if (!watch.reported) {
        const canceled = watch.cutShort();
        const completion = watch.completion.?;
        if (completion.failure) |status| if (!canceled) {
            try w.resolveRemoval(io, watch, batch);
            // The file of a watch on one was an entry of the directory, and
            // its removal a record of its own.
            const why: ?lookout.Refusal = if (!directoryGone(io, watch, status))
                .{ .system = @backingInt(status) }
            else if (watch.only != null) .gone else null;
            if (why) |refused|
                try batch.unwatched(w.gpa, io, id, watch.root, refused, watch.root_target)
            else
                try batch.push(w.gpa, io, id, watch.root, .removed, watch.root_target);
            w.discard(id);
            return;
        };
        if (!try w.rooted(io, watch, batch)) return;
        if (canceled or completion.transferred == 0) {
            try w.resolveRemoval(io, watch, batch);
            try batch.push(w.gpa, io, id, watch.root, .overflow, watch.root_target);
            w.lost(io, watch);
        } else {
            w.report(io, watch, completion.transferred, batch) catch |err| {
                w.lost(io, watch);
                return err;
            };
        }
        watch.reported = true;
    }
    // rearm may discard the watch; keep no reference to it afterwards.
    const armed = try w.rearm(io, watch, batch);
    if (armed) watch.postedNext();
}

/// Whether a read that ended in `status` ended because the directory it was
/// posted on was removed, and not because its volume or share went away.
fn directoryGone(io: Io, watch: *const Watch, status: windows.NTSTATUS) bool {
    if (status == .DELETE_PENDING or status == .FILE_DELETED) return true;
    const opened: Io.File = .{ .handle = watch.handle, .flags = .{ .nonblocking = true } };
    const held = opened.stat(io) catch return false;
    return held.nlink == 0;
}

/// Whether something was refused in passing, and is to be asked again:
/// `retry`.
pub fn owes(w: *const Windows) bool {
    for (w.watches.values()) |watch| if (watch.unarmed or watch.unasked) return true;
    return false;
}

/// Asks again what was refused in passing. The kernel has kept the changes
/// made meanwhile for the read posted here, or completes it empty, which is
/// the `overflow` of too many.
pub fn retry(w: *Windows, io: Io, batch: *Batch) contract.PollError!void {
    var i: usize = 0;
    while (i < w.watches.count()) {
        const id = w.watches.keys()[i];
        const watch = w.watches.values()[i];
        if ((!watch.unasked or try w.rooted(io, watch, batch)) and watch.unarmed) try w.complete(io, watch, batch);
        // A watch that ended gave its place to another.
        if (i < w.watches.count() and w.watches.keys()[i] == id) i += 1;
    }
}

/// Whether `watch` goes on, its root's name still leading to its handle, or
/// not saying for the moment. False when it is over: it has been told so,
/// and freed.
fn rooted(w: *Windows, io: Io, watch: *Watch, batch: *Batch) contract.PollError!bool {
    if (watch.only != null) return true;
    const why: ?lookout.Refusal = switch (rootState(io, watch)) {
        .stands => {
            watch.unasked = false;
            return true;
        },
        .unasked => {
            if (!watch.unasked) try batch.push(w.gpa, io, watch.id, watch.root, .overflow, .directory);
            watch.unasked = true;
            return true;
        },
        .gone => null,
        .lost => |refused| refused,
    };
    try w.resolveRemoval(io, watch, batch);
    if (why) |refused|
        try batch.unwatched(w.gpa, io, watch.id, watch.root, refused, .directory)
    else
        try batch.push(w.gpa, io, watch.id, watch.root, .removed, .directory);
    w.discard(watch.id);
    return false;
}

/// Whether a watch holds a name for its next read to decide.
fn holdsName(w: *const Windows) bool {
    for (w.watches.values()) |watch| {
        if (watch.held_removal != null or watch.pending_rename != null) return true;
    }
    return false;
}

/// Reports every held removal as the removal it is: no move onto its
/// name came.
fn resolveRemovals(w: *Windows, io: Io, batch: *Batch) contract.PollError!void {
    for (w.watches.values()) |watch| try w.resolveRemoval(io, watch, batch);
}

/// Reports `watch`'s held removal, if it holds one.
fn resolveRemoval(w: *Windows, io: Io, watch: *Watch, batch: *Batch) contract.PollError!void {
    const gone = watch.held_removal orelse return;
    trace.log("windows push removed held path={s}", .{gone});
    try batch.push(w.gpa, io, watch.id, gone, .removed, watch.goneTarget(watch.held_target));
    watch.held_removal = null;
    w.gpa.free(gone);
}

/// `gone` when the handle says the directory is, `lost` when the name leads
/// elsewhere or will not be looked at, and `unasked` when it was refused in
/// passing.
const RootState = union(enum) { stands, gone, lost: lookout.Refusal, unasked };

fn rootState(io: Io, watch: *const Watch) RootState {
    const named = Io.Dir.cwd().statFile(io, watch.root, .{ .follow_symlinks = false }) catch |err| {
        const opened: Io.File = .{ .handle = watch.handle, .flags = .{ .nonblocking = true } };
        const held = opened.stat(io) catch return if (refusal.lasts(err)) .{ .lost = .of(err) } else .unasked;
        if (held.nlink == 0) return .gone;
        return if (refusal.lasts(err)) .{ .lost = .of(err) } else .unasked;
    };
    return if (named.inode == watch.root_inode) .stands else .{ .lost = .gone };
}

/// Reads again from disk the entry counts a lost read of `watch` leaves
/// wrong: the directories it reaches whose count rests on its reads. See
/// `Budget.reread` and `Budget.restsOn`.
///
/// Called once the read is over, before the next is posted: what the
/// kernel buffers from here on is read after the count and counted on
/// top of it, as it should be.
fn lost(w: *Windows, io: Io, watch: *const Watch) void {
    const Loss = struct {
        w: *const Windows,
        watch: *const Watch,

        const Self = @This();

        fn stale(loss: Self, dir: []const u8) bool {
            return Budget.restsOn(loss.w.watches.values(), loss.watch, dir);
        }
    };
    w.budget.reread(Loss, Loss.stale, io, .{ .w = w, .watch = watch });
}

/// Posts the next read, and says so when it cannot be posted.
///
/// A watch whose read cannot be armed again reports nothing ever after.
/// That used to be swallowed, which left the caller with a live watch id
/// over a tree that had gone quiet; now the watch is dropped and the
/// root is reported as `lookout.Kind.unwatched`, which is what it is.
///
/// Only a system out of resources is asked again, by `retry`. A code nobody
/// has a name for ends the watch here, where elsewhere it passes: a read
/// never posted is a watch that never speaks again. The event carries it.
fn rearm(w: *Windows, io: Io, watch: *Watch, batch: *Batch) contract.PollError!bool {
    w.arm(watch) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SystemResources => {
            if (!watch.unarmed) try batch.push(w.gpa, io, watch.id, watch.root, .overflow, watch.root_target);
            watch.unarmed = true;
            return false;
        },
        else => |refused| {
            const why: lookout.Refusal = if (watch.refused) |code| .{ .system = code } else .of(refused);
            const root = try w.gpa.dupe(u8, watch.root);
            defer w.gpa.free(root);
            const id = watch.id;
            try batch.unwatched(w.gpa, io, id, root, why, watch.root_target);
            w.discard(id);
            return false;
        },
    };
    return true;
}

/// Drops a watch that is over. The read that failed is the
/// one that was outstanding, so nothing of the kernel's is left pointing
/// at the buffer and it can be freed here rather than retired.
fn discard(w: *Windows, id: WatchId) void {
    const entry = w.watches.fetchSwapRemove(id) orelse return;
    windows.CloseHandle(entry.value.handle);
    w.free(entry.value);
}

/// Turns one completed read into events.
fn report(w: *Windows, io: Io, watch: *Watch, transferred: u32, batch: *Batch) contract.PollError!void {
    // A completed read wrote no more than `arm` offered.
    assert(transferred <= watch.accepted_len, "transferred <= watch.accepted_len");
    w.names.forget();
    const dir = watch.dir();

    if (watch.cursor == null) {
        const it = records.iterate(watch.buffer[0..transferred], watch.layout());
        if (watch.held_removal) |gone| {
            // The last read ended on this removal; this one says whether a
            // move onto the name came next.
            const replaced = switch (records.arrival(it)) {
                .moved => |record| try w.sameName(record, dir, gone),
                .none, .unsaid => false,
            };
            if (replaced) {
                trace.log("windows drop replaced held path={s}", .{gone});
                watch.held_removal = null;
                w.gpa.free(gone);
            } else {
                try w.resolveRemoval(io, watch, batch);
            }
        }
        watch.cursor = it;
    }
    while (true) {
        var it = watch.cursor.?;
        // A chain this cannot follow is a read that cannot be accounted
        // for: what is left of it is lost, and `lookout.Kind.overflow`
        // is what lookout says when it has lost something and cannot
        // say what. The caller already handles it.
        const record = (it.next() catch {
            try batch.push(w.gpa, io, watch.id, watch.root, .overflow, watch.root_target);
            w.lost(io, watch);
            return;
        }) orelse return;

        const relative = try record.wtf8Alloc(w.gpa);
        defer w.gpa.free(relative);
        // The kernel spells a nested path with backslashes already, so
        // joining is only about the root.
        const path = try std.Io.Dir.path.join(w.gpa, &.{ dir, relative });
        defer w.gpa.free(path);
        trace.log("windows record watch={d} action={s} path={s}", .{
            watch.id.raw(), actionName(record.action), path,
        });

        const said: Target = if (record.kind()) |kind| .of(kind) else .unknown;
        // An ignore file changed is a change to the rules, reported or not, and
        // so is another directory at a name.
        watch.filter.noticeEvent(watch.root, path, if (record.action == c.file_action_modified) .contents else .name);
        // The kernel walked the tree whatever the filter says; what the
        // filter can still do is keep the event from the caller. The two
        // names of a rename are the exception: they are paired first and
        // the filter is applied to the pair -- see `reportRename`.
        switch (record.action) {
            c.file_action_renamed_old_name, c.file_action_renamed_new_name => {
                try w.reportRename(io, watch, record.action, path, said, batch);
            },
            c.file_action_removed => if (try w.wants(io, watch, path)) {
                try w.reportRemoval(io, watch, it, dir, path, said, batch);
            } else try batch.leaveOut(w.gpa, io, watch.id, path, .removed),
            c.file_action_added => if (try w.wants(io, watch, path)) {
                try w.reportOne(io, watch, record.action, path, said, batch);
            } else try batch.leaveOut(w.gpa, io, watch.id, path, .created),
            else => if (try w.wants(io, watch, path)) {
                try w.reportOne(io, watch, record.action, path, said, batch);
            },
        }
        watch.cursor = it;
    }
}

/// Reports the removal of `path`, unless the records `rest` has still to
/// walk go on to move an entry onto its name.
///
/// Replacing an entry by a rename, `ReadDirectoryChangesW` writes as the
/// replaced entry's `FILE_ACTION_REMOVED` and then the rename: an old
/// name and a new name within the directory, or an `ADDED` from another.
/// Reported as it comes, the removal lands in the window with the
/// creation or the rename, and the removal outranks both, so a file saved
/// by renaming over a watched name was reported `removed` while it stood
/// there. The rename says everything: on `inotify` and FSEvents it is the
/// only record of the move, and what the caller hears is `created` or
/// `renamed` at the name, by the rule `reportRename` keeps. When the read
/// ends before it says, the removal is held for the next one:
/// `Watch.held_removal`.
///
/// The records carry no more than that. An entry deleted and another
/// created at the same name, back to back, is written the same way as a
/// move onto it from another directory, and is reported as that move:
/// `created`, which says the name holds an entry it did not before.
///
/// Either way the entry that was at `path` left, so the count moves now.
fn reportRemoval(w: *Windows, io: Io, watch: *Watch, rest: records.Iterator, dir: []const u8, path: []const u8, said: Target, batch: *Batch) contract.PollError!void {
    switch (records.arrival(rest)) {
        .moved => |record| if (try w.sameName(record, dir, path)) {
            trace.log("windows drop replaced path={s}", .{path});
            return w.recount(io, watch, path, .vanished, batch);
        },
        .none => {},
        .unsaid => {
            trace.log("windows hold removed path={s}", .{path});
            try w.resolveRemoval(io, watch, batch);
            watch.held_removal = try w.gpa.dupe(u8, path);
            watch.held_target = said;
            return w.recount(io, watch, path, .vanished, batch);
        },
    }
    try w.reportOne(io, watch, c.file_action_removed, path, said, batch);
}

/// Whether `record`, read on `dir`, names `path`.
fn sameName(w: *Windows, record: records.Record, dir: []const u8, path: []const u8) Allocator.Error!bool {
    const relative = try record.wtf8Alloc(w.gpa);
    defer w.gpa.free(relative);
    const there = try std.Io.Dir.path.join(w.gpa, &.{ dir, relative });
    defer w.gpa.free(there);
    return path_cmp.eql(there, path);
}

/// A record's action as the documentation spells it, for the trace.
fn actionName(action: u32) []const u8 {
    return switch (action) {
        c.file_action_added => "ADDED",
        c.file_action_removed => "REMOVED",
        c.file_action_modified => "MODIFIED",
        c.file_action_renamed_old_name => "RENAMED_OLD_NAME",
        c.file_action_renamed_new_name => "RENAMED_NEW_NAME",
        else => "unknown",
    };
}

/// Whether an event for `subject` is reported against `watch`: it is the
/// watched file, for a watch on one, and it is not excluded by the
/// filter.
fn wants(w: *Windows, io: Io, watch: *const Watch, subject: []const u8) CompiledFilter.QueryError!bool {
    if (watch.only != null) return path_cmp.eql(subject, watch.root);
    if (watch.filter.isEmpty()) return true;
    const parent = std.Io.Dir.path.dirname(subject) orelse watch.root;
    const policy = w.names.policy(io, parent, watch.identity_override);
    return !try watch.filter.excludesPolicy(io, policy, watch.root, subject);
}

/// Holds an old name, or joins a new name to the old one held.
///
/// Both halves are held and joined whether or not the watch wants them,
/// and a name it does not want is then treated exactly as a name outside
/// the watch: both names wanted is `renamed`; only the new one wanted is
/// `created` there, as a rename in from outside would be; only the old
/// one wanted is `removed` there, as a rename out would be; neither is
/// nothing.
fn reportRename(w: *Windows, io: Io, watch: *Watch, action: u32, subject: []const u8, said: Target, batch: *Batch) contract.PollError!void {
    const wanted = try w.wants(io, watch, subject);
    if (action == c.file_action_renamed_old_name) {
        // Copied before the one it replaces is freed, so a copy that
        // fails leaves the watch holding what it held.
        const owned = try w.gpa.dupe(u8, subject);
        if (watch.pending_rename) |old| w.gpa.free(old);
        watch.pending_rename = owned;
        watch.pending_target = said;
        if (wanted) try w.recount(io, watch, subject, .vanished, batch);
        return;
    }
    const from = watch.pending_rename;
    var transferred = false;
    defer if (transferred) {
        watch.pending_rename = null;
        if (from) |old| w.gpa.free(old);
    };
    const keeps_from = if (from) |old| try w.wants(io, watch, old) else false;
    // The new name is where the entry is now, so it can be asked what the
    // entry is, whichever name is reported.
    const target = targetOf(io, subject, said);
    if (from) |old| if (!keeps_from) try batch.leaveOut(w.gpa, io, watch.id, old, .removed);
    if (!wanted) {
        try batch.leaveOut(w.gpa, io, watch.id, subject, .created);
        if (keeps_from) {
            const gone = if (target != .unknown) target else watch.goneTarget(watch.pending_target);
            try batch.push(w.gpa, io, watch.id, from.?, .removed, gone);
        }
        transferred = true;
        return;
    }
    watch.noteRoot(target);
    if (keeps_from) {
        try batch.pushRename(w.gpa, io, watch.id, subject, from.?, target);
    } else {
        // Renamed in from outside the watch, or from a name it does not
        // want: a creation as far as anyone watching it can tell.
        try batch.push(w.gpa, io, watch.id, subject, .created, target);
    }
    try w.recount(io, watch, subject, .appeared, batch);
    transferred = true;
}

/// What the path is, for the actions that leave it there: what the record
/// `said`, or where it said nothing what is there now. An entry gone by then is
/// `unknown`; the watched path itself is the exception, because
/// `Watch.root_target` remembers it.
fn targetOf(io: Io, subject: []const u8, said: Target) Target {
    if (said != .unknown) return said;
    const stat = Io.Dir.cwd().statFile(io, subject, .{ .follow_symlinks = false }) catch
        return .unknown;
    return .of(stat.kind);
}

fn reportOne(w: *Windows, io: Io, watch: *Watch, action: u32, subject: []const u8, said: Target, batch: *Batch) contract.PollError!void {
    var move: Budget.Move = .unchanged;
    switch (action) {
        c.file_action_added => {
            const target = targetOf(io, subject, said);
            watch.noteRoot(target);
            try batch.push(w.gpa, io, watch.id, subject, .created, target);
            move = .appeared;
        },
        c.file_action_removed => {
            try batch.push(w.gpa, io, watch.id, subject, .removed, watch.goneTarget(said));
            move = .vanished;
        },
        c.file_action_modified => {
            // A directory's own times move whenever anything inside it
            // moves, and no other backend reports that.
            const target = targetOf(io, subject, said);
            if (target != .directory) {
                try batch.push(w.gpa, io, watch.id, subject, .modified, target);
            }
        },
        else => {},
    }
    if (move == .unchanged) return;
    try w.recount(io, watch, subject, move, batch);
}

/// Keeps the entry budget of the directory `subject` is in, and reports
/// `lookout.Kind.overflow` when it is past, and when it is within it again.
///
/// The budget is one directory's, not one watch's: a recursive watch
/// over twenty directories of three hundred entries is inside a budget
/// of a thousand, and counting every creation anywhere under the root
/// against one number said it was not.
///
/// Nor is it counted once per watch. Every watch that reaches the
/// directory reads its own copy of the change -- two watches over one
/// folder, or a pending watch parked in a folder another watch holds --
/// and counting each copy reached the budget at half the folder's size.
/// One copy counts, chosen by `Budget.counter`, and with it every watch the
/// change reached is told what it has not heard of the directory yet.
fn recount(w: *Windows, io: Io, watch: *Watch, subject: []const u8, move: Budget.Move, batch: *Batch) contract.PollError!void {
    const change: Change = .{
        .dir = std.Io.Dir.path.dirname(subject) orelse return,
        .subject = subject,
        .io = io,
        .w = w,
    };
    // Which watches the change reaches, asked first: a filter's question
    // can fail, and the budget's choice cannot.
    const watches = w.watches.values();
    const reached = try w.gpa.alloc(bool, watches.len);
    defer w.gpa.free(reached);
    for (watches, reached) |other, *slot| slot.* = try change.reaches(other);
    const Reached = struct {
        watches: []const *Watch,
        reached: []const bool,
        fn reads(r: @This(), other: *Watch) bool {
            const at = std.mem.findScalar(*Watch, r.watches, other) orelse return false;
            return r.reached[at];
        }
    };
    if (Budget.counter(*Watch, Reached, Reached.reads, watches, .{ .watches = watches, .reached = reached }) != watch) return;
    const standing = try w.budget.note(io, change.dir, std.Io.Dir.path.basename(subject), move);
    for (watches, reached) |other, reaches| {
        if (!reaches or !try w.budget.owes(change.dir, other.id, standing)) continue;
        try batch.push(w.gpa, io, other.id, other.root, .overflow, .directory);
        w.budget.said(change.dir, other.id, standing);
    }
}

/// One change to an entry, as every watch reads its own copy of it.
const Change = struct {
    /// The directory the entry is in.
    dir: []const u8,
    subject: []const u8,
    io: Io,
    w: *Windows,

    /// Whether `watch` read a copy of this change and keeps it, as one
    /// of the entries of a directory it reports. See `Watch.reach`.
    fn reaches(change: Change, watch: *Watch) CompiledFilter.QueryError!bool {
        const reach = watch.reach() orelse return false;
        return reach.covers(change.dir) and try change.w.wants(change.io, watch, change.subject);
    }
};

/// The Win32 surface lookout uses, declared against `std.os.windows`'
/// types.
///
/// `std.os.windows` declares neither `CreateFileW` nor
/// `NtNotifyChangeDirectoryFile`, so they are written out here, by hand and
/// not through `@cImport` for the same reason as everywhere else in this
/// package: no C compilation step.
const c = struct {
    // Win32's names, in Zig's casing: `FILE_SHARE_READ` is
    // `file_share_read`. Functions keep
    // their symbol names and parameters their documented ones.
    const Bool = c_int;

    const file_list_directory: windows.DWORD = 0x0001;
    const file_share_read: windows.DWORD = 0x0001;
    const file_share_write: windows.DWORD = 0x0002;
    const file_share_delete: windows.DWORD = 0x0004;
    const open_existing: windows.DWORD = 3;
    const file_flag_backup_semantics: windows.DWORD = 0x0200_0000;
    const file_flag_overlapped: windows.DWORD = 0x4000_0000;

    const file_notify_change_file_name: windows.DWORD = 0x001;
    const file_notify_change_dir_name: windows.DWORD = 0x002;
    const file_notify_change_attributes: windows.DWORD = 0x004;
    const file_notify_change_size: windows.DWORD = 0x008;
    const file_notify_change_last_write: windows.DWORD = 0x010;
    const file_notify_change_creation: windows.DWORD = 0x040;
    const file_notify_change_security: windows.DWORD = 0x100;

    const file_action_added: windows.DWORD = records.Action.added;
    const file_action_removed: windows.DWORD = records.Action.removed;
    const file_action_modified: windows.DWORD = records.Action.modified;
    const file_action_renamed_old_name: windows.DWORD = records.Action.renamed_old_name;
    const file_action_renamed_new_name: windows.DWORD = records.Action.renamed_new_name;

    const SecurityAttributes = extern struct {
        nLength: windows.DWORD,
        lpSecurityDescriptor: ?*anyopaque,
        bInheritHandle: Bool,
    };

    // kernel32's CreateFileW, declared as the system documents it, called only from this file
    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const windows.WCHAR,
        dwDesiredAccess: windows.DWORD,
        dwShareMode: windows.DWORD,
        lpSecurityAttributes: ?*SecurityAttributes,
        dwCreationDisposition: windows.DWORD,
        dwFlagsAndAttributes: windows.DWORD,
        hTemplateFile: ?windows.HANDLE,
    ) callconv(.winapi) windows.HANDLE;
    /// What `ReadDirectoryChangesW` calls, which takes the event a
    /// reactor call signals and its status block as they are.
    // ntdll's NtNotifyChangeDirectoryFile, declared as the system documents it, called only from this file
    extern "ntdll" fn NtNotifyChangeDirectoryFile(
        FileHandle: windows.HANDLE,
        Event: ?windows.HANDLE,
        ApcRoutine: ?*const anyopaque,
        ApcContext: ?*anyopaque,
        IoStatusBlock: *windows.IO_STATUS_BLOCK,
        Buffer: *anyopaque,
        Length: windows.ULONG,
        CompletionFilter: windows.ULONG,
        WatchTree: windows.BOOLEAN,
    ) callconv(.winapi) windows.NTSTATUS;
    /// What `NotifyEx` is called by. A `Watch` holds a pointer to one, and its
    /// tests run on every system, where Windows' convention is not to be had.
    const convention: std.lang.CallingConvention = if (builtin.target.os.tag == .windows) .winapi else .c;
    /// ntdll's `NtNotifyChangeDirectoryFileEx`, which `extendedCall` looks up:
    /// the same with a `DIRECTORY_NOTIFY_INFORMATION_CLASS` at its end.
    const NotifyEx = fn (
        FileHandle: windows.HANDLE,
        Event: ?windows.HANDLE,
        ApcRoutine: ?*const anyopaque,
        ApcContext: ?*anyopaque,
        IoStatusBlock: *windows.IO_STATUS_BLOCK,
        Buffer: *anyopaque,
        Length: windows.ULONG,
        CompletionFilter: windows.ULONG,
        WatchTree: windows.BOOLEAN,
        DirectoryNotifyInformationClass: c_int,
    ) callconv(convention) windows.NTSTATUS;
    /// `DirectoryNotifyExtendedInformation`.
    const directory_notify_extended_information: c_int = 2;
};

/// A watch of which only what the reads leave behind is live, for the tests that
/// need no Windows.
fn readWatch() Watch {
    return .{
        .id = .fromRaw(0),
        .root = &.{},
        .root_inode = 0,
        .handle = windows.INVALID_HANDLE_VALUE,
        .request = .{ .event = windows.INVALID_HANDLE_VALUE, .owns_event = false },
        .only = null,
        .root_target = .directory,
        .recursive = false,
        .filter = .none,
        .buffer = &.{},
        .pending_rename = null,
        .held_removal = null,
        .accepted_len = 0,
        .retiring_next = null,
    };
}

test "extended records refused at a read's end cut it short however often it is asked" {
    const refusing = struct {
        fn call(_: windows.HANDLE, _: ?windows.HANDLE, _: ?*const anyopaque, _: ?*anyopaque, _: *windows.IO_STATUS_BLOCK, _: *anyopaque, _: windows.ULONG, _: windows.ULONG, _: windows.BOOLEAN, _: c_int) callconv(c.convention) windows.NTSTATUS {
            return .NOT_SUPPORTED;
        }
    };
    var watch = readWatch();
    watch.extended = refusing.call;
    watch.completion = .{ .transferred = 0, .failure = .NOT_SUPPORTED };
    // Asked again where telling the loss failed for want of memory.
    for (0..2) |_| {
        try std.testing.expect(watch.cutShort());
        try expect.equal(records.Layout.plain, watch.layout());
    }
    // The same answer to a plain read ends the watch.
    watch.completion = .{ .transferred = 0, .failure = .NOT_SUPPORTED };
    try std.testing.expect(!watch.cutShort());
    watch.completion = .{ .transferred = 0, .failure = null };
    try std.testing.expect(!watch.cutShort());
}

test "a read that ends as it is posted is the next to report" {
    var watch = readWatch();
    watch.reported = true;
    watch.unarmed = true;
    // What `arm` leaves where the call did not stay outstanding.
    watch.completion = .{ .transferred = 24, .failure = null };
    watch.postedNext();
    try expect.equal(@as(u32, 24), watch.completion.?.transferred);
    try std.testing.expect(!watch.reported and !watch.unarmed);

    // One that did leaves the completion that was reported.
    watch.reported = true;
    watch.request.outstanding = true;
    watch.postedNext();
    try std.testing.expect(watch.completion == null and !watch.reported);
}

test "a failed Windows removal transfer keeps its held path" {
    try expectHeldTransferFailure(.removal);
}

test "a failed Windows rename flush keeps its held path" {
    try expectHeldTransferFailure(.flush);
}

test "a failed Windows rename pair transfer keeps its held path" {
    try expectHeldTransferFailure(.pair);
}

test "a rename held past its read asks anew how its directory compares names" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    // Only the state used by this platform-independent transfer is live.
    var backend: Windows = undefined;
    backend.gpa = gpa;
    backend.names = .{};
    backend.watches = .empty;
    defer backend.watches.deinit(gpa);
    var watch: Watch = .{
        .id = .fromRaw(0),
        .root = root,
        .root_inode = 0,
        .handle = windows.INVALID_HANDLE_VALUE,
        .request = .{ .event = windows.INVALID_HANDLE_VALUE, .owns_event = false },
        .only = null,
        .root_target = .directory,
        .recursive = false,
        .filter = try .compile(gpa, .{ .ignore = &.{"*.tmp"} }),
        .buffer = &.{},
        .pending_rename = null,
        .held_removal = null,
        .accepted_len = 0,
        .retiring_next = null,
    };
    defer watch.filter.deinit();
    defer if (watch.pending_rename) |held| gpa.free(held);
    try backend.watches.put(gpa, watch.id, &watch);
    var batch: Batch = .init(.{});
    defer batch.deinit(gpa);
    watch.pending_rename = try std.Io.Dir.path.join(gpa, &.{ root, "old" });
    // The read the old name came in asked of its directory.
    _ = backend.names.policy(io, root, null);
    const before = identity.test_access.reads;
    try backend.flushRenames(io, &batch);
    try expect.equal(@as(usize, 1), identity.test_access.reads - before);
    try expect.equal(@as(usize, 1), batch.events.items.len);
    try expect.equal(lookout.Kind.removed, batch.events.items[0].kind);
}

fn expectHeldTransferFailure(comptime transfer: enum { removal, flush, pair }) !void {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const old_path = try std.Io.Dir.path.join(testing.allocator, &.{ root, "old" });
    defer testing.allocator.free(old_path);
    const new_path = try std.Io.Dir.path.join(testing.allocator, &.{ root, "new" });
    defer testing.allocator.free(new_path);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    // Only the state used by these platform-independent transfers is live.
    var backend: Windows = undefined;
    backend.gpa = failing.allocator();
    backend.watches = .empty;
    defer backend.watches.deinit(testing.allocator);
    backend.budget = .init(testing.allocator, 8);
    defer backend.budget.deinit();
    // Whole: the backend reads the watch through its map, past these transfers' fields.
    var watch: Watch = .{
        .id = .fromRaw(0),
        .root = root,
        .root_inode = 0,
        .handle = windows.INVALID_HANDLE_VALUE,
        .request = .{ .event = windows.INVALID_HANDLE_VALUE, .owns_event = false },
        .only = null,
        .root_target = .directory,
        .recursive = false,
        .filter = .none,
        .buffer = &.{},
        .pending_rename = null,
        .held_removal = null,
        .accepted_len = 0,
        .retiring_next = null,
    };
    defer if (watch.held_removal) |held| testing.allocator.free(held);
    defer if (watch.pending_rename) |held| testing.allocator.free(held);
    try backend.watches.put(testing.allocator, watch.id, &watch);
    var batch: Batch = .init(.{});
    defer batch.deinit(testing.allocator);
    // What the record said goes with the name, the failed attempt between.
    watch.held_target = .directory;
    watch.pending_target = .directory;
    const held = try testing.allocator.dupe(u8, old_path);
    if (transfer == .removal) watch.held_removal = held else watch.pending_rename = held;

    const result = switch (transfer) {
        .removal => backend.resolveRemoval(io, &watch, &batch),
        .flush => backend.flushRenames(io, &batch),
        .pair => backend.reportRename(io, &watch, c.file_action_renamed_new_name, new_path, .unknown, &batch),
    };
    try expect.failure(error.OutOfMemory, result);
    const kept = if (transfer == .removal) watch.held_removal else watch.pending_rename;
    try testing.expect(kept != null);
    try testing.expectEqualStrings(old_path, kept.?);
    try expect.equal(@as(usize, 0), batch.events.items.len);
    backend.gpa = testing.allocator;
    switch (transfer) {
        .removal => try backend.resolveRemoval(io, &watch, &batch),
        .flush => try backend.flushRenames(io, &batch),
        .pair => try backend.reportRename(io, &watch, c.file_action_renamed_new_name, new_path, .unknown, &batch),
    }
    try expect.equal(@as(usize, 1), batch.events.items.len);
    try expect.equal(if (transfer == .pair) lookout.Kind.renamed else .removed, batch.events.items[0].kind);
    if (transfer != .pair) try expect.equal(Target.directory, batch.events.items[0].target);
    try testing.expect(watch.held_removal == null and watch.pending_rename == null);
}
