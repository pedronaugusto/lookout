//! Test assembly above the watcher.
const lookout = @import("lookout.zig");
test {
    if (comptime lookout.supported(.inotify)) _ = @import("backend/inotify_test.zig");
    _ = @import("backend/windows_test.zig");
    if (comptime lookout.supported(.fsevents)) _ = @import("backend/fsevents_test.zig");
    _ = @import("lookout.zig");
    _ = @import("testing/suite_test.zig");
    _ = @import("testing/resources_test.zig");
    _ = @import("testing/runtime_test.zig");
    _ = @import("testing/gaps_test.zig");
    _ = @import("testing/fuzz_test.zig");
    _ = @import("testing/ignore_files_test.zig");
    _ = @import("links_test.zig");
    _ = @import("Baseline_test.zig");
    _ = @import("ChangeLog.zig");
    _ = @import("testing/clock_test.zig");
    _ = @import("testing/timeout.zig");
    _ = @import("Checkpoint/History.zig");
    if (comptime lookout.supported(.kqueue)) _ = @import("backend/Kqueue.zig");
    _ = @import("backend/windows/records.zig");
}
