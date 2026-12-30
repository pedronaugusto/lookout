//! The Apple backend: FSEvents.
//!
//! FSEvents and `ReadDirectoryChangesW` recurse in the kernel. A
//! whole tree costs one stream and no descriptors, where `kqueue` costs
//! one descriptor per directory and per file; it names the entry that
//! changed, where `kqueue` says only that a directory moved; it pairs
//! the two halves of a rename; and it is the only one of the five that
//! can say what happened before the watch existed, which is
//! `@import("../options.zig").Options.checkpoint`. That is why it, and not `kqueue`, is
//! `lookout.default_backend` on Apple targets.
//!
//! What it costs in exchange:
//!
//! * FSEvents delivers on a dispatch queue, which is a thread the system
//!   owns. lookout starts none of its own and never calls the caller back
//!   on it: the delivery thread appends to a fixed buffer and signals a
//!   reactor `Wake`, and everything else happens on the thread that calls
//!   `lookout.Watcher.poll`. `lookout.Watcher.fd` hands out the wake's
//!   descriptor, so a program with a wait loop of its own still works.
//!   How much that buffer holds is `@import("../options.zig").Options.buffer_bytes`.
//! * FSEvents coalesces on its own, before lookout sees anything. Its
//!   stream uses `@import("../options.zig").Options.latency` for that window and
//!   `NoDefer`, so the first event is requested without waiting for the
//!   rest of the window. Passing zero removes lookout's delay, but macOS
//!   still imposed a measured 10.459 ms median (11.714 ms p99) delivery
//!   floor. Several changes to one path can therefore arrive as one event
//!   with several flags set.
//! * It is not a queue of facts but a report of what changed, so it can
//!   say "I lost track, look again": `kFSEventStreamEventFlagMustScanSubDirs`
//!   and the two dropped-event flags all become `lookout.Kind.overflow`.

const std = @import("std");
const expect = @import("shakedown").expect;
const assert = aegis.assert.invariant;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const reactor = @import("reactor");

const lookout = @import("../types.zig");
const Batch = @import("../Batch.zig");
const stamp = @import("../stamp.zig");
const Volume = @import("fsevents/Volume.zig");
const Mounts = @import("fsevents/Mounts.zig");
const CoreServices = @import("fsevents/CoreServices.zig");
const CheckpointPaths = @import("../Checkpoint/History.zig");
const checkpoint_format = @import("../Checkpoint/format.zig");
const aegis = @import("aegis");
const Budget = @import("../Budget.zig");
const name_policy = @import("../identity.zig");
const CompiledFilter = @import("../CompiledFilter.zig");
const buffer = @import("../buffer.zig");
const path_cmp = @import("../path.zig");
const PathTree = @import("../path/tree.zig").PathTree;
const refusal = @import("../refusal.zig");
const records = @import("fsevents/records.zig");
const trace = @import("../trace.zig");
const walk = @import("../walk.zig");
const filesystem = @import("../filesystem.zig");
const timing = @import("../timing.zig");
const Checkpoint = @import("../Checkpoint.zig");
const Options = @import("../options.zig").Options;
const contract = @import("../watch_contract.zig");
const AddOptions = @import("../options.zig").AddOptions;
const milliseconds = @import("../options.zig").milliseconds;
const builtin = @import("builtin");
const Record = records.Record;
const Target = lookout.Target;
const WatchId = lookout.WatchId;
const flag = records.flag;

const FsEvents = @This();

gpa: Allocator,
/// The FSEvents functions, opened from the system by `init`.
core_services: *const CoreServices,
/// The serial queue every stream delivers on.
queue: c.dispatch_queue_t,
/// The serial queue fseventsd is asked on for what a window holds back. See
/// `hurry`.
asking: c.dispatch_queue_t,
/// What is mounted where, and the kernel's word that it changed, which it
/// says on `queue` and through the sink's wake.
mounts: Mounts,
/// Shared with the delivery thread. Heap-allocated because its address is
/// handed to the streams and must outlive any reordering of this struct.
sink: *Sink,
/// One stream per watch.
streams: std.array_hash_map.Auto(WatchId, *Stream),
/// Scratch the drain copies the sink into, reused between polls.
staging: std.ArrayList(u8),
/// The staging delivery's loss flag stays with its bytes until reporting
/// succeeds, including a delivery containing only an overflow notice.
staging_overflowed: bool = false,
/// How many entries each watched directory holds, against
/// `@import("../options.zig").Options.max_dir_entries`.
budget: Budget,
/// Owned restarting state, copied at init. Each stream consumes its matching
/// watch only after registration and restoration succeed.
restarting: ?Checkpoint,
resume_used: []bool,
/// Every path each watch believes exists, seeded by walking the watch
/// when it is added and kept current from what it reports. Path keys are
/// owned here and compared the way the file system compares them.
///
/// This is the price of FSEvents' flags. They are not a sequence of
/// things that happened: FSEvents keeps them per path and does not clear
/// them, so a file created an hour ago and written now still arrives
/// with `ItemCreated` set beside `ItemModified`, and no reading of the
/// flags alone can tell a creation from a write. What can tell them
/// apart is whether lookout has seen the path before. It costs a string
/// and initial metadata per watched file -- still nothing against `kqueue`'s descriptor per
/// watched file, which is the comparison that matters on this platform.
known: std.array_hash_map.Custom(KnownKey, Known, KnownKeyContext, true),
/// Paths and retained revisions share storage; known keys borrow their nodes.
paths: *CheckpointPaths,
/// The known paths again, of every watch, by the directory each is in, so
/// that what is below a path is found without reading all of `known`. A
/// directory is here while a path in it is known, whether it is itself or not.
folders: PathTree(Folder) = .empty,
/// FSEvents' coalescing window, in seconds. The stream takes the same
/// window as `@import("../options.zig").Options.latency`; `NoDefer` still makes its
/// first event immediate.
stream_latency: f64,
/// How many halves have been held. See `awaitPartners`.
halves_held: u64 = 0,
/// The seeding walks still under way, by watch. `add` starts the stream
/// and returns; what the watch is to know is walked by `wait`, a slice
/// at a time between deliveries. See `seedSlice`.
seeding: std.array_hash_map.Auto(WatchId, Seeding) = .empty,
/// How much of a seeding walk one slice takes: `seed_slice` of time,
/// or `seed_slice_dirs` directories when set, which tests do to stop a
/// walk part of the way through.
seed_slice_dirs: ?usize = null,
/// The records read last, which a test that fails prints.
log: if (builtin.is_test) Log else void = if (builtin.is_test) .{} else {},

pub const Log = struct {
    pub const size = 64;
    lines: [size]Line = undefined,
    next: usize = 0,

    pub const Line = struct {
        watch: WatchId,
        flags: u32,
        event: u64,
        tail: [96]u8,
        tail_len: usize,
    };

    fn add(l: *Log, record: Record) void {
        const line = &l.lines[l.next % size];
        const tail = record.path[record.path.len -| line.tail.len..];
        line.* = .{ .watch = record.id, .flags = record.flags, .event = record.event, .tail = undefined, .tail_len = tail.len };
        @memcpy(line.tail[0..tail.len], tail);
        l.next += 1;
    }
};

/// A slice of a seeding walk takes about this long before `wait` looks
/// for a delivery again, so a change made while a large tree is walked
/// waits no longer than this, and the walk costs no more than one listing
/// call per directory more than it did in one piece.
const seed_slice = aegis.units.Duration(.millisecond, u32).fromRaw(2).convert(.nanosecond, i96, .exact);

/// A reading of the awake clock, which a seeding slice is measured on.
const Awake = aegis.units.Instant(.awake, .nanosecond, i96);

/// A watch's seeding walk, while it is under way.
const Seeding = struct {
    walker: walk.Walker,
    /// When the walk was asked for, where that was after the stream started:
    /// by a filter replaced, by a directory that arrived and could not be
    /// listed, or by a loss. Null for the walk behind a new stream. What was made there
    /// before then may have had its record told, dropped or not read yet, or
    /// have none: see `Ahead.perhaps`.
    late: ?stamp.Stamp = null,
    /// The first directory the walk found on another device, owned. See
    /// `seedSlice`.
    mount: ?[]u8 = null,
    /// Whether `overflow` was said for a directory the walk could not list.
    told: bool = false,
    /// Whether one was refused only for the moment. The walk goes on past
    /// it and lists it when `retry` says so, and says `overflow` once more
    /// when it is whole: what changed there meanwhile may not have been told
    /// for what it was.
    owes: bool = false,

    /// Whether all that is left of the walk is what `retry` is to ask for.
    fn waits(s: *const Seeding) bool {
        return s.walker.done() and s.walker.postponed.items.len != 0;
    }

    fn deinit(s: *Seeding, gpa: Allocator) void {
        s.walker.deinit(gpa);
        if (s.mount) |mount| gpa.free(mount);
        s.* = undefined;
    }
};

/// Fresh streams replay a conservative device boundary. Remember the initial
/// metadata until the path first changes, so old accumulated flags do not
/// report the state add just seeded. Checkpoint replay bypasses this baseline.
/// The seeding walk reads it with each directory listing; a record compares
/// it with an `lstat`, which reports the same fields for an unchanged entry.
const Initial = walk.Meta;

/// The known paths of one directory, linked by `CheckpointPaths.Node.sibling`.
const Folder = struct { paths: std.DoublyLinkedList = .{} };

/// What lookout remembers of a path that is there.
const Known = struct {
    /// See `Initial`. Null once the path has changed.
    initial: ?Initial = null,
    /// The object last seen at the path, which is what tells the two halves
    /// of one rename from halves of two (`Asking.was`). Read again by every
    /// record that says another may have taken the name, and null when it
    /// is not known.
    inode: ?Io.File.INode = null,
    /// Whether the caller was told that it is there. A resumed watch's walk
    /// knows paths made meanwhile whose creation the log has yet to say. See
    /// `priorOf`.
    told: bool = false,
    /// See `Ahead.perhaps`: the path's next record, if nothing has changed
    /// there by then, is of its creation.
    perhaps: bool = false,
};

pub const KnownKey = struct {
    id: WatchId,
    path: []const u8,
    history: ?*CheckpointPaths.Node = null,
};

pub const KnownKeyContext = struct {
    pub fn hash(_: KnownKeyContext, key: KnownKey) u32 {
        return @truncate(path_cmp.hashOwned(key.id.raw(), key.path));
    }

    pub fn eql(_: KnownKeyContext, a: KnownKey, b: KnownKey, _: usize) bool {
        return a.id == b.id and path_cmp.eql(a.path, b.path);
    }
};

/// What `@import("../options.zig").Options.buffer_bytes` may ask for here.
///
/// The default holds a burst of ten thousand paths without losing one:
/// a record is a twenty-byte header and the path, so four megabytes is
/// room for ten thousand paths of nearly four hundred bytes each. It is
/// memory held for the life of the watcher, which is the price of the
/// delivery thread never having to allocate and never having to wait.
const bounds: buffer.Bounds = .{
    .min = .fromRaw(4 * 1024),
    .max = .fromRaw(64 * 1024 * 1024),
    .default = .fromRaw(4 * 1024 * 1024),
};

/// How long the other half of a rename has to come, each of the two times
/// fseventsd is asked for it, and how many halves in a row are waited for. See
/// `awaitPartners`.
///
/// Paid only while a half is held: for a rename whose halves came in two
/// deliveries, and for an entry moved into the watch or out of it.
const grace_ms = 25;
const grace_rounds = 4;

/// What the delivery thread writes and `drain` reads, and what `deliver`
/// and `drain` take turns over.
///
/// Deliberately a byte buffer and not a list of allocations: the thread
/// filling it is not lookout's, and a backend that allocates there would
/// be holding a general-purpose allocator's lock inside a system
/// callback.
const Delivery = struct {
    /// Sized by `@import("../options.zig").Options.buffer_bytes`, allocated once at `init`
    /// and never moved: the delivery thread writes into it.
    buffer: []u8,
    /// How much of `buffer` is written. A slice offset the delivery thread
    /// advances under the lock and checks against `buffer.len` at every
    /// append, so it stays plain (a measured boundary, not a unit).
    len: usize,
    /// Set when a delivery did not fit. Cleared by the drain that reports
    /// it.
    overflowed: bool,
    /// How many times the system has called `deliver`, and how many paths
    /// it brought, since the last drain, and reset by it: no danger there.
    /// Counted rather than logged
    /// because the counting happens on a thread lookout does not own and
    /// must not write to a file from. See `trace`.
    deliveries: usize,
    /// Paths `append` had no room for since the last drain.
    dropped: usize,

    /// Written here and read back in `drain`, both through
    /// src/backend/fsevents/records.zig, which is where the layout is
    /// written down and where it is fuzzed.
    fn append(d: *Delivery, id: WatchId, flags: u32, event: u64, subject: []const u8) void {
        if (d.len + records.encodedLen(subject) > d.buffer.len) {
            d.overflowed = true;
            d.dropped += 1;
            return;
        }
        d.len += records.encode(d.buffer[d.len..], id, flags, event, subject);
        assert(d.len <= d.buffer.len, "d.len <= d.buffer.len");
    }

    /// The same record for a path held as a volume prefix and the rest,
    /// encoded into the buffer without joining them first.
    fn appendVolumePath(d: *Delivery, id: WatchId, flags: u32, event: u64, prefix: []const u8, tail: []const u8) void {
        const length = records.encodedVolumePathLen(prefix, tail);
        if (d.len + length > d.buffer.len) {
            d.overflowed = true;
            d.dropped += 1;
            return;
        }
        d.len += records.encodeVolumePath(d.buffer[d.len..], id, flags, event, prefix, tail);
        assert(d.len <= d.buffer.len, "d.len <= d.buffer.len");
    }
};

/// What a copy out of the `Delivery` found besides the bytes.
const Handed = struct {
    overflowed: bool,
    deliveries: usize,
    dropped: usize,
};

/// The delivery thread's end and the polling thread's end of one queue.
///
/// The lock between the two is a spin lock: the delivery thread is the
/// system's, has no `std.Io` to block on, and every section held under it
/// is bounded -- a copy of at most `buffer` bytes, a few counters -- with
/// no allocation, no syscall and no lookout logic inside. Where a section
/// needs memory, it is made before the lock is taken.
const Sink = struct {
    delivery: aegis.Guarded(Delivery),
    /// Set once per delivery; its handle is handed out by `fd`. A signal
    /// pending is as good as a thousand.
    arrival: reactor.Wake,

    fn signal(s: *Sink) void {
        s.arrival.signal();
    }

    /// Appends the bytes the delivery thread has handed over to `into`,
    /// and with `take` empties the sink and its counts. `into` is grown
    /// before the lock is taken, because the delivery thread spins on the
    /// lock and an allocation is not a bounded section: it is sized to
    /// what the sink holds, and sized again if more arrived meanwhile.
    /// Nothing leaves the sink when the allocation fails.
    fn copyOut(s: *Sink, gpa: Allocator, into: *std.ArrayList(u8), take: bool) Allocator.Error!Handed {
        var room: usize = 0;
        while (true) {
            try into.ensureUnusedCapacity(gpa, room);
            var held = s.delivery.acquire();
            defer held.deinit();
            const d = held.value();
            if (d.len > into.capacity - into.items.len) {
                room = d.len;
                continue;
            }
            into.appendSliceAssumeCapacity(d.buffer[0..d.len]);
            const handed: Handed = .{ .overflowed = d.overflowed, .deliveries = d.deliveries, .dropped = d.dropped };
            if (take) {
                d.len = 0;
                d.overflowed = false;
                d.deliveries = 0;
                d.dropped = 0;
            }
            return handed;
        }
    }
};

/// One watch: one FSEvents stream, and what the caller asked it to mean.
pub const Stream = struct {
    id: WatchId,
    sink: *Sink,
    ref: CoreServices.FsEventStreamRef,
    volume: Volume,
    /// False for host streams covering scopes with more than one device.
    persistent: bool,
    /// A mount this stream does not see past, owned, while the stream that
    /// would is refused in passing. See `crossMount`.
    mount: ?[]u8 = null,
    /// The turn of the mount table (`Mounts.turn`) this watch has heard of all
    /// before.
    mounts_seen: u64 = 0,
    /// Whether the last the caller heard of a watched directory is that it is
    /// not there. See `lookAtMounts`.
    told_gone: bool = false,
    /// The path the caller named, absolute and canonical.
    root: []u8,
    /// Which paths under the stream's own root this watch is about.
    /// FSEvents is always recursive, so a narrower watch is a filter.
    scope: Scope,
    /// `@import("../options.zig").AddOptions.filter`, copied.
    ///
    /// FSEvents recurses in the kernel and cannot be told to leave a
    /// directory out, so here the filter drops the events rather than
    /// saving the work -- see `lookout.prunesIgnored`.
    filter: CompiledFilter,
    identity_override: ?name_policy.Policy = null,
    /// The half of a rename whose partner has not been delivered yet. Each
    /// stream has its own: the partner comes on the stream the half came on,
    /// and one of another watch says nothing of it. The path is owned here --
    /// see `records.Half`.
    pairing: records.Pairing = .{},
    /// The functions `ask` calls, for it runs on a queue and has the stream
    /// alone.
    core_services: *const CoreServices,
    /// Whether fseventsd is being asked for what this stream's window holds
    /// back. See `hurry`.
    asked: aegis.Atomic(Asked) = .init(.idle),
    /// Greatest record id fully reported into Batch for this stream.
    cursor: u64,
    resume_index: ?usize,
    /// Whether this stream was started from a checkpoint rather than from
    /// now, which `@import("../options.zig").Options.checkpoint` asked for. The persisted path baseline closes the resume gap.
    resumed: bool,
    /// When `HistoryDone` arrived, or `null` while the system is still
    /// reading its log. The persisted path baseline closes the resume gap.
    replayed: ?Io.Timestamp,
    /// The paths the checkpoint's baseline held, borrowed from it, until
    /// the log has been read back. The walk that seeds a resumed stream
    /// already knows what was made while nobody watched, and a record
    /// from the log for such a path is its creation, not a modification.
    before: ?path_cmp.Set(void) = null,
    /// When the stream started, by the system's real-time clock, which is
    /// the clock a file's times are stamped from. A path the seeding walk
    /// has not reached yet is judged by its own times against this. See
    /// `aheadOfWalk`.
    started: stamp.Stamp = .fromRaw(0),
    /// How coarse the volume's file times are: a time this much before
    /// `started` may still be a change made after it, and what the slack
    /// decides errs towards reporting. See `filesystem.stampGrain`.
    stamp_grain: stamp.Span = .fromRaw(0),
    /// Set, with release, once the fields the delivery thread reads are
    /// written, and read with acquire by every delivery. FSEvents orders
    /// its start before its first callback, but inside the framework,
    /// where a race detector cannot see it; this says it where it can.
    published: aegis.Atomic(Publication) = .init(.unpublished),

    /// Whether the fields a delivery reads are written. See `published`.
    const Publication = enum(u8) { unpublished, published };

    const Asked = enum(u8) { idle, asking };

    const Scope = enum {
        /// Everything under `root`.
        tree,
        /// `root` and its immediate entries.
        directory,
        /// Only `root` itself. The stream is created on the parent
        /// directory, because FSEvents watches directories.
        file,
    };

    /// Whether an event at `subject` is one this watch reports: in its
    /// scope, and not excluded by its filter.
    fn keeps(st: *const Stream, io: Io, subject: []const u8) CompiledFilter.QueryError!bool {
        return st.wants(subject) and !try st.filter.excludes(io, st.root, subject);
    }

    /// The earliest file time that may stamp a change made after the
    /// stream started.
    fn since(st: *const Stream) stamp.Stamp {
        return st.started.saturatingSub(st.stamp_grain);
    }

    fn wants(st: *const Stream, subject: []const u8) bool {
        const rest = path_cmp.relative(st.root, subject) orelse return false;
        if (rest.len == 0) return true;
        if (st.scope == .file) return false;
        if (st.scope == .tree) return true;
        return std.mem.findAny(u8, rest, path_cmp.separators) == null;
    }

    /// The directories whose entries this stream reports, and so whose
    /// entry budget it keeps; `null` for a watch on a file.
    ///
    /// A watch on a file has its stream on the folder only to see the
    /// file. It is told nothing about the folder's other entries, so it
    /// cannot keep the folder's count, and on no other backend is a file
    /// watch told when its folder is past the budget. Counting the folder
    /// through it moved the count only when the file came or went, and
    /// that count outlived the folder's own watch.
    pub fn reach(st: *const Stream) ?Budget.Reach {
        return switch (st.scope) {
            .tree => .{ .dir = st.root, .recursive = true },
            .directory => .{ .dir = st.root, .recursive = false },
            .file => null,
        };
    }

    fn rootTarget(st: *const Stream) Target {
        return if (st.scope == .file) .file else .directory;
    }

    /// Whether a loss the system reports at `subject` can have taken
    /// events this watch wanted: `subject` is inside the watch, or the
    /// watch is inside `subject`. The second half is what a watch on a
    /// file needs, whose stream is on the parent directory: the loss is
    /// reported at the parent, which `wants` rightly refuses as an
    /// event, and which is nonetheless where this file's events were
    /// lost.
    fn concerns(st: *const Stream, subject: []const u8) bool {
        return st.wants(subject) or path_cmp.within(subject, st.root);
    }
};

