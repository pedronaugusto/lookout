# lookout design

lookout is one API for watching files and directory trees over FSEvents,
`kqueue`, `inotify`, `ReadDirectoryChangesW` and polling. This page says how it
is put together and why: the layers, who owns which state, what always holds,
and the decisions that shaped it. The README says what it does and how to use
it.

## The claim

A program written against `Watcher` sees the same events whichever mechanism is
underneath. Where a mechanism cannot give the same thing, the difference is not
hidden and not guessed at: it is a predicate the program can ask before it
depends on it (`pairsRenames`, `reportsRootMove`, `reportsCloses`,
`prunesIgnored`, `tracksCheckpoint`), and each answer is absolute, so a caller
can `switch` on it without a fallback arm. A kind of event that silently meant
nothing on four backends out of five would be worse than no kind at all, so
`closed` is off by default and `reportsCloses` says who can tell.

The contract is held by test, not by promise. One suite runs once for every
backend the target can execute, and the polling backend, which is built and
selectable everywhere, is held to the same assertions on the same machine. A
behaviour only a kernel backend has is a behaviour a caller cannot rely on, so
it does not belong in the contract.

## Layers

From the top, as `ci/layers.zig` lists them from the bottom:

```
 watcher            Watcher: the set of watches, their ids, poll, wake, pending watches
 platform backends  FsEvents, Kqueue, Inotify, Windows, Poll, and which of them a target has
 operation contracts  the results watcher and backends share
 watch trees        Tree (a registration per node), Links (followed symbolic links), Budget (entries per directory)
 history            ChangeLog: what `poll` handed out, for `since` and `sync`
 batching           Batch: the events of one window, coalescing, holds, the ceiling
 configuration      Options, AddOptions
 snapshots          Baseline, Checkpoint
 baseline storage   the versioned, checksummed file format
 records            Snapshot (a directory's listing), checkpoint records, FSEvents records
 event contracts    Kind, Event, WatchId, Backend and the predicates
 path policy        CompiledFilter
 primitives         timing, path, path tree, walk, buffer sizing, filesystem facts, name identity, Filter, trace
```

Each layer imports only the ones below it. The rule is not a convention:
every production source has exactly one place in that list, and gantry's lint
fails a source that imports upward or has none.

The decoders of bytes someone else wrote (the `inotify` read, the
chain `ReadDirectoryChangesW` leaves, an FSEvents delivery) are files of their own,
compiled on every target. A parser is fuzzed, and a decoder that only exists on
one operating system can only be fuzzed there, which for a backend whose host is
a CI runner would be nowhere a change is written.

`backend.zig` writes the union of backends out per target instead of
generating it, because the set really differs per target and a reader should
see which. A comptime check holds `supported` equal to what the union contains.

## One owner per state

| State | Owner |
|---|---|
| The watches, and the ids issued for them | `Watcher`; ids come from a checked counter and are never reissued, and a watcher that has issued them all refuses the next `add` |
| The events of one window; coalescing; what is held back; the ceiling | `Batch` |
| Entries counted per directory, against `max_dir_entries` | `Budget` |
| A registration per directory of a recursive watch (`kqueue`, polling) | `Tree` |
| A registration per directory of a recursive watch (`inotify`) | `Inotify`: by kernel descriptor in `wds` and by path in `places`, which owns the paths; every change is made to both or to neither |
| A directory's last listing, to name what changed by comparison | `Snapshot` (kept by `kqueue` and polling; `inotify` is told the name and keeps none) |
| Which symbolic links a watch follows, by device and inode or volume and file id | `Links`, and nowhere else: no backend knows links exist |
| What a pattern matches | sweep, through `CompiledFilter`; `Filter` is data a caller fills and owns nothing |
| What a filesystem does with names | `filesystem` and `identity`, measured per root and per directory |
| The FSEvents delivery buffer | the delivery `Sink`, behind an aegis lock the system's thread and `poll` share |
| The history an FSEvents checkpoint resumes from | `Checkpoint.History`, a shared revision a checkpoint leases rather than copies |
| A tree as it was, for answering an overflow or a restart | `Baseline`, the caller's; its file is written through airlock |
| What `poll` handed out, for `since` and `sync` | `ChangeLog`, behind its own lock, made at `init` where `Options.history` is set |
| How another thread ends a blocked `poll` | The watcher's `reactor.Wake`, made at `init` and only signaled after |
| How a backend waits, and the arithmetic on timeouts around it | `timing`, over reactor's `waitAny`; the backends hold no clock arithmetic of their own |

