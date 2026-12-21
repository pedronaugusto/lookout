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