/// The flags that say the system lost track: `MustScanSubDirs` is the
/// instruction, and the two dropped flags are the informational ones
/// beside it saying whether the bottleneck was in the kernel or in this
/// process. Each becomes `lookout.Kind.overflow` on its own, because a
/// loss the system does not say how to recover from is still a loss.
const lost_track: u32 = flag.must_scan_sub_dirs | flag.user_dropped | flag.kernel_dropped;

/// Opens CoreServices, then creates the delivery queue, the buffer it
/// fills, and the wake the delivery thread tells the watcher a delivery has
/// arrived through. `error.BackendUnavailable` when the system has no
/// CoreServices to open.
pub fn init(gpa: Allocator, io: Io, options: Options) contract.InitError!FsEvents {
    const core_services = try CoreServices.load(io);
    // The wake is reactor's: closed on exec, and made where a child being
    // started cannot be handed it half-made.
    var wake = reactor.Wake.init(io) catch |err| return switch (err) {
        error.SystemResources => error.ProcessFdQuotaExceeded,
        error.Unexpected => error.Unexpected,
    };
    errdefer wake.deinit(io);

    const sink = try gpa.create(Sink);
    errdefer gpa.destroy(sink);
    const bytes = try gpa.alloc(u8, buffer.clamp(options.buffer_bytes, bounds).raw());
    errdefer gpa.free(bytes);
    sink.* = .{
        .delivery = .init(.{ .buffer = bytes, .len = 0, .overflowed = false, .deliveries = 0, .dropped = 0 }),
        .arrival = wake,
    };

    const queue = std.c.dispatch.queue_create("dev.lookout.fsevents", null) orelse
        return error.SystemResources;

    errdefer std.c.dispatch.release(queue.as_object());
    const asking = std.c.dispatch.queue_create("dev.lookout.fsevents.asking", null) orelse
        return error.SystemResources;
    errdefer std.c.dispatch.release(asking.as_object());
    var restarting: ?Checkpoint = if (options.checkpoint) |checkpoint|
        .{ .state = try checkpoint_format.copy(gpa, checkpoint.state.value) }
    else
        null;
    errdefer if (restarting) |*checkpoint| checkpoint.deinit();
    const resume_used = try gpa.alloc(bool, if (restarting) |checkpoint| checkpoint.state.value.watches.len else 0);
    errdefer gpa.free(resume_used);
    @memset(resume_used, false);
    var mounts: Mounts = try .init(gpa, queue, &sink.arrival);
    errdefer mounts.deinit(gpa);
    const paths = try CheckpointPaths.init(gpa);
    return .{
        .gpa = gpa,
        .core_services = core_services,
        .queue = queue,
        .asking = asking,
        .sink = sink,
        .mounts = mounts,
        .streams = .empty,
        .staging = .empty,
        .budget = .init(gpa, options.max_dir_entries),
        .restarting = restarting,
        .resume_used = resume_used,
        .paths = paths,
        .known = .empty,
        .stream_latency = latencySeconds(milliseconds(options.latency)),
    };
}

/// FSEventStreamCreate takes its latency as a CFTimeInterval: seconds in a double.
fn latencySeconds(ms: u32) f64 {
    return aegis.units.Duration(.millisecond, u32).fromRaw(ms).toSeconds(f64);
}

/// Stops every stream, waits for the delivery thread to be done with
/// them, and closes the wake it signaled.
pub fn deinit(f: *FsEvents, io: Io) void {
    for (f.streams.values()) |stream| f.destroy(stream);
    f.streams.deinit(f.gpa);
    for (f.seeding.values()) |*seeding| seeding.deinit(f.gpa);
    f.seeding.deinit(f.gpa);
    f.staging.deinit(f.gpa);
    if (f.restarting) |*checkpoint| checkpoint.deinit();
    f.gpa.free(f.resume_used);
    f.budget.deinit();
    f.known.deinit(f.gpa);
    f.folders.deinit(f.gpa);
    f.paths.release();
    f.mounts.deinit(f.gpa);
    std.c.dispatch.release(f.asking.as_object());
    std.c.dispatch.release(f.queue.as_object());
    // Through `io`: a reactor runtime keeps what it knows of a descriptor
    // it has waited on until it is told the descriptor is gone.
    f.sink.arrival.deinit(io);
    {
        // Every stream is destroyed, so nothing contends for the buffer.
        var held = f.sink.delivery.acquire();
        defer held.deinit();
        f.gpa.free(held.value().buffer);
    }
    f.gpa.destroy(f.sink);
    f.* = undefined;
}

/// The descriptor of the arrival wake. Readable when a delivery has arrived
/// that `lookout.Watcher.poll` has not drained yet.
pub fn fd(f: *const FsEvents) ?posix.fd_t {
    return f.sink.arrival.handle();
}

/// Copies only polling-thread state. Callback bytes are still in the log
/// beyond each stream's cursor and need no snapshot copy. A retained failed
/// drain has not committed its cursor and must be retried first.
///
/// A watch still being seeded has no baseline to hand over yet, so there is
/// no checkpoint until `poll` has finished walking it.
pub fn capture(f: *const FsEvents, gpa: Allocator, batch: *const Batch, include_ready: bool, roots: []const contract.WatchInfo) Allocator.Error!?Checkpoint {
    if (f.staging.items.len != 0 or f.staging_overflowed) return null;
    if (f.seeding.count() != 0) return null;
    // Nor is there one while a mount waits for the stream that sees past it.
    if (f.owes()) return null;
    var watches: std.ArrayList(checkpoint_format.Watch) = .empty;
    defer watches.deinit(gpa);
    defer for (watches.items) |watch| {
        gpa.free(watch.changes);
        watch.baseline.release();
    };
    for (roots) |root| {
        const stream = f.streams.get(root.id) orelse return null;
        if (!stream.persistent) return null;
        const identity = stream.volume.identity orelse return null;
        const name = try gpa.dupeSentinel(u8, stream.root, 0);
        defer gpa.free(name);
        const current = Volume.readIdentity(f.core_services, name, stream.volume.device) orelse return null;
        if (!Volume.matches(identity, current)) return null;
        const changes = try batch.capture(gpa, root.id, include_ready);
        errdefer gpa.free(changes);
        var half: ?checkpoint_format.Half = null;
        if (stream.pairing.held) |held| half = .{ .path = held.path, .flags = held.flags, .event = held.event };
        const paths = try f.paths.snapshot(gpa, root.id, root.path);
        errdefer paths.release();
        const cursor = stream.cursor;
        try watches.append(gpa, .{
            .root = root.path,
            .recursive = root.recursive,
            .cursor = cursor,
            .identity = identity,
            .changes = changes,
            .half = half,
            .baseline = paths,
            .ignore = stream.filter.ignore,
            .only = stream.filter.only,
            .max_depth = stream.filter.max_depth,
            .case = stream.filter.case,
            .normalization = stream.filter.normalization,
            .policy = stream.filter.policy,
            .identity_override = stream.identity_override,
        });
    }
    return .{ .state = try checkpoint_format.copy(gpa, .{ .version = checkpoint_format.version, .backend = .fsevents, .watches = watches.items }) };
}

fn resumeIndex(f: *const FsEvents, root: []const u8) ?usize {
    const checkpoint = f.restarting orelse return null;
    for (checkpoint.state.value.watches, 0..) |watch, i| {
        if (!f.resume_used[i] and path_cmp.eql(root, watch.root)) return i;
    }
    return null;
}

/// The requested root's checkpoint was refused during a pending watch's
/// promotion. Its owner reports loss and recreates a fresh registration.
pub fn discardCheckpoint(f: *FsEvents, root: []const u8) void {
    if (f.resumeIndex(root)) |index| f.resume_used[index] = true;
}

/// A copy of what the delivery thread has handed over and no drain has
/// taken yet, and whether `buffer_bytes` has already turned some of it
/// away. Nothing is drained: a test that must know what the system has
/// delivered while nobody polls -- which is the whole claim of a buffer
/// the caller sized -- reads it here. The copy is the caller's to free.
pub fn copyHeld(f: *FsEvents, gpa: Allocator) Allocator.Error!Held {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(gpa);
    const handed = try f.sink.copyOut(gpa, &bytes, false);
    return .{ .bytes = try bytes.toOwnedSlice(gpa), .overflowed = handed.overflowed };
}

/// See `copyHeld`. Read `bytes` with `fsevents_records.iterate`.
pub const Held = struct {
    bytes: []u8,
    overflowed: bool,
};

/// How many FSEvents streams this backend holds: one per watch, because
/// the kernel recurses and a whole tree costs no more than a single path.
/// See `lookout.Watcher.Stats`.
pub fn registrationCount(f: *const FsEvents) usize {
    return f.streams.count();
}

/// Registers `abs_path`, a copy of which the backend keeps.
pub fn add(
    f: *FsEvents,
    io: Io,
    id: WatchId,
    abs_path: []const u8,
    options: AddOptions,
    batch: *Batch,
) contract.AddError!void {
    return f.addFor(io, id, abs_path, abs_path, options, batch);
}

/// The caller's root identifies a resume watch even when its registration
/// is parked on an ancestor while that root is absent.
///
/// The stream starts first and the walk that seeds what the watch knows
/// comes after it, so a change made while the tree is walked is in the
/// stream. A fresh watch is walked by `wait`, a slice at a time, and `add`
/// returns once the stream runs; a watch resumed from a checkpoint is
/// walked here, since what it reports at once is the comparison of that
/// walk with the checkpoint's baseline. So is one that tells what exists.
pub fn addFor(f: *FsEvents, io: Io, id: WatchId, abs_path: []const u8, requested: []const u8, options: AddOptions, batch: *Batch) contract.AddError!void {
    try f.streams.ensureUnusedCapacity(f.gpa, 1);
    try f.seeding.ensureUnusedCapacity(f.gpa, 1);
    const seen = f.mounts.turn();
    const stream = try f.startStream(io, id, abs_path, requested, options, false);
    // The table owns the started stream and its initial state. If the
    // baseline cannot be built, remove stops delivery before releasing
    // the stream, its names, and counts no other watch needs.
    f.streams.putAssumeCapacity(id, stream);
    errdefer f.remove(io, id);
    stream.mounts_seen = seen;
    if (!f.mounts.has(stream.volume.device)) {
        // Mounted since the table was read, or a volume the table does not name
        // by its device, and whose going nothing here can tell.
        try f.mounts.refresh(f.gpa);
        if (!f.mounts.has(stream.volume.device)) stream.mounts_seen = f.mounts.turn();
    }
    // The root itself, before anything below it: FSEvents names the
    // watched path as readily as it names an entry, and a path the
    // backend has never heard of is a path it reports as created. This
    // is the whole of the seeding for a watch on a single file.
    _ = f.rememberInitial(io, stream, null, stream.root, null, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unexpected,
    };
    if (stream.scope == .file) return;
    f.seeding.putAssumeCapacity(id, .{ .walker = try .init(f.gpa, stream.root) });
    if (stream.resume_index == null) {
        trace.log("fsevents seeding watch={d} root={s}", .{ id.raw(), stream.root });
        if (options.existing) try f.seedTelling(io, id, batch);
        return;
    }
    while (f.seedStep(io, id, if (options.existing) batch else null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return error.Unexpected,
    }) {}
    if (f.seeding.fetchOrderedRemove(id)) |entry| {
        var seeding = entry.value;
        defer seeding.deinit(f.gpa);
        if (seeding.mount != null) return error.InvalidCheckpoint;
    }
    if (stream.resume_index) |index| {
        const saved = f.restarting.?.state.value.watches[index];
        // Compare the persisted baseline with the walk just taken. A gone
        // path is a deletion even if the daemon never delivers its record.
        // Remembered live names already cover changes racing the walk.
        // The same paths are kept until the log has been read back. See
        // `Stream.before`.
        var before: path_cmp.Set(void) = .empty;
        errdefer before.deinit(f.gpa);
        var saved_paths = saved.baseline.iterator();
        defer saved_paths.deinit();
        while (saved_paths.next()) |subject| {
            try before.put(f.gpa, subject, {});
            if (!try stream.keeps(io, subject)) continue;
            if (f.known.contains(.{ .id = id, .path = subject })) continue;
            const there = (try pathExists(io, subject)) orelse {
                try batch.deferChange(f.gpa, io, id, stream.root, .overflow, null, stream.rootTarget());
                continue;
            };
            if (!there) try batch.deferChange(f.gpa, io, id, subject, .removed, null, .unknown);
        }
        for (saved.changes) |change| try restoreChange(f.gpa, io, batch, stream, change);
        if (saved.half) |half| if (try stream.keeps(io, half.path)) {
            try f.resolveHalf(io, batch, id);
            const owned = try f.gpa.dupe(u8, half.path);
            f.streams.get(id).?.pairing.held = .{ .id = id, .path = owned, .flags = half.flags, .event = half.event };
        };
        stream.before = before;
        f.resume_used[index] = true;
    }
    trace.log("fsevents seeded watch={d} known={d}", .{ id.raw(), f.known.count() });
}

/// Walks the whole of the fresh watch `id` at once and tells each entry as
/// existing. The stream runs, and none of its records is read before the walk
/// is over: one about an entry the walk found is judged against what the walk
/// told of it, as one about an entry it did not find is of its creation.
///
/// What the walk was refused, and a mount it met, is left to `wait` as for any
/// other: the caller is told that what is there is not all known.
fn seedTelling(f: *FsEvents, io: Io, id: WatchId, batch: *Batch) contract.AddError!void {
    const seeding = f.seeding.getPtr(id).?;
    const stream = f.streams.get(id).?;
    while (!seeding.walker.done()) {
        if (f.seedStep(io, id, batch)) |_| {} else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => |refused| {
                if (!seeding.told) try batch.deferChange(f.gpa, io, id, stream.root, .overflow, null, stream.rootTarget());
                seeding.told = true;
                if (refusal.lasts(refused)) {
                    seeding.walker.abandon(f.gpa);
                } else {
                    try seeding.walker.postpone(f.gpa);
                    seeding.owes = true;
                }
            },
        }
    }
    if (seeding.mount != null or seeding.owes) return;
    var done = f.seeding.fetchOrderedRemove(id).?.value;
    done.deinit(f.gpa);
}

/// Queues a change a checkpoint carried, as the watch resuming it would
/// have reported it: a path outside its scope or excluded by its filter
/// is left out, and a rename with one side left out is the creation or
/// removal of the other, as in live pairing. A token is a file anyone may
/// have edited, and its patterns may not be the ones this watch has.
fn restoreChange(gpa: Allocator, io: Io, batch: *Batch, stream: *const Stream, change: checkpoint_format.Change) Batch.PushError!void {
    const keeps = try stream.keeps(io, change.path);
    if (change.from) |from| {
        const keeps_from = try stream.keeps(io, from);
        if (keeps and keeps_from) return batch.deferChange(gpa, io, stream.id, change.path, .renamed, from, change.target);
        if (keeps) return batch.deferChange(gpa, io, stream.id, change.path, .created, null, change.target);
        if (keeps_from) return batch.deferChange(gpa, io, stream.id, from, .removed, null, change.target);
        return;
    }
    if (!keeps) return;
    if (change.refusal) |why| return batch.trouble(gpa, io, stream.id, change.path, why, change.target);
    try batch.deferChange(gpa, io, stream.id, change.path, change.kind, null, change.target);
}