`Watcher` is not thread-safe, and only three of its fields are touched by
another thread: the `woken` flag and the `Wake`, by `wake`, and the history, by
`clock`, `since` and `sync`. `wake` never reads the backend's state, because
reading any of it, even to learn which backend this is, races with the polling
thread's writes. `woken` is the fact and the `Wake` only ends a sleep, so a wake
that finds nothing waiting is kept by the flag, and the object it left set costs
the next wait one early return that the loop absorbs.

## What always holds

- **lookout starts no thread and calls nothing back.** Everything happens on the
  thread that calls `poll`. On Apple targets the system delivers on a dispatch
  queue it owns; that thread copies each path and its flags into a fixed
  buffer under a short lock and signals a `reactor.Wake`, and nothing else.
  A test counts allocations made while that lock is held: there are none.
- **`std.Io` is never stored.** `init`, `add`, `remove`, `refilter`, `poll` and
  `deinit` each take the `io` they go through; `init`'s only makes the object
  `wake` sets. A baseline keeps its allocator and takes `io` per call; a
  checkpoint can outlive its watcher.
- **`poll` is a cancellation point on every backend, and a cancellation never
  costs an event.** Kernel backends read what the kernel handed them under
  cancel protection, because an event read and not yet recorded would be lost;
  the wait for the descriptor to have something takes nothing, so it alone is
  open to a cancellation, and one that lands anywhere else is reported after,
  with the batch intact for the next poll.
- **Loss is a notice, never silence.** A kernel queue that overflowed, a buffer
  that filled, a directory past `max_dir_entries`, a window past `max_events`
  and a watch the system had no room for all become `overflow` or `unwatched`
  events against the watch root, and an allocation failure that may have cost
  events does the same on the next `poll`. Those two kinds bypass every wait
  and outrank ordinary changes.
- **One watch's failure is never another's.** A path the system will not have
  read is a loss of the watch it is in, reported against it once, and not an
  error of `poll`: everything found or queued beside it is handed out in the
  same or the next `poll`. Memory and a cancellation are the errors, being no
  answer about a path.
- **Only a refusal that lasts ends a watch.** Gone, not a directory and not
  this process's to read are about the path: `unwatched`. No descriptor, no
  memory and a failed read are about the moment: `overflow`, the watch stays,
  and the look is made again on the watcher's own deadline, one second doubling
  to sixteen, which bounds a `poll` with no timeout. `src/refusal.zig` draws the
  line for every backend, for followed links, pending watches and ignore files.
  An error nobody has a name for passes, but for the next read of a Windows
  watch: one never posted is a watch that never speaks again. The per-user
  watch limit on Linux lasts, being an administrator's to raise. `Event.refusal`
  carries the reason, so that limit does not read as a path refused, and the
  system's own code where lookout has no name for it. A file below a root that
  `kqueue` has no descriptor for is `unwatched` as well, once and for that file
  alone: its directory still reports, and an `overflow` would have a tree larger
  than the descriptor limit walked over and over.
- **Every change within a watch's scope and filters made after `add` returns is
  reported**, subject to coalescing: one event per watch and path per window,
  keeping the most significant kind (`attributes` < `modified` < `closed` <
  `created` < `existing` < `renamed` < `removed` < `overflow` < `unwatched`).
- **An event slice and its paths belong to the watcher until the next `poll`
  or `deinit`.** A `poll` that failed handed nothing out, and what it gathered
  is the next one's to return.
- **Kernel spellings are kept as they came.** Event paths and canonical roots
  are the kernel's; `WatchInfo.requested` keeps the caller's root. lookout makes
  no guess about Unicode equivalence or case that no query established.
- **A returned error set is one for all backends.** The backend is chosen when
  the watcher is made, not when the program is compiled, so a set per backend
  would be a set per value of an option.

## Decisions

### Backends

- **FSEvents is the Apple default, and `kqueue` an opt-in.** FSEvents recurses in
  the kernel, so a tree costs one stream and no descriptors; it names the entry
  that changed; it pairs the two halves of a rename; and it alone can say what
  happened before the watch existed. `kqueue` answers faster on a small tree
  but splits a rename in two and holds a descriptor per
  directory and per file. FSEvents has a measured system-delivery floor of
  about ten milliseconds even with `latency` zero, and the API says so rather
  than promising what the system will not give.
