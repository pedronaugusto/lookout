//! What it says of a watch that the system would not have a path looked at.
//!
//! A refusal that lasts is about the path: it is gone, or it is not this
//! process's to read. Trying again says the same, so what hung on the look
//! is over, and `@import("types.zig").Kind.unwatched` says so.
//!
//! One that passes is about the moment: no descriptor left, no memory, a
//! read that failed. It says nothing of the path, so the watch stays,
//! `Kind.overflow` says once that something may be missed, and the look is
//! made again on a later `poll`. No other watch waits for it.

/// Whether `err`, which a look at a path failed with, lasts.
///
/// One not named here passes: a watch is not ended on an error nobody can
/// say the meaning of, and trying again costs one look.
pub fn lasts(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.SymLinkLoop,
        error.NameTooLong,
        error.BadPathName,
        // The user's limit on watches, the administrator's to raise.
        error.WatchLimitReached,
        => true,
        else => false,
    };
}

/// Why lookout is not watching a path: `@import("types.zig").Event.refusal`.
pub const Refusal = union(enum) {
    /// The path is not there any more, is not a directory any more, leads to
    /// another one than was watched, or is on a file system that was
    /// unmounted.
    gone,
    /// The path is not this process's to read.
    access_denied,
    /// The system will not follow the path: a loop of links, a name too
    /// long, or one it does not take.
    bad_path,
    /// The user has as many watches as the system allows. Only `inotify`
    /// says this one, of `fs.inotify.max_user_watches`, which an
    /// administrator raises: the path can be read, and nothing is wrong
    /// with it.
    watch_limit,
    /// The system had no descriptor or no memory for the path, and lookout
    /// does not ask again by itself. A file below a watch's root on
    /// `kqueue` is the one: its directory is still watched, and says when
    /// the file comes, goes or is renamed.
    resources,
    /// The path is a link past `Watcher.AddOptions.max_followed_links`.
    link_limit,
    /// The path turned out to be one this watcher already watches.
    already_watched,
    /// The watcher has no id left for the path, see `error.IdExhausted`.
    ids_exhausted,
    /// The system refused with a code lookout has no name for. The code is
    /// the system's own: an `NTSTATUS` on Windows, an `errno` elsewhere.
    /// Null where the system gave none.
    system: ?u32,

    /// What `err`, which a look at a path failed with, says of the path.
    pub fn of(err: anyerror) Refusal {
        return switch (err) {
            error.FileNotFound, error.NotDir => .gone,
            error.AccessDenied, error.PermissionDenied => .access_denied,
            error.SymLinkLoop, error.NameTooLong, error.BadPathName => .bad_path,
            error.WatchLimitReached => .watch_limit,
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => .resources,
            error.PathAlreadyWatched => .already_watched,
            error.IdExhausted => .ids_exhausted,
            else => .{ .system = null },
        };
    }
};

/// How long after a look that was refused in passing it is made again, in
/// milliseconds. Doubled by each look refused after it, up to `again_most_ms`:
/// walking a large tree over and over is not what a machine out of
/// descriptors is to spend itself on.
pub const again_ms = 1000;
pub const again_most_ms = 16 * again_ms;

test "what is about the path lasts, and what is about the moment passes" {
    const expect = @import("shakedown").expect;
    for ([_]anyerror{ error.AccessDenied, error.PermissionDenied, error.FileNotFound, error.NotDir }) |err|
        try expect.equal(true, lasts(err));
    for ([_]anyerror{ error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources, error.InputOutput, error.Unexpected }) |err|
        try expect.equal(false, lasts(err));
}

test "the watch limit is not said as a path that may not be read" {
    const expect = @import("shakedown").expect;
    try expect.equal(Refusal.watch_limit, Refusal.of(error.WatchLimitReached));
    try expect.equal(Refusal.access_denied, Refusal.of(error.AccessDenied));
    try expect.equal(Refusal.gone, Refusal.of(error.FileNotFound));
    try expect.equal(Refusal.resources, Refusal.of(error.ProcessFdQuotaExceeded));
    try expect.equal(Refusal{ .system = null }, Refusal.of(error.Unexpected));
}