/// Whether two pattern lists are the same patterns in the same order.
fn samePatterns(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// Creates and starts a stream, transferring ownership only on success.
/// Seeding happens after start so changes during the walk stay queued.
fn startStream(f: *FsEvents, io: Io, id: WatchId, abs_path: []const u8, requested: []const u8, options: AddOptions, force_live: bool) contract.AddError!*Stream {
    const stat = try Io.Dir.cwd().statFile(io, abs_path, .{});
    const scope: Stream.Scope = if (stat.kind != .directory)
        .file
    else if (options.recursive)
        .tree
    else
        .directory;

    // FSEvents watches directories, so a watch on a file is a stream on
    // its parent filtered down to the one name.
    const stream_path = if (scope == .file)
        std.Io.Dir.path.dirname(abs_path) orelse abs_path
    else
        abs_path;

    const cs = f.core_services;
    var volume = try Volume.read(cs, f.gpa, stream_path);
    errdefer volume.deinit(f.gpa);
    const policy = name_policy.read(io, abs_path).policy(options.identity);
    const resumed = if (force_live) null else f.resumeIndex(requested);
    if (resumed) |index| {
        const saved = f.restarting.?.state.value.watches[index];
        // A watch parked on an ancestor registers it with a filter of its
        // own; the caller's scope and patterns apply once it is promoted.
        if (path_cmp.eql(abs_path, requested)) {
            if (saved.recursive != options.recursive) return error.InvalidCheckpoint;
            if (!samePatterns(saved.ignore, options.filter.ignore) or !samePatterns(saved.only, options.filter.only) or saved.max_depth != options.filter.max_depth or saved.case != options.filter.case or saved.normalization != options.filter.normalization or !std.meta.eql(saved.identity_override, options.identity)) return error.InvalidCheckpoint;
        }
        const identity = volume.identity orelse return error.InvalidCheckpoint;
        if (!Volume.matches(identity, f.restarting.?.state.value.watches[index].identity)) return error.InvalidCheckpoint;
    }
    const started = realNow();
    const since = if (resumed) |index| f.restarting.?.state.value.watches[index].cursor else if (!force_live and volume.identity != null)
        cs.FSEventsGetLastEventIdForDeviceBeforeTime(volume.device, cs.CFAbsoluteTimeGetCurrent() + 978307200)
    else
        cs.FSEventsGetCurrentEventId();
    // Start at the captured boundary, including fresh subscriptions. SinceNow
    // is resolved later by fseventsd and can skip the caller's first write.
    const stream = try f.gpa.create(Stream);
    errdefer f.gpa.destroy(stream);
    const root = try f.gpa.dupe(u8, abs_path);
    errdefer f.gpa.free(root);
    var filter = try CompiledFilter.compilePolicy(f.gpa, options.filter, policy);
    errdefer filter.deinit();
    stream.* = .{
        .id = id,
        .sink = f.sink,
        .core_services = cs,
        .ref = undefined,
        .volume = volume,
        .persistent = !force_live and volume.identity != null,
        .root = root,
        .scope = scope,
        .filter = filter,
        .identity_override = options.identity,
        .cursor = since,
        .resume_index = resumed,
        .resumed = resumed != null,
        .replayed = null,
        .started = started,
        .stamp_grain = filesystem.stampGrain(f.gpa, stream_path),
    };
    stream.published.store(.published, .release);

    trace.log("fsevents add watch={d} scope={s} root={s} stream_path={s}", .{
        id.raw(), @tagName(scope), abs_path, stream_path,
    });
    stream.ref = try createStream(cs, stream, if (stream.persistent) volume.relative(stream_path) else stream_path, since, f.stream_latency);
    // Invalidation is what unschedules a stream, and it requires one that
    // is scheduled, so this may only run after the line below it.
    errdefer {
        cs.FSEventStreamInvalidate(stream.ref);
        cs.FSEventStreamRelease(stream.ref);
    }
    cs.FSEventStreamSetDispatchQueue(stream.ref, f.queue);
    if (cs.FSEventStreamStart(stream.ref) == 0) return error.WatchLimitReached;
    trace.log("fsevents started watch={d} since={d} latency={d} streams={d} latest={d} dev={d} now={d}", .{
        id.raw(),                                     since,
        f.stream_latency,                             f.streams.count() + 1,
        cs.FSEventStreamGetLatestEventId(stream.ref), cs.FSEventStreamGetDeviceBeingWatched(stream.ref),
        cs.FSEventsGetCurrentEventId(),
    });

    return stream;
}

/// Builds the CoreFoundation array FSEvents wants and creates the stream.
fn createStream(
    cs: *const CoreServices,
    stream: *Stream,
    subject: []const u8,
    since: u64,
    latency: f64,
) contract.AddError!CoreServices.FsEventStreamRef {
    const cf_path = cs.CFStringCreateWithBytes(
        null,
        subject.ptr,
        @intCast(subject.len),
        c.cf_string_encoding_utf8,
        0,
    ) orelse return error.SystemResources;
    defer cs.CFRelease(cf_path);

    const values: [1]?*const anyopaque = .{cf_path};
    const paths = cs.CFArrayCreate(null, &values, 1, cs.kCFTypeArrayCallBacks) orelse
        return error.SystemResources;
    defer cs.CFRelease(paths);

    var context: CoreServices.FsEventStreamContext = .{ .info = stream };
    // `kFSEventStreamCreateFlagFileEvents` is what makes FSEvents name
    // files rather than only the directories containing them.
    // `NoDefer` makes the first event of a burst arrive at once rather
    // than after the latency window, which is what a caller expects from
    // something that already has its own coalescing. `WatchRoot` is what
    // reports the watched path itself being moved.
    const flags: u32 = c.stream_create_flag_file_events |
        c.stream_create_flag_no_defer |
        c.stream_create_flag_watch_root;
    // NoDefer makes the first event immediate; this latency controls how
    // long later events may be collected, matching lookout's own tail.
    return (if (stream.persistent)
        cs.FSEventStreamCreateRelativeToDevice(null, deliver, &context, stream.volume.device, paths, since, latency, flags)
    else
        cs.FSEventStreamCreate(null, deliver, &context, paths, since, latency, flags)) orelse error.SystemResources;
}

/// A tree crossing a mount needs the host's live namespace. A host cursor
/// cannot be persisted safely. The caller reports the registration gap as
/// loss in its own delivery phase; checkpoints stay unavailable for this watch.
/// Its tree is walked again behind the new stream.
fn useLiveStream(f: *FsEvents, io: Io, id: WatchId) contract.AddError!void {
    const old = f.streams.get(id).?;
    if (!old.persistent) return;
    const next = try f.startStream(io, id, old.root, old.root, .{ .recursive = old.scope == .tree, .filter = old.filter.spec(), .identity = old.identity_override }, true);
    errdefer f.destroy(next);
    next.mounts_seen = old.mounts_seen;
    next.told_gone = old.told_gone;
    // What the old stream had yet to deliver is told by neither.
    try f.rewalk(io, old, old.root);
    next.pairing = old.pairing;
    old.pairing = .{};
    f.streams.getPtr(id).?.* = next;
    f.destroy(old);
}

/// Takes the watch `id` to a stream that sees past the mount at `at`, and
/// answers whether it has one. The caller says `overflow`.
///
/// Refused, the stream it had goes on and does not see past the mount. For
/// the moment, `retry` asks again; for good, the mount is a hole. Neither is
/// returned: the records of a delivery are every watch's, and an error would
/// have them read again by each poll for as long as it lasts.
fn crossMount(f: *FsEvents, io: Io, id: WatchId, at: []const u8, batch: *Batch) contract.PollError!bool {
    const stream = f.streams.get(id).?;
    f.useLiveStream(io, id) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // What a stream that would not start is called, and the system
            // does not say why it would not: asked again.
            error.WatchLimitReached => {},
            else => if (refusal.lasts(err)) {
                if (path_cmp.within(stream.root, at) and !path_cmp.eql(stream.root, at))
                    try batch.unwatched(f.gpa, io, id, at, .of(err), .directory);
                return false;
            },
        }
        if (stream.mount == null) stream.mount = try f.gpa.dupe(u8, at);
        return false;
    };
    return true;
}

/// Whether a stream that would see past a mount, or a directory a walk was to
/// list, was refused in passing and is to be asked for again: `retry`.
pub fn owes(f: *const FsEvents) bool {
    for (f.streams.values()) |stream| if (stream.mount != null) return true;
    for (f.seeding.values()) |*seeding| if (seeding.owes) return true;
    return false;
}

/// Asks again for each stream refused in passing. One that starts says
/// `overflow` once more: nothing told what changed past the mount before.
/// The directories refused are listed by the next slices of their walks.
pub fn retry(f: *FsEvents, io: Io, batch: *Batch) contract.PollError!void {
    for (f.seeding.values()) |*seeding| try seeding.walker.relist(f.gpa);
    // A stream takes the place of the one it follows: no entry moves.
    for (f.streams.keys()) |id| {
        const before = f.streams.get(id).?;
        const at = before.mount orelse continue;
        before.mount = null;
        const crossed = f.crossMount(io, id, at, batch) catch |err| {
            before.mount = at;
            return err;
        };
        f.gpa.free(at);
        if (!crossed) continue;
        const stream = f.streams.get(id).?;
        try batch.push(f.gpa, io, id, stream.root, .overflow, stream.rootTarget());
    }
}

/// Hands the delivery thread every event fseventsd holds for any stream,
/// its latency window notwithstanding: `FSEventStreamFlushSync` returns only
/// once the callback has run for each. The next drain reads them. An event
/// fseventsd has not yet read from the kernel is not among them; one it has
/// is, and it has read everything before an event any stream was given,
/// since it reads the kernel's queue in order.
pub fn flush(f: *FsEvents) void {
    for (f.streams.values()) |stream| f.core_services.FSEventStreamFlushSync(stream.ref);
}

/// Stops watching `id`.
pub fn remove(f: *FsEvents, io: Io, id: WatchId) void {
    _ = io; // Every backend takes it; this one closes nothing through it.
    const entry = f.streams.fetchSwapRemove(id) orelse return;
    if (f.seeding.fetchOrderedRemove(id)) |old| {
        var seeding = old.value;
        seeding.deinit(f.gpa);
    }
    f.budget.release(*const FsEvents, stillCounted, entry.value.root, f);
    f.budget.leave(entry.value.root, id);
    f.forgetWatch(id);
    f.destroy(entry.value);
    // destroy waits for callbacks already running. Only then can the
    // old stream's records be removed without another callback putting
    // them back under the id a pending promotion will reuse.
    f.staging.shrinkRetainingCapacity(withoutStream(f.staging.items, id));
    var held = f.sink.delivery.acquire();
    defer held.deinit();
    const d = held.value();
    d.len = withoutStream(d.buffer[0..d.len], id);
}

/// Compacts whole records written by Sink, without allocating or changing
/// the order of other streams' records. Used under the sink lock as well
/// as on the polling thread's retained delivery.
fn withoutStream(bytes: []u8, id: WatchId) usize {
    var it = records.iterate(bytes);
    var kept: usize = 0;
    while (true) {
        const start = it.offset;
        const record = (it.next() catch aegis.assert.never("Sink appends only whole records, under the lock its callers hold")) orelse break;
        if (record.id == id) continue;
        const len = it.offset - start;
        @memmove(bytes[kept..][0..len], bytes[start..it.offset]);
        kept += len;
    }
    return kept;
}

/// Replaces the delivery filter, retaining the stream unless newly reached
/// mounts require the host namespace.
pub fn refilter(f: *FsEvents, io: Io, id: WatchId, next: lookout.Filter, batch: *Batch) contract.RefilterError!void {
    const stream = f.streams.get(id) orelse return error.UnknownWatch;
    const replacement = try CompiledFilter.compilePolicy(f.gpa, next, stream.filter.policy);
    const late = realNow();
    var previous = stream.filter;
    stream.filter = replacement;
    errdefer {
        stream.filter.deinit();
        stream.filter = previous;
    }
    // What the new filter lets in is walked again, as a fresh watch is:
    // by `wait`, behind the stream. A walk under way starts over.
    if (stream.scope != .file) try f.seeding.ensureUnusedCapacity(f.gpa, 1);
    var walker: ?walk.Walker = if (stream.scope != .file) try .init(f.gpa, stream.root) else null;
    errdefer if (walker) |*w| w.deinit(f.gpa);
    // Every question is asked before anything changes: one that fails (an
    // ignore file read out of memory) leaves the watch as it was.
    var pruned: std.ArrayList(bool) = .empty;
    defer pruned.deinit(f.gpa);
    try pruned.ensureTotalCapacity(f.gpa, f.known.count());
    for (f.known.keys()) |key| pruned.appendAssumeCapacity(key.id == id and try stream.filter.prunes(io, stream.root, key.path));
    var reached: path_cmp.Set(void) = .empty;
    defer reached.deinit(f.gpa);
    var counted = f.budget.counts.all();
    while (counted.next()) |held| {
        const dir = held.path;
        const was_out = previous.ends(stream.root, dir) or try previous.prunes(io, stream.root, dir);
        const out = stream.filter.ends(stream.root, dir) or try stream.filter.prunes(io, stream.root, dir);
        if (was_out and !out)
            try reached.put(f.gpa, dir, {});
    }
    // From the last, so a swap brings in only an entry already decided.
    var i: usize = f.known.count();
    while (i > 0) {
        i -= 1;
        if (!pruned.items[i]) continue;
        f.retire(f.known.keys()[i].history.?);
        f.known.swapRemoveAt(i);
    }
    const NewlyReached = struct {
        reached: *const path_cmp.Set(void),

        const Self = @This();

        fn includes(r: Self, dir: []const u8) bool {
            return r.reached.contains(dir);
        }
    };
    f.budget.reread(NewlyReached, NewlyReached.includes, io, .{ .reached = &reached });
    if (walker) |fresh| {
        // What the walk before owed this one does.
        var owed = false;
        if (f.seeding.fetchOrderedRemove(id)) |old| {
            var stale = old.value;
            owed = stale.owes;
            stale.deinit(f.gpa);
        }
        f.seeding.putAssumeCapacity(id, .{ .walker = fresh, .late = late, .told = owed, .owes = owed });
    }
    _ = batch;
    previous.deinit();
}

/// Whether a watch still held reports the entries of `dir`, so that its
/// count outlives the watch being removed. See `Budget.release`.
fn stillCounted(f: *const FsEvents, dir: []const u8) bool {
    for (f.streams.values()) |stream| {
        const reach = stream.reach() orelse continue;
        if (reach.covers(dir)) return true;
    }
    return false;
}

fn destroy(f: *FsEvents, stream: *Stream) void {
    trace.log("fsevents stop watch={d} root={s} streams={d}", .{
        stream.id.raw(), stream.root, f.streams.count(),
    });
    // The stream is asked for nothing once it is stopped: what `hurry` put on
    // the queue has run by then, and only the caller's thread puts more. This
    // waits for fseventsd's answer, as stopping the stream does.
    std.c.dispatch.sync_f(f.asking, null, settled);
    // Stop, invalidate, release, in that order and with nothing between.
    // `FSEventStreamInvalidate` is what unschedules the stream from the
    // queue, and it requires the stream to still be scheduled: calling
    // `FSEventStreamSetDispatchQueue(ref, null)` first -- which is the
    // other way to unschedule -- makes the invalidation fail its own
    // assertion and do nothing, which leaves the stream registered with
    // the system after it has been released, still holding the pointer
    // to the memory freed below.
    f.core_services.FSEventStreamStop(stream.ref);
    f.core_services.FSEventStreamInvalidate(stream.ref);
    f.core_services.FSEventStreamRelease(stream.ref);
    // Invalidation says no further delivery will be made; it does not say
    // that one already running has returned, and `stream` is what it
    // holds a pointer to. The queue is serial, so an empty block run
    // synchronously on it returns only once everything accepted before it
    // has finished.
    std.c.dispatch.sync_f(f.queue, null, settled);
    stream.volume.deinit(f.gpa);
    if (stream.before) |*before| before.deinit(f.gpa);
    if (stream.mount) |mount| f.gpa.free(mount);
    if (stream.pairing.held) |half| f.gpa.free(half.path);
    f.gpa.free(stream.root);
    stream.filter.deinit();
    f.gpa.destroy(stream);
}

/// The block `destroy` waits on. It does nothing; arriving is the point.
fn settled(_: ?*anyopaque) callconv(.c) void {}

/// What FSEvents calls on the dispatch queue. Copies and gets out: no
/// allocation, no parsing, no lookout logic on a thread lookout does not
/// own.
fn deliver(
    ref: CoreServices.FsEventStreamRef,
    info: ?*anyopaque,
    count: usize,
    paths: ?*anyopaque,
    flags: [*]const u32,
    ids: [*]const u64,
) callconv(.c) void {
    _ = ref;
    // FSEvents' callback context, the `info` FSEventStreamCreate took: the Stream, alive until the stream is invalidated
    const stream: *Stream = @ptrCast(@alignCast(info.?));
    // FSEvents' callback paths: without kFSEventStreamCreateFlagUseCFTypes, a C array of C strings, count long
    const list: [*]const [*:0]const u8 = @ptrCast(@alignCast(paths.?));
    // the handoff from `add`, made visible (`Stream.published`); a stream
    // is published before it is started, so this never drops a delivery
    if (stream.published.load(.acquire) == .unpublished) return;

    {
        var held = stream.sink.delivery.acquire();
        defer held.deinit();
        const d = held.value();
        d.deliveries += 1;
        for (0..count) |i| {
            const subject = std.mem.span(list[i]);
            if (stream.persistent) {
                // The callback cannot allocate. Encode the two path pieces
                // directly into the bounded sink under its existing lock.
                const prefix = std.mem.trimEnd(u8, stream.volume.prefix, "/");
                const tail = std.mem.trimStart(u8, subject, "/");
                d.appendVolumePath(stream.id, flags[i], ids[i], prefix, tail);
            } else d.append(stream.id, flags[i], ids[i], subject);
        }
    }
    // After the lock: the write is a system call, which no section held
    // against the polling thread may make.
    stream.sink.signal();
}

/// Waits on the arrival wake until the drain produces something `batch`
/// did not already hold, `wakeup` is set, or `timeout` runs out.
pub fn wait(f: *FsEvents, io: Io, batch: *Batch, wakeup: *reactor.Wake, timeout: Io.Timeout) contract.PollError!void {
    // A drain takes the delivery thread's records and decides what each
    // one was, asking the file system as it goes, so nothing in here is a
    // place to stop but the wait for the wake to be set, which takes no
    // record: see `Watcher.poll` and `timing.ready`.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try f.collect(io, batch, wakeup, timeout.toDeadline(io), protection);
    // Whatever is still held when the wait is over never found its
    // partner, however many deliveries it waited through.
    try f.resolveHeld(io, batch);
}

fn collect(f: *FsEvents, io: Io, batch: *Batch, wakeup: *reactor.Wake, until: Io.Timeout, protection: Io.CancelProtection) contract.PollError!void {
    const before = batch.revision;
    var patience: timing.Patience = .{};
    var delivered = false;

    while (true) {
        try f.drain(io, batch);
        if (batch.revision != before or f.holdsHalf()) {
            const woken = try f.awaitPartners(io, batch, wakeup, protection);
            // A half alone, its partner not come within the grace, is
            // decided now rather than when the next delivery happens to
            // arrive, which a wait with no deadline could make never: a
            // file saved by a rename and then deleted carries the rename
            // in its flags.
            try f.resolveHeld(io, batch);
            if (woken or batch.revision != before) return;
        }
        if (delivered and try patience.over(io, wakeup, until, protection)) return;
        delivered = false;
        // With nothing to report, a seeding walk takes a slice, and the
        // look for a delivery after it does not wait while there is more
        // to walk: a change made meanwhile is reported a slice later at
        // most, and a `poll` with a deadline walks until it.
        const walking = try f.seedSlice(io, batch);
        if (batch.revision != before) return;
        switch (try f.arrival(io, wakeup, if (walking) timing.within(0) else until, protection)) {
            .delivery => delivered = true,
            .woken => return,
            .quiet => if (!walking or timing.expired(io, until)) return,
        }
    }
}

/// Reads on while a rename has only its first half: deciding at once would
/// turn one `renamed` into a removal and a creation. True when `wakeup` ended
/// it, which the wait that saw it has consumed.
///
/// A stream's first delivery after a quiet moment comes at once, and the next
/// when its window is over: a rename cut between the two has its other half
/// held back for all of `Options.latency`. fseventsd is asked for it instead
/// (`hurry`), as the half is held, and once more when it did not come, for what
/// fseventsd had not read from the kernel the first time. The partner ends
/// the wait, or a record the half must be told before (`tellBefore`), or the
/// clock. An answer does not: that nothing more is queued does not say that
/// nothing is on its way, for fseventsd can be later than that with the second
/// half. One later than the clock is told by itself.
fn awaitPartners(f: *FsEvents, io: Io, batch: *Batch, wakeup: *reactor.Wake, protection: Io.CancelProtection) contract.PollError!bool {
    for (0..grace_rounds) |_| {
        const held = f.halves_held;
        for (0..2) |_| {
            for (f.streams.values()) |stream| if (stream.pairing.held != null) f.hurry(stream);
            const until = timing.within(grace_ms).toDeadline(io);
            while (f.holdsHalf()) {
                switch (try f.arrival(io, wakeup, until, protection)) {
                    .delivery => try f.drain(io, batch),
                    .quiet => break,
                    .woken => return true,
                }
            } else return false;
        }
        // One held meanwhile, of a later rename cut in its turn, is waited for
        // as long as the first was.
        if (f.halves_held == held) return false;
    }
    return false;
}

/// Whether a stream holds a half of a rename.
fn holdsHalf(f: *const FsEvents) bool {
    for (f.streams.values()) |stream| if (stream.pairing.held != null) return true;
    return false;
}

/// Has fseventsd asked to deliver now what `stream`'s window holds back.
///
/// The polling thread calls this, and nothing else does. What asks is a
/// message to fseventsd and its answer, with no bound of its own: it is made
/// on `asking`, under no lock, so that an fseventsd that does not answer holds
/// up that queue and no `poll`. Not on `queue`, where the deliveries asked for
/// arrive. One call at a time for each stream, however many halves it held.
fn hurry(f: *FsEvents, stream: *Stream) void {
    if (stream.asked.load(.monotonic) == .asking) return;
    trace.log("fsevents ask watch={d}", .{stream.id.raw()});
    stream.asked.store(.asking, .monotonic);
    std.c.dispatch.async_f(f.asking, stream, ask);
}