- **The backend is chosen per watch under `auto`.** A network or FUSE filesystem
  gets polling, since notification APIs do not see changes made elsewhere; local
  watches in the same watcher keep the native backend, and a watcher holds a
  polling registry beside it for the ones that do not. The type is measured
  with `statfs`/`statvfs`, or drive type and the remote-device flag on
  Windows. A failed or unavailable query reports `unknown` and keeps the
  default; an explicit backend choice is always kept.
- **Polling is a backend, not a fallback.** It needs nothing from the kernel, so
  it covers every target without a mechanism and every filesystem the mechanism
  cannot see, and it lets one suite hold every backend to one contract. A
  conservative tick checks entries whose times are not strictly older than their
  snapshot by content until they age, so a change within the timestamp's
  granularity is not missed.
- **FSEvents subscribes first and seeds after.** Its stream starts before the
  walk that tells an existing path from a new one, so a change made while the
  walk runs is in the stream, and `add` returns once the stream runs: the walk is
  taken by `poll`, a slice of about two milliseconds at a time between
  deliveries, one directory listing at a time (`walk.Walker`). Seeding is kernel
  bound, about 58 ms per 50,000 files, which a large tree paid inside `add`
  before. What the walk has not reached is decided by the file: born at or
  after the stream started is a creation, changed since is a change, untouched
  since is history the stream replayed, gone is a removal. An entry the walk
  itself reads as changed since the stream started is left to that change's
  record. A new filter has the tree walked again, and what was made between the
  two, whose record the filter before may have told, dropped or not seen yet, is
  known as there: its next record is its creation if the file is as the walk
  found it, and otherwise what changed. A directory that cannot be listed is a
  hole in the walk and an `overflow`; one refused only for the moment is put off,
  what is in it still decided by the file, until a later `poll` lists it. The
  times are the filesystem's, against the system's real-time
  clock, which APFS stamps in nanoseconds and never behind (measured); a volume
  with coarser stamps widens the window by its grain, so the doubt goes to
  reporting. A resumed watch is walked inside `add`, since the comparison with
  its checkpoint's baseline is what it reports first, and a watch still walking
  has no checkpoint. A loss has the place it was in walked again the same way,
  what was known there let go of first, since what the lost records said is in no
  memory: `overflow` is told at once, the walk tells nothing, and a change after it
  is judged against what is there and not against what was. However many losses
  come, a watch has one walk. The other backends walk to subscribe (a registration per
  directory), so their walk stays inside `add`.
- **A mount is told by the kernel's notice and the mount table, not by FSEvents.** A
  stream on one device, which every watch has that can be resumed, has no record of a
  volume mounted below its root nor of its own being ejected. The kernel says of every
  mount on the machine that there was one (`EVFILT_FS`), and `getfsstat` says which,
  from memory: no volume is asked, since one on a server that has gone would hold the
  look up, and no descriptor is held on any. The notice is asked for before the table is
  first read. An unmount has the table read at once, on the delivery queue: a volume
  that takes another's path can take its device number too, and only having seen the
  place empty tells the two apart. A mount below a recursive watch is an `overflow` and
  a stream of the whole host. Where the watch does not go into the mount point, by its
  depth, its filter or not being recursive, there is nothing to tell. A volume mounted
  over the watched path, or over a directory above it, is `removed`, as is the ejection
  of the volume the path is on: the watch is on what the path named, which the path no
  longer leads to.
- **`kqueue` and polling compare listings**; `inotify` and Windows are told the
  name. The comparison is the same one `Baseline` offers the caller, kept by the
  watcher instead. A directory that may no longer be listed is let go of as
  `unwatched`, the watch ending where it is the root: the caller knows whether
  the path is worth another `add`. One refused only for the moment keeps its
  listing, so what changed meanwhile is found by the comparison that succeeds.
- **fanotify is left out**: it needs `CAP_SYS_ADMIN`, which a library cannot ask
  of its program.
- **`inotify`'s registrations are lookout's to keep, so an overflow remakes
  them.** The kernel watches an inode and lookout keeps the name each watch has
  for it, moved by the records that say so. When the queue overflows those
  records are lost, so each recursive watch is walked again before `overflow`
  is handed out: the caller looks at the tree once, and everything after its
  look is reported. A root found gone from its name ends the watch as
  `unwatched`, since the record that would have said how is lost too. A
  directory the walk may not list is a hole in its watch, or the end of it at
  the root, and the walk goes on: the record that asked for it is the whole
  watcher's, and failing it would leave every record behind it unread. One
  refused only for the moment has the tree walked again later, and `overflow`
  said again once it is whole.
