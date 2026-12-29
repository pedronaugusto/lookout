//! An owned resume snapshot. Each watch keeps its volume and log identity,
//! its own log cursor and the changes already read from that log but not handed out by poll.

const std = @import("std");
const expect = @import("shakedown").expect;
const Checkpoint = @This();
const Allocator = std.mem.Allocator;
const format = @import("Checkpoint/format.zig");
const Refusal = @import("refusal.zig").Refusal;
const builtin = @import("builtin");

state: format.Owned,

/// Releases the snapshot and its retained path revision. It may outlive the
/// watcher, whose allocator must remain valid until all revisions are released.
pub fn deinit(p: *Checkpoint) void {
    p.state.deinit();
    p.* = undefined;
}

/// Writes an owned text token. The caller frees it with gpa.
pub fn token(p: Checkpoint, gpa: Allocator) Allocator.Error![]u8 {
    return format.write(gpa, p.state.value);
}

pub const ParseError = error{ OutOfMemory, InvalidCheckpoint };

/// Reads an owned snapshot. The input is borrowed only during this call.
/// Tokens without the current baseline format, volume and log identity are refused. Call deinit when
/// the snapshot is no longer needed.
pub fn parse(gpa: Allocator, text: []const u8) Checkpoint.ParseError!Checkpoint {
    return .{ .state = try format.parse(gpa, text) };
}

test "checkpoint tokens own their paths and refuse unknown formats" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const root = if (builtin.target.os.tag == .windows) "C:\\watch" else "/watch";
    var original: Checkpoint = .{ .state = try format.copy(gpa, .{ .version = 3, .backend = .fsevents, .watches = &.{.{
        .root = root,
        .baseline = .{ .flat = &.{root} },
        .recursive = true,
        .cursor = 1234,
        .identity = .{ .volume = @splat('1'), .log = @splat('2') },
        .changes = &.{.{ .path = root, .kind = .modified, .target = .file }},
    }} }) };
    const text = try original.token(gpa);
    original.deinit();
    var parsed = try parse(gpa, text);
    gpa.free(text);
    defer parsed.deinit();
    try expect.equal(@as(u64, 1234), parsed.state.value.watches[0].cursor);
    try testing.expectEqualStrings(root, parsed.state.value.watches[0].changes[0].path);
    for ([_][]const u8{ "", "1.fsevents.1234", "{}", "{\"version\":1,\"backend\":\"fsevents\",\"watches\":[]}", "{\"version\":1,\"backend\":\"poll\",\"watches\":[]}", "{\"version\":2,\"backend\":\"fsevents\",\"watches\":[]}" }) |bad| {
        try expect.failure(error.InvalidCheckpoint, parse(gpa, bad));
    }
}

test "a checkpoint token keeps names that are not UTF-8" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const root = if (builtin.target.os.tag == .windows) "C:\\watch\xfe" else "/watch\xfe";
    // A byte no UTF-8 has, and half a surrogate pair as UTF-8 would spell it.
    const names = [_][]const u8{ root ++ "/raw\xff", root ++ "/lone\xed\xa0\x80", root ++ "/text" };
    var original: Checkpoint = .{ .state = try format.copy(gpa, .{ .version = 3, .backend = .fsevents, .watches = &.{.{
        .root = root,
        .baseline = .{ .flat = &names },
        .recursive = true,
        .cursor = 1,
        .identity = .{ .volume = @splat('1'), .log = @splat('2') },
        .changes = &.{.{ .path = names[0], .from = names[1], .kind = .renamed, .target = .file }},
        .half = .{ .path = names[1], .flags = 0x800, .event = 1 },
    }} }) };
    defer original.deinit();
    const text = try original.token(gpa);
    defer gpa.free(text);
    try testing.expect(std.unicode.utf8ValidateSlice(text));
    var parsed = try parse(gpa, text);
    defer parsed.deinit();
    const watch = parsed.state.value.watches[0];
    try testing.expectEqualStrings(root, watch.root);
    var known = watch.baseline.iterator();
    defer known.deinit();
    for (names) |name| try testing.expectEqualStrings(name, known.next().?);
    try expect.equal(@as(?[]const u8, null), known.next());
    try testing.expectEqualStrings(names[0], watch.changes[0].path);
    try testing.expectEqualStrings(names[1], watch.changes[0].from.?);
    try testing.expectEqualStrings(names[1], watch.half.?.path);
}