/// What `hurry` puts on the queue. The stream is there and started: `destroy`
/// waits for this queue before it stops one.
fn ask(context: ?*anyopaque) callconv(.c) void {
    // the context dispatch_async_f was handed in `hurry`: the Stream
    const stream: *Stream = @ptrCast(@alignCast(context.?));
    // The last event id it has queued, which decides nothing: see
    // `awaitPartners`.
    _ = stream.core_services.FSEventStreamFlushAsync(stream.ref);
    stream.asked.store(.idle, .monotonic);
}

/// What ended a wait on the arrival wake.
const Arrival = enum {
    /// The delivery thread signaled, which the wait has cleared.
    delivery,
    /// The timeout ran out. A timeout already run out still gets a look.
    quiet,
    /// `wakeup` was set.
    woken,
};

fn arrival(f: *FsEvents, io: Io, wakeup: *reactor.Wake, until: Io.Timeout, protection: Io.CancelProtection) contract.PollError!Arrival {
    const member = try timing.ready(io, &.{ .{ .wake = &f.sink.arrival }, .{ .wake = wakeup } }, until, protection) orelse return .quiet;
    if (member == 1) return .woken;
    f.emptyArrival();
    return .delivery;
}

/// Clears the arrival signal; a program's own wait on `fd` ends here too.
fn emptyArrival(f: *FsEvents) void {
    f.sink.arrival.clear();
}

/// Takes everything the delivery thread has left and turns it into
/// events.
fn drain(f: *FsEvents, io: Io, batch: *Batch) contract.PollError!void {
    // A failed drain keeps its bytes. Replaying can repeat bookkeeping,
    // which Watcher.poll covers with its conservative recovery notice.
    errdefer f.budget.reread(void, everyDirectory, io, {});
    var overflowed = f.staging_overflowed;
    var deliveries: usize = 0;
    var dropped: usize = 0;
    if (f.staging.items.len == 0 and !f.staging_overflowed) {
        // Nothing has left the sink when this fails, including its loss
        // notice.
        const handed = try f.sink.copyOut(f.gpa, &f.staging, true);
        overflowed = handed.overflowed;
        deliveries = handed.deliveries;
        dropped = handed.dropped;
        f.staging_overflowed = overflowed;
    }
    if (trace.enabled() and (deliveries != 0 or f.staging.items.len != 0)) {
        trace.log("fsevents drain deliveries={d} bytes={d} dropped={d} overflowed={}", .{
            deliveries, f.staging.items.len, dropped, overflowed,
        });
    }
    if (overflowed) {
        for (f.streams.values()) |stream| {
            // A delivery that did not fit may have carried the sentinel,
            // and a stream waiting for one that was dropped would catch
            // up for ever: with the baseline of its checkpoint, which only
            // the sentinel lets go of.
            if (stream.replayed == null) stream.replayed = .now(io, .awake);
            if (stream.before) |*before| before.deinit(f.gpa);
            stream.before = null;
            try batch.push(f.gpa, io, stream.id, stream.root, .overflow, stream.rootTarget());
        }
    }

    var delivered: std.ArrayList(Record) = .empty;
    defer delivered.deinit(f.gpa);
    var halves: usize = 0;
    var it = records.iterate(f.staging.items);
    // The delivery thread writes a whole record under the lock and the
    // drain copies under the same lock, so a tail this cannot decode is not
    // one either of them wrote. What has been decoded is reported; the rest
    // says nothing that can be acted on.
    while (it.next() catch |err| switch (err) {
        error.TruncatedRecord => null,
    }) |record| {
        trace.log("fsevents record watch={d} event={d} flags=0x{x} path={s}", .{
            record.id.raw(), record.event, record.flags, record.path,
        });
        if (builtin.is_test) f.log.add(record);
        try delivered.append(f.gpa, record);
        if (record.renamed()) halves += 1;
    }

    // Which records a pairing has already spoken for. FSEvents puts
    // both halves of a rename in one delivery but not always next to
    // each other -- the directory they are in can be named between
    // them -- so a partner is looked for anywhere in the delivery and
    // struck off here.
    const used = try f.gpa.alloc(bool, delivered.items.len);
    defer f.gpa.free(used);
    @memset(used, false);

    // What pairing finds at each path, for this delivery and no longer. The
    // paths it asks about are those of renamed records and of the halves held
    // from the drains before.
    var looked: Looked = .empty;
    defer looked.deinit(f.gpa);
    for (f.streams.values()) |stream| halves += @intFromBool(stream.pairing.held != null);
    try looked.ensureTotalCapacity(f.gpa, halves);
    const asking: Asking = .{ .f = f, .io = io, .looked = &looked };

    // The halves held from the drains before look for their partners here.
    var pairable: Pairable = .{ .records = delivered.items, .used = used };
    defer if (pairable.halves) |*made| made.deinit(f.gpa);
    try f.rejoin(io, batch, &pairable, asking);
    // What is held may have had its partner in what was dropped, and the walk
    // that follows tells both names as it finds them.
    if (overflowed) try f.resolveHeld(io, batch);

    // Where the system said it lost track, and of which watch. The paths
    // are slices of `staging`, which lives until the next drain.
    var losses: std.ArrayList(Loss) = .empty;
    defer losses.deinit(f.gpa);

    for (delivered.items, 0..) |_, i| {
        if (used[i]) continue;
        try f.tellBefore(io, batch, delivered.items[i]);
        try f.report(io, batch, &pairable, i, &losses, asking);
    }
    for (delivered.items) |record| {
        if (f.streams.get(record.id)) |stream| stream.cursor = @max(stream.cursor, record.event);
    }

    // What was lost is in no count, so the counts it touched are read
    // again from disk -- see `Budget.reread`. Once the delivery is done
    // and not where the loss was said: the records after that are
    // changes made since, and a re-read made before them would take them
    // in and then count them again from their records.
    if (overflowed) {
        // A delivery that did not fit was every watch's.
        f.budget.reread(void, everyDirectory, io, {});
    } else if (losses.items.len != 0) {
        f.budget.reread(Losses, Losses.stale, io, .{ .f = f, .items = losses.items });
    }
    // Nor is it in what the watches know. Here for the same reason, and once
    // for all this delivery lost.
    if (overflowed) {
        for (f.streams.values()) |stream| try f.rewalk(io, stream, stream.root);
    } else for (losses.items) |loss| try f.rewalk(io, loss.stream, loss.at);
    // Mount records belong to the old stream, as do loss pointers above.
    // Replace it only after the delivery and budget rereads finish.
    try f.reportVolumes(io, batch, delivered.items);
    f.staging.clearRetainingCapacity();
    f.staging_overflowed = false;
    try f.lookAtMounts(io, batch);
}

/// Tells the volumes a delivery says came or went below a watch's root. What a
/// volume brought or took has no records, so either is a loss. Only a stream of
/// the whole host has such records; one at the root or above it is the root's
/// own, which `lookAtMounts` tells for every stream.
fn reportVolumes(f: *FsEvents, io: Io, batch: *Batch, delivered: []const Record) contract.PollError!void {
    for (delivered) |record| {
        if (record.flags & (flag.mount | flag.unmount) == 0) continue;
        const stream = f.streams.get(record.id) orelse continue;
        if (stream.scope != .tree or !stream.wants(record.path) or path_cmp.eql(record.path, stream.root)) continue;
        try batch.push(f.gpa, io, record.id, stream.root, .overflow, stream.rootTarget());
        if (stream.persistent and record.flags & flag.mount != 0) {
            _ = try f.crossMount(io, record.id, record.path, batch);
        } else try f.rewalk(io, stream, record.path);
    }
}

/// Tells each watch what the volumes that came and went since the last look are
/// to it. A stream on one device has no record of either.
///
/// A watch whose own volume went, or whose path another one was mounted over,
/// is over: what it watched is not at its path, and `removed` says so once,
/// here or where the system said it first (`flag.root_changed`). One with a
/// mount below it that its stream does not see is told `overflow`, and takes a
/// stream that does. Any other mount is nothing to a watch.
fn lookAtMounts(f: *FsEvents, io: Io, batch: *Batch) contract.PollError!void {
    if (!f.mounts.take()) return;
    errdefer f.mounts.giveBack();
    try f.mounts.refresh(f.gpa);
    const mounts, const now = try f.mounts.copy(f.gpa);
    defer f.gpa.free(mounts);
    // From the last, whose place one that ends gives to a watch already told.
    var i = f.streams.count();
    while (i > 0) {
        i -= 1;
        const stream = f.streams.values()[i];
        if (Mounts.covers(mounts, stream.mounts_seen, stream.volume.device, stream.root)) {
            const told = if (stream.scope == .file)
                !f.known.contains(.{ .id = stream.id, .path = stream.root })
            else
                stream.told_gone;
            trace.log("fsevents volume gone from root={s}", .{stream.root});
            if (!told) try batch.push(f.gpa, io, stream.id, stream.root, .removed, stream.rootTarget());
            f.remove(io, stream.id);
            continue;
        }
        try f.lookBelow(io, batch, stream, mounts);
        f.streams.values()[i].mounts_seen = now;
    }
    f.mounts.settle(f.gpa, now);
}

/// Tells `stream`'s watch of what was mounted and unmounted below its root,
/// where it goes that far. A stream of the whole host has a record of each.
fn lookBelow(f: *FsEvents, io: Io, batch: *Batch, stream: *const Stream, mounts: []const Mounts.Mount) contract.PollError!void {
    if (stream.scope != .tree or !stream.persistent) return;
    for (mounts) |mount| {
        if (!path_cmp.within(stream.root, mount.path) or path_cmp.eql(stream.root, mount.path)) continue;
        const known = mount.came <= stream.mounts_seen;
        if (if (mount.gone) |gone| !known or gone <= stream.mounts_seen else known) continue;
        if (stream.filter.ends(stream.root, mount.path) or try stream.filter.prunes(io, stream.root, mount.path)) continue;
        try batch.push(f.gpa, io, stream.id, stream.root, .overflow, stream.rootTarget());
        if (mount.gone != null) {
            try f.rewalk(io, stream, mount.path);
        } else if (try f.crossMount(io, stream.id, mount.path, batch)) return;
    }
}

/// Has the seeding walk read again what `stream`'s watch knows at `lost` and
/// below it, once records of it are lost. What was known there is let go of:
/// a path gone since would swallow the creation of the next one of its name,
/// and one made since would have its removal taken for that of a path that
/// came and went.
///
/// Nothing the walk finds is told. The caller was told `overflow` and looks
/// for itself, and what changes after that look has a record, which is judged
/// as behind any seeding walk. Until the walk is over there is no checkpoint:
/// `capture`.
///
/// A walk under way takes the place in, from the start where it had listed it,
/// so however many losses there are, a watch has one walk.
fn rewalk(f: *FsEvents, io: Io, stream: *const Stream, lost: []const u8) CompiledFilter.QueryError!void {
    const id = stream.id;
    const at = if (path_cmp.within(lost, stream.root)) stream.root else lost;
    const is_root = path_cmp.eql(at, stream.root);
    if (!is_root and try stream.filter.prunes(io, stream.root, at)) return;
    trace.log("fsevents walk again root={s} at={s}", .{ stream.root, at });
    const late = realNow();
    // Null where it is there and cannot be looked at.
    const meta: ?Initial, const there = if (Io.Dir.cwd().statFile(io, at, .{ .follow_symlinks = false })) |stat|
        .{ .of(stat), true }
    else |err| switch (err) {
        error.FileNotFound, error.NotDir => .{ null, false },
        error.Canceled => return error.Canceled,
        else => .{ null, true },
    };
    const ahead = f.aheadOfWalk(id, at);
    const listed = switch (stream.scope) {
        .tree => !stream.filter.ends(stream.root, at),
        .directory => is_root,
        .file => false,
    };
    // The walk is made before anything is let go of: a failure here has the
    // delivery read again, with what was known still there.
    if (there and listed and !ahead and (if (meta) |read| read.kind == .directory else true)) {
        const held = try f.seeding.getOrPut(f.gpa, id);
        if (!held.found_existing) held.value_ptr.* = .{ .walker = .{} };
        errdefer if (!held.found_existing) {
            var none = f.seeding.pop().?.value;
            none.deinit(f.gpa);
        };
        try held.value_ptr.walker.again(f.gpa, at);
    }
    if (f.seeding.getPtr(id)) |seeding| seeding.late = late;
    f.forgetSubtree(id, at);
    // Ahead of the walk, it is found with the directory it is in.
    if (!there or ahead) return;
    const read = meta orelse return f.rememberObject(id, at, null);
    _ = f.rememberInitial(io, stream, late, at, read, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        // Only a look at the path is refused, and that was taken above.
        else => aegis.assert.never("rememberInitial looks at a path only where it was handed no metadata"),
    };
}

/// One place the system said it lost track, for one watch.
const Loss = struct {
    stream: *const Stream,
    /// The directory to read again, with everything below it.
    at: []const u8,
};

/// The counts a drain's losses leave wrong: in a directory at or below
/// where the loss was said, and resting on the reads of the watch that
/// lost them. See `Budget.restsOn`.
const Losses = struct {
    f: *const FsEvents,
    items: []const Loss,

    fn stale(losses: Losses, dir: []const u8) bool {
        for (losses.items) |loss| {
            if (!path_cmp.within(loss.at, dir)) continue;
            if (Budget.restsOn(losses.f.streams.values(), loss.stream, dir)) return true;
        }
        return false;
    }
};

fn everyDirectory(_: void, _: []const u8) bool {
    return true;
}

/// One delivery's records, which of them a pairing has spoken for, and their
/// halves once one is looked for: most deliveries hold no rename, and one that
/// replays old ones may have nothing to pair.
const Pairable = struct {
    records: []const Record,
    used: []bool,
    halves: ?records.Halves = null,

    fn sorted(p: *Pairable, gpa: Allocator, asking: Asking) (Allocator.Error || Io.Cancelable)!*records.Halves {
        if (p.halves == null) p.halves = try .init(gpa, p.records, p.used, asking);
        return &p.halves.?;
    }
};

/// Joins the half each stream holds to its partner, where this delivery has
/// it. One that has not leaves the half held: the system promises the order of
/// its records, and not that the two halves follow each other, so another
/// change can stand between them and a delivery end after that one.
fn rejoin(f: *FsEvents, io: Io, batch: *Batch, pairable: *Pairable, asking: Asking) contract.PollError!void {
    for (f.streams.values()) |stream| {
        if (stream.pairing.held == null) continue;
        for (pairable.records) |record| {
            if (record.id == stream.id and record.renamed()) break;
        } else continue;
        const halves = try pairable.sorted(f.gpa, asking);
        // What was found at its path goes: a half that stays held may be told,
        // and its path freed, while this delivery is read.
        const taken = try stream.pairing.take(halves, pairable.used, asking) orelse {
            asking.drop(stream.pairing.held.?.path);
            continue;
        };
        errdefer {
            // Looked up: a mount told on the way gives the watch another stream.
            f.streams.get(taken.half.id).?.pairing.held = taken.half;
            pairable.used[taken.partner] = false;
        }
        try f.reportTaken(io, batch, pairable.records, taken, asking);
        asking.drop(taken.half.path);
        f.gpa.free(taken.half.path);
    }
}

/// Tells the half `record`'s stream holds before `record` is, where it is about
/// the held name: a change at it or below it, or a directory above it made,
/// moved or removed. All of that came after the rename, and told in the other
/// order the half would undo it. So it is with a loss, a mount and a root that
/// moved, for which the tree is walked again. Any other record is told in its
/// place, and the half waits on.
fn tellBefore(f: *FsEvents, io: Io, batch: *Batch, record: Record) contract.PollError!void {
    const stream = f.streams.get(record.id) orelse return;
    const half = stream.pairing.held orelse return;
    const walked = lost_track | flag.root_changed | flag.mount | flag.unmount;
    const moves = flag.item_created | flag.item_removed | flag.item_renamed;
    if (record.flags & walked != 0 or path_cmp.within(half.path, record.path) or
        (record.flags & moves != 0 and path_cmp.within(record.path, half.path))) try f.resolveHalf(io, batch, record.id);
}

/// The pairing owns the half until reporting it and its partner succeeds.
fn reportTaken(f: *FsEvents, io: Io, batch: *Batch, delivered: []const Record, taken: records.Pairing.Taken, asking: Asking) contract.PollError!void {
    const stream = f.streams.get(taken.half.id) orelse return f.reportHalf(io, batch, taken.half);

    const partner = delivered[taken.partner];
    const arrived = (try records.arrived(partner, taken.half.record(), asking)) orelse return f.incomplete(io, batch, stream);
    if (arrived) {
        try f.joined(io, batch, stream, partner.path, taken.half.path, partner.target());
    } else {
        try f.joined(io, batch, stream, taken.half.path, partner.path, partner.target());
    }
    try f.recount(io, batch, partner.path, .unchanged, stream);
}

/// What the matching in src/backend/fsevents/records.zig asks the
/// watcher about a path: whether it is inside that watch's scope, whether
/// the file system has it now, which file is and was there, and whether two
/// are one entry's.
///
/// Scope and not the filter: a rename between a name the filter keeps
/// and one it excludes is still one rename, and which half the caller
/// hears about is decided on the pair -- see `joined`. Refusing the
/// excluded half here left the kept one to be read on its flags alone,
/// and a file saved by renaming an excluded temporary over a watched
/// name carries nothing in them that says it changed.
pub const Asking = struct {
    f: *FsEvents,
    /// What the questions of this one delivery go through.
    io: Io,
    /// What they have found so far, so that a path is looked at once however
    /// many halves it is held against. Has room for every path they name:
    /// a question allocates nothing. Null to look each time.
    looked: ?*Looked = null,

    pub fn wanted(a: Asking, id: WatchId, subject: []const u8) bool {
        const stream = a.f.streams.get(id) orelse return false;
        return stream.wants(subject);
    }

    pub fn exists(a: Asking, subject: []const u8) Io.Cancelable!?bool {
        return (try a.find(subject)).exists();
    }

    fn find(a: Asking, subject: []const u8) Io.Cancelable!Found {
        const looked = a.looked orelse return look(a.io, subject);
        if (looked.get(subject)) |found| return found;
        const found = try look(a.io, subject);
        looked.putAssumeCapacity(subject, found);
        return found;
    }

    /// Lets go of what was found at `subject`, whose bytes are about to be
    /// freed.
    fn drop(a: Asking, subject: []const u8) void {
        if (a.looked) |looked| _ = looked.swapRemove(subject);
    }

    pub fn object(a: Asking, subject: []const u8) Io.Cancelable!?Io.File.INode {
        return (try a.find(subject)).inode();
    }

    pub fn was(a: Asking, id: WatchId, subject: []const u8) ?Io.File.INode {
        const known = a.f.known.get(.{ .id = id, .path = subject }) orelse return null;
        return known.inode;
    }

    /// Whether `old` is found only as another spelling of the entry `new`,
    /// which a volume that takes a name in any case allows. What is found at
    /// the two is asked first: only links of one file go further.
    pub fn respells(a: Asking, old: []const u8, new: []const u8) Io.Cancelable!bool {
        const found = (try a.find(old)).inode() orelse return false;
        if (found != ((try a.find(new)).inode() orelse return false)) return false;
        const dir = std.Io.Dir.path.dirname(old) orelse return false;
        if (!path_cmp.eql(dir, std.Io.Dir.path.dirname(new) orelse return false)) return false;
        var name: Volume.EntryName = undefined;
        const entry = Volume.entryName(old, &name) orelse return false;
        if (!std.mem.eql(u8, entry, std.Io.Dir.path.basename(new))) return false;
        return !(name_policy.read(a.io, dir).case_sensitive orelse true);
    }
};