- **On `inotify` a watched root's own name is asked about.** The kernel tells an
  inode's watch that the inode was deleted once the last process that has it
  open lets go of it, which can be never. What it says at once is that a file's
  number of names changed, and, in the directory that held it, that a directory
  was removed. So a watch on a file looks at its path at the one, and a watch on
  a directory has the directory it is in watched too, for removals alone. One
  that is not this process's to read, or past the user's limit, is gone without:
  the removal is then told when the last process lets go. The
  record of a file is the same for its other metadata, and the file can have
  moved since: where it is not at its name, `removed` is said once no record of
  a move came within the moment that half a rename is held for. A
  file has as many names as links, and one of the others going or moving is
  `attributes`.
- **What `inotify` has registered is found by path without a pass over it.** A
  record names a descriptor, and what it means is about a path: the directories
  below one that moved, whether a watch still has the one an entry count is
  for. `PathTree` keeps values by path with each directory linked to what is in
  it, so either costs what is there. A map from watch and path alone, which is
  what `Tree` has, finds one path and not what is below it; `Tree` links its
  nodes to one another for that, and can, since each was listed in one that is
  still there. Here a directory can go before what was below it is let go of,
  and a watch can have two descriptors at one path until a record is read, so
  the links are between paths and not between registrations.
- **`ReadDirectoryChangesW` is one outstanding read per watch**, held through
  reactor (`kernel.Overlapped`), on a handle opened with `FILE_SHARE_DELETE` so
  watching a directory does not stop anyone deleting it. Every read signals one
  `Wake` as it ends, so a `poll` waits on two whatever the number of watches,
  and the reads and their buffers stay the watcher's: no timeout or cancellation
  takes one back with its records in it. A wake is not a descriptor there, so
  `fd` is null. A read completed with zero bytes means the kernel's
  buffer filled, and is `overflow`. A rename of the watched root happens in the
  parent, which the watch is not on, and is `silent`; the answer is a
  predicate, not a surprise.

### Events and waiting

- **Three windows, each answering a different question.** `latency` merges what
  arrives together after the first event and reports the most significant kind.
  `settle` holds `modified` until the file has stopped changing, and nothing
  else, since a creation, a removal and a rename are facts about a name rather
  than contents. `debounce` holds every ordinary change until the path has been
  quiet and reports the kind seen last, which is what a caller rebuilding from
  the end state wants (a file created and removed in one window is one
  `removed`, removed and recreated one `created`, which coalescing by
  significance cannot say). `debounce` supersedes the other two. `attributes`
  is the least of the kinds in all three: it ends no hold, lengthens none and
  replaces nothing held, since a write followed by a change of mode is still a
  file to be read again, and an editor's save ends with one.
- **A delivery is in the order in which things happened**, because an event with
  `from` cannot be applied without one. Merging keeps one event for each path,
  so its place is that of the change it tells: a name's when it came or went,
  contents' when they last changed, and a held path's when it changed and not
  when it fell due. A name that a rename took away and that is there again is
  another thing, so what is told of it is what happened after the rename,
  whatever the ranks say. The window is sorted once, as it is handed out, and
  not at all where it is in order. FSEvents delivers in no promised order, and
  its records are taken as they come.
- **A hold goes where its path goes.** A rename moves what is held of the path
  under `settle`, and of every path below it in both modes, to the new names:
  the write is still untold, and the old name is not there to be read. The room
  is taken and every new name made before the rename is recorded, so memory
  that runs out leaves both undone. It costs a look at each held path for a
  renamed directory, and a look-up for a file.
- **A held path has a deadline of its own**, and the wait is the shorter of the
  caller's timeout and the next one due, so a `poll` with no timeout cannot
  sleep through a deadline the watcher set itself. A backend waits until the
  batch has *changed*, not until it has grown, for the same reason.
- **Time is `Io.Duration` and `Io.Timeout`, and the rounding is reactor's.** A
  backend waits through `reactor.waitAny` on its descriptor and the watcher's
  `Wake`, which rounds up so a wait never ends before its deadline, and an
  expired timeout still gets one non-blocking look, so a zero duration makes a
  check.
