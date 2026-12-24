//! How a backend waits, and the arithmetic on timeouts that goes with it.
//!
//! Every backend waits for the same two things: its own descriptor to have
//! something, or the watcher's `reactor.Wake` to be set. The wait itself is
//! reactor's, over whichever `std.Io` the caller has: native on a reactor
//! runtime, a descriptor wait in slices on any other. What stays here is
//! where a cancellation may land.
//!
//! A backend runs its work under `std.Io`'s cancel protection, because an
//! event the kernel handed over and lookout has not yet recorded would be
//! lost to a cancellation. `ready` lifts that protection for exactly the
//! wait, which takes nothing off any descriptor, so a cancellation ends the
//! wait with the batch intact and the kernel's events still queued.

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const reactor = @import("reactor");

/// A timeout of `ms` milliseconds on the monotonic clock.
pub fn within(ms: u32) Io.Timeout {
    return .{ .duration = .{ .raw = aegis.units.Duration(.millisecond, u32).fromRaw(ms).toIoDuration(), .clock = .awake } };
}

/// Whether `timeout` has run out. One that never does has not. A timeout
/// of zero has, which is what makes a `poll` given one still make a single
/// non-blocking check: waits check before they give up.
pub fn expired(io: Io, timeout: Io.Timeout) bool {
    const left = timeout.toDurationFromNow(io) orelse return false;
    return Span.fromIoDuration(left.raw, .exact).compare(.fromRaw(0)) != .gt;
}

/// Whichever of the two timeouts ends first.
pub fn soonest(io: Io, a: Io.Timeout, b: Io.Timeout) Io.Timeout {
    const left_a = a.toDurationFromNow(io) orelse return b;
    const left_b = b.toDurationFromNow(io) orelse return a;
    return if (Span.fromIoDuration(left_a.raw, .exact).compare(.fromIoDuration(left_b.raw, .exact)) != .gt) a else b;
}

/// A span of std's clock, in aegis's units.
const Span = aegis.units.Duration(.nanosecond, i96);

/// Milliseconds left of `timeout`, rounded up so a wait never ends before
/// it, or null when it never runs out. Zero means it has. For the waits
/// that are not reactor's: a completion port takes milliseconds.
pub fn remainingMs(io: Io, timeout: Io.Timeout) ?u32 {
    const left = timeout.toDurationFromNow(io) orelse return null;
    return milliseconds(left.raw);
}

/// `span` in whole milliseconds, rounded up so that a wait is never cut
/// short, a negative span being zero and a span past the range the
/// backends take being the largest they do.
pub fn milliseconds(span: Io.Duration) u32 {
    const whole = aegis.units.Duration(.millisecond, i96).fromIoDuration(span, .up);
    if (whole.compare(.fromRaw(0)) != .gt) return 0;
    return @intCast(@min(whole.raw(), std.math.maxInt(u32)));
}

/// What a wait can end in besides a member being ready.
pub const Error = Io.Cancelable || error{Unexpected};

/// The index of the first member of `set` that is ready, or null when
/// `timeout` ran out first. The one place a backend's wait may be
/// canceled: see the top of this file.
pub fn ready(io: Io, set: []const reactor.Waitable, timeout: Io.Timeout) Error!?usize {
    const protection = io.swapCancelProtection(.unblocked);
    defer _ = io.swapCancelProtection(protection);
    return reactor.waitAny(io, set, timeout) catch |err| switch (err) {
        error.Timeout => null,
        error.Canceled => error.Canceled,
        error.Unsupported, error.Unexpected => error.Unexpected,
    };
}

/// What ends a wait whose descriptor never runs dry. A backend that read
/// something and found nothing in it to report looks again at once, and where
/// a program writes to a file the filter leaves out without pause there is
/// always more: the descriptor comes before the wake in the set, and is ready
/// however late it is. So a backend asks this after each such look.
pub const Patience = struct {
    /// Looks made since the timeout ran out.
    late: u8 = 0,

    /// How many are made: what was queued when a `poll` that does not wait was
    /// called is mostly read by it, and one that waited is over in microseconds.
    const most_late = 16;

    /// Whether the wait is over: `timeout` has run out, or `wakeup` is set,
    /// which this consumes as a wait does. A cancellation lands here as
    /// `protection`, the caller's, says.
    pub fn over(p: *Patience, io: Io, wakeup: *reactor.Wake, timeout: Io.Timeout, protection: Io.CancelProtection) Error!bool {
        if (expired(io, timeout)) {
            if (p.late == most_late) return true;
            p.late += 1;
        }
        const own = io.swapCancelProtection(protection);
        defer _ = io.swapCancelProtection(own);
        _ = reactor.waitAny(io, &.{.{ .wake = wakeup }}, within(0)) catch |err| return switch (err) {
            error.Timeout => false,
            error.Canceled => error.Canceled,
            error.Unsupported, error.Unexpected => error.Unexpected,
        };
        return true;
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");

test "a timeout that never runs out never expires" {
    try testing.expect(!expired(testing.io, .none));
    try expect.equal(@as(?u32, null), remainingMs(testing.io, .none));
}

test "a timeout that has run out is expired and has nothing left" {
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    const timeout = within(10).toDeadline(io);
    try testing.expect(!expired(io, timeout));
    clock.advance(.fromMilliseconds(100));
    try testing.expect(expired(io, timeout));
    try expect.equal(@as(?u32, 0), remainingMs(io, timeout));
    try testing.expect(expired(io, within(0)));
}

test "what is left rounds up, so a wait never ends before its deadline" {
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    const one_ns: Io.Timeout = .{ .duration = .{ .raw = .fromNanoseconds(1), .clock = .awake } };
    try expect.equal(@as(?u32, 1), remainingMs(io, one_ns));
    try expect.equal(@as(?u32, 2_500), remainingMs(io, within(2_500)));
    // Past what a completion port takes is the largest it does.
    try expect.equal(@as(?u32, std.math.maxInt(u32)), remainingMs(io, .{ .duration = .{ .raw = .fromSeconds(std.math.maxInt(u32)), .clock = .awake } }));
}

test "the sooner of two timeouts, and a timeout that never ends gives way" {
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    const short = within(5);
    const long = within(500);
    try expect.equal(short, soonest(io, short, long));
    try expect.equal(short, soonest(io, long, short));
    try expect.equal(short, soonest(io, .none, short));
    try expect.equal(long, soonest(io, long, .none));
}

test "a wait that finds nothing to report ends at its wake, and soon after its timeout" {
    const io = testing.io;
    var wakeup: reactor.Wake = try .init(io);
    defer wakeup.deinit(io);
    var patience: Patience = .{};
    for (0..100) |_| try testing.expect(!try patience.over(io, &wakeup, .none, .unblocked));
    wakeup.signal();
    try testing.expect(try patience.over(io, &wakeup, .none, .unblocked));
    try testing.expect(!try patience.over(io, &wakeup, .none, .unblocked));

    const spent = within(0).toDeadline(io);
    var looks: usize = 0;
    while (!try patience.over(io, &wakeup, spent, .unblocked)) looks += 1;
    try expect.equal(@as(usize, Patience.most_late), looks);
}