/// Reports one record, pairing it with another of the delivery when it
/// is half of a rename.
fn report(
    f: *FsEvents,
    io: Io,
    batch: *Batch,
    pairable: *Pairable,
    at: usize,
    losses: *std.ArrayList(Loss),
    asking: Asking,
) contract.PollError!void {
    const record = pairable.records[at];
    const stream = f.streams.get(record.id) orelse {
        trace.log("fsevents drop no-stream watch={d} path={s}", .{ record.id.raw(), record.path });
        return;
    };
    // Before the scope check, not after it: the path a loss is reported
    // at is the directory to rescan, which the system coalesces upwards,
    // and for a watch on a file that is the parent directory -- a path
    // the watch does not want an event for and cannot afford to ignore
    // a loss at.
    if (record.flags & lost_track != 0 and stream.concerns(record.path)) {
        trace.log("fsevents push overflow root={s} at={s}", .{ stream.root, record.path });
        try batch.push(f.gpa, io, record.id, stream.root, .overflow, stream.rootTarget());
        try losses.append(f.gpa, .{ .stream = stream, .at = record.path });
    }
    // The marker that the system has finished reading its log back to
    // the captured registration boundary or an explicit checkpoint. Nothing
    // happened to a path, so there is nothing to report; it is swallowed
    // rather than left to look like a change to the watch root. The persisted path baseline, rather than this marker or its
    // arrival time, establishes which missing paths must be reported.
    if (record.flags & flag.history_done != 0) {
        if (stream.replayed == null) stream.replayed = .now(io, .awake);
        if (stream.before) |*before| before.deinit(f.gpa);
        stream.before = null;
        trace.log("fsevents history done root={s}", .{stream.root});
        return;
    }
    // So is a move of the directory a watched file is in, or of one above it:
    // the system says it of the path the stream is on, which is that directory.
    if (stream.scope == .file and record.flags & flag.root_changed != 0 and path_cmp.within(record.path, stream.root))
        return f.lookAtFile(io, batch, stream);
    if (!stream.wants(record.path)) {
        trace.log("fsevents drop out-of-scope root={s} path={s}", .{ stream.root, record.path });
        return;
    }
    // An ignore file changed is a change to the rules, reported or not, and so
    // is another directory at a name. The flags add up, so a name is one that
    // may hold another by now for as long as the system says it was made.
    const moves = flag.item_created | flag.item_removed | flag.item_renamed | flag.root_changed;
    stream.filter.noticeEvent(stream.root, record.path, if (record.flags & moves != 0) .name else .contents);
    // The watched path itself moved or vanished. FSEvents reports both
    // against the root with one flag and does not say which, and
    // `lookout.reportsRootMove` is what a caller switches on: it answers
    // `removed` for this backend, and it answers absolutely, so the
    // shape cannot depend on what the file system happens to hold when
    // the delivery is read. Asking whether the root was there made a
    // root deleted and recreated inside one window a `renamed` -- the
    // one shape this backend says it never gives. It is the rule
    // coalescing already has for every other path: removed and
    // recreated inside one window is `removed`, which means look at this
    // path again.
    if (record.flags & flag.root_changed != 0) {
        trace.log("fsevents push removed root={s}", .{stream.root});
        try batch.push(f.gpa, io, record.id, stream.root, .removed, stream.rootTarget());
        stream.told_gone = true;
        // What was in it went with it, and none of it has a record. The stream
        // is on the name, and goes on with whatever is there next.
        try losses.append(f.gpa, .{ .stream = stream, .at = stream.root });
        return;
    }

    stream.told_gone = false;
    // What was mounted here or unmounted, `drain` tells as the loss it is. To
    // the path itself nothing happened.
    if (record.flags & (flag.mount | flag.unmount) != 0) return;

    const since = try f.sinceSeeded(io, record);
    switch (since) {
        .unchanged => return,
        .unanswered => return f.incomplete(io, batch, stream),
        .changed, .gone => {},
    }

    // A rename is paired before the filter is asked, because the filter
    // is about the two names and the pair is one change: see `joined`.
    if (record.renamed()) return f.pairOrHold(io, batch, pairable, at, stream, asking);

    // The kernel walked the tree whatever the filter says; what the
    // filter can still do is keep the event from the caller.
    if (try stream.filter.excludesKnown(io, stream.filter.policy, stream.root, record.path, if (record.isFile()) .file else .unknown)) {
        trace.log("fsevents drop filtered path={s}", .{record.path});
        // The flags add up, so which change this is they do not say; what
        // the name was or is, they do, and a file's leads nowhere.
        if (record.flags & (flag.item_is_symlink | flag.item_is_dir) != 0)
            try batch.leaveOut(f.gpa, io, record.id, record.path, .renamed);
        return;
    }

    try f.reportLooked(io, batch, record, stream, since == .gone);
}

/// Reports one half of a rename: with its partner when the delivery has it,
/// and held for the next delivery when not.
fn pairOrHold(
    f: *FsEvents,
    io: Io,
    batch: *Batch,
    pairable: *Pairable,
    at: usize,
    stream: *Stream,
    asking: Asking,
) contract.PollError!void {
    const record = pairable.records[at];
    const halves = try pairable.sorted(f.gpa, asking);
    if (try halves.partnerOf(record, at + 1, asking)) |partner_at| {
        pairable.used[partner_at] = true;
        const partner = pairable.records[partner_at];
        const arrived = (try records.arrived(partner, record, asking)) orelse return f.incomplete(io, batch, stream);
        if (arrived) {
            try f.joined(io, batch, stream, partner.path, record.path, partner.target());
        } else {
            try f.joined(io, batch, stream, record.path, partner.path, record.target());
        }
        try f.recount(io, batch, record.path, .unchanged, stream);
        try f.recount(io, batch, partner.path, .unchanged, stream);
        return;
    }
    // No partner in this delivery. On a name the filter excludes,
    // the half says nothing the caller asked about: were its partner
    // in the next delivery, that half would be read alone as the
    // rename in or out it would have been paired into. It is not
    // held, where it would push out a half that is worth waiting on.
    if (try stream.filter.excludes(io, stream.root, record.path)) {
        trace.log("fsevents drop filtered unpaired path={s}", .{record.path});
        return batch.leaveOut(f.gpa, io, record.id, record.path, .renamed);
    }
    // It may be in the next one, so the decision waits: calling it
    // now would turn one `renamed` into a removal and a creation on
    // a backend that pairs them.
    try f.hold(io, batch, record);
}

/// Says what became of a watched file whose directory was moved, or came to be
/// where one was moved from. Of the file there is no record, so its path is
/// looked at: nothing there, or another file, is `removed`, as for any watched
/// path that moves (`lookout.reportsRootMove`).
fn lookAtFile(f: *FsEvents, io: Io, batch: *Batch, stream: *const Stream) contract.PollError!void {
    const was = f.known.getPtr(.{ .id = stream.id, .path = stream.root });
    switch (try look(io, stream.root)) {
        .unknown => try f.incomplete(io, batch, stream),
        .absent => if (was != null) {
            trace.log("fsevents push removed root={s}", .{stream.root});
            try batch.push(f.gpa, io, stream.id, stream.root, .removed, .file);
            f.forget(stream.id, stream.root);
        },
        .object => |now| if (was) |known| {
            if (known.inode == now) return;
            const other = known.inode != null;
            if (other) try batch.push(f.gpa, io, stream.id, stream.root, .removed, .file);
            known.* = .{ .inode = now };
        } else {
            trace.log("fsevents push created root={s}", .{stream.root});
            try batch.push(f.gpa, io, stream.id, stream.root, .created, .file);
            try f.remember(stream.id, stream.root);
            try f.identify(io, stream.id, stream.root);
        },
    }
}

/// `reportLooked`, of a path nobody has looked at yet.
fn reportPlain(f: *FsEvents, io: Io, batch: *Batch, record: Record, stream: *const Stream) contract.PollError!void {
    return f.reportLooked(io, batch, record, stream, false);
}

/// Reports a record that is not half of a rename, by resolving the
/// accumulated flags against the file system. `absent` says that a look
/// already made for this record found nothing at its path.
///
/// The flags are not a sequence of things that happened. FSEvents keeps
/// them per path and does not clear them, so a file created an hour ago
/// and written now still arrives with `ItemCreated` set alongside
/// `ItemModified`. What resolves them is the file: whether it is there,
/// and whether lookout has seen it before.
fn reportLooked(
    f: *FsEvents,
    io: Io,
    batch: *Batch,
    record: Record,
    stream: *const Stream,
    absent: bool,
) contract.PollError!void {
    const seen, const gone = switch (try f.priorOf(record, stream)) {
        .known => .{ true, false },
        .unknown => .{ false, false },
        .gone => .{ true, true },
        .replayed => {
            trace.log("fsevents drop ahead-untouched path={s}", .{record.path});
            return;
        },
        .unanswered => return f.incomplete(io, batch, stream),
    };
    // A known path with no removal or rename flag, and a newly-created
    // path with neither, are present as far as this record can say. A
    // later removal races any `stat` made here in exactly the same way
    // and will carry its own record. Save the filesystem query for the
    // ambiguous cases: accumulated removal flags and an unknown path
    // whose flags do not say it was created.
    const there = if (gone)
        false
    else if (needsExistenceCheck(record.flags, seen))
        !absent and ((try pathExists(io, record.path)) orelse return f.incomplete(io, batch, stream))
    else
        true;

    if (!there) {
        // Gone. Whatever the flags remember about it, the fact now is
        // that the path is not there. A path lookout never knew about came
        // and went between two polls, and the tree is as it was.
        if (seen) {
            trace.log("fsevents push removed path={s}", .{record.path});
            try batch.push(f.gpa, io, record.id, record.path, .removed, record.target());
            f.forget(record.id, record.path);
            if (record.target() == .directory) {
                f.forgetSubtree(record.id, record.path);
                f.budget.forget(record.path);
            }
            try f.recount(io, batch, record.path, .vanished, stream);
        } else {
            trace.log("fsevents drop gone-unknown path={s}", .{record.path});
        }
        return;
    }
    if (!seen) {
        trace.log("fsevents push created path={s}", .{record.path});
        try batch.push(f.gpa, io, record.id, record.path, .created, record.target());
        try f.remember(record.id, record.path);
        try f.identify(io, record.id, record.path);
        // A directory can arrive with a tree already inside it -- an
        // archive unpacked, or a rename this backend could not pair --
        // and what is inside it is as new to lookout as the directory
        // is. The backends that recurse themselves walk it here; this
        // one has to as well, or the first write to a file inside would
        // be the first lookout had heard of the path and would be
        // reported as its creation.
        if (record.target() == .directory and stream.scope == .tree) {
            try f.adopt(io, batch, record.id, record.path, stream);
        }
        try f.recount(io, batch, record.path, .appeared, stream);
        return;
    }
    const another = if (record.flags & (flag.item_removed | flag.item_renamed) != 0)
        try f.replaced(io, record.id, record.path)
    else
        false;
    // Both flags on a path that still exists and was already known mean
    // that the old entry left and another now occupies its name. Removal
    // wins inside a coalescing window so the caller knows to read it anew.
    // A removal alone on a name that is there again means the same: the
    // system recorded the removal before the name was taken again, and
    // the creation, in a later delivery, says nothing a known path does
    // not already say -- a symbolic link replaced in two steps carries
    // no content or metadata flag, and was otherwise not reported at all.
    //
    // So does a rename where the name leads to another directory than it did,
    // or leads into one or out of one where it did not: two swapped, or one
    // moved over another, which has to be empty. What is below the name is not
    // what was. Where nothing says which directory was there, it is told: the
    // half of a rename at a name that is taken is of one that arrived.
    const directory = record.target() == .directory or
        (another != false and try f.leadsInto(io, record.id, record.path));
    if (wasReplaced(record.flags) or record.flags & flag.item_removed != 0 or (directory and another != false)) {
        trace.log("fsevents push replaced-as-removed path={s}", .{record.path});
        try batch.push(f.gpa, io, record.id, record.path, .removed, record.target());
        if (directory) {
            f.budget.forget(record.path);
            try f.refreshKnown(io, batch, record.id, record.path, stream);
        }
        try f.recount(io, batch, record.path, .unchanged, stream);
        return;
    }
    try f.reportKnown(io, batch, record, another == true);
}

/// Reports what a record says of a path that was known and is still there.
/// `another` says that the file there is not the one last seen.
fn reportKnown(f: *FsEvents, io: Io, batch: *Batch, record: Record, another: bool) contract.PollError!void {
    // Contents and metadata, but not a directory's. A directory's own
    // times move whenever anything inside it moves, so reporting them
    // would make every ancestor of a change produce an event of its own
    // -- which no other backend does and a caller cannot use. It matters
    // more here than anywhere: FSEvents keeps these flags per path and
    // never clears them, so the first delivery naming a directory
    // carries whatever was last done to it, however long ago.
    if (record.target() != .directory) {
        if (record.flags & flag.item_modified != 0) {
            trace.log("fsevents push modified path={s}", .{record.path});
            try batch.push(f.gpa, io, record.id, record.path, .modified, .file);
        } else if (record.flags & (flag.item_inode_meta_mod |
            flag.item_change_owner |
            flag.item_xattr_mod |
            flag.item_finder_info_mod) != 0)
        {
            trace.log("fsevents push attributes path={s}", .{record.path});
            try batch.push(f.gpa, io, record.id, record.path, .attributes, .file);
        } else if (record.renamed() and
            (another or record.flags & (flag.item_created | flag.item_removed) == 0))
        {
            // A rename half alone, on a name that was there and still
            // is, and nothing else said about it, or another file there
            // than the one last seen: something was renamed over the file
            // from a name this watch does not see -- outside it, or
            // excluded by its filter -- or from one remade since it was
            // last seen. The file is a new one, and `inotify` and Windows
            // say `created` for the same move.
            trace.log("fsevents push created renamed-over path={s}", .{record.path});
            try batch.push(f.gpa, io, record.id, record.path, .created, .file);
        } else {
            trace.log("fsevents drop known-no-change path={s}", .{record.path});
        }
    } else {
        trace.log("fsevents drop dir-metadata path={s}", .{record.path});
    }
}

/// What lookout knew of a record's path before the record.
const Prior = enum {
    known,
    unknown,
    /// Not there now, and there before as far as anything says.
    gone,
    /// There before and untouched since its stream started: the record
    /// says nothing new.
    replayed,
    /// The file system would not say.
    unanswered,
};

fn priorOf(f: *FsEvents, record: Record, stream: *const Stream) Allocator.Error!Prior {
    // While the log is read back after a resume, a path is new if the
    // checkpoint's baseline did not hold it, whatever the walk that seeded
    // the stream found since, and until the log has said so once.
    const recalled = if (stream.before) |before| before.contains(record.path) else true;
    if (f.known.getPtr(.{ .id = record.id, .path = record.path })) |known|
        return if (recalled or known.told) .known else .unknown;
    if (!recalled) return .unknown;
    // A path the seeding walk has not reached is not known yet whether it
    // was there before the watch or not, and the file says.
    if (!f.aheadOfWalk(record.id, record.path)) return .unknown;
    return switch (judgeAhead(f.gpa, stream, f.seeding.getPtr(record.id).?.late, record.path)) {
        .created, .perhaps => .unknown,
        .existed => {
            try f.remember(record.id, record.path);
            return .known;
        },
        .gone => .gone,
        .untouched => .replayed,
        .unknown => .unanswered,
    };
}

/// Whether the seeding walk of watch `id` has yet to list the folder
/// `subject` is in.
fn aheadOfWalk(f: *const FsEvents, id: WatchId, subject: []const u8) bool {
    const seeding = f.seeding.getPtr(id) orelse return false;
    return seeding.walker.ahead(subject);
}

/// What a path ahead of the seeding walk was, read from its own times
/// against the moment its stream started, since nothing remembered says.
const Ahead = enum {
    /// Made since the stream started, and since the walk was asked for: its
    /// creation.
    created,
    /// Made since the stream started and untouched since the walk was asked
    /// for (`Seeding.late`). Its creation was told or dropped by the filter of
    /// the day, or it was made elsewhere and moved here, or the record of it
    /// is still to come, and nothing says which. The walk remembers it as
    /// there, which a removal or a write is then told against, and a record
    /// that finds it as the walk did is taken for its creation.
    perhaps,
    /// There before, and changed since: a change to a known path.
    existed,
    /// There before and untouched since: the record is history the
    /// stream replayed from before it started.
    untouched,
    /// Not there now. Whether it was before is not known, so it is
    /// reported as a removal, which asks no more of a caller than to
    /// look again.
    gone,
    /// The file system would not say.
    unknown,
};

/// A file born a stamp's slack before its stream started or later reads as
/// made since, and one whose status changed within that slack as changed:
/// on a volume with coarse stamps, the doubt goes to reporting it.
fn judgeAhead(gpa: Allocator, stream: *const Stream, late: ?stamp.Stamp, subject: []const u8) Ahead {
    const name = gpa.dupeSentinel(u8, subject, 0) catch return .unknown;
    defer gpa.free(name);
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, name, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) {
        return switch (std.c.errno(-1)) {
            .NOENT, .NOTDIR => .gone,
            else => .unknown,
        };
    }
    const since = stream.since();
    const born = stampOf(st.birthtime());
    if (born.compare(since) != .lt) {
        const from = late orelse return .created;
        if (born.compare(from) != .lt) return .created;
        return if (stampOf(st.ctime()).compare(from) != .lt) .existed else .perhaps;
    }
    if (stampOf(st.ctime()).compare(since) != .lt) return .existed;
    return .untouched;
}

fn stampOf(t: std.c.timespec) stamp.Stamp {
    return stamp.ofTimespec(t.sec, t.nsec);
}

fn needsExistenceCheck(flags: u32, seen: bool) bool {
    // A rename half says the name was left or arrived at and not which,
    // and one that reaches here had no partner to say it: renamed out
    // of the watch leaves the flags of the file that was there, with no
    // removal among them.
    if (flags & (flag.item_removed | flag.item_renamed) != 0) return true;
    return !seen and flags & flag.item_created == 0;
}

fn wasReplaced(flags: u32) bool {
    return flags & (flag.item_removed | flag.item_created) ==
        (flag.item_removed | flag.item_created);
}

/// Reports everything inside a directory that has just appeared, and
/// remembers it. What could not be looked at there is a loss of this
/// watch's, `passOver`, and no failure of the delivery.
fn adopt(
    f: *FsEvents,
    io: Io,
    batch: *Batch,
    id: WatchId,
    root: []const u8,
    stream: *const Stream,
) contract.PollError!void {
    if (stream.filter.ends(stream.root, root)) return;
    try f.budget.begin(root);
    defer f.budget.end();
    const Adopting = struct {
        f: *FsEvents,
        io: Io,
        batch: *Batch,
        id: WatchId,
        stream: *const Stream,

        const Self = @This();

        fn visit(a: *Self, entry: walk.Entry) walk.Ended!walk.Step {
            try a.f.budget.found(entry.dir, entry.name);
            if (try a.stream.filter.prunes(a.io, a.stream.root, entry.path)) return .over;
            // Counted again from this walk only where the walk goes in.
            const next: walk.Step = if (a.stream.filter.ends(a.stream.root, entry.path)) .over else .into;
            if (entry.kind == .directory and next == .into) try a.f.budget.begin(entry.path);
            if (a.f.known.contains(.{ .id = a.id, .path = entry.path })) return next;
            if (!try a.stream.filter.excludesKnown(a.io, a.stream.filter.policy, a.stream.root, entry.path, .of(entry.kind))) {
                try a.batch.push(a.f.gpa, a.io, a.id, entry.path, .created, .of(entry.kind));
            }
            const known = (try a.f.rememberNew(a.id, entry.path)).?;
            known.* = .{ .inode = if (entry.meta) |read| read.inode else null, .told = true };
            return next;
        }

        fn hole(a: *Self, dir: []const u8, refused: walk.Refused) walk.Ended!void {
            try a.f.passOver(a.io, a.batch, a.stream, dir, refused);
        }
    };
    var adopting: Adopting = .{ .f = f, .io = io, .batch = batch, .id = id, .stream = stream };
    try walk.treeWithHoles(*Adopting, true, Adopting.visit, Adopting.hole, f.gpa, io, root, &adopting);
}

