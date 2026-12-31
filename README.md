# lookout

lookout watches files and directory trees in Zig. One `Watcher` coalesces changes over
native notification backends or polling, with explicit overflow events and backend
capability queries.

Work in progress toward the public cut. Filesystem policy is measured per root
and directory where supported; sweep parses and composes normalized filters.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/lookout#v0.12.1"`, then obtain
the `lookout` module through `b.dependency` and add it to your executable's imports.
Forward your target and optimize settings.

## Stability

lookout is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.7 to 0.8), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

[examples/usage.zig](examples/usage.zig) watches an absolute `dir_path`, writes
through an open scratch directory with the supplied `std.Io`, and prints to a
buffered standard output writer, `output`.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const lookout = @import("lookout");

var watcher: lookout.Watcher = try .init(gpa, io, .{});
defer watcher.deinit(io);

const id = try watcher.add(io, dir_path, .{ .recursive = true });
defer watcher.remove(io, id);

try scratch.writeFile(io, .{ .sub_path = "notes.txt", .data = "hello" });

const one_second: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } };
for (try watcher.poll(io, one_second)) |event| {
    try output.print("{s} {s}\n", .{ @tagName(event.kind), event.path });
}
```
<!-- END GENERATED -->

A program that keeps a picture of the tree asks for what is there first, and needs no
walk of its own beside the watch:

<!-- BEGIN GENERATED zig build docs -- existing -->
```zig
_ = try watcher.add(io, dir_path, .{ .recursive = true, .existing = true });
while (true) {
    for (try watcher.poll(io, .none)) |event| switch (event.kind) {
        .existing, .created, .modified => try index.read(event.path),
        .removed => index.drop(event.path),
        // A file may have been written as well. With no `from`, the
        // watched path itself was moved away.
        .renamed => if (event.from) |from| {
            try index.move(from, event.path);
            try index.read(event.path);
        } else index.drop(event.path),
        // What changed there is not known.
        .overflow, .unwatched => try index.readAgain(event.path),
        .attributes, .closed => {},
    };
}
```
<!-- END GENERATED -->

## Design

[docs/design.md](docs/design.md) gives the layers, who owns which state, what
always holds, and the reasons behind the decisions. What follows is what a user
of the API needs to know.

The watcher module uses Zig's standard library and five packages, listed under
[Built with](#built-with). A watcher keeps
the allocator it is made with for watches, paths and event storage, and keeps no
`std.Io`: `add`, `remove`, `refilter`, `poll` and `deinit` each take the `io` they go
through. A returned event slice and its paths belong to the watcher until the next poll or
`deinit`. Baselines keep their allocator the same way and take `io` per call;
baselines and checkpoints retain their storage and must be released. A checkpoint
can outlive its watcher; the watcher allocator must remain valid until every shared
checkpoint is released.

`add` accepts file or directory watches, optional recursion and filters. Pending watches
wait at an existing ancestor for a missing path to appear. Filters select paths by
pattern, predicate or depth (`.filter = .{ .max_depth = 2 }` is the root's entries and
theirs), and `refilter` changes the selection. Patterns are git's, as
in a `.gitignore` line: `*`, `?` and brackets within a component, `**` as a whole
component across components, `\` escapes (a separator on Windows), and a pattern
with no separator matching a name at any depth. A pattern git refuses is
`InvalidPattern`. Each path is matched against all of a watch's patterns in one
pass over it, compared as the file system compares names. A filter can also read the
ignore files under the watch (`ignore_files`, `.gitignore` by default) as git reads them,
negation, directory-only lines and precedence included; an event naming one, or an
`overflow`, refilters the watch, and one that cannot be read is listed by `unreadIgnoreFiles`. Excluded directories are
pruned where the backend supports it; other backends discard their events.

Every change within a watch's scope and filters made after `add` returns is reported, subject to coalescing.
With FSEvents, `add` returns once the stream runs, without walking the tree: the walk that
tells an existing path from a new one runs behind the stream, inside `poll`, a couple of
milliseconds at a time between deliveries. A change to a path the walk has not reached yet
is judged by the file's own birth and change times against the moment the stream started
(exact on APFS; on a volume with coarse times the doubt goes to reporting), and a removal
there is `removed`. A watch resumed from a checkpoint is walked by `add`, which reports
what changed while nothing watched.

`AddOptions.existing` has a watch tell what is there before it tells a change: each path
as `existing`, a directory before what is in it, over as many polls as `max_events` makes
of it. Nothing falls between the list and the changes on any backend: a path told and
then removed is `removed`, and one made or written meanwhile is told as existing, as its
change, or as both. `add` then walks the tree on every backend, FSEvents included.

Recursive watches do not follow symbolic links unless `follow_symlinks` is set. With it,
a link to a directory is watched as if the directory were there, wherever it leads,
including outside the root, and changes below it are reported under the link's path
with the watch's id and filter. A link into a directory the watch already reaches, or
into one holding such a directory, is not followed; this is decided by device and inode,
or volume and file id on Windows, not by path. Each followed link is a registration of its
own, and `add` walks the tree once more to find the links. A link changed to lead
elsewhere is reported on its own path and the watch moves to the new directory; a
dangling link is an entry until it changes. A watch follows at most `max_followed_links`
links and reports a link past that as `unwatched`. Such a watch produces no checkpoint.

`Watcher.Options` holds the watcher's settings and `Watcher.AddOptions` a watch's.
Their spans are `std.Io.Duration`s, kept to the millisecond and rounded up.
`latency` combines events collected together. `settle` waits for modified file
contents to stop changing. `debounce` holds ordinary changes until the path is quiet
and reports the last kind; it takes precedence over the other windows. A change of
attributes neither ends a wait nor starts it again, and never takes the place of another
kind: a file written and then given another mode is `modified`. What waits when its path
or a directory above it is renamed is told under the new name, after the rename. Overflow
and unwatched notices bypass these waits.

`Options.kinds` chooses which changes are told, `.{ .attributes = false }` for one that
does not care for permissions and times. By default it is all but `closed`, which only
`inotify` can tell (`reportsCloses`). A rename left out is a removal and a creation, a
loss is told whatever was chosen, and so is a watched path that goes, since its watch ends
with it. Where a kind is *asked*, the kernel is asked for it only if it is chosen; where it
is *dropped*, the change is read all the same and goes no further:

| Kind | `inotify` | `kqueue` | `windows` | `fsevents`, `poll` |
| --- | --- | --- | --- | --- |
| `attributes` | asked | asked | asked, told as `modified` | dropped |
| `modified` | asked | dropped | dropped | dropped |
| `closed` | asked | never told | never told | never told |
| `created`, `removed`, `renamed` | dropped | dropped | dropped | dropped |

A path the system will not have read does not fail `poll`, and every other watch goes
on. One that is gone, or not the process's to read, is reported `unwatched` once,
against its own watch, and `Event.refusal` says why: a path that is gone, one that
may not be read, or the user's watch limit on Linux, among others. At a watch's root that is the end of the watch, and it does not
start again when the path is readable: `remove` it, then `add` the path. A refusal that
passes (no descriptor left, no memory, a read that failed) ends nothing: it is an
`overflow` of its watch, and a later `poll` looks again.

A seeded `Baseline` can diff the current tree after an overflow. A baseline does not follow symbolic links, so for a watch with
`follow_symlinks` it answers for the tree itself and not for what lies below its links.
`save(io, filename, .{})` atomically replaces a versioned, SHA-256 checksummed file;
`Baseline.load(gpa, io, filename, root, options)` restores it on every backend, and
`diff(io)` answers what changed since the last run with one walk.
Keep the file outside the watched tree. A tree whose file would be past the 256 MiB
`load` reads is not saved: `BaselineTooLarge`. Corrupt files return `InvalidBaseline`,
old versions `UnsupportedBaselineVersion`, and mismatched platform, root, scope,
budget or patterns `ForeignBaseline`. Predicate filters return
`UnsupportedBaselineFilter`: executable predicates cannot be stored. `save` writes
through [airlock](https://github.com/pedronaugusto/airlock): a temporary file next to
the destination, renamed over it, so readers see the old file or the new one. It does
not sync by default. `save(io, filename, .{ .durable = true })` also makes the new file
survive a power cut on every platform: the temporary file is synced before the rename
and the directory after it, one barrier and one flush on macOS and two flushes on Linux
and Windows. A failed sync before the rename leaves the old file; a failed directory
sync after it is `PublishedNotDurable`, with the new file in place; a filesystem that
refuses the syncs is `LevelUnavailable`. A crash during a save can leave a temporary
file named after `Baseline.temp_prefix`, which `airlock.pruneTemps` removes. Neither in-memory nor persisted baselines
recover transient changes absent from both snapshots.

With `Options.history`, the watcher keeps in memory what `poll` has handed out, so it
can answer git's file-monitor question: what changed since a moment of its own.
`clock(io)` names the moment (`Clock.format` writes it as a token to keep);
`since(io, arena, id, clock)` lists each path of the watch that changed after it, with
the clock the answer reaches, or null where the watcher cannot say: another watcher's
or an earlier run's clock, one from before the watch was added, refiltered, lost
changes to an overflow or ran out of the room `history` gives, and any once the watch
stopped or has an unwatched hole. Null means look at everything. `sync(io, dir,
timeout)` makes the answer reach a change made just before the question: it writes a
file of the watcher's own in `dir`, a directory the watch reports, and waits for
`poll` to hand out its creation and removal, as git's daemon does with its cookies;
the file is never handed out. A change that `settle` or `debounce` still holds back is in
the answer too. These three, like `wake`, may be called from any thread;
`sync` needs another thread polling.
Each change carries its `target`, file or directory, from the listing that saw it, so a
removed directory is known for one without a `stat`.

`poll` takes a `std.Io.Timeout` and is a `std.Io` cancellation point. Cancellation preserves
gathered events for a later poll. Every backend waits through reactor, and a cancellation
ends a blocked `poll` on every one. Under a reactor runtime the wait holds no thread and
wakes for nothing. Under any other `std.Io` it holds the calling thread: in one wait of the
Io's own where the Io has concurrent batches, as `std.Io.Threaded` has outside Windows, and
otherwise five milliseconds at a time, looking for a cancellation between. `wake` ends a blocked wait from
another thread on every backend. `fd` returns a pollable descriptor where the backend
provides one.

FSEvents checkpoints retain per-watch volume and log identity, durable cursors and
pending changes and the path baseline the watch knew. Capture retains a shared
path revision without walking or copying the tree; token writing flattens it
to a self-contained baseline. Paths removed since a retained revision are reclaimed
when that revision is released. On resume a path in that
baseline that is gone is reported as a deletion once, independent of event ids
and replay arrival time. The replay has no time window or id-space barrier;
Version-1/2 checkpoint tokens are refused. Resume with matching canonical roots, scopes and filters: a
token records its ignore and include patterns and is refused under others, while a predicate
filter cannot be recorded and is the caller's to keep the same. Saved changes a resumed watch
would not report live are dropped. A changed
volume or log yields `InvalidCheckpoint`; watches spanning mounted volumes keep live
coverage but cannot produce a checkpoint. A watch whose walk is still under way, the first or the one after an `overflow`, has no
checkpoint until `poll` finishes it. Other backends return null.
[examples/since.zig](examples/since.zig) exercises checkpoint tokens and resuming.

Filesystem name capabilities and caller policy are separate: `Watcher.capabilities(id)`
reports `names` (nullable facts) and `policy` (effective matching policy).
`directoryCapabilities(io, id, directory)` probes a canonical directory below a watch.
Unknown capability selects exact spelling and sensitive matching; `AddOptions.identity`
can override the policy without changing the reported facts. Darwin measures volume
case sensitivity, Windows measures directory case flags, and Linux measures supported
filesystem/directory flags. Normalization remains unknown where no supported query
establishes it; lookout makes no platform guess about Unicode equivalence.

`Filter.case` and `Filter.normalization` are independent matching preferences.
Set normalization to `.nfc` for canonical equivalence: `[é]` matches `é` and `e` plus
combining acute, and never plain `e`; `?` consumes one composed scalar. Sweep owns
composition, classes, ranges, escapes and folding; lookout passes original glob text.
A class member that remains several scalars under NFC is `InvalidPattern`.
Kernel event names and canonical roots are retained unchanged; `WatchInfo.requested`
retains the original caller root independently. Public `path` helpers take canonical
kernel paths and compare exact bytes. Baseline format 2 and checkpoint format 3
retain matching preferences and refuse older formats.

## API

| API | Result |
| --- | --- |
| `Baseline.seed`, `diff`, `deinit` | Own, compare and release a tree snapshot. |
| `Baseline.save`, `load` | Atomically persist, durably on request, and restore a checked snapshot for any backend. |
| `Watcher.checkpoint`, `Checkpoint.token`, `parse`, `deinit` | Own, persist and resume FSEvents log cursors and known path baselines. |
| `Watcher.capabilities(id)` | The backend and filesystem fact for one watch; null for an unknown id. |

## Scope

- It does not guarantee delivery of every intermediate write or rename.
- It does not turn overflow recovery into a complete history of transient changes.
- It does not follow symbolic links during recursive tree walks unless `follow_symlinks` asks for it, and never into a directory the watch already reaches: loops and overlapping paths would produce duplicate reports.
- It does not recover transient history on backends without a persistent log.
- It does not supply an application event loop or rebuild policy.
- It does not run on 32-bit targets.

<!-- performance: quiet pass -->

## Platforms

The automatic backend is FSEvents on Apple targets, kqueue on supported BSD targets,
inotify on Linux, ReadDirectoryChangesW on Windows and polling elsewhere.
For each `.auto` watch, network and FUSE filesystems select polling instead; local
watches in the same watcher retain their native backend. Explicit backend choices
are kept. `Watcher.capabilities(id)` reports the selected backend and filesystem
fact (`local`, `network`, `fuse`, or `unknown`), measured with statfs/statvfs on POSIX
and drive type plus the remote-device flag on Windows. Failed or unavailable type
queries report `unknown` and keep the default backend. Pending watches recheck when
they move to another ancestor or their root. `backend()` reports the watcher's
primary backend; use the per-watch result for backend capability queries. A watcher
with polling registrations returns null from `fd` and `checkpoint`; drive it with
`poll` and persist a Baseline for those roots. Detection describes the root mount,
so watch nested mounted volumes separately. `supported`
lets a caller check availability before choosing a backend. `pairsRenames`,
`reportsRootMove`, `reportsCloses`, `prunesIgnored` and `tracksCheckpoint` describe
differences that affect event handling.

| Backend | Snapshot comparison |
| --- | --- |
| Polling | Entries whose mtime or ctime is not strictly older than their snapshot in a conservative two-second tick are checked by content until they age; hashes cover files up to 1 MiB. A larger or unreadable racy entry cannot be compared: it is reported once more as it leaves the racy window, up to about 4 s after it was written, and not on any scan before. Under `settle` its path stays held until then, so a write to it is one event, delivered only once it leaves the window. One stamped with a time to come, by a server whose clock is ahead or by whoever wrote it, never leaves it, and is reported after ten seconds. A file system that keeps no times, or a writer that puts them back, hides a write of the same size: `.poll_contents = .fromRaw(64 * 1024)` reads every file up to that size on every scan. |

A `Baseline` compares its listings the same way, so a rewrite that keeps a
file's size within one tick of the file system's clock is a modification.

On Apple targets the FSEvents backend opens CoreServices from the system when
the first watcher is made, so the build links only libSystem, from what Zig
ships, and a named Apple target builds on any host with no SDK. A system
without CoreServices makes `Watcher.init` return `error.BackendUnavailable`.

The events of one `poll` are in the order in which what each tells happened, so a program
can apply them one after another: `mv log log.1` and a new `log` come as the rename and then
the creation, whatever was written to either in between. `kqueue` and polling find changes
by listing and tell them in the order found. FSEvents promises no order across
files and events: a loaded Mac's fseventsd can hand a stream one change after a later one,
so there lookout tells changes in the order delivered and promises nothing about which of two
was made first.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library. On Apple targets the
  module links libc and opens CoreServices at run time; nothing else is linked
  anywhere.
- [aegis](https://github.com/pedronaugusto/aegis) supplies the watch and revision
  ids, the byte count of `Options.buffer_bytes`, the limits, the guarded state
  shared with the system's delivery thread and the one opening of CoreServices
  every watcher in a process shares.
- [airlock](https://github.com/pedronaugusto/airlock) writes the baseline file
  atomically and, on request, durably.
- [reactor](https://github.com/pedronaugusto/reactor) waits for a backend's
  descriptor and for `wake`, over any `std.Io`, and on Windows holds each watch's
  outstanding read.
- [strand](https://github.com/pedronaugusto/strand) writes and reads the JSON in
  baselines and checkpoints.
- [sweep](https://github.com/pedronaugusto/sweep) compiles and matches filter
  patterns.
- [preflight](https://github.com/pedronaugusto/preflight) runs the source checks,
  the tests and CI. It and shakedown are dev dependencies, which
  [bay](https://github.com/pedronaugusto/bay) gives lookout's own development and a
  project that depends on lookout never sees.
- [shakedown](https://github.com/pedronaugusto/shakedown) is the clock, fault
  injection and counting allocator the tests run on, and under airlock's test
  seam, `airlock.testing`, which counts and fails a durable save's syncs.

## Testing

Development runs through bay.

`bay test` runs the suite and examples in Debug by default, exercising the
backends available on the host. Tests cover filters, pending paths, renames,
overflow, cancellation, settling, checkpoints and resource cleanup. `bay examples` runs the examples separately. `bay bench` holds lookout's own speed
claims to their ceilings in ReleaseFast; run it on a quiet machine. `bay test`
runs each once with `--smoke`, judging nothing. On FSEvents a test waits for the change it
made itself, never for a later one, and fails as `FsEventsBackedUp` when fseventsd delivers
nothing of it within a minute. CI also runs
`bay lint`, which includes `bay check-consumer`: a project that depends
on lookout by path, built with only aegis, airlock, reactor, strand and sweep fetched.

[CI](.github/workflows/ci.yml) has three tiers. The ci tier, on every push to main and every
landing, runs the source checks, the documented snippets, and the Debug suite with the examples
and each benchmark once on `ubuntu-latest`, `macos-latest` and `windows-latest`. The release tier,
which a tag requires, adds the suite in ReleaseSafe on all three hosts and in ReleaseFast on
Ubuntu, the Windows SDK link, and the hardened profile, `bay hardened` (safety on,
`std.testing.allocator` on shakedown's quarantine, so a use after free faults at the line). Its
cross compile job builds the library and the backend-bearing tests (`bay dev install`) for
`x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-linux-musl`, `x86_64-windows-gnu`,
`x86_64-windows-msvc`, `aarch64-windows-gnu`, `x86_64-freebsd` and `x86_64-netbsd`, without
running them; Apple targets are built and run by the native macOS jobs. The nightly tier runs
the suite in ReleaseSafe on all three hosts and on `windows-11-arm`, in ReleaseFast on Ubuntu,
in Debug on `ubuntu-24.04-arm`, musl and MSVC, on riscv64 Linux's kernel under QEMU
(ReleaseSafe) and on FreeBSD's under KVM (Debug), and
`bay hardened-fuzz` (the properties under Zig's fuzzer), `bay hardened-tsan` (the suite under
ThreadSanitizer) and the fuzz job.

## Licence

MIT. See [LICENSE](LICENSE).