- **Every wait is reactor's, and what a cancellation can do follows.** On a
  reactor runtime the wait is an operation of the task's own loop: it holds no
  thread and a cancellation ends it. On any other `std.Io` it is the calling
  thread's: one wait through the `Io`'s concurrent batch where it has one, which
  a cancellation ends too, and otherwise, and on Windows, a wait of a few
  milliseconds at a time that looks for a cancellation between, which costs a
  wakeup in each.
- **`wake` is the one way to let go of a blocked `poll` from another thread.**
  It sets a flag and signals the `Wake` every backend's wait includes; a wake
  that lands between two polls is kept for the next, which is why a task stops
  with a flag it reads between polls plus a `wake`, and not with either alone.
- **A rename is `renamed` with `from` where the backend pairs it**, and
  `removed` plus `created` where it cannot. A name a filter excludes is
  treated exactly as a name outside the watch, so a file saved by writing an
  excluded temporary and renaming it over a watched name is `created`, and an
  event never names an excluded path. FSEvents records carry no identity: two
  halves are one rename there unless the file at the new name is known not to
  be the one last seen at the old. Where the system has delivered one half
  alone, it is asked for the rest, and that half is told as a removal or a
  creation once a fixed moment is over, whatever the system answered: that it
  has nothing more says nothing of what is on its way. A rename whose second
  half comes later still is told as both. A watch waits for one
  half at a time: where a second comes alone meanwhile, the first is `removed`
  or `created` by itself.

### Trees, links and filters

- **Pending watches.** A path that does not exist yet is registered on its
  nearest existing ancestor and promoted when it appears, under the id the
  caller already holds. Several can wait in one folder.
- **Symbolic links are not followed unless asked, and then by identity.** With
  `follow_symlinks` a link to a directory is watched as if the directory were
  there; a link into a directory the watch already reaches, or into one holding
  such a directory, is not followed, so a cycle is never walked and no
  directory is reported under two names. The decision is by device and inode,
  or volume and file id, never by path. Each followed link is a registration of
  its own, made with whatever backend the watcher uses, and `Links` spells what
  it reports under the link, so no backend learns that links exist. At most
  `max_followed_links` are followed; one past that is `unwatched`. A look at the
  followed links asks each where it leads once: what changes meanwhile is told
  by an event of its own, and the next look is for that. A watch that
  follows links produces no checkpoint, since its history is not the log's.
- **Patterns are git's, and matching is sweep's.** One grammar for every site
  that matches a path, so an exponential matcher is closed by
  construction and `a**/c` means what git means. A pattern git refuses is
  `InvalidPattern`. A watch's patterns are compiled into sets that answer for a
  path in one pass over it, whatever their number. lookout keeps the
  include/exclude policy and the predicate.