/// Goes on without `dir`, a directory in a tree that arrived and that could
/// not be listed. One that is not ours to read has nothing in it to know. Any
/// other is a loss of the watch's, and one refused only for the moment is
/// left to the seeding walk, which `retry` has list it.
fn passOver(f: *FsEvents, io: Io, batch: *Batch, stream: *const Stream, dir: []const u8, refused: walk.Refused) walk.Ended!void {
    switch (refused) {
        error.AccessDenied, error.PermissionDenied => return,
        else => {},
    }
    trace.log("fsevents passed over {s} err={s}", .{ dir, @errorName(refused) });
    f.budget.partial(dir);
    try f.incomplete(io, batch, stream);
    if (refusal.lasts(refused)) return;
    const held = try f.seeding.getOrPut(f.gpa, stream.id);
    if (!held.found_existing) held.value_ptr.* = .{ .walker = .{} };
    const seeding = held.value_ptr;
    seeding.late = realNow();
    seeding.told = true;
    seeding.owes = true;
    try seeding.walker.addPostponed(f.gpa, dir);
}

/// Reports one rename, whose two names are both in the watch's scope,
/// and keeps what lookout remembers in step with it.
///
/// The filter is applied to the pair, and a name it excludes is treated
/// exactly as a name outside the watch: both names kept is `renamed`;
/// only the new one kept is `created` there, as a rename in from outside
/// would be; only the old one kept is `removed` there, as a rename out
/// would be; neither is nothing.
///
/// For a rename that stays a rename, everything remembered under the
/// old name is moved to the new one, which is what a byte-for-byte
/// record of a tree gets wrong after a directory is renamed: every path
/// under the old name is still remembered under it, so the first write
/// inside the new name is a path lookout has never seen and is reported
/// as a creation.
fn joined(
    f: *FsEvents,
    io: Io,
    batch: *Batch,
    stream: *const Stream,
    to: []const u8,
    from: []const u8,
    target: Target,
) contract.PollError!void {
    const id = stream.id;
    stream.filter.noticeEvent(stream.root, to, .name);
    stream.filter.noticeEvent(stream.root, from, .name);
    const keeps_to = !try stream.filter.excludes(io, stream.root, to);
    const keeps_from = !try stream.filter.excludes(io, stream.root, from);
    if (!keeps_to) try batch.leaveOut(f.gpa, io, id, to, .created);
    if (!keeps_from) try batch.leaveOut(f.gpa, io, id, from, .removed);
    f.budget.forget(from);
    if (keeps_to and keeps_from) {
        trace.log("fsevents push renamed path={s} from={s}", .{ to, from });
        try batch.pushRename(f.gpa, io, id, to, from, target);
        try f.rekey(id, from, to);
        // A name the seeding walk had not reached is known from here on
        // all the same, and what it was still to list under the old name
        // it lists under the new one -- or, the old name's folder not
        // listed yet, it lists the folder where it now is.
        try f.remember(id, to);
        try f.identify(io, id, to);
        if (f.seeding.getPtr(id)) |seeding| {
            try seeding.walker.rename(f.gpa, from, to);
            if (target == .directory and stream.scope == .tree) try seeding.walker.add(f.gpa, to);
        } else if (target == .directory and stream.scope == .tree and stream.filter.max_depth != null) {
            // Moved nearer the root, it brings in what was too far down to be
            // known. Before the tree has been walked nothing says what was.
            try f.adopt(io, batch, id, to, stream);
        }
        return;
    }
    // Whatever was remembered under the old name was remembered under a
    // name the caller never heard about, or is about to hear is gone.
    f.forget(id, from);
    if (target == .directory) f.forgetSubtree(id, from);
    if (keeps_to) {
        trace.log("fsevents push created renamed-in path={s} from={s}", .{ to, from });
        try batch.push(f.gpa, io, id, to, .created, target);
        try f.remember(id, to);
        try f.identify(io, id, to);
        // As for any directory that arrives with a tree in it: what is
        // inside is as new to the caller as the directory is.
        if (target == .directory and stream.scope == .tree) try f.adopt(io, batch, id, to, stream);
    } else if (keeps_from) {
        trace.log("fsevents push removed renamed-out path={s} to={s}", .{ from, to });
        try batch.push(f.gpa, io, id, from, .removed, target);
    } else {
        trace.log("fsevents drop filtered renamed path={s} from={s}", .{ to, from });
    }
}

/// Holds an unpaired rename until its partner comes or the wait for it is over.
///
/// A stream has one place, and a second half without a partner takes it from
/// the first. That one is told alone then, `removed` or `created`, and its
/// partner, should it come yet, as the other of the two: the reader ends up
/// with what is there, and does not hear that it is one entry.
fn hold(f: *FsEvents, io: Io, batch: *Batch, record: Record) contract.PollError!void {
    // Copied first: the buffer the record points into is emptied before
    // the next delivery is read, and a dupe that fails must leave what
    // is already held where it was.
    const owned = try f.gpa.dupe(u8, record.path);
    errdefer f.gpa.free(owned);
    try f.resolveHalf(io, batch, record.id);
    trace.log("fsevents hold renamed path={s}", .{record.path});
    f.halves_held += 1;
    f.streams.get(record.id).?.pairing.held = .{
        .id = record.id,
        .path = owned,
        .flags = record.flags,
        .event = record.event,
    };
}

/// Gives up on the halves that never found their partners, at the end of the
/// whole wait rather than at the end of one delivery.
fn resolveHeld(f: *FsEvents, io: Io, batch: *Batch) contract.PollError!void {
    for (f.streams.keys()) |id| try f.resolveHalf(io, batch, id);
}

fn resolveHalf(f: *FsEvents, io: Io, batch: *Batch, id: WatchId) contract.PollError!void {
    const half = f.streams.get(id).?.pairing.held orelse return;
    try f.reportHalf(io, batch, half);
    // Looked up again: a mount told on the way gives the watch another stream,
    // which takes the half over.
    f.streams.get(id).?.pairing.held = null;
    f.gpa.free(half.path);
}

/// Reports a half that never found its partner: the path was renamed
/// out of the watch, or renamed and then deleted, and what is left is
/// the removal or the creation the other backends would give. A half on
/// a name the filter excludes is never held -- see `pairOrHold`.
fn reportHalf(f: *FsEvents, io: Io, batch: *Batch, half: records.Half) contract.PollError!void {
    const stream = f.streams.get(half.id) orelse return;
    trace.log("fsevents unpaired renamed path={s}", .{half.path});
    try f.reportPlain(io, batch, half.record(), stream);
}

/// Records that a path exists, as the caller is told or knows.
fn remember(f: *FsEvents, id: WatchId, subject: []const u8) Allocator.Error!void {
    const known = try f.rememberNew(id, subject) orelse f.known.getPtr(.{ .id = id, .path = subject }).?;
    known.told = true;
}

/// `remember`, with which object a walk read at the path.
fn rememberObject(f: *FsEvents, id: WatchId, subject: []const u8, meta: ?Initial) Allocator.Error!void {
    const known = try f.rememberNew(id, subject) orelse return;
    known.inode = if (meta) |read| read.inode else null;
}

/// Reads which object is at a known path now. Unknown where it cannot be
/// read: gone again, or not ours to look at.
fn identify(f: *FsEvents, io: Io, id: WatchId, subject: []const u8) Io.Cancelable!void {
    const known = f.known.getPtr(.{ .id = id, .path = subject }) orelse return;
    known.inode = try inodeAt(io, subject);
}

/// `identify`, and whether another object than the one last seen there is
/// at the path now. Null where either is not known.
fn replaced(f: *FsEvents, io: Io, id: WatchId, subject: []const u8) Io.Cancelable!?bool {
    const known = f.known.getPtr(.{ .id = id, .path = subject }) orelse return null;
    const last = known.inode;
    try f.identify(io, id, subject);
    const now = known.inode orelse return null;
    return now != (last orelse return null);
}

/// Whether a directory is at `subject` now, or something is known below it.
fn leadsInto(f: *FsEvents, io: Io, id: WatchId, subject: []const u8) Io.Cancelable!bool {
    var below = f.knownBelow(id, subject);
    while (below.next()) |node| if (!path_cmp.eql(node.path, subject)) return true;
    const stat = Io.Dir.cwd().statFile(io, subject, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        // Gone again, which has a record of its own, or not to be looked at.
        else => false,
    };
    return stat.kind == .directory;
}

/// Records a path not yet known and returns its slot, in one lookup:
/// seeding does this once per entry of the tree. Null if already known.
fn rememberNew(f: *FsEvents, id: WatchId, subject: []const u8) Allocator.Error!?*Known {
    const entry = try f.known.getOrPut(f.gpa, .{ .id = id, .path = subject });
    if (entry.found_existing) return null;
    // The new entry is the last one, still keyed by the borrowed name.
    errdefer _ = f.known.pop();
    const node = try f.paths.prepare(id, subject);
    errdefer f.paths.discard(node);
    try f.place(node);
    f.paths.publish(node);
    entry.key_ptr.path = node.path;
    entry.key_ptr.history = node;
    entry.value_ptr.* = .{};
    return entry.value_ptr;
}

/// Seeding on an ordinary add is a baseline, not a change to report.
/// `listed` is the metadata the walk read with the name, if it could.
///
/// The walk runs behind the stream, so what it finds may already carry a
/// change made since the stream started, whose record is on its way: an
/// entry the walk reads as changed since then is left to that record,
/// unknown if it was made since (its record says `created`) and known with
/// nothing to compare if it was there before (its record says what
/// changed). The root is the watch's own, there when `add` was asked.
///
/// `late` is the walk's, `Seeding.late`. A resumed stream's records say what
/// the log holds, so nothing is compared with a walk until the log has been
/// read back.
///
/// `telling` says that the walk tells what it finds. An entry made since the
/// stream started is then remembered as well, with nothing to compare, since
/// its going has to be told: its record says at most that it was written.
/// Answers whether the entry is remembered, and so there to be told.
fn rememberInitial(f: *FsEvents, io: Io, stream: *const Stream, late: ?stamp.Stamp, subject: []const u8, listed: ?Initial, telling: bool) !bool {
    if (stream.resumed and (late == null or stream.before != null)) {
        try f.rememberObject(stream.id, subject, listed);
        return true;
    }
    const meta: Initial = listed orelse if (Io.Dir.cwd().statFile(io, subject, .{ .follow_symlinks = false })) |stat|
        .of(stat)
    else |err| switch (err) {
        // Gone already: nothing to remember.
        error.FileNotFound, error.NotDir => return false,
        // There, and never to be compared with: it is known by its name.
        else => if (refusal.lasts(err)) {
            try f.rememberObject(stream.id, subject, null);
            return true;
        } else return err,
    };
    const is_root = path_cmp.eql(subject, stream.root);
    var perhaps = false;
    if (!is_root and meta.ctime.compare(stream.since()) != .lt) switch (judgeAhead(f.gpa, stream, late, subject)) {
        .gone => return false,
        .created => {
            if (telling) try f.rememberObject(stream.id, subject, meta);
            return telling;
        },
        .existed, .untouched, .unknown => {
            try f.rememberObject(stream.id, subject, meta);
            return true;
        },
        .perhaps => perhaps = true,
    };
    const known = try f.rememberNew(stream.id, subject) orelse return true;
    known.* = .{ .initial = meta, .inode = meta.inode, .perhaps = perhaps };
    return true;
}

/// Old replay flags on an unchanged seeded path say nothing new. A missing
/// path or changed inode, contents or metadata still goes through reporting.
/// `unanswered` when the path cannot be looked at; a cancel is the caller's,
/// not an answer about the path.
fn sinceSeeded(f: *FsEvents, io: Io, record: Record) Io.Cancelable!SinceSeeded {
    const entry = f.known.getPtr(.{ .id = record.id, .path = record.path }) orelse return .changed;
    const initial = entry.initial orelse return .changed;
    const stat = Io.Dir.cwd().statFile(io, record.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            entry.initial = null;
            return .gone;
        },
        error.Canceled => return error.Canceled,
        else => return .unanswered,
    };
    if (std.meta.eql(initial, Initial.of(stat))) {
        if (!entry.perhaps) return .unchanged;
        // Its creation, and reported as that of any path not known yet.
        f.forget(record.id, record.path);
        return .changed;
    }
    entry.initial = null;
    return .changed;
}

/// `changed` too of a path that was not looked at, one the walk that began
/// the watch did not see or that has changed since, and of one whose creation
/// may not have been told (`Ahead.perhaps`).
const SinceSeeded = enum { unchanged, changed, gone, unanswered };

/// Records that a path does not.
fn forget(f: *FsEvents, id: WatchId, subject: []const u8) void {
    if (f.known.fetchSwapRemove(.{ .id = id, .path = subject })) |entry| f.retire(entry.key.history.?);
}

/// Forgets everything remembered at `root` and under it, a subtree that has
/// gone.
fn forgetSubtree(f: *FsEvents, id: WatchId, root: []const u8) void {
    var below = f.knownBelow(id, root);
    while (below.next()) |node| f.forget(id, node.path);
}

/// Puts a path about to be known among those of its directory. On failure
/// it is not there. A path with nothing above it is in none.
fn place(f: *FsEvents, node: *CheckpointPaths.Node) Allocator.Error!void {
    const dir = path_cmp.above(node.path) orelse return;
    const folder = f.folders.get(dir) orelse try f.folders.put(f.gpa, dir, .{});
    folder.value.?.paths.append(&node.sibling);
}

/// Takes a placed path out from among those of its directory.
fn displace(f: *FsEvents, node: *CheckpointPaths.Node) void {
    const dir = path_cmp.above(node.path) orelse return;
    const folder = f.folders.get(dir).?;
    folder.value.?.paths.remove(&node.sibling);
    if (folder.value.?.paths.first == null) f.folders.remove(f.gpa, folder);
}

/// Lets go of a known path's node, whose key is gone from `known` or about
/// to be. Its bytes may go with it.
fn retire(f: *FsEvents, node: *CheckpointPaths.Node) void {
    f.displace(node);
    f.paths.remove(node);
}

/// The known paths of watch `id` at `root` and below it, that at `root`
/// first. The one `next` answered may be forgotten before `next` is asked
/// again; nothing else may be, and none be placed.
fn knownBelow(f: *FsEvents, id: WatchId, root: []const u8) KnownBelow {
    const key = f.known.getKey(.{ .id = id, .path = root });
    return .{ .id = id, .top = if (key) |known| known.history.? else null, .folders = f.folders.below(root) };
}

const KnownBelow = struct {
    id: WatchId,
    top: ?*CheckpointPaths.Node,
    folders: PathTree(Folder).Below,
    /// The next path of the folder being read.
    upcoming: ?*std.DoublyLinkedList.Node = null,

    fn next(k: *KnownBelow) ?*CheckpointPaths.Node {
        if (k.top) |node| {
            k.top = null;
            return node;
        }
        while (true) {
            while (k.upcoming) |link| {
                const node: *CheckpointPaths.Node = .ofSibling(link);
                k.upcoming = link.next;
                path_cmp.look();
                if (node.id == k.id) return node;
            }
            const folder = k.folders.next() orelse return null;
            k.upcoming = folder.value.?.paths.first;
        }
    }
};

fn forgetWatch(f: *FsEvents, id: WatchId) void {
    var i: usize = 0;
    while (i < f.known.count()) {
        if (f.known.keys()[i].id != id) {
            i += 1;
            continue;
        }
        f.retire(f.known.keys()[i].history.?);
        f.known.swapRemoveAt(i);
    }
}

/// Remembers what is at and below `root` anew, as far as the watch goes, after
/// the directory there was replaced. What could not be looked at is
/// `passOver`'s, as in `adopt`.
fn refreshKnown(
    f: *FsEvents,
    io: Io,
    batch: *Batch,
    id: WatchId,
    root: []const u8,
    stream: *const Stream,
) contract.PollError!void {
    f.forgetSubtree(id, root);
    try f.remember(id, root);
    try f.identify(io, id, root);
    if (stream.scope != .tree and !path_cmp.eql(root, stream.root)) return;
    if (stream.filter.ends(stream.root, root)) return;

    const Refreshing = struct {
        f: *FsEvents,
        io: Io,
        batch: *Batch,
        id: WatchId,
        stream: *const Stream,

        const Self = @This();

        fn visit(r: *Self, entry: walk.Entry) walk.Ended!walk.Step {
            if (try r.stream.filter.prunes(r.io, r.stream.root, entry.path)) return .over;
            try r.f.rememberObject(r.id, entry.path, entry.meta);
            return if (r.stream.scope == .tree and !r.stream.filter.ends(r.stream.root, entry.path)) .into else .over;
        }

        fn hole(r: *Self, dir: []const u8, refused: walk.Refused) walk.Ended!void {
            try r.f.passOver(r.io, r.batch, r.stream, dir, refused);
        }
    };
    var refreshing: Refreshing = .{ .f = f, .io = io, .batch = batch, .id = id, .stream = stream };
    try walk.treeWithHoles(*Refreshing, true, Refreshing.visit, Refreshing.hole, f.gpa, io, root, &refreshing);
}

/// Moves everything remembered under `old` to sit under `new`, which is
/// what a directory rename does to a tree. Each object is the one it was.
fn rekey(f: *FsEvents, id: WatchId, old: []const u8, new: []const u8) Allocator.Error!void {
    const Move = struct { before: *CheckpointPaths.Node, after: ?*CheckpointPaths.Node = null };
    var moved: std.ArrayList(Move) = .empty;
    var committed = false;
    defer {
        if (!committed) for (moved.items) |move| if (move.after) |after| {
            f.displace(after);
            f.paths.discard(after);
        };
        moved.deinit(f.gpa);
    }

    var below = f.knownBelow(id, old);
    while (below.next()) |node| try moved.append(f.gpa, .{ .before = node });
    // Keep the remembered names available until every replacement path,
    // its place and the map capacity have been allocated. Publishing cannot
    // fail.
    for (moved.items) |*move| {
        const rest = path_cmp.relative(old, move.before.path).?;
        const renamed = if (rest.len == 0)
            try f.gpa.dupe(u8, new)
        else
            try std.Io.Dir.path.join(f.gpa, &.{ new, rest });
        errdefer f.gpa.free(renamed);
        const node = try f.paths.prepareOwned(id, renamed);
        errdefer f.paths.gpa.destroy(node);
        try f.place(node);
        move.after = node;
    }
    try f.known.ensureUnusedCapacity(f.gpa, moved.items.len);
    for (moved.items) |move| {
        const removed = f.known.fetchSwapRemove(.{ .id = id, .path = move.before.path }).?;
        f.retire(removed.key.history.?);
        const after = move.after.?;
        const key: KnownKey = .{ .id = id, .path = after.path, .history = after };
        if (f.known.getPtr(key)) |there| {
            there.inode = removed.value.inode;
            f.displace(after);
            f.paths.discard(after);
        } else {
            f.paths.publish(after);
            f.known.putAssumeCapacity(key, .{ .inode = removed.value.inode });
        }
    }
    committed = true;
}