test "a checkpoint token says why a path is not watched, and only of one that is not" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const root = if (builtin.target.os.tag == .windows) "C:\\watch" else "/watch";
    const refusals = [_]?Refusal{ .gone, .link_limit, .{ .system = 13 }, .{ .system = null }, null };
    var changes: [refusals.len]format.Change = undefined;
    for (refusals, &changes) |refusal, *change| change.* = .{ .path = root, .kind = .unwatched, .target = .directory, .refusal = refusal };
    const identity: format.Identity = .{ .volume = @splat('1'), .log = @splat('2') };
    var state: format.State = .{ .version = 3, .backend = .fsevents, .watches = &.{.{ .root = root, .baseline = .{ .flat = &.{} }, .recursive = true, .cursor = 1, .identity = identity, .changes = &changes }} };
    var original: Checkpoint = .{ .state = try format.copy(gpa, state) };
    defer original.deinit();
    const text = try original.token(gpa);
    defer gpa.free(text);
    var parsed = try parse(gpa, text);
    defer parsed.deinit();
    for (refusals, parsed.state.value.watches[0].changes) |refusal, change| try expect.equal(refusal, change.refusal);

    changes[0].kind = .removed;
    state.watches = &.{.{ .root = root, .baseline = .{ .flat = &.{} }, .recursive = true, .cursor = 1, .identity = identity, .changes = &changes }};
    var wrong: Checkpoint = .{ .state = try format.copy(gpa, state) };
    defer wrong.deinit();
    const refused = try wrong.token(gpa);
    defer gpa.free(refused);
    try expect.failure(error.InvalidCheckpoint, parse(gpa, refused));
}

// A host cursor alone cannot identify the volume or its current log.
test "checkpoint tokens require volume and log identity" {
    const root = if (builtin.target.os.tag == .windows) "C:\\watch" else "/watch";
    const text = try std.testing.allocator.print("{{\"version\":3,\"backend\":\"fsevents\",\"watches\":[{{\"root\":{f},\"baseline\":[],\"recursive\":true,\"cursor\":1234}}]}}", .{std.json.fmt(root, .{})});
    defer std.testing.allocator.free(text);
    if (parse(std.testing.allocator, text)) |value| {
        var accepted = value;
        accepted.deinit();
        return error.IdentityMissing;
    } else |err| try expect.equal(error.InvalidCheckpoint, err);
}

test "checkpoint paths cannot omit their baseline or escape the root" {
    const gpa = std.testing.allocator;
    const root = if (builtin.target.os.tag == .windows) "C:\\watch" else "/watch";
    const escaped = try std.Io.Dir.path.join(gpa, &.{ root, "..", "outside" });
    defer gpa.free(escaped);
    const identity: format.Identity = .{ .volume = @splat('1'), .log = @splat('2') };
    const text = try std.json.Stringify.valueAlloc(gpa, format.Wire.State{ .version = 3, .backend = .fsevents, .watches = &.{.{ .root = root, .cursor = 1, .identity = identity, .recursive = true, .baseline = &.{escaped} }} }, .{});
    defer gpa.free(text);
    try expect.failure(error.InvalidCheckpoint, parse(gpa, text));
    const missing = try std.json.Stringify.valueAlloc(gpa, .{ .version = 3, .backend = "fsevents", .watches = &.{.{ .root = root, .cursor = 1, .identity = identity, .recursive = true }} }, .{});
    defer gpa.free(missing);
    try expect.failure(error.InvalidCheckpoint, parse(gpa, missing));
}

test "a checkpoint token naming one root twice is refused" {
    const gpa = std.testing.allocator;
    const root = if (builtin.target.os.tag == .windows) "C:\\watch" else "/watch";
    const identity: format.Identity = .{ .volume = @splat('1'), .log = @splat('2') };
    const watch: format.Wire.Watch = .{ .root = root, .cursor = 1, .identity = identity, .recursive = true, .baseline = &.{root} };
    const once = try std.json.Stringify.valueAlloc(gpa, format.Wire.State{ .version = 3, .backend = .fsevents, .watches = &.{watch} }, .{});
    defer gpa.free(once);
    var parsed = try parse(gpa, once);
    parsed.deinit();
    const twice = try std.json.Stringify.valueAlloc(gpa, format.Wire.State{ .version = 3, .backend = .fsevents, .watches = &.{ watch, watch } }, .{});
    defer gpa.free(twice);
    try expect.failure(error.InvalidCheckpoint, parse(gpa, twice));
}
