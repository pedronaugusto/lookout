//! Production source layers, lowest first. Every production source has one
//! place; test code is in no layer.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "primitives", .patterns = &.{
        "src/timing.zig",
        "src/intake.zig",
        "src/stamp.zig",
        "src/filesystem.zig",
        "src/identity.zig",
        "src/bulk.zig",
        "src/backend/fsevents/CoreServices.zig",
        "src/backend/inotify/records.zig",
        "src/backend/windows/records.zig",
        "src/buffer.zig",
        "src/path.zig",
        "src/path/tree.zig",
        "src/trace.zig",
        "src/refusal.zig",
        "src/walk.zig",
        "src/IgnoreState.zig",
        "src/Filter.zig",
    } },
    .{ .name = "path policy", .patterns = &.{
        "src/CompiledFilter.zig",
    } },
    .{ .name = "event contracts", .patterns = &.{
        "src/types.zig",
    } },
    .{ .name = "records", .patterns = &.{
        "src/Snapshot.zig",
        "src/backend/fsevents/records.zig",
        "src/Checkpoint/**",
    } },
    .{ .name = "baseline storage", .patterns = &.{"src/Baseline/**"} },
    .{ .name = "snapshots", .patterns = &.{
        "src/Baseline.zig",
        "src/Checkpoint.zig",
        "src/backend/fsevents/Volume.zig",
        "src/backend/fsevents/Mounts.zig",
    } },
    .{ .name = "configuration", .patterns = &.{
        "src/options.zig",
    } },
    .{ .name = "batching", .patterns = &.{
        "src/Batch.zig",
    } },
    .{ .name = "history", .patterns = &.{
        "src/ChangeLog.zig",
    } },
    .{ .name = "watch trees", .patterns = &.{
        "src/Budget.zig",
        "src/Links.zig",
        "src/Tree.zig",
    } },
    .{ .name = "operation contracts", .patterns = &.{
        "src/watch_contract.zig",
    } },
    .{ .name = "platform backends", .patterns = &.{
        "src/backend/FsEvents.zig",
        "src/backend/Inotify.zig",
        "src/backend/Kqueue.zig",
        "src/backend/Poll.zig",
        "src/backend/Windows.zig",
        "src/backend.zig",
    } },
    .{ .name = "watcher", .patterns = &.{
        "src/lookout.zig",
    } },
};

pub const entries: []const []const u8 = &.{};

pub const modules: []const gantry.NamedModule = &.{};
pub const references: []const gantry.rules.ReferenceRule = &.{
    .{ .name = "named dependencies", .unresolved_only = true, .except_targets = &.{
        "aegis",
        "airlock",
        "airlock.testing",
        "builtin",
        "reactor",
        "shakedown",
        "std",
        "strand",
        "sweep",
    } },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

pub const required = [_][]const u8{
    "src/timing.zig",
    "src/stamp.zig",
    "src/filesystem.zig",
    "src/identity.zig",
    "src/backend/inotify/records.zig",
    "src/backend/windows/records.zig",
    "src/buffer.zig",
    "src/path.zig",
    "src/path/tree.zig",
    "src/trace.zig",
    "src/walk.zig",
    "src/IgnoreState.zig",
    "src/Filter.zig",
    "src/CompiledFilter.zig",
    "src/types.zig",
    "src/Snapshot.zig",
    "src/backend/fsevents/records.zig",
    "src/Checkpoint/format.zig",
    "src/Checkpoint/History.zig",
    "src/Baseline/format.zig",
    "src/Baseline.zig",
    "src/Checkpoint.zig",
    "src/backend/fsevents/Volume.zig",
    "src/backend/fsevents/Mounts.zig",
    "src/options.zig",
    "src/Batch.zig",
    "src/ChangeLog.zig",
    "src/Budget.zig",
    "src/Links.zig",
    "src/Tree.zig",
    "src/watch_contract.zig",
    "src/backend/FsEvents.zig",
    "src/backend/Inotify.zig",
    "src/backend/Kqueue.zig",
    "src/backend/Poll.zig",
    "src/backend/Windows.zig",
    "src/backend.zig",
    "src/lookout.zig",
    "src/tests.zig",
};

/// Tokens only their owners may spell: each backend alone speaks to its
/// kernel interface. The notice of a mount, which FSEvents does not give,
/// comes by a kernel queue alone, and `Mounts.zig` has one for it.
pub const owned: []const gantry.rules.TokenRule = &.{
    .{ .name = "inotify backend", .tokens = &.{ "inotify_init1", "inotify_add_watch", "inotify_rm_watch" }, .owners = &.{ "src/backend/Inotify.zig", "src/backend/inotify/**" } },
    .{ .name = "fsevents backend", .tokens = &.{ "FSEventStreamCreate", "FSEventStreamStart" }, .owners = &.{ "src/backend/FsEvents.zig", "src/backend/fsevents/**" } },
    .{ .name = "kqueue backend", .tokens = &.{"kevent"}, .owners = &.{ "src/backend/Kqueue.zig", "src/backend/fsevents/Mounts.zig" } },
    .{ .name = "windows backend", .tokens = &.{ "ReadDirectoryChangesW", "CreateFileW" }, .owners = &.{ "src/backend/Windows.zig", "src/backend/windows/**" } },
    .{ .name = "windows backend", .kind = .string, .tokens = &.{"kernel32"}, .owners = &.{ "src/backend/Windows.zig", "src/backend/windows/**", "src/filesystem.zig", "src/identity.zig" } },
    // A test double is a shakedown `Clock`, `FaultIo`, `Layer` or allocator
    // (`alloc.LockProbe` looks at a lock when it is called), never a copied
    // vtable with a slot replaced: such a copy keeps its state in globals and
    // cannot be stacked.
    .{ .name = "test doubles on shakedown", .tokens = &.{ "vtable", "VTable" }, .owners = &.{} },
};