/// Lists the next folder of watch `id`'s seeding walk, and answers whether
/// there is more. The walk is what makes everything already there known,
/// so the first thing to happen to it is not reported as its creation.
///
/// Names and initial metadata only: no descriptor is kept, which is the
/// difference between this and what the `kqueue` backend has to do.
///
/// `telling` is where each entry is told as existing, for an `add` that asks
/// for it.
fn seedStep(f: *FsEvents, io: Io, id: WatchId, telling: ?*Batch) !bool {
    const seeding = f.seeding.getPtr(id).?;
    const stream = f.streams.get(id).?;
    const Seeding_ = struct {
        f: *FsEvents,
        io: Io,
        stream: *const Stream,
        late: ?stamp.Stamp,
        mount: *?[]u8,
        telling: ?*Batch,

        const Self = @This();

        fn visit(s: *const Self, entry: walk.Entry) !walk.Step {
            try s.f.budget.found(entry.dir, entry.name);
            if (try s.stream.filter.prunes(s.io, s.stream.root, entry.path)) {
                trace.log("fsevents seed filtered {s}", .{entry.path});
                return .over;
            }
            // A stream of the whole host sees past every mount.
            if (entry.kind == .directory and s.stream.scope == .tree and s.stream.persistent) {
                const name = try s.f.gpa.dupeSentinel(u8, entry.path, 0);
                defer s.f.gpa.free(name);
                const device = Volume.deviceOf(name) catch {
                    try s.crosses(entry.path);
                    return .over;
                };
                // Gone since the listing is no mount. It is remembered all
                // the same: it was there, and the record of its removal is
                // still to come.
                if (device) |on| if (on != s.stream.volume.device) try s.crosses(entry.path);
            }
            trace.log("fsevents seed remembered {s}", .{entry.path});
            const there = try s.f.rememberInitial(s.io, s.stream, s.late, entry.path, entry.meta, s.telling != null);
            if (s.telling) |batch| {
                const filter = &s.stream.filter;
                if (there and !try filter.excludesKnown(s.io, filter.policy, s.stream.root, entry.path, .of(entry.kind)))
                    try batch.deferChange(s.f.gpa, s.io, s.stream.id, entry.path, .existing, null, .of(entry.kind));
            }
            return if (s.stream.scope == .tree and !s.stream.filter.ends(s.stream.root, entry.path)) .into else .over;
        }

        fn crosses(s: *const Self, at: []const u8) Allocator.Error!void {
            if (s.mount.* == null) s.mount.* = try s.f.gpa.dupe(u8, at);
        }
    };
    // Counted from this listing: the walk is the truth of what a folder
    // holds, and only a folder the walk goes into is counted again from
    // it; one it passes over keeps the count the watches that reach it
    // keep. See `Budget.begin`.
    const walker = &seeding.walker;
    if (walker.done()) return false;
    try f.budget.begin(walker.frontier.items[walker.next]);
    defer f.budget.end();
    // A listing that ends early counted a part of the folder.
    errdefer f.budget.partial(walker.frontier.items[walker.next]);
    const seeder: Seeding_ = .{ .f = f, .io = io, .stream = stream, .late = seeding.late, .mount = &seeding.mount, .telling = telling };
    return walker.step(*const Seeding_, true, Seeding_.visit, f.gpa, io, &seeder);
}

/// Walks a slice of every seeding walk under way, and answers whether
/// any has more to list now. A walk that ends is done with here: one that
/// found a directory on another device takes the stream that sees across
/// devices, with an `overflow` for what that stream could not see before it
/// ran.
///
/// One walk at a time, the oldest first. A directory that cannot be listed
/// is an `overflow` and not the end of the walk: what is in it is not known,
/// and the caller is told to look again. One refused only for the moment is
/// listed again by `retry`, and the walk stays until it is whole.
fn seedSlice(f: *FsEvents, io: Io, batch: *Batch) contract.PollError!bool {
    return f.seed(io, batch, false);
}

/// Walks every seeding walk under way to its end, as `wait` would over as
/// many slices as it takes, or to what `retry` is to ask for.
pub fn seedWhole(f: *FsEvents, io: Io, batch: *Batch) contract.PollError!void {
    const left = try f.seed(io, batch, true);
    assert(!left, "!left");
}

/// The oldest watch whose seeding walk has more to do now.
fn seedingNext(f: *const FsEvents) ?WatchId {
    for (f.seeding.keys(), f.seeding.values()) |id, *seeding| if (!seeding.waits()) return id;
    return null;
}

fn seed(f: *FsEvents, io: Io, batch: *Batch, whole: bool) contract.PollError!bool {
    if (f.seedingNext() == null) return false;
    const until = Awake.fromTimestamp(Io.Timestamp.now(io, .awake), .exact).saturatingAdd(seed_slice);
    var dirs: usize = 0;
    while (f.seedingNext()) |id| {
        const more = f.seedStep(io, id, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => |refused| try f.seedPast(io, batch, id, refused),
        };
        dirs += 1;
        if (!more) {
            try f.seedOver(io, batch, id);
            continue;
        }
        if (whole) continue;
        if (f.seed_slice_dirs) |limit| {
            if (dirs >= limit) break;
        } else if (Awake.fromTimestamp(Io.Timestamp.now(io, .awake), .exact).compare(until) != .lt) break;
    }
    return f.seedingNext() != null;
}

/// Takes the seeding walk of watch `id` past the directory it could not
/// list, and answers whether there is more after it.
fn seedPast(f: *FsEvents, io: Io, batch: *Batch, id: WatchId, refused: anyerror) contract.PollError!bool {
    const stream = f.streams.get(id).?;
    const seeding = f.seeding.getPtr(id).?;
    trace.log("fsevents seed passed over a directory root={s} err={s}", .{ stream.root, @errorName(refused) });
    const passes = !refusal.lasts(refused);
    // The first that passes is always told: it is what ends a `poll` with no
    // timeout, whose next wait is bounded by the time to ask again.
    if (!seeding.told or (passes and !seeding.owes)) try f.incomplete(io, batch, stream);
    seeding.told = true;
    if (passes) {
        try seeding.walker.postpone(f.gpa);
        seeding.owes = true;
    } else seeding.walker.abandon(f.gpa);
    return !seeding.walker.done();
}

/// Done with the seeding walk of watch `id`, which has listed all it could:
/// for good, unless `retry` is to ask for the rest.
fn seedOver(f: *FsEvents, io: Io, batch: *Batch, id: WatchId) contract.PollError!void {
    const seeding = f.seeding.getPtr(id).?;
    trace.log("fsevents seeded watch={d} known={d}", .{ id.raw(), f.known.count() });
    if (seeding.mount) |mount| {
        try f.incomplete(io, batch, f.streams.get(id).?);
        _ = try f.crossMount(io, id, mount, batch);
        f.gpa.free(mount);
        seeding.mount = null;
        // The stream that sees past it has the tree walked behind it.
        if (!seeding.walker.done()) return;
    }
    if (seeding.waits()) return;
    if (seeding.owes) try f.incomplete(io, batch, f.streams.get(id).?);
    var done = f.seeding.fetchOrderedRemove(id).?.value;
    done.deinit(f.gpa);
}

/// The system's real-time clock: the clock a file's times are stamped
/// from, which a test's `Io` may not keep.
fn realNow() stamp.Stamp {
    var now: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &now) != 0) return .fromRaw(0);
    return stampOf(now);
}

/// What one look at a path found.
const Found = union(enum) {
    absent,
    /// The file system would not say.
    unknown,
    object: Io.File.INode,

    /// Unknown is distinct from absent: it cannot decide a rename or removal.
    fn exists(found: Found) ?bool {
        return switch (found) {
            .absent => false,
            .unknown => null,
            .object => true,
        };
    }

    fn inode(found: Found) ?Io.File.INode {
        return switch (found) {
            .absent, .unknown => null,
            .object => |there| there,
        };
    }
};

/// What one delivery's questions found, by path. Keys are borrowed.
const Looked = path_cmp.Set(Found);

/// Looks at what `subject` names now. A cancel is no answer about it: it is
/// the caller's.
fn look(io: Io, subject: []const u8) Io.Cancelable!Found {
    const stat = Io.Dir.cwd().statFile(io, subject, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .absent,
        error.Canceled => return error.Canceled,
        else => return .unknown,
    };
    return .{ .object = stat.inode };
}

/// Whether `subject` is there now, or null when the file system would not say.
fn pathExists(io: Io, subject: []const u8) Io.Cancelable!?bool {
    return (try look(io, subject)).exists();
}

/// Which object `subject` names now, or null when it cannot be read.
fn inodeAt(io: Io, subject: []const u8) Io.Cancelable!?Io.File.INode {
    return (try look(io, subject)).inode();
}

fn incomplete(f: *FsEvents, io: Io, batch: *Batch, stream: *const Stream) Batch.PushError!void {
    try batch.push(f.gpa, io, stream.id, stream.root, .overflow, stream.rootTarget());
}

test "the arrival wake is closed on exec" {
    const io = std.testing.io;
    var f = try FsEvents.init(std.testing.allocator, io, .{});
    defer f.deinit(io);
    try std.testing.expect(std.c.fcntl(f.sink.arrival.handle().?, c.f_getfd, @as(c_int, 0)) & c.fd_cloexec != 0);
}

test "a seeding walk that runs out of memory leaves no watch behind at add, and finishes when retried" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sub/deep");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/deep/kept", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var f = try FsEvents.init(gpa, io, .{});
        defer f.deinit(io);
        f.gpa = failing.allocator();
        f.budget.gpa = failing.allocator();
        var batch = Batch.init(.{});
        defer batch.deinit(gpa);
        if (f.add(io, .fromRaw(0), root, .{ .recursive = true }, &batch)) |_| {
            // The walk behind the stream fails part of the way through, or
            // not; one that failed goes on from where it was.
            const seeded = if (f.seedWhole(io, &batch)) |_| true else |err| fail: {
                try expect.equal(error.OutOfMemory, err);
                break :fail false;
            };
            const induced = failing.has_induced_failure;
            f.gpa = gpa;
            f.budget.gpa = gpa;
            if (!seeded) try f.seedWhole(io, &batch);
            try expect.equal(@as(usize, 4), f.known.count());
            try expect.equal(@as(usize, 0), f.seeding.count());
            if (!induced) break;
        } else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(@as(usize, 0), f.streams.count());
            try expect.equal(@as(usize, 0), f.known.count());
            try expect.equal(@as(usize, 0), f.budget.counts.count());
        }
    }
}

/// What `batch` holds for `subject`, if anything.
fn kindAt(batch: *const Batch, subject: []const u8) ?lookout.Kind {
    for (batch.events.items) |event| {
        if (path_cmp.eql(event.path, subject)) return event.kind;
    }
    return null;
}

/// Whether the folders hold every known path once, each in its own, and
/// nothing else.
fn foldersSound(f: *const FsEvents) bool {
    if (!f.folders.sound()) return false;
    var placed: usize = 0;
    var folders = f.folders.all();
    while (folders.next()) |folder| {
        var link = folder.value.?.paths.first orelse return false;
        while (true) {
            const node: *CheckpointPaths.Node = .ofSibling(link);
            const key = f.known.getKey(.{ .id = node.id, .path = node.path }) orelse return false;
            if (key.history != node or !path_cmp.eql(path_cmp.above(node.path).?, folder.path)) return false;
            placed += 1;
            link = link.next orelse break;
        }
    }
    return placed == f.known.count();
}

test "a renamed file and a directory that is gone cost what was there, however much else is known" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const id: WatchId = .fromRaw(0);
    const other: WatchId = .fromRaw(1);
    var costs: [2][4]usize = undefined;
    for (&costs, [_]usize{ 16, 256 }) |*cost, beside| {
        var f = try FsEvents.init(gpa, io, .{});
        defer f.deinit(io);
        var name: [64]u8 = undefined;
        for (0..beside) |i| {
            try f.remember(id, try std.mem.print(&name, "/w/beside/{d}", .{i}));
            try f.remember(id, try std.mem.print(&name, "/w/{d}/deep/file", .{i}));
        }
        // `/w/gone/unknown` is known itself to neither watch, only what is in it.
        for ([_][]const u8{ "/w/page.tmp", "/w/gone", "/w/gone/a", "/w/gone/unknown/b", "/w/gone/c", "/w/gone/c/d", "/w/goner" }) |path| try f.remember(id, path);
        try f.remember(other, "/w/gone/a");
        const known = f.known.count();

        var at = path_cmp.test_access.looks;
        const steps = [_]*const fn (*FsEvents) Allocator.Error!void{
            struct {
                fn save(b: *FsEvents) Allocator.Error!void {
                    try b.rekey(id, "/w/page.tmp", "/w/page");
                }
            }.save,
            struct {
                fn move(b: *FsEvents) Allocator.Error!void {
                    try b.rekey(id, "/w/gone", "/w/moved/here");
                }
            }.move,
            struct {
                fn delete(b: *FsEvents) Allocator.Error!void {
                    b.forgetSubtree(id, "/w/moved/here");
                }
            }.delete,
            struct {
                fn again(b: *FsEvents) Allocator.Error!void {
                    b.forgetSubtree(id, "/w/moved/here");
                }
            }.again,
        };
        for (steps, cost, 0..) |step, *looks, i| {
            at = path_cmp.test_access.looks;
            try step(&f);
            looks.* = path_cmp.test_access.looks - at;
            try testing.expect(f.foldersSound());
            if (i == 1) for ([_][]const u8{ "/w/page", "/w/moved/here", "/w/moved/here/a", "/w/moved/here/unknown/b", "/w/moved/here/c", "/w/moved/here/c/d", "/w/goner" }) |path|
                try testing.expect(f.known.contains(.{ .id = id, .path = path }));
            try expect.equal(if (i < 2) known else known - 5, f.known.count());
        }
        // The other watch's path stayed where it was, as did the like name.
        try testing.expect(f.known.contains(.{ .id = other, .path = "/w/gone/a" }));
        try testing.expect(f.known.contains(.{ .id = id, .path = "/w/goner" }));
    }
    try expect.equalSlices(usize, &costs[0], &costs[1]);
}

test "a directory's new name that runs out of memory leaves what is known as it was" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const id: WatchId = .fromRaw(0);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var f = try FsEvents.init(gpa, io, .{});
        defer f.deinit(io);
        for ([_][]const u8{ "/w/old", "/w/old/a", "/w/old/b/c", "/w/new", "/w/new/a" }) |path| try f.remember(id, path);
        const known = f.known.count();
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        f.gpa = failing.allocator();
        const result = f.rekey(id, "/w/old", "/w/new");
        f.gpa = gpa;
        try testing.expect(f.foldersSound());
        if (result) |_| {
            // Two of the names were known already.
            try expect.equal(known - 2, f.known.count());
            try testing.expect(f.known.contains(.{ .id = id, .path = "/w/new/b/c" }));
            break;
        } else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(known, f.known.count());
            try testing.expect(f.known.contains(.{ .id = id, .path = "/w/old/b/c" }));
        }
    }
    try testing.expect(fail_index > 0);
}

test "add returns before its walk, and a path the walk has not reached is judged by its own times" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b");
    for ([_][]const u8{ "a/b/old", "a/b/kept", "a/b/gone" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var names: [4][]u8 = undefined;
    for (&names, [_][]const u8{ "a/b/old", "a/b/kept", "a/b/gone", "a/b/new" }) |*name, sub| name.* = try std.Io.Dir.path.join(gpa, &.{ root, sub });
    defer for (names) |name| gpa.free(name);
    const old, const kept, const gone, const new = names;

    var f = try FsEvents.init(gpa, io, .{});
    defer f.deinit(io);
    f.seed_slice_dirs = 1;
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try f.add(io, id, root, .{ .recursive = true }, &batch);
    // The stream runs; nothing below the root is known yet.
    try expect.equal(@as(usize, 1), f.seeding.count());
    try testing.expect(try f.capture(gpa, &batch, true, &.{}) == null);
    try testing.expect(try f.seedSlice(io, &batch));
    try testing.expect(f.aheadOfWalk(id, old));
    try testing.expect(!f.known.contains(.{ .id = id, .path = old }));

    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/old", .data = "changed" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/new", .data = "made" });
    try tmp.dir.deleteFile(io, "a/b/gone");
    try synthesize(gpa, f.streams.get(id).?, &.{
        .{ .path = old, .flags = flag.item_created | flag.item_modified },
        .{ .path = kept, .flags = flag.item_created | flag.item_modified },
        .{ .path = gone, .flags = flag.item_removed },
        .{ .path = new, .flags = flag.item_created | flag.item_modified },
    });
    try f.drain(io, &batch);
    try expect.equal(lookout.Kind.modified, kindAt(&batch, old).?);
    try expect.equal(lookout.Kind.removed, kindAt(&batch, gone).?);
    try expect.equal(lookout.Kind.created, kindAt(&batch, new).?);
    // Untouched since the stream started: history it replayed.
    try expect.equal(@as(?lookout.Kind, null), kindAt(&batch, kept));

    // The walk reaches them after, and reports nothing again.
    const reported = batch.events.items.len;
    try f.seedWhole(io, &batch);
    try expect.equal(@as(usize, 0), f.seeding.count());
    try expect.equal(reported, batch.events.items.len);
    try testing.expect(f.known.contains(.{ .id = id, .path = kept }));
    try testing.expect(f.known.contains(.{ .id = id, .path = new }));
}

test "what the walk finds changed since its stream started is left to the change's record" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/old", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/kept", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const old = try std.Io.Dir.path.join(gpa, &.{ root, "a/old" });
    defer gpa.free(old);
    const new = try std.Io.Dir.path.join(gpa, &.{ root, "a/new" });
    defer gpa.free(new);
    const kept = try std.Io.Dir.path.join(gpa, &.{ root, "a/kept" });
    defer gpa.free(kept);

    var f = try FsEvents.init(gpa, io, .{});
    defer f.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try f.add(io, id, root, .{ .recursive = true }, &batch);
    // Written after `add` returned and before the walk listed the folder:
    // the walk reads the changed file.
    try tmp.dir.writeFile(io, .{ .sub_path = "a/old", .data = "changed" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/new", .data = "made" });
    try f.seedWhole(io, &batch);
    try testing.expect(!f.known.contains(.{ .id = id, .path = new }));
    try expect.equal(@as(?Initial, null), f.known.get(.{ .id = id, .path = old }).?.initial);
    try testing.expect(f.known.get(.{ .id = id, .path = kept }).?.initial != null);
    try synthesize(gpa, f.streams.get(id).?, &.{
        .{ .path = old, .flags = flag.item_created | flag.item_modified },
        .{ .path = new, .flags = flag.item_created | flag.item_modified },
    });
    try f.drain(io, &batch);
    try expect.equal(lookout.Kind.modified, kindAt(&batch, old).?);
    try expect.equal(lookout.Kind.created, kindAt(&batch, new).?);
}

test "what was made before a refilter is known after it, and created if its record was still to come" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const made = try std.Io.Dir.path.join(gpa, &.{ root, "made" });
    defer gpa.free(made);

    for ([_]?lookout.Kind{ null, .created, .modified, .removed }) |kind| {
        var f = try FsEvents.init(gpa, io, .{});
        defer f.deinit(io);
        var batch = Batch.init(.{});
        defer batch.deinit(gpa);
        const id: WatchId = .fromRaw(0);
        try f.add(io, id, root, .{ .recursive = true, .filter = .{ .ignore = &.{"other"} } }, &batch);
        // This test owns every record: the system's, of this round's file or
        // the one before it at the same path, would come beside them.
        f.core_services.FSEventStreamStop(f.streams.get(id).?.ref);
        std.c.dispatch.sync_f(f.queue, null, settled);
        try f.seedWhole(io, &batch);
        try tmp.dir.writeFile(io, .{ .sub_path = "made", .data = "one" });
        defer tmp.dir.deleteFile(io, "made") catch {};
        // A time of its own for what follows, on a volume that keeps it.
        try io.sleep(.fromMilliseconds(5), .awake);
        try f.refilter(io, id, .none, &batch);
        try f.seedWhole(io, &batch);
        // Whichever filter saw it first, it is there.
        try testing.expect(f.known.get(.{ .id = id, .path = made }).?.initial != null);
        const what = kind orelse continue;
        switch (what) {
            .modified => try tmp.dir.writeFile(io, .{ .sub_path = "made", .data = "two and three" }),
            .removed => try tmp.dir.deleteFile(io, "made"),
            else => {},
        }
        batch.reset(gpa);
        const flags = flag.item_created | @as(u32, if (what == .removed) flag.item_removed else flag.item_modified);
        try synthesize(gpa, f.streams.get(id).?, &.{.{ .path = made, .flags = flags }});
        try f.drain(io, &batch);
        try expect.equal(what, kindAt(&batch, made).?);
        try testing.expect(f.known.contains(.{ .id = id, .path = made }) == (what != .removed));
    }
}