- **Ignore files are read as git reads them, by sweep.** `Filter.ignore_files`
  stacks a watch's `.gitignore` files with sweep's `ignore.Checker`: the files
  above a path read when it is first asked about, none inside an excluded
  directory, a deeper file over a shallower one. One reading per watch, which
  the watcher owns and every filter compiled for the watch shares. The caller's
  patterns and predicate are asked first and win. An event naming an ignore
  file is the signal it changed: it is noticed where each backend turns kernel
  output into an event, before the filter drops anything, never by a walk, and
  the watch is refiltered against what the files now say. An `overflow` is that
  signal too, since the event may be among what was lost. An event that says
  something came to a name or went from it has what was read there and below let
  go of (sweep's `Checker.forget`), before anything is asked of what is there
  now: a directory moved away takes its files along, and no event names them.
  FSEvents promises no order, so a change below a directory that is told before
  the directory's own is judged by the files of the one before it. A file that cannot be
  read counts as absent and is listed; a read that runs out of memory fails the
  operation that asked, never answering kept. Below a followed link the files
  decide what is reported, not what is walked: the link's walk filter is a
  predicate with no `Io`. Baselines read none, as they store no predicate.
- **Excluded directories are pruned where lookout recurses** (`inotify`,
  `kqueue`, polling): never opened, never registered. Where the kernel recurses
  (FSEvents, Windows) the filter can only drop the events; `prunesIgnored` is
  that difference.
- **Name matching follows what was measured.** Case sensitivity is read per
  volume (Darwin), per directory flag (Windows) or per supported
  filesystem/directory flag (Linux); normalization is unknown wherever no query
  establishes it. Unknown selects exact spelling and sensitive matching. The
  measured facts and the caller's policy are separate things: `AddOptions.identity`
  overrides the policy without changing what is reported, and `Filter.case` and
  `Filter.normalization` are independent preferences, with `.nfc` meaning
  canonical equivalence on composed scalars.
- **Entries are budgeted per directory, not per watch**: a recursive watch over
  twenty directories of three hundred entries is twenty directories inside a
  budget of a thousand. Every backend reaches the same signal, `overflow`, by
  its own route, so the code a caller writes to handle it is one. An `overflow`
  has a caller walk the tree, and lookout read the ignore files and look for
  links again. So a backend the kernel names every entry for, which has missed
  nothing, says it to each watch once as the directory goes past the budget and
  once as it comes back, and one that lists says it for each listing cut short.

### What is told

- **What exists is told from what the backend took as there.** With
  `AddOptions.existing` a watch tells its root and every entry it covers as
  `existing`, before any change. The list is not a second walk beside the
  backend's: an entry listed by one and unknown to the other could go without
  a word. Each backend tells the listing it judges the next change against, so
  a path told is a path whose going is told too. Why nothing falls between the
  list and the first change:
  - *`inotify`*: a directory is registered before it is listed. What is made or
    removed after the registration has a record in the queue; what was there
    before is in the listing.
  - *`kqueue`*: a directory is registered before it is listed, and the listing
    is the snapshot the next one is compared with. A change after it differs
    from the snapshot.
  - *polling*: the listing is the snapshot, and there is nothing else.
  - *FSEvents*: the stream starts before the walk. The walk is made whole
    before any record is read, and remembers what it tells with its metadata: a
    record that finds the entry as the walk did is of something told already.
    Where the entry's times are too fresh to show a later write, nothing is
    compared and the record is told.
  - *`ReadDirectoryChangesW`*: the read is posted before the walk. A removal has
    a record whatever the walk saw.

  A file written while the watch was being added is told as existing whatever
  the system says of the write: the caller hears of it after `add`, and reads
  what is in it then.

  The doubt goes one way. An entry made while the watch was being added is told
  once where the two can be told apart, and again as its change where they
  cannot. One look at the system's queue goes into the window that tells the end
  of the list, where `existing` outranks `created` and is outranked by
  `renamed` and `removed`; what a longer queue holds is told as changes after
  it. `max_events` does not cut the list: it comes over as many polls as it
  takes, and no change is read before its end.
- **The kinds are a watcher's.** `Options.kinds` says which ordinary changes are
  told. A kernel is asked once for an object several watches share, and a window
  merges what several watches see, so the choice is made once for both. A kind
  left out is dropped before the window merges, so a file made and written is
  `modified` to a caller who asked for writes alone, where the system says both.
  A rename not asked for is the removal and the creation it is made of. Where
  the kernel can be asked it is: `inotify` for writes, closes and metadata,
  `kqueue` and Windows for metadata. Creations, removals and renames are always
  asked for, since lookout keeps its registrations by them, and FSEvents takes
  no such choice. Some things are told whatever was chosen: a loss, what exists,
  and the watched path itself going or moving, which ends the watch.
- **Depth is the filter's.** `Filter.max_depth` counts components below the
  root. It is the same two questions a pattern answers, whether a path is told
  and whether a directory is walked into, so every backend has it by asking what
  it already asks, a `refilter` moves it, and links and baselines keep to it. A
  directory at the limit is told and not walked into: the one case where a path
  is told that nothing below is wanted of. `recursive` stays what it was: what is
  asked of the system.
- **Polling compares contents on every scan only when asked.** Times are
  trusted once they are older than a tick could hide. A file system that does
  not keep them, or a writer that puts them back, needs
  `Options.poll_contents`: the largest file read whole on every scan. It is a
  size because the cost is one: each such file, read each interval.
- **Windows says what a removed entry was, where it can.** The directory read
  asks for the extended records, which carry the entry's attributes, and takes
  the plain ones on a system that has no such call or a file system that refuses
  it. Both layouts are decoded by one walk, compiled and fuzzed everywhere. An
  extended record saves the `stat` every record cost before, and is longer, so
  the buffer is twice what it was by default and holds about as many.

### Answering a loss

- **`overflow` says the record is incomplete, not what was missed**, because
  nothing underneath knows. A `Baseline` makes the question answerable: seeded
  when the watch is taken, `diff` reads the tree again and returns the
  creations, modifications, attribute changes and removals since the last look,
  at the cost of one listing and one `stat` per entry per directory. It does
  not follow links, so for a watch that does it answers for the tree and not
  for what lies below its links.
- **A baseline can be saved and loaded on every backend**, so a restart can ask
  what changed while the program was away, with one walk. The file is versioned
  and SHA-256 checksummed, the checksum checked before any JSON is read. It is
  written through airlock: a temporary beside the destination, renamed over it,
  so a reader sees the old file or the new one, and durably (the temporary
  synced before the rename and the directory after) when asked. A file made on
  another platform, root, scope, budget or set of patterns is refused as
  `ForeignBaseline`, and a predicate filter, which cannot be stored, as
  `UnsupportedBaselineFilter`; the format refuses what it does not know.
- **A checkpoint is FSEvents' log, resumed.** Where the system keeps a
  persistent log, a checkpoint holds each watch's volume and log identity, its
  cursor, the changes read but not yet handed out, and the path baseline the
  watch knew, so a resumed watch reports a deletion since the checkpoint once,
  whatever order the records arrive in. Capture leases a shared revision rather
  than copying the tree; a path removed since is a tombstone kept until no
  lease can see it, and freed only on the watcher's thread, so a thread that
  merely drops a checkpoint never uses the watcher's allocator. A changed volume
  or log is `InvalidCheckpoint`; other backends return null. A checkpoint is
  taken after the events were processed, so a crash replays rather than loses.
- **Neither a baseline nor a checkpoint recovers transient changes** absent from
  both snapshots. lookout does not turn overflow recovery into a history.
- **A history answers git's file-monitor question, in memory.** With
  `Options.history` the watcher keeps each path `poll` handed out, once, with
  the tick it last did, so `since(clock)` is a lookup and not a walk; a clock is
  the watcher's random epoch and a tick, so another watcher's, or one from an
  earlier run, is refused rather than misread. It answers only for what a watch
  saw whole and says null otherwise: the clock before the watch was added or
  refiltered, before an overflow or a failed allocation, before the history
  forgot its paths at the `history` bound; never once the watch stopped or has
  an `unwatched` hole. A history over a watcher's lifetime is what this is; one
  across restarts is a checkpoint's or a baseline's.
- **`sync` is git's cookie.** An answer covers what `poll` has handed out, and
  a write made just before the question may still be in the kernel or the
  coalescing window. `sync` writes a file of the watcher's own where the watch
  reports and waits, on a condition another thread signals, until `poll` has
  handed out its creation and then its removal: the kernel backends deliver in
  order, but for FSEvents, which promises none and on a loaded Mac can hand out
  a change after a later one, and a polling registration scans whole after the
  creation was seen. A change `settle` or `debounce` holds back is not waited
  for: the history is told its path as the file is seen, so `since` names it
  before `poll` does. A watch that loses changes or stops ends the wait, since
  the file may be among what was lost, and no clock from before is answered for
  any watch the file is under: another one may not have come as far as the file.
  The files are recognized by the epoch in their names and never handed out,
  even after a wait gave up. The history is read and written under a blocking
  lock, because the question comes from a thread that is not the poller's.

### Tests

- **Counts and fakes before peers.** Resource cleanup, allocation under the
  delivery lock, cancellation, settling, filters and pending paths are tested
  on shakedown's clock, fault injection and counting allocator; the durable
  save's syncs are counted and failed through airlock's test seam.
- **Parsers are fuzzed** from any host, because their files compile everywhere.
- **Speed claims are ceilings, not rows.** `bay bench` holds each claim
  (a change reaching a blocked poll, a rename then delete, a cancel before a
  poll, a wake from a thread, stopping by flag) to its ceiling on every backend
  the target has, in ReleaseFast, on a quiet machine. CI runs each once with
  `--smoke` and judges nothing.
- **No environment is read.** A program that names the `lookout` scope at the
  debug level in `std_options.log_scope_levels` gets one `std.log` line per
  backend decision; one that does not compiles them out.

## Left out, and why

- **Guaranteed delivery of every intermediate write or rename.** The mechanisms
  coalesce and drop; lookout reports the end state and says when it lost track.
- **A history of transient changes** after an overflow, or on a backend with no
  persistent log.
- **An application event loop or a rebuild policy.** `fd` hands out a pollable
  descriptor where the backend has one, and `wake` and `poll`'s timeout cover the
  rest; what to do with an event is the program's.
- **fanotify**, for its privilege.