test "a folder renamed before the walk lists it is listed where it went" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/deep/file", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const from = try std.Io.Dir.path.join(gpa, &.{ root, "a" });
    defer gpa.free(from);
    const to = try std.Io.Dir.path.join(gpa, &.{ root, "z" });
    defer gpa.free(to);
    const moved = try std.Io.Dir.path.join(gpa, &.{ root, "z/deep/file" });
    defer gpa.free(moved);

    var f = try FsEvents.init(gpa, io, .{});
    defer f.deinit(io);
    f.seed_slice_dirs = 1;
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try f.add(io, id, root, .{ .recursive = true }, &batch);
    // The root is listed, `a` known and not yet listed.
    try testing.expect(try f.seedSlice(io, &batch));
    try tmp.dir.rename("a", tmp.dir, "z", io);
    try synthesize(gpa, f.streams.get(id).?, &.{
        .{ .path = from, .flags = flag.item_renamed | flag.item_is_dir },
        .{ .path = to, .flags = flag.item_renamed | flag.item_is_dir },
    });
    try f.drain(io, &batch);
    try expect.equal(lookout.Kind.renamed, kindAt(&batch, to).?);
    try f.seedWhole(io, &batch);
    // Known under its new name, so a write to it is a change, not a creation.
    try testing.expect(f.known.get(.{ .id = id, .path = moved }).?.initial != null);
}

test "a watch that does not recurse knows nothing below a folder that is replaced or renamed" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]bool{ false, true }) |renamed| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "a");
        try tmp.dir.writeFile(io, .{ .sub_path = "a/file", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const from = try std.Io.Dir.path.join(gpa, &.{ root, "a" });
        defer gpa.free(from);
        const to = try std.Io.Dir.path.join(gpa, &.{ root, "z" });
        defer gpa.free(to);
        const folder = if (renamed) to else from;
        const inside = try std.Io.Dir.path.join(gpa, &.{ folder, "file" });
        defer gpa.free(inside);

        var f = try FsEvents.init(gpa, io, .{});
        defer f.deinit(io);
        var batch = Batch.init(.{});
        defer batch.deinit(gpa);
        const id: WatchId = .fromRaw(0);
        try f.add(io, id, root, .{}, &batch);
        const stream = f.streams.get(id).?;
        if (renamed) {
            // Before the root is listed, so the walk is still to come.
            try tmp.dir.rename("a", tmp.dir, "z", io);
            try synthesize(gpa, stream, &.{
                .{ .path = from, .flags = flag.item_renamed | flag.item_is_dir },
                .{ .path = to, .flags = flag.item_renamed | flag.item_is_dir },
            });
            try f.drain(io, &batch);
        } else {
            try f.seedWhole(io, &batch);
            try tmp.dir.deleteTree(io, "a");
            try tmp.dir.createDirPath(io, "a");
            try tmp.dir.writeFile(io, .{ .sub_path = "a/file", .data = "x" });
            try synthesize(gpa, stream, &.{.{ .path = from, .flags = flag.item_created | flag.item_removed | flag.item_is_dir }});
            try f.drain(io, &batch);
            try expect.equal(lookout.Kind.removed, kindAt(&batch, from).?);
        }
        try f.seedWhole(io, &batch);
        try testing.expect(f.known.contains(.{ .id = id, .path = folder }));
        try testing.expect(!f.known.contains(.{ .id = id, .path = inside }));
    }
}

test "a file moved out and another moved in are not the halves of one rename" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    for ([_][]const u8{ "left", "saved" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "one" });
    for ([_][]const u8{ "arrived", "next" }) |name| try outside.dir.writeFile(io, .{ .sub_path = name, .data = "another" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var f = try FsEvents.init(gpa, io, .{});
    defer f.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try f.add(io, id, root, .{ .recursive = true }, &batch);
    try f.seedWhole(io, &batch);
    const stream = f.streams.get(id).?;
    // Asked record by record and never drained: the stream's own records of
    // the same moves come when they come.
    const asking: Asking = .{ .f = &f, .io = io };
    var records_of: [5]Record = undefined;
    var filled: usize = 0;
    defer for (records_of[0..filled]) |record| gpa.free(record.path);
    for ([_][]const u8{ "left", "arrived", "moved", "saved", "kept" }) |name| {
        const path = try std.Io.Dir.path.join(gpa, &.{ root, name });
        records_of[filled] = .{ .id = id, .path = path, .flags = flag.item_renamed, .event = 0 };
        filled += 1;
    }
    const left, const arrived, const moved, const saved, const kept = records_of;

    try tmp.dir.rename("left", outside.dir, "left", io);
    try outside.dir.rename("arrived", tmp.dir, "arrived", io);
    try testing.expect(!try records.pairs(left, arrived, asking));
    try testing.expect(!try records.pairs(arrived, left, asking));

    // What arrived is known for what it is, so its own rename pairs.
    try f.reportPlain(io, &batch, arrived, stream);
    try expect.equal(lookout.Kind.created, kindAt(&batch, arrived.path).?);
    try tmp.dir.rename("arrived", tmp.dir, "moved", io);
    try testing.expect(try records.pairs(arrived, moved, asking));
    try testing.expect(try records.pairs(moved, arrived, asking));

    // So does that of a file another was renamed over.
    try outside.dir.rename("next", tmp.dir, "saved", io);
    try f.reportPlain(io, &batch, saved, stream);
    try tmp.dir.rename("saved", tmp.dir, "kept", io);
    try testing.expect(try records.pairs(saved, kept, asking));
}

test "seeding remembers each entry with the metadata an lstat reads" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deep/kept", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "top", .data = "contents" });
    try tmp.dir.symLink(io, "top", "sub/link", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var f = try FsEvents.init(gpa, io, .{});
    defer f.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    try f.add(io, .fromRaw(0), root, .{ .recursive = true }, &batch);
    try f.seedWhole(io, &batch);
    // A replayed record is compared with a later lstat: the seeded value
    // must be exactly what that lstat reads for an unchanged entry.
    try expect.equal(@as(usize, 6), f.known.count());
    for (f.known.keys(), f.known.values()) |key, known| {
        const stat = try Io.Dir.cwd().statFile(io, key.path, .{ .follow_symlinks = false });
        try expect.equal(Initial.of(stat), known.initial.?);
        try expect.equal(stat.inode, known.inode.?);
    }
}

test "removing an FSEvents stream releases its unreported delivery state" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var f = try FsEvents.init(gpa, io, .{});
    defer f.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    const gone: WatchId = .fromRaw(0);
    const kept: WatchId = .fromRaw(1);
    try f.add(io, gone, root, .{}, &batch);
    try f.add(io, kept, root, .{}, &batch);
    // This test owns the two records below. Stop and join native replay
    // callbacks before constructing that exact delivery.
    f.core_services.FSEventStreamStop(f.streams.get(gone).?.ref);
    f.core_services.FSEventStreamStop(f.streams.get(kept).?.ref);
    std.c.dispatch.sync_f(f.queue, null, settled);
    {
        var held = f.sink.delivery.acquire();
        defer held.deinit();
        const d = held.value();
        d.len = 0;
        d.overflowed = false;
        // A stopped pending registration can be replaced under the same id.
        // Its buffered records and rename half belong to the old stream.
        d.append(gone, flag.item_created, 1, root);
        d.append(kept, flag.item_modified, 2, root);
    }
    try f.staging.resize(gpa, 2 * records.encodedLen(root));
    const first = records.encode(f.staging.items, gone, flag.item_created, 3, root);
    _ = records.encode(f.staging.items[first..], kept, flag.item_modified, 4, root);
    for ([_]WatchId{ gone, kept }) |id|
        f.streams.get(id).?.pairing.held = .{ .id = id, .path = try gpa.dupe(u8, root), .flags = flag.item_renamed, .event = 5 };
    f.remove(io, gone);
    try testing.expect(f.streams.get(kept).?.pairing.held != null);
    const held = try f.copyHeld(gpa);
    defer gpa.free(held.bytes);
    for ([_][]const u8{ held.bytes, f.staging.items }) |bytes| {
        var it = records.iterate(bytes);
        const record = (try it.next()).?;
        try expect.equal(kept, record.id);
        try expect.equal(@as(?Record, null), try it.next());
    }
    try f.add(io, gone, root, .{}, &batch);
    try f.drain(io, &batch);
    for (batch.events.items) |event| try testing.expect(event.id != gone);
}

/// Keeps the entry budget of the directory a change happened in, and
/// reports `lookout.Kind.overflow` when it is past, and when it is within it
/// again.
///
/// Every stream the change is in hands over its own record of it -- two
/// watches over one folder, or a pending watch parked in a folder another
/// watch holds -- and counting each record reached the budget at a
/// fraction of the folder's size. One record counts, chosen by
/// `Budget.counter`, and with it every watch the change reached is told what
/// it has not heard of the directory yet.
fn recount(
    f: *FsEvents,
    io: Io,
    batch: *Batch,
    subject: []const u8,
    move: Budget.Move,
    stream: *const Stream,
) contract.PollError!void {
    const change: Change = .{
        .dir = std.Io.Dir.path.dirname(subject) orelse return,
        .subject = subject,
    };
    // Which streams the change reaches, asked first: a filter's question
    // can fail, and the budget's choice cannot.
    const streams = f.streams.values();
    const reached = try f.gpa.alloc(bool, streams.len);
    defer f.gpa.free(reached);
    for (streams, reached) |other, *slot| slot.* = try change.reaches(io, other);
    const Reached = struct {
        streams: []const *Stream,
        reached: []const bool,
        fn reads(r: @This(), other: *Stream) bool {
            const at = std.mem.findScalar(*Stream, r.streams, other) orelse return false;
            return r.reached[at];
        }
    };
    const counting = Budget.counter(*Stream, Reached, Reached.reads, streams, .{ .streams = streams, .reached = reached }) orelse return;
    if (counting != stream) return;
    const standing = try f.budget.note(io, change.dir, std.Io.Dir.path.basename(subject), move);
    for (streams, reached) |other, reaches| {
        if (!reaches or !try f.budget.owes(change.dir, other.id, standing)) continue;
        try batch.push(f.gpa, io, other.id, other.root, .overflow, other.rootTarget());
        f.budget.said(change.dir, other.id, standing);
    }
}

/// One change to an entry, as every stream it is in hands over its own
/// record of it.
const Change = struct {
    /// The directory the entry is in.
    dir: []const u8,
    subject: []const u8,

    /// Whether `stream` reports this change as one of the entries of a
    /// directory it reports: the directory is in its reach, the entry in
    /// its scope, and its filter keeps it. A watch's own root is not an
    /// entry of anything it reports, and neither is a watched file. See
    /// `Stream.reach`.
    fn reaches(change: Change, io: Io, stream: *Stream) CompiledFilter.QueryError!bool {
        const reach = stream.reach() orelse return false;
        return reach.covers(change.dir) and
            stream.wants(change.subject) and
            !try stream.filter.excludes(io, stream.root, change.subject);
    }
};

test "accumulated removal and creation flags identify a replacement" {
    try std.testing.expect(wasReplaced(flag.item_removed | flag.item_created));
    try std.testing.expect(wasReplaced(
        flag.item_removed | flag.item_created | flag.item_modified,
    ));
    try std.testing.expect(!wasReplaced(flag.item_removed));
    try std.testing.expect(!wasReplaced(flag.item_created | flag.item_modified));
}

test "only ambiguous plain records query the filesystem" {
    try std.testing.expect(!needsExistenceCheck(flag.item_created, false));
    try std.testing.expect(!needsExistenceCheck(flag.item_created | flag.item_modified, true));
    try std.testing.expect(!needsExistenceCheck(flag.item_modified, true));
    try std.testing.expect(needsExistenceCheck(flag.item_modified, false));
    try std.testing.expect(needsExistenceCheck(flag.item_removed, true));
    try std.testing.expect(needsExistenceCheck(flag.item_removed | flag.item_created, true));
    try std.testing.expect(needsExistenceCheck(flag.item_renamed, true));
    try std.testing.expect(needsExistenceCheck(flag.item_renamed | flag.item_created | flag.item_modified, true));
}

test "stream latency follows the watcher latency" {
    try expect.equal(@as(f64, 0.0), latencySeconds(0));
    try expect.equal(@as(f64, 0.05), latencySeconds(50));
    try expect.equal(@as(f64, 1.5), latencySeconds(1_500));
}

/// One record of a delivery made by hand.
const Synthetic = struct { path: []const u8, flags: u32, event: ?u64 = null };

/// Makes the delivery the system would make for `items`, through the
/// callback it would call and into the buffer that callback writes.
/// Nothing between the system's queue and `drain` is bypassed.
fn synthesize(gpa: Allocator, stream: *Stream, items: []const Synthetic) !void {
    const cs = CoreServices.get() orelse return error.BackendUnavailable;
    var paths: [4][*:0]const u8 = undefined;
    var flags: [4]u32 = undefined;
    var ids: [4]u64 = undefined;
    var filled: usize = 0;
    defer for (paths[0..filled]) |path| gpa.free(std.mem.span(path));
    for (items) |item| {
        paths[filled] = try gpa.dupeSentinel(u8, if (stream.persistent) stream.volume.relative(item.path) else item.path, 0);
        flags[filled] = item.flags;
        ids[filled] = item.event orelse cs.FSEventsGetCurrentEventId();
        filled += 1;
    }
    // The callback takes its paths as `void *`: the same C array of C strings FSEvents hands it.
    deliver(stream.ref, stream, filled, &paths, &flags, &ids);
}

/// The constants FSEvents and `fcntl` take; libdispatch, libSystem's and so
/// linked into every Apple program, is std's (`std.c.dispatch`). The
/// CoreFoundation and CoreServices functions are `CoreServices`, opened at
/// run time.
///
/// Hand-written rather than `@cImport`ed: a handful of constants against a
/// stable system ABI, and declaring them here keeps the package free of a C
/// compilation step.
const c = struct {
    // Apple's names, in Zig's casing: `kFSEventStreamCreateFlagNoDefer` is
    // `stream_create_flag_no_defer`. Functions keep their symbol names.
    const dispatch_queue_t = std.c.dispatch.queue_t;

    const cf_string_encoding_utf8: u32 = 0x0800_0100;

    const stream_create_flag_no_defer: u32 = 0x00000002;
    const stream_create_flag_watch_root: u32 = 0x00000004;
    const stream_create_flag_file_events: u32 = 0x00000010;

    /// Darwin's `fcntl` commands and flags, for the arrival wake's descriptor.
    const f_getfd: c_int = 1;
    const fd_cloexec: c_int = 1;
};

test "a failed FSEvents rekey keeps every remembered name" {
    const io = std.testing.io;
    const testing = std.testing;
    const id: WatchId = .fromRaw(0);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var backend = try FsEvents.init(testing.allocator, io, .{});
        defer backend.deinit(io);
        try backend.remember(id, "/old");
        try backend.remember(id, "/old/child");
        backend.gpa = failing.allocator();
        backend.paths.gpa = failing.allocator();
        defer backend.gpa = testing.allocator;
        defer backend.paths.gpa = testing.allocator;
        if (backend.rekey(id, "/old", "/new")) |_| {
            try testing.expect(backend.known.contains(.{ .id = id, .path = "/new" }));
            try testing.expect(backend.known.contains(.{ .id = id, .path = "/new/child" }));
            break;
        } else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(@as(usize, 2), backend.known.count());
            try testing.expect(backend.known.contains(.{ .id = id, .path = "/old" }));
            try testing.expect(backend.known.contains(.{ .id = id, .path = "/old/child" }));
            try expect.equal(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

test "allocation failure during delivery retains FSEvents bytes and position" {
    const io = std.testing.io;
    const testing = std.testing;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        const first = try std.Io.Dir.path.join(testing.allocator, &.{ root, "first" });
        defer testing.allocator.free(first);
        const last = try std.Io.Dir.path.join(testing.allocator, &.{ root, "last" });
        defer testing.allocator.free(last);
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var f = try FsEvents.init(failing.allocator(), io, .{ .latency = .fromMilliseconds(0) });
        defer f.deinit(io);
        var batch = Batch.init(.{});
        defer batch.deinit(failing.allocator());
        const id: WatchId = .fromRaw(0);
        try f.add(io, id, root, .{}, &batch);
        try f.seedWhole(io, &batch);
        // No disk changes after registration: only this synthetic delivery.
        try synthesize(testing.allocator, f.streams.get(id).?, &.{
            .{ .path = first, .flags = flag.item_created },
            .{ .path = last, .flags = flag.item_created },
        });
        const before = f.streams.get(id).?.cursor;
        failing.fail_index = failing.alloc_index + fail_index;
        const answer = f.drain(io, &batch);
        failing.fail_index = std.math.maxInt(usize);
        if (answer) |_| break else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(before, f.streams.get(id).?.cursor);
        }
        try f.drain(io, &batch);
        var saw_first = false;
        var saw_last = false;
        for (batch.events.items) |event| {
            if (std.mem.eql(u8, event.path, first)) saw_first = true;
            if (std.mem.eql(u8, event.path, last)) saw_last = true;
        }
        try testing.expect(saw_first and saw_last);
    }
    try testing.expect(fail_index > 0);
}

test "a file stream accepts the replay sentinel outside its event scope" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "one" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, "file", gpa);
    defer gpa.free(root);
    const parent = std.Io.Dir.path.dirname(root).?;
    var backend = try FsEvents.init(gpa, io, .{});
    defer backend.deinit(io);
    var batch = Batch.init(.{});
    defer batch.deinit(gpa);
    const id: WatchId = .fromRaw(0);
    try backend.add(io, id, root, .{}, &batch);
    const stream = backend.streams.get(id).?;
    stream.resumed = true;
    try synthesize(gpa, stream, &.{.{ .path = parent, .flags = flag.history_done }});
    try backend.drain(io, &batch);
    if (stream.replayed == null) std.debug.print("file replay sentinel discarded root={s} parent={s} scope={s}\n", .{ root, parent, @tagName(stream.scope) });
    try testing.expect(stream.replayed != null);
    try expect.equal(@as(usize, 0), batch.events.items.len);
}

// Integration fixtures use the adapter’s own callback and native declarations.
pub const test_access = if (builtin.is_test) struct {
    pub const Asking = AskingFixture;
    pub const Pairable = PairableFixture;
    pub const append = Delivery.append;
    pub const signal = Sink.signal;
    pub const c = cAccess;
    pub const drain = drainFixture;
    pub const hold = holdFixture;
    pub const emptyArrival = emptyArrivalFixture;
    pub const rejoin = rejoinFixture;
    pub const reportPlain = reportPlainFixture;
    pub const resolveHeld = resolveHeldFixture;
    pub const settled = settledFixture;
    pub const synthesize = synthesizeFixture;
    pub const Synthetic = SyntheticFixture;
} else struct {};
const synthesizeFixture = synthesize;

const SyntheticFixture = Synthetic;

const AskingFixture = Asking;

const PairableFixture = Pairable;

const settledFixture = settled;

const cAccess = c;

const emptyArrivalFixture = emptyArrival;

const drainFixture = drain;

const rejoinFixture = rejoin;

const reportPlainFixture = reportPlain;

const holdFixture = hold;

const resolveHeldFixture = resolveHeld;

test {
    _ = records;
    _ = CoreServices;
    _ = Mounts;
}
