# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.13.0] - 2027-01-01

### Breaking

- lookout is on reactor 0.14 and strand 0.21: a program that uses either beside it moves to it.

### Changed

- Pins strand 0.21.0 and reactor 0.14.0; developed on preflight 0.28.1.

## [0.12.1] - 2026-12-31

### Changed

- Pins reactor 0.13.2; developed on preflight 0.28.0.

## [0.12.0] - 2026-12-31

### Breaking

- lookout is on strand 0.20: a program that uses strand beside it moves to it.

### Changed

- Pins strand 0.20.0 and reactor 0.13.1; development on preflight 0.27.3.

## [0.11.0] - 2026-12-30

### Breaking

- `lookout.Kind` takes in `existing`. A `switch` over every member names it too; a watch that does not ask for it never tells one.
- `lookout.Watcher.Options.report_closes` is gone: write `.kinds = .{ .closed = true }`.

### Added

- `lookout.Watcher.AddOptions.existing`: a watch tells every path that is there, as `Kind.existing`, before any change, and nothing made, changed or removed while it was being added is left out.
- `lookout.Filter.max_depth`: how many components below its root a watch goes. A directory at the limit is told and never opened or registered. Baselines and checkpoints keep it, and are refused where it is another.
- `lookout.Watcher.Options.poll_contents`: files up to this size are compared by content on every scan of a polled watch, for a file system whose times do not say that a file was written.
- `lookout.Watcher.Options.kinds` and `lookout.Kinds`: which changes a watcher tells. `inotify` is asked for writes, closes and metadata, and `kqueue` and Windows for metadata, only where they are chosen; the rest is dropped before it can outrank a chosen kind in the same window.

### Changed

- On inotify, `lookout.Watcher.add` of a directory, which has the directory it is in watched too, fails with `FileNotFound` where that one is gone, with `SystemResources` where the kernel has no memory for the watch, and with `Unexpected` where it refuses for a reason lookout has no name for. Where that one is not this process's to read, or is past the user's limit on watches, `add` succeeds, and its documents say what is told later for it.
- On Windows 10 1709 and later, `removed` of an entry in a watched directory says whether it was a file or a directory, where the file system says so. It was `Target.unknown`. What a changed entry is comes with its record and no longer costs a `stat`. The records are longer, and the default of `Options.buffer_bytes` there is 128 KiB, twice what it was.
- The events of a `lookout.Watcher.poll` are in the order in which what each tells happened, on every backend but FSEvents, whose own order is not promised. `mv log log.1` and a new `log` in one window are the rename and then `created`, also where `log` had changed before.
- With `settle` or `debounce`, a file that is written and then has its mode or times changed is `modified`. `attributes` neither ends the wait of a held change, nor has it wait longer, nor takes its place, whatever kind that is.
- The documents of `lookout.Kind.renamed` and the example of a program that keeps an index say that a renamed path may have been written as well, and read it after the move.
- On inotify, FSEvents and Windows, a directory past `lookout.Watcher.Options.max_dir_entries` is an `overflow` once when it goes past, and once when it is within the limit again. Changes in it are told as in any other.
- With a filter, looking for links to follow, beginning a watch on a path that was waited for, and `lookout.Watcher.refilter` ask the system once how a directory compares names, and not once for each entry or change in it.
- With `follow_symlinks`, a tree that appears under a watch is listed once for the links in it, however many of its directories one `poll` tells.
- Pins aegis 0.7.0, airlock 0.11.0, sweep 0.6.1, reactor 0.13.0 and strand 0.19.0.

### Fixed

- With `settle`, a file that is written and then renamed before it was quiet is `modified` under its new name, after the rename. What is held, by `settle` or by `debounce`, of the paths below a directory that is renamed is told under their new names too.
- A path renamed away and made again in one window is `created`, after the rename where that is told.
- On FSEvents and Windows, a rename whose two halves the system delivers apart is told as `renamed` where both reach the watch within the wait for the second. It could be `removed` at the old name and `created` at the new one, and still is on macOS where the system delivers the second half later than that: nothing is lost then but the pair.
- On FSEvents, a watcher with several watches waits for the other half of a rename in each of them. A change in one could end the wait of another, whose rename was then `removed` and `created`.
- With `Filter.ignore_files`, a directory made at a name another had, or moved to it, is judged by its own ignore files, and one that is moved keeps its own under its new name.
- An ignore file is known by its name as the volume compares names: where case is folded, a change to `.GitIgnore` is a change to the rules as one to `.gitignore` is.
- `lookout.Watcher.sync` deletes the file it writes also where a cancel comes as it does, and is then `Canceled`.
- On FSEvents, `lookout.Event.refusal` of an `unwatched` that a checkpoint keeps is there for the watch that resumes from it.
- With `follow_symlinks`, a `lookout.Watcher.poll` ends however often a followed link is changed while it runs: each is followed anew once, and again when the later change is told.
- With `debounce`, a path renamed twice before it was quiet is one `renamed` from its first name to its last, and the name between is `removed`. A path renamed back is `modified` there.
- On Windows, a read that ends in the moment it is posted is reported. Its changes were dropped and no further read was posted, so the watch said nothing ever after.
- On inotify, `poll` ends at its timeout, at `wake` and at a cancel while the other half of a rename is awaited and programs write without pause. That wait is over in about a tenth of a second, however much there is to read.
- On inotify, `lookout.Watcher.refilter` fails where the system refuses to say more of the watched path, and the watch keeps the filter it had. A filter that begins to read ignore files, on a watcher that does not tell `modified`, was taken as if it were in force, and a write to the path's own ignore file was then not heard.
- On inotify, a watched path moved just after a change to its metadata is `renamed`, whether or not one read brings both. A watched file removed while a process has it open is `removed` within some hundredths of a second where nothing else changes, and a tenth of one where something does.
- On FSEvents, what changes after an `overflow` is told for what it is. What was made while records were lost and then removed was not told, nor was a file or directory made where one of the same name had gone in the loss. The part of the tree the loss was in is walked again by the next `poll`s, and `lookout.Watcher.checkpoint` answers null until that is done.
- On FSEvents, a directory that takes the name of another, by a swap or by a move over an empty one, is told: `removed` at the name, which asks for another look at it, as for a directory deleted and made again. Nothing was said, and a removal of what had come with it was not told either. A file and a directory that swap names are told at both.
- On FSEvents, a watch on a file says `removed` when the directory the file is in, or one above it, is moved or deleted, and `created` when the file is at its path again. It said nothing then or ever after.
- On FSEvents, a volume mounted or unmounted below a recursive watch is an `overflow` of the watch, and what is on a mounted one is watched. Nothing was said of either unless the watch crossed a volume when it was added, and then of the first mount alone.
- On FSEvents, a watch whose volume is ejected, or whose path another volume is mounted over, says `removed`, once, and is over. It said nothing. No descriptor of a watcher keeps a volume from being ejected.
- On Windows, a `poll` that reads both that a watch can no longer be read and that one of its ignore files changed reports the first and leaves the second. It was illegal behavior.
- On `kqueue` and on a polled watch, a directory replaced by another at its name is `removed` where the watch does not recurse, and at the last level of `Filter.max_depth`. It was told only where the watch goes into the directory.
- `lookout.Checkpoint.token` keeps a name that is not UTF-8, the watched path's own included, as its bytes. It was illegal behavior, for a watch on a file system that lists one. Earlier versions refuse such a token.
- On FSEvents, a watch resumed from a checkpoint no longer says `created` for good of a path that was made and removed while nobody watched: `removed` follows. The removal was not told, nor that of a path made meanwhile and removed before the system's log was read back.
- On FSEvents, a watched directory that is moved away or deleted, and made again at its path, is watched for what is in the new one. What the old one held was still taken as there.
- A watch with `.pending` on a path with a name longer than the file system's names may be waits as for any path that is not there, whatever the build mode.

## [0.10.1] - 2026-12-27

### Changed

- Pins reactor 0.11.3.

## [0.10.0] - 2026-12-25

### Breaking

- `Baseline.SaveError` takes in `BaselineTooLarge`: `Baseline.save` refuses a tree whose file would pass the 256 MiB `Baseline.load` reads, and the file it was to replace stays. It wrote it, and `load` then answered `InvalidBaseline`. A `switch` over every member names it too.

### Changed

- Pins airlock 0.9.0, sweep 0.5.0, aegis 0.6.0, reactor 0.11.1 and strand 0.18.0.
- The first `poll` after an `add` that resumes from a checkpoint takes time in proportion to the changes made meanwhile. With tens of thousands of files gone, it spent most of it moving the rest of the queue up by one for each.
- With a filter, a run of changes in one directory asks the system once how the directory compares names, where each change on `inotify` asked twice, at up to five system calls each, and each on Windows once or twice. Without a filter Windows no longer asks at all, and neither does any backend for a watch whose `AddOptions.identity` answers it.
- On FSEvents, a rename takes time in proportion to what is renamed, and a deleted directory to what was known below it. Each looked at every path the watcher knows, so saving a file by renaming a temporary one over it cost more the larger the tree, and deleting a tree cost the square of it. It takes some 16 bytes more for each path known, and one path more for each directory.
- A watch on a network or FUSE filesystem that `.auto` polls beside the native backend is looked at once a `poll_interval`, and once by a `poll` whose timeout is zero. It was looked at twice an interval, and twice more each time the native backend had something to say about another watch.
- On FSEvents, a directory that is deleted takes its entry count with it. The count was kept for as long as the watch, so a watch on a tree where directories come and go grew by one for each.
- On FSEvents, a file that was there when the watch was added and is deleted is looked up once, not twice.
- On `inotify`, a directory made or moved below a recursive watch, or let in by a new filter, is listed once and not twice.
- On `inotify`, a change to a file allocates nothing before it is recorded. Each one made three copies of its paths first.
- With `Filter.ignore_files`, whether to report a change to a file takes one match against the ignore files, where the system says that it is a file. It took four on `inotify`, three in a listing and two on FSEvents. What is reported is the same.
- With `settle` or `debounce`, a `poll` that wakes before anything held back is due looks at none of it. It went over all of it twice each time.
- With `follow_symlinks`, a change costs the same however many links the tree holds that are not followed. Each change was compared with every one of them, and so was each link when the watch was added, as in a `node_modules` made of links.
- A changed ignore file, or a `Watcher.refilter`, that leaves out many of the changes collected and not yet returned takes time in proportion to them. It moved all that followed for each one left out, so a `.gitignore` that names a folder with tens of thousands of changes in it held `poll` for seconds.
- On FSEvents, a `poll` that finds many files moved out of the watch, or into it, takes time in proportion to them. Each was compared with every one after it to find the other half of its rename: ten thousand files moved out at once were fifty million comparisons, which neither the timeout nor `wake` ended.

### Fixed

- `Watcher.since` after a `Watcher.sync` names a change that `settle` or `debounce` still holds back. `sync` returned while the change was held, and the answer left it out: a program took the file for unchanged. The path is named again once `poll` hands it out.
- `Watcher.sync` returns for a directory named through a symbolic link, as `/tmp` is on macOS. The watch reports its file under the kernel's spelling, which was not taken for the same file, so the call timed out.
- `Watcher.sync` waits for the removal of its file where two watches take the directory in. Both saying that the file was there ended the wait early.
- `Watcher.sync` returns when the watch loses changes, or stops, while it waits. Its file could be among what was lost, and the call then waited out its timeout, or for ever without one. `Watcher.since` answers null for a clock from before, of every watch the directory is in.
- `Watcher.since` answers null once a watch taken with `AddOptions.pending` has stopped, where its path turned out to be reached through a symbolic link. It went on answering that nothing had changed.
- With `follow_symlinks` and `settle`, a write to a file over 1 MiB below a followed link is one event on a watch that is polled. It was reported when the window closed and again some four seconds later.
- With `settle`, a file over 1 MiB on a polled watch whose modification time lies ahead of the clock is reported ten seconds after it was written. It was held until the clock reached that time.
- On `kqueue` and on a polled watch, a change in a directory past `max_dir_entries` is reported once. It was reported again by every look for as long as the directory stayed past it, and a new subdirectory there was let go of and walked anew each time. `Baseline.diff` said such a change again in every diff.
- A name the system lists twice while its directory changes no longer leaks memory on `kqueue`, on a polled watch and in a `Baseline`.
- A `Baseline` seeded with a directory past `max_dir_entries` says `overflow` in the first diff that finds the directory within it. The diff named files as `created` that were there all along, and said nothing. On `kqueue` and on a polled watch such a directory is likewise an `overflow` once more when it is within the limit again.
- On `kqueue`, a file that `only` leaves out and that appears after the watch was added is not reported when it is written to, and takes no descriptor.
- On a polled watch, a directory moved away while a file or a symbolic link takes its name is let go of. What changed in it was reported under the name it had left.
- On `kqueue`, a directory that holds more than `max_dir_entries` when it is first watched, at `add` or as it appears below a recursive watch, is a `Kind.overflow` of the watch. It was said only once an entry came or went there, and until then a write to an entry past the limit was not reported and nothing said so.
- On `kqueue`, what is made in a new directory while it is being taken into a recursive watch is reported. An entry made after the directory was listed and before it was registered was not, and nothing below a subdirectory among them was, until something else changed there.
- On `kqueue`, a file that has another hard link stays watched when that other name is removed or renamed. The watched path was reported as `removed` or `renamed`, and nothing that happened to it afterwards was.
- On `kqueue`, a file that is gone again before it could be opened, as the temporary one of a save is, is no longer an `unwatched` path. It was, and with `Options.history` that made `since` answer null for the watch from then on.
- On macOS, FreeBSD and the other BSDs, a named pipe that nobody has open for writing no longer holds up `add` and `poll`, itself watched or found through a link that is followed. The call waited for a writer, and neither `wake` nor a cancel ended it.
- On Linux, two directories that exchange names (`mv --exchange`) are both watched afterwards. One of them was not, with everything below it, and nothing said so.
- On Linux, a watched file or directory that is removed, or replaced by another, while a process has it open is `removed` at once. A file was `attributes` only, a directory was nothing, and `removed` came when the last process let go of it. A watched file whose other hard link is renamed stays watched. It was `renamed`, and the watch ended. `Watcher.fd` is readable for whatever is removed from the directory a watched one is in, which `poll` reports nothing of.
- On every backend but polling, `poll` ends at its timeout, at `wake` and at a cancel while a program writes without pause to files the filter leaves out. It went on reading for as long as they came, and a path held by `settle` or `debounce` was not handed out either.
- `poll` called where `std.Io`'s cancel protection holds cancellation back no longer returns `Canceled`. Every backend but Windows lifted the caller's protection for its wait.
- On Windows, a watch in which changes never stop no longer keeps the watches added after it from being reported.
- On Windows, a directory whose path is 260 characters or longer can be watched. `add` answered `FileNotFound`, and a watch added with `.pending` waited for ever once the directory was there.
- On Windows, a watch goes on when the thread that added it, or that polled last, ends: the system cancels what that thread had asked for, which was reported as the root being `removed`. It is an `overflow`. A root whose volume or share went away is `unwatched`, with the code of the system as `Event.refusal`, and no longer `removed`.
- On Windows, a watched file is `removed` once. When the directory it was in went too, it was `removed` again, as a directory. That is `unwatched` with the refusal `gone`, and says that the watch is over. An `overflow` of a watch on a file has the target `file`.
- On Linux, `.auto` polls CephFS, Lustre, GPFS, OCFS2, GFS2, OrangeFS and the shared folders of VirtualBox and VMware, and `capabilities` says `network` for them. They were taken for local, and what another machine or the host changed was never reported.
- On FSEvents, a file made after `add` while the filter left it out, and let in by a later `Watcher.refilter` or a changed ignore file, is known to be there: its removal is `removed` and a write to it `modified`. Its removal was not reported, and its next write was `created`.
- On FSEvents, a directory that cannot be listed while the watch learns what is there, at `add`, after a `Watcher.refilter` or as a tree arrives, is a hole in what it knows and no longer the end of it. Out of descriptors or memory for the moment, one refusal left the rest of the tree unknown for as long as the watch: a removal there was not reported, and a write was `created`. The directory is listed again by a later `poll`, and `overflow` said once more when the tree is whole.
- On FSEvents, a watch without `recursive` no longer looks into a subdirectory that is replaced or renamed. It listed and kept everything below it, and said `overflow` for what it could not list there.
- On a filesystem whose directory listings do not say what an entry is, such as XFS made with `ftype=0`, a recursive watch on `inotify` covers the subdirectories, and `follow_symlinks` finds the links on every backend. The watch covered its root alone, and nothing said so.
- With `follow_symlinks`, a directory that cannot be listed, one whose path is too long among them, hides no link outside it. The links in every directory listed after it were not followed, and nothing said so.
- A path added with `AddOptions.pending` whose content cannot be listed as it appears is an `overflow`, and what could be listed is reported. A directory refused for want of a descriptor or of memory ended the look at what the path already held, and nothing said that the rest was missed.
- An `add` that fails reports nothing later. A subdirectory it could not read on its way was `unwatched` under the id of the next watch added, on `kqueue`, `inotify` and a polled watch.
- `Baseline.load` answers for a root that is gone when it is named through a symbolic link, as `/tmp` is on macOS, or by a relative path. It was `ForeignBaseline` or `FileNotFound`, where the next `diff` is to say that the root was removed.

## [0.9.1] - 2026-12-23

### Changed

- With `follow_symlinks`, a link whose own name the filter leaves out is now followed when it appears, looked at again when it changes, and let go of when it goes. A watch can report changes it did not report before: with `only = &.{"**/*.zig"}`, those to `.zig` files below a link made after the watch was added. Only links there when it was added were followed. The link itself is still not reported, it counts toward `max_followed_links`, and a link that `ignore` names is not followed.
- On FSEvents, a `poll` that reads many files moved into or out of a watch at once looks at each a fixed number of times. It looked at each again for every other one moved with it, thousands of times over in a large move, and answered no cancel until it was done.
- Pins airlock 0.8.3, reactor 0.10.4, strand 0.16.2 and sweep 0.4.5.

### Fixed

- `Watcher.init` with `Options.history` that runs out of memory for the history releases the backend it had made: its descriptor on `kqueue` and `inotify`, its buffers and pipe on FSEvents.
- `Watcher.remove` after a `poll` that failed or was canceled drops what that `poll` had gathered for the watch. The next `poll` returned it, under an id the caller had let go of.
- The documentation of `RootMove.silent` and `reportsRootMove` says what a Windows watch does once its root was moved: the next change below it ends the watch as `unwatched`. It said the watch goes on under the new name.
- On FSEvents, a rename that changes only the case of a name (`mv readme.md README.md`) on a volume that takes any case, as a Mac's own is, is one `renamed` with its old name in `from`. Each spelling was reported by itself, and the old one never as gone.
- On FSEvents, a directory deleted while a new recursive watch is still walking its tree is no longer taken for a mounted volume. The watch said `overflow`, gave no checkpoint from then on, and refused one it was to resume from with `error.InvalidCheckpoint`.
- On `kqueue`, a directory whose own name the filter leaves out, walked for what it wants below, is not reported when it is deleted or moved, or when its metadata changes. With `only = &.{"**/*.zig"}` every directory deleted was a `removed`.
- On `inotify`, a large tree takes time in proportion to the directories a call or a change is about, where some took it in proportion to the square of them: a `refilter` that lets directories in, a tree whose directories are deleted or moved, an `overflow`, and removing one of two watches that overlap. Forgetting how many entries a directory held is quicker the same way on every backend that counts them.
- On `inotify`, a file or directory moved out of a watch is reported `removed`, and a link let go of, within a moment also by a `poll` with no timeout. It waited there until something else changed.
- With `Filter.ignore_files`, an ignore file that begins with a UTF-8 byte order mark keeps its first pattern, as in git: the mark was read as part of it, so that line matched nothing.

## [0.9.0] - 2026-12-22

### Breaking

- `Watcher.poll` returns no file-system error: `Watcher.PollError` is `OutOfMemory`, `Canceled` and `Unexpected`. The file-system errors in it were a followed link's, returned by every `poll` for as long as the link, or where it leads, could not be looked at. That is now told of the link's own watch. A `switch` that names one of them no longer compiles.

### Changed

- Only a refusal that lasts ends a watch. A path that is gone, is not a directory or is not this process's to read is `unwatched`. One refused for the moment (no descriptor left, no memory, a read that failed) is an `overflow` of its watch, said once: the watch stays, no other watch waits for it, and a later `poll` looks again, one with no timeout included. It holds on every backend, at a root and below one, for a followed link, for a pending watch and for a tree that changed ignore files admit. Where nothing was watched meanwhile, `overflow` is said again when the look succeeds.
- `Watcher.refilter` of a watch whose root may no longer be read returns `error.AccessDenied` on `inotify`, where it returned `error.Unexpected`, and any other refusal by its own name. So does `Watcher.add`.
- On Windows, a watch whose next read the system will not start is `Kind.unwatched` when the code is one lookout has no name for, with the code in `Event.refusal`: nothing would be reported of it again. Only a system out of memory or resources is asked again, and is an `overflow`.

### Added

- `Event.refusal` says why a path is `unwatched`: `Refusal` tells the user's watch limit on Linux (`watch_limit`), which an administrator raises, from a path that is not this process's to read (`access_denied`), one that is gone, one there was no descriptor or memory for, a link past `max_followed_links`, a path already watched, and a code of the system's that lookout has no name for (`system`).

### Fixed

- On inotify, a recursive watch whose root is moved or removed stops whole, as `Kind.renamed` says: every kernel watch below the root is released with the root's, and no event names a path under the old root afterwards. A `refilter` does not start it again.
- On inotify, each watch has its own name for what it watches, where overlapping watches shared the first one's. A directory two watches reach goes on being reported to both, under its new path, after it is moved; the watch of a root moved inside a wider watch stops and the wider one goes on; and two watched hard links of one file are each reported under their own path.
- On inotify, a directory moved into one made since the last `poll`, made again under the name of one that left the watch, or renamed over an empty one is watched where it is now, and an empty one renamed over is not reported `removed` in place of the rename.
- On inotify, a kernel queue that overflows no longer leaves holes in a recursive watch. Before `overflow` is handed out each tree is walked and its registrations made what it holds: a directory made while records were lost is watched, a moved one is watched under its new name, and a gone one is released. A watch whose own root is no longer at its name ends as `unwatched`.
- On inotify, unmounting a watched file system is reported: `removed` for a watch whose root was on it, and `unwatched` for a directory below a root.
- On inotify, a directory deleted or moved before `poll` reads its creation, or while a walk reaches it, is reported by what became of it and no longer also as `unwatched`, after which `since` answered null for the rest of the watch.
- On inotify, deleting or moving a walked directory that the filter leaves out is not reported, as for any other name the filter excludes.
- `Watcher.add` with `Filter.ignore_files` and a filter that is refused (`InvalidPattern`, `PatternTooLong`) or runs out of memory while it is compiled returns that error and adds nothing: its reading of the ignore files is released once, and no filter is released that was never made.
- `Watcher.refilter` that turns `Filter.ignore_files` on with a filter that is refused, or runs out of memory while it is compiled, leaves the watch as it was, with no reading of ignore files: the next `poll`, `unreadIgnoreFiles`, `remove` and `deinit` find what the watch held before.
- A watch added with `AddOptions.pending` whose path appears and cannot be registered (no permission to list it, no room for another watch on Linux) stops waiting and says `unwatched` against the path in that `poll`. A path gone again before it could be registered still parks the watch, as does a refused checkpoint.
- A pending watch whose waiting folder is deleted and made anew at the same name parks on the new one, so a `poll` with no timeout, or one driven by `fd`, wakes when the path appears.
- A watch with `Filter.ignore_files` that lost changes (`Kind.overflow`) reads its ignore files again in that `poll` and is refiltered against them, so what it reports and which directories it registers follow the files as they are now, whether or not the change to one was among what was lost.
- Where a rename comes from is always told: when the window reports its path as something else (`mv a b; rm b`, `rm b; mv a b`, a second rename onto it, an `unwatched` notice, a later change under `debounce`), the old name is reported `removed` in the same window. A `refilter` that leaves the new name out and the old one in does the same, as does a rename restored below a followed link.
- On `kqueue` and `poll`, a file saved by renaming another over it and a directory deleted and made again at the same name inside one window go on being watched: the new object is registered in place of the old one, the directory's contents are reported `created`, and it is itself `removed`, as any path removed and made again in one window is.
- On `poll`, a watched directory replaced by another at its name is reported `removed` and stops, as on `kqueue` and `inotify`.
- On `kqueue` and `poll`, a subdirectory of a recursive watch that may no longer be read is reported `unwatched` and let go of, as one unreadable when the watch was added is.
- On `kqueue` and `poll`, a watched root that can no longer be read ends its own watch and holds back no other: it is reported `unwatched` once, as a watch that ended is on every backend, and what the other watches found is handed out. `poll` returned the error instead, on every call while it lasted, and on `kqueue` every event queued behind it, any watch's, waited with it. The watch does not start again when the path is readable again: `remove` it, then `add` the path.
- On `kqueue`, a path below a root that the kernel refuses to register is reported `unwatched` and dropped, whatever the reason. It failed that `poll` and each one after it.
- A watch that cannot take on what its changed ignore files say is reported `overflow` whatever refused it, and keeps what it had. Anything but the watch limit was returned by `poll`, and again by each `poll` after it, for every watch.
- A followed link whose directory lookout can no longer watch is reported `unwatched` where the watch's `only` patterns name what is below the link and not the link itself. The notice was filtered out as a change would be, and the link went quiet.
- A `refilter` whose `only` patterns lead through a directory lookout cannot watch reports it `unwatched`. The notice was dropped as a change to the directory would be, and what was asked for below it went quiet.
- On `inotify`, a directory that may not be listed while a tree is walked, after an overflow or because the directory is new, is reported `unwatched` and let go of, and at a watch's root it ends that watch. It failed the `poll`, and each one after it, since the record that had the tree walked stayed unread with everything behind it. `add` and `refilter` report such a directory below the root the same way and go on.
- On FSEvents, a directory that arrives or is replaced and cannot be listed is an `overflow` of its watch. A mount inside a watched tree that no stream can be made to see past is `unwatched`, with the watch going on, or an `overflow` until such a stream starts where the refusal passes. Each failed `poll`, and the same delivery was read again by the next one.
- On FSEvents, two halves of renames in one delivery are one `renamed` only when the file at the new name is the one last seen at the old name: a file moved out of the watch and another moved in are `removed` and `created`. Where lookout does not know which file the old name held, the halves still pair. A file renamed over a watched one, its other half not paired, is `created` whenever another file is there than the one last seen, whatever older flags the system keeps on the name.

## [0.8.3] - 2026-12-20

### Changed

- Pins airlock 0.8.2 and sweep 0.4.4 and reactor 0.10.3 and strand 0.16.1 and aegis 0.5.1.
- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.

## [0.8.2] - 2026-12-20

### Fixed

- The speed claims' two waits for a change on FSEvents (`blocked_change`, `rename_then_delete`), which `zig build test` runs with `--smoke`, no longer take fseventsd being behind for a missed change. They failed as `EventNotObserved` after one empty poll of 5 seconds, twice on 2026-12-20 on a loaded Mac, where 0.8.1 had the suite's own waits fail by name. On FSEvents an empty poll now flushes the stream and the wait goes on, until a minute from the change (the suite's bound, `Bounds.change`), then fails as `FsEventsBackedUp`. A late change is measured, and a full run judges it against its ceiling; elsewhere an empty poll is still the change not reported.
- The poll backend reported a file over the content-hash cap (1 MiB) `modified` on every scan while its timestamps were in the last two-second tick, whether or not anything touched it: 8078 reports in 3.3 s for one write of 1.25 MiB, and under `settle` one write could become several events when the scans stalled for longer than the window (gaps_test's slow-write test on a hosted Mac, 2026-12-20). Such an entry, which nothing can compare while it is racy, is now reported once more as it leaves the racy window, up to about 4 s after the write, and on no scan before; `settle` holds its path until then (`Batch.keep`), so the write is one event, delivered once the file leaves the window. An unreadable racy entry is treated the same way.

### Added

- A test that `sync`, asked from one task on a reactor runtime with no worker thread, is answered by a poll on another task of the same runtime: the wait gives the poll its turn.

## [0.8.1] - 2026-12-20

### Fixed

- The suite's FSEvents waits no longer rest on delivery order, which FSEvents does not keep under load: a wait for a change waits for that change itself (`wait.Pace.until`, `past`), with no control stream of its own, and fails by name as `FsEventsBackedUp` when fseventsd delivers nothing of it within a minute. A loaded Mac's fseventsd handed a stream a change after a later one (relic's fsmonitor test, 2026-12-19) and gave a new control stream nothing for a minute while the system's event ids ran on: 41 tests of one Debug suite failed `ControlNotDelivered` beside a gate. A wait for nothing in particular (a drain, a check that something is not reported) still ends by a control's sentinels, and on FSEvents fails as `FsEventsBackedUp` when the control is starved; the FSEvents burst test waits for the burst itself, not for a file written after it.
- The README says what lookout guarantees about FSEvents order: none across files and events.

### Changed

- Development on preflight 0.21.1, the workflow generated for it.

## [0.8.0] - 2026-12-19

### Breaking

- `LOOKOUT_TRACE` is gone: lookout reads no environment. A program that wants a line per backend decision names the `lookout` scope at the debug level in `std_options.log_scope_levels` (`.{ .scope = .lookout, .level = .debug }`), and the lines go to `std.log` under it; a program that does not compiles them out, whatever its log level. The variable was read with libc's `getenv` or from the Windows environment block, a library reaching into the process for a switch that is the program's.
- `Filter.allow` is a `*const Filter.Allow`, an interface the caller embeds in whatever answers: its `allowFn` is given the `Allow` it was asked through and finds its owner from it with `@fieldParentPtr`. `Filter.context` is gone. Before: `.filter = .{ .allow = rule, .context = &state }` with `fn rule(context: ?*anyopaque, path: []const u8) bool`. After: a struct holding `allowing: Filter.Allow = .{ .allowFn = rule }` beside its state, `.filter = .{ .allow = &owner.allowing }`, with `fn rule(allow: *const Filter.Allow, path: []const u8) bool`.
- `Baseline.LoadError` takes the file's read errors from aegis's `own.ReadFileError` in place of std's `Io.Dir.ReadFileAllocError`, which adds `Io.File.StatError`'s: the length's read, a cancel there among them, is returned. A `switch` over every member names those too.
- `Watcher.Stats` has a field without a default, `overflows` (below, Added): a `Stats` a caller builds itself names it.
- `Watcher.PollError`, and so `Watcher.poll`'s error set, takes what looking at a followed link, or at where it leads, failed with past the link not being there (a cancel, an I/O error, a filesystem the system cannot name). It adds `FileSystem`, `InputOutput`, `OperationUnsupported` and `UnrecognizedVolume`; a `switch` over every member of `poll`'s errors names them too. Before, such a failure was taken for the link leading nowhere and the link was left idle.
- `Baseline.SeedError` holds `UnsupportedBaselineFilter`: `Baseline.seed` and `Baseline.load` refuse a filter with `Filter.ignore_files` (below, Added), as `save` and `load` refuse one with `allow`. A baseline stores what it compares, and rules read from the tree it compares are not that.
- `Watcher.woken` is an `aegis.Atomic` of a two-state enum (`quiet`, `woken`) where it was a `std.atomic.Value(bool)`. It is the watcher's own flag, set by `wake` and cleared by `poll`; call those, not the field.

### Added

- `Filter.ignore_files` (`Filter.IgnoreFiles`, `.gitignore` by default): the ignore files under a watch, read as git reads them by sweep's `ignore.Checker`, negation, directory-only lines and a deeper file over a shallower one included. What they exclude is excluded as an `ignore` pattern excludes it, an ignored tree never opened or registered where lookout recurses; `ignore`, `only` and `allow` are asked first and win. An event naming one of the files anywhere under the watch refilters the watch against what they now say. A file that is there and cannot be read counts as absent, as git warns and goes on, and is listed by `Watcher.unreadIgnoreFiles`; a read that runs out of memory fails the `poll`, `add` or `refilter` that asked. The ignore files a watch cannot take on after they change are an `overflow` of its root.
- `Watcher.unreadIgnoreFiles(id)`: the ignore files of a watch that could not be read, as absolute paths.
- `Watcher.Stats.overflows`: the overflow notices `poll` has handed out since `init`, each one the system saying it lost track of a tree (a kernel queue that overflowed, FSEvents' dropped or must-rescan flags, a delivery lost to allocation failure). A program that logs losses reads it there, as does a test asking why an event it waited for never came.

### Fixed

- A watch on a FreeBSD 9p mount (`p9fs`) polls under `Backend.auto`, as on Linux 9p, and `Watcher.capabilities` names its filesystem `network`. p9fs marks its mounts local, but a directory's vnode there lasts only while the server's version of it (QEMU: its modification time in seconds) matches, so a lookup after a change made in a new second made a second vnode, and kqueue's notes, on the one the watch holds, missed every change made through the other.
- On FSEvents, a cancel while looking at whether a path is there, or whether a seeded path is unchanged, reaches `poll` and `add` as `error.Canceled`, where it was taken as an unknown answer and reported as an overflow of the watch; a rename half held for the next delivery stays held when the look for its partner is canceled.
- A pending watch moves and is promoted make before break: the ancestor it is parked on has a registration of its own, and the new ancestor, or the real watch on the path that appeared, is registered beside it; the old registration goes only once the new one stands, with the links it follows and the entries it reports as made. A cancel or a failure on the way leaves the watch pending on its ancestor, as it was, where the old order removed the ancestor first and could leave the watch on nothing.
- A cancel is never lost below `poll`, `add` and `refilter`: every walk of a tree, a look at whether a pending watch's path is there, and a followed link's look at itself pass `Canceled` to the caller, where a walk's `Canceled` became `Unexpected` and the others took it for the path or link not being there.
- A `poll` that a cancel ends after a wait has read something leaves it for the next `poll` to collect as well as return: the next one promotes the pending watch whose path appeared, follows the links found, and keeps a parked watch's ancestor events to itself. Before, it handed what the wait had read straight out, and a pending watch whose path had appeared stayed pending.
- A cancel that lands on the length of a baseline file is `Baseline.load`'s `Canceled`. std's whole-file read took a length it could not learn for none and read on; the file is read through aegis's `own.readFile`, with the same limit.
- A cancel that lands while a baseline measures its root's names is the baseline's `Canceled`, where `Baseline.seed`, `load` and `diff` took it for a filesystem that says nothing and went on with exact-spelling rules: the kernel's spelling of the root (macOS) returns it, and a look at a directory's naming flags (Linux on ext4 or f2fs, Windows) puts it back for the next cancellation point, the facts left unknown.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
- Pins aegis 0.5.0, airlock 0.8.1, sweep 0.4.3 (the ignore stack's out-of-memory fix), reactor 0.10.0 and strand 0.16.0; development on shakedown 0.8.0 and preflight 0.20.1, and the workflow generated for that preflight's ci, release and nightly tiers (its Windows links in one job).

- lookout's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json declares; the hardened and hardened-tsan legs pass.
- No glint-ignore is left in lookout: getattrlistbulk is declared in a seam of its own (`src/bulk.zig`); an inotify tail that does not decode is taken as lost, so every directory is read again; a sync's cookie is deleted whether its creation was seen or not, a failed wait returned before a failed delete; an error held impossible is an `aegis.assert.never` with its reason; the examples remove their scratch when they end, however they end, and a scratch they cannot remove is their failure too; the speed claims return a cancel that ended a round's writer, and a fixture's scratch they could not remove when the run ends.
- glint 0.8: bytes from outside enter through `src/intake.zig`, lookout's one input seam (a baseline file, marked untrusted for its parser; a watched file's contents read to hash; inotify's records). The backends and the files that ask the system about a path (`filesystem`, `identity`, `trace`) are its declared seams for operations Zig leaves unchecked, in `glint.json`. std's assert is aegis's `assert.invariant`, and the seeding slice, the option defaults and the timeout comparisons are aegis spans and instants.
- The change log waits on its guard (`guard.wait(&condition, io, deadline)`) and a listing's budget is `assert.invariant`, where it was `assert.post`.
- A capture's racy rule is the same rule in aegis units: the tick before `taken`'s, floored to the two-second timestamp tick, where it divided raw nanoseconds.
- Checkpoint tokens and baseline files are read and written through strand (a new dependency), the family's one JSON, in place of `std.json`: bounded by their own size, with the same bytes as before, so a token or a baseline already written reads as it did. A name or a filter pattern that is not UTF-8 is written as its byte values, as `std.json` wrote it. On strand 0.14.0, airlock 0.5.5 and aegis 0.1.18.
- On preflight 0.18, under the aegis pack: a polled tree's nodes live in a pool, each directory handle with one owner (`own.OwnedIo`) at an address that holds while the table grows; the watcher's flags are aegis atomic cells; a file's times and the clock they are compared with are aegis instants on the real clock, written to a baseline as the integers they were; the hold a debounce or settle window measures is an aegis span; FSEvents' C callback arguments carry their contract where they are cast.
- Development: the tests wait on the system's deliveries, never on the clock, so a loaded machine is late and not red (at load 40 the clock-bound waits failed by the dozen, on FSEvents first). What says a watcher is past everything a test caused is what its backend promises (`testing/timeout.zig`, `Pace`). On inotify, kqueue and Windows the kernel queues an event during the call that made the change, for every watcher at once: a control watcher of the same backend on a directory of its own is given a sentinel, and the next once the last is reported, and the wait ends once two such rounds found the watched watcher quiet throughout. FSEvents orders events within a stream and none between two, and a wait that took another stream's sentinel for the watched stream's clock could end before the change arrived; each sentinel's delivery is followed by `FSEventStreamFlushSync` on every watched stream, which delivers what fseventsd has read, and fseventsd has read the change, since it reads the kernel's queue in order. The flush alone is no bound: it returns without an event fseventsd has not read yet, as a write followed at once by a flush showed in 8 runs of 10. Polling promises no order between directories, on a network share none at all: the wait ends at the first `poll`, whose scan covers the whole watch, that returns nothing with nothing held. The 10 000-file burst waits on a file written after it in its own watched directory. A wait that ends without its event fails as `EventNotObserved`, naming the backend, and a wait for another thread's write also says whether a listing of the directory shows the file then; after an overflow notice it fails as `EventsDropped`, and an `add` that FSEvents refuses while a control's own stream is refused too as `FsEventsRefused`. No clock gives a wait up, so a system that delivers nothing at all is named by the run's watchdog.

## [0.7.4] - 2026-10-25

### Fixed

- A tree walk (FSEvents' seeding, inotify's registration and adoption) returns a cancel and every other failure to open or list a directory, where it skipped the directory or ended its listing and reported the walk complete: only a directory that is gone again or is not ours to read is skipped, as the walk promises. Its metadata read the same way: what is gone or not ours to read has none, anything else is returned.
- A snapshot's content hash returns a cancel instead of reporting the file modified; a file that cannot be read is still taken as modified, as documented.

## [0.7.3] - 2026-10-21

### Added

- The watcher's history (`Options.history`, in memory): `Watcher.clock` names a moment in what `poll` has handed out (`Clock`, written and read back as a `lookout:` token), `Watcher.since` answers which paths of a watch changed after one, or null where it cannot say (another watcher's clock, a watch added, refiltered or overflowed since, the history out of room, a watch stopped or with an unwatched hole), and `Watcher.sync` writes a file of the watcher's own in a watched directory and waits until `poll` has handed out its creation and removal, so the answer reaches a change made just before the question, as git's fsmonitor daemon does with its cookies. The three may be called from any thread. It is the question git asks a file monitor and relic's `fsmonitor.ChangeSource` asks a program.

## [0.7.2] - 2026-10-21

### Changed

- aegis 0.1.14 (from 0.1.12) and sweep 0.2.3 (from 0.2.2), which preflight 0.12.1 selects.
- Development: preflight 0.12.1, and the lint gates the aegis pack, glint's A001-A005 (A004 already).

### Fixed

- Development: the test's lock probe asks the delivery buffer's guard whether it is held (`isHeld`) instead of reading the guarded lock's word, which aegis's A001 names as a bypass of the guard.

## [0.7.1] - 2026-10-18

### Changed

- Development: the suite runs under the release tier's hardened profile (`bay hardened`, `bay hardened-fuzz`, `bay hardened-tsan`), which takes the place of the `thread-sanitizer` build option and its declared ThreadSanitizer job.

### Fixed

- A `Baseline` missed a file rewritten to the same size within one tick of the file system's clock (a kernel tick on Linux), which leaves its size and times as they were: its listings now check entries whose times are racy by content, as polling does. Found by fuzzing the baseline property.
- Development: a fuzzing campaign ran to its end and then hung. The baseline property set `std.testing.io` up again around each input and tore it down after, but Zig 0.17's fuzzing runner already holds one around the whole test; the runner then tore down what the property had left undefined and waited on a lock in it for good.

## [0.7.0] - 2026-10-17

### Breaking

- `Watcher.port` is gone: the Windows backend has no completion port.

### Changed

- The Windows backend holds each watch's read through reactor (`kernel.Overlapped`, `NtNotifyChangeDirectoryFile`), every read signaling one wake, and a poll waits on that wake and the watcher's own at once, whatever the number of watches: a cancel ends the wait (it ended only when the port's wait returned, on a thread of reactor's `wait` lane), on a runtime it holds no thread, and nothing is canceled at a poll's timeout, so no read's records are lost to one. `wake` sets the `Wake` alone.
- Pins reactor 0.6.0, aegis 0.1.12 and shakedown 0.4.11, and preflight 0.9.0 for development.

## [0.6.0] - 2026-10-17

### Breaking

- With FSEvents, `add` returns once the stream runs and the walk that seeds what a watch knows runs inside `poll`, a slice of about two milliseconds at a time, so `add` on a large tree no longer waits for it (about 58 ms per 50,000 files). `checkpoint` returns null for a watch whose walk is still under way. A resumed watch is still walked by `add`. A path the walk has not reached yet is judged by its own birth and change times against the moment the stream started, and an entry the walk reads as changed since then is left to that change's record.

## [0.5.4] - 2026-10-17

### Fixed

- The poll backend missed, now and then, a write that kept a file's size right after the file was written: a filesystem stamps times from a coarser clock than the one a scan reads, so the write before the scan could be stamped in the two-second tick before the scan's, which the scan took as old enough to trust, and the write after it with the same stamp. That tick is compared by content too.

## [0.5.3] - 2026-10-14

### Changed

- The fuzz properties draw any bytes with shakedown's `gen.bytesInto`, where the package kept its own copy.

## [0.5.2] - 2026-10-14

### Changed

- Pins aegis 0.1.6, airlock 0.3.3, reactor 0.4.0.

## [0.5.1] - 2026-10-13

### Changed

- Pins airlock 0.3.1, sweep 0.2.2, aegis 0.1.3, reactor 0.2.3, preflight 0.4.1 and shakedown 0.3.2.

## [0.5.0] - 2026-10-13

### Breaking

- The options `-Dmacos-sdk` and `-Dbundled-macos-sdk` are gone, and so is the pinned macOS SDK package. The FSEvents backend opens CoreServices from the system when the first watcher is made instead of linking it, so an Apple target links only libSystem, from what Zig ships, and a named Apple target builds on any host with no SDK. A system without CoreServices, or without a function lookout calls, makes `Watcher.init` return `error.BackendUnavailable`.

## [0.4.2] - 2026-10-13

### Changed

- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.4.1] - 2026-10-12

### Fixed

- The pinned macOS SDK is fetched by git at its commit, not as GitHub's archive of it: the archive GitHub served a CI runner unpacked to other files than the pinned hash, so a cold cache could not build for a named Apple target.

### Changed

- Pins airlock 0.2.1, sweep 0.2.1, aegis 0.1.1, reactor 0.2.2, preflight 0.3.4 and shakedown 0.2.6.

## [0.4.0] - 2026-10-12

### Breaking

- The tests build airlock's seam on lookout's own shakedown, bound to airlock's aegis (airlock 0.2.0's `testing` and `aegis`).
- lookout is developed with [bay](https://github.com/pedronaugusto/bay): preflight and shakedown are dev dependencies, and the tests, examples, checks and benchmarks are the development build's (`bay test`, `bay check`, `bay bench`). lookout ships with aegis, airlock, reactor and sweep, and the options `-Dmacos-sdk` and `-Dbundled-macos-sdk`; what a project that depends on it builds is unchanged. airlock, aegis, reactor and sweep are pinned to the revisions airlock's own bay build is made with.
- The FSEvents backend signals arrivals through a reactor `Wake` where it made a pipe of its own outside conduit's fork gap; `Watcher.fd` hands out the wake's descriptor as before.
- Pins the newest green aegis, airlock, reactor, shakedown, sweep and preflight. The filter's cache is asked for sweep's `Set.Bytes` (`.fromRaw(1 << 16)`), which sweep now takes as the most a cache holds.
- CI gates glint's A004 and Z026 through the `glint` object of `ci/preflight.json` with the whole default rule set (it ran the A rules alone from `ci/glint.json`); the retired exception files are gone, and the byte-size tests order sizes with aegis `add`, `sub` and `compare`.
- `WatchId` is an aegis id (`aegis.id.Id`) and ids come from a checked issuer. Read the number with `id.raw()` where `@backingInt(id)` did, and make one with `.fromRaw(n)`. The first id a watcher issues is 1, no longer 0. Ids are never reissued, and a watcher that has issued all of them (2^32 - 1, removed watches included) now refuses the next `add` with `error.IdExhausted` where it overflowed: a panic in safe builds and a reused id in ReleaseFast. A followed link the watcher has no id left for is reported `unwatched`, as one past `max_followed_links` is.
- `Options.buffer_bytes` is a byte count, `aegis.units.Bytes(usize)`: write `.buffer_bytes = .fromRaw(1 << 20)`. Nothing else in `Options` is a size in bytes, so a count of events or entries can no longer be given for it.
- Remove the OS-global `folds_case` and Latin-1 normalization engine. Canonical kernel paths are exact identity keys, and public path helpers require canonical spellings. `WatchInfo.requested` retains the caller root. Name capabilities are nullable per-root/per-directory facts; unknown means exact matching, with explicit `AddOptions.identity` and independent `Filter.case`/`Filter.normalization` overrides.
- NFC matching is owned by sweep and operates on composed scalars after parsing syntax. Multi-scalar NFC class members return `InvalidPattern`; raw glob text is retained. Baseline format 2 and checkpoint format 3 persist matching policy and preferences, and refuse older formats.
- Requires Zig 0.17.0; Zig 0.16 no longer builds lookout. On the BSDs and Apple targets the mount query is declared in Zig instead of imported from C headers, and a named Apple target links against `-Dmacos-sdk=<path>` or the pinned framework SDK: the build no longer asks the host for its SDK at configure time, and `--sysroot` is no longer read.
- A `Watcher` keeps no `std.Io`. `Watcher.init(gpa, io, options)` takes the one that makes the object `wake` sets, and `add`, `remove`, `refilter`, `poll` and `deinit` take the `io` they go through, as `std.Io.File.close(io)` does.
- `Watcher.poll(io, timeout)` takes a `std.Io.Timeout` instead of a millisecond count: `.none` waits indefinitely, and a timeout already run out, a zero duration among them, checks once without blocking. Waits are kept to the millisecond, rounded up.
- `Options` and `AddOptions` are `Watcher.Options` and `Watcher.AddOptions`. Their spans are `std.Io.Duration`s: `poll_interval`, `latency`, `settle` and `debounce` replace `poll_interval_ms`, `latency_ms`, `settle_ms` and `debounce_ms`.
- A `Baseline` keeps its allocator and no `std.Io`: `deinit()` takes no allocator, `diff(io)` and `save(io, filename, options)` take the `io`. `save` takes the `SaveOptions` that `saveWithOptions` took, which is gone. `Baseline.Error` is `Baseline.SeedError` and `Baseline.DiffError`.
- Filter patterns are git's, matched by [sweep](https://github.com/pedronaugusto/sweep): `**` crosses directories only as a whole component (`build/**`, `**/x`, `a/**/b`), and anywhere else it is `*`, so `a**/c` now names `ax/c` and no longer `ax/y/c`. `[...]` brackets are syntax, and so is a `\` escape except on Windows, where `\` is a separator. `?` is one character on Linux too, where it was one byte. Case follows measured directory policy; canonical composition is an explicit NFC preference where capability is unknown. A pattern git refuses (an unclosed `[`, an unknown `[:class:]`, a trailing `\`) makes `Watcher.add`, `Watcher.refilter`, `Baseline.seed` and `Baseline.load` return `error.InvalidPattern`, and one past sweep's length `error.PatternTooLong`.
- `Filter` is what a caller asks for and nothing more: `Filter.dupe`, `Filter.deinit`, `Filter.excludes`, `Filter.prunes` and `Filter.isEmpty` are gone, and a filter owns nothing.
- FSEvents checkpoints persist the known path baseline and report paths gone on resume exactly once, even when deletion records arrive late or are numbered after the replay marker; version-1 tokens are refused.
- Checkpoints require volume and FSEvents log identities and use per-device history; `add` returns `InvalidCheckpoint` for a changed identity or unavailable history, and mounted volumes need separate watches for resumable history.
- Replace `Watcher.position`, `Position`, `Options.since` and `tracksPosition` with owned `Watcher.checkpoint(gpa)`, `Checkpoint`, `Options.checkpoint` and `tracksCheckpoint`; tokens keep per-watch cursors and unhanded changes, and old scalar tokens are refused.
- `overflow` and `unwatched` bypass debounce and settling, clear held changes on the same watch and path, and retain their precedence until delivery: ordinary changes < overflow < unwatched.
- After `poll` returns `OutOfMemory`, retrying reports `overflow` for every still-live watch root; unread kernel deliveries remain pending where possible, and recovery survives repeated allocation failures and wakeups.
- `Watcher.InitError` includes `OutOfMemory`; FSEvents preserves sink and buffer allocator failures instead of reporting `SystemResources`.
- Every backend's wait is [reactor](https://github.com/pedronaugusto/reactor)'s, and lookout depends on it. A blocked `poll` is now cancelable on every backend but Windows: a cancellation ends the wait at once where it used to be reported after something happened, the timeout ran out or `wake` was called. On a reactor runtime the wait holds no thread; on any other `std.Io` the calling thread looks for a cancellation every few milliseconds, where it used to sleep in the kernel until its descriptor was ready. On Windows the wait on the completion port is made through `reactor.blocking`, so it holds up no worker, and a cancellation still lands when it returns.
- `wake` returns at once on the `poll` backend too, where it took up to `poll_interval` or a tenth of a second. A wake while nothing waits is kept as before.
- A watcher holds the object `wake` sets: one descriptor on Linux (an eventfd, where the inotify backend held a pipe of two), a pipe of two on macOS and the BSDs, where neither the `kqueue` nor the `poll` backend held a descriptor for it, and an event on Windows.
- Under `std.Io.Threaded` a blocked `poll` wakes about 150 times a second to look for a cancellation, where it slept in the kernel until something happened. That is reactor's fallback for an `Io` that is not a runtime, and it costs about 1.5 ms of CPU a second (macOS and Linux, measured). A reactor runtime holds no thread and wakes for nothing.
- A consumer's build fetches reactor beside aegis, airlock and sweep.

### Added

- `Watcher.AddOptions.follow_symlinks` makes a recursive watch follow links to directories and report changes below a link under the link's path. A link into a directory the watch already reaches is refused by device and inode, or volume and file id; `max_followed_links` bounds each watch and a link past it is reported `unwatched`. Off by default.
- `Baseline.save(io, filename, .{ .durable = true })` makes the replacement survive a power cut on Linux, macOS and Windows: the new file is synced before it replaces the old one and its directory after. A failed sync before the replacement leaves the old file; a failed directory sync after it is `error.PublishedNotDurable`, with the new file in place; a filesystem that refuses the syncs is `error.LevelUnavailable`. A save writes its temporary file under `Baseline.temp_prefix`.
- `Watcher.capabilities(id)` reports the filesystem fact and backend per watch; `.auto` uses polling on network and FUSE mounts, while explicit backend choices are kept.
- `Baseline.save` and `load` atomically persist versioned, checksummed tree snapshots on every backend and refuse corrupt, foreign and old-version files by name.
- `Baseline.Change` carries the `target` its listing found, file or directory, including for a path that has gone.
- `Watcher.refilter(id, filter)` changes a live watch's filter without
  removing its registration or changing its id. Newly admitted directories
  are registered where the backend watches directories individually;
  excluded ones are released, and newly reached directories enter the
  entry budget.
- Export `path.relative` and `path.within` for callers that need the same
  platform case folding and separator handling as lookout's watches.
- `zig build bench` runs lookout's own speed checks, each held to its ceiling on every backend the target has: a change while `poll` is blocked, a rename then delete, a cancellation before `poll`, a wake, a task stopped by a flag, and what a filter costs a path. `zig build test` runs each once with `--smoke`, judging nothing; CI times none.

### Changed

- The Smith fuzz tests are shakedown `check` properties.
- The fetched package holds the build files, `src` and the three documents; the benchmarks, examples, `ci/` and `.github/` stay in the repository, and a project depending on lookout builds the module and nothing else.
- A path is matched against all of a watch's patterns in one pass over it, whatever their number and shape: a filter of twenty ignore patterns and three include patterns decides a path about six times faster than before, and one pattern about one and a half times.
- Resuming an FSEvents checkpoint reports only what the watch would report live: a saved change outside the watch or excluded by its filter is dropped, and a saved rename with one side left out is the creation or removal of the other. Token paths must be absolute, without NUL or `.`/`..` components, or the token is `error.InvalidCheckpoint`.
- Checkpoint tokens record the watch's `ignore` and `only` patterns, and a watch resumed under other patterns is refused with `error.InvalidCheckpoint`. A predicate filter (`allow`) cannot be recorded and is not compared.
- `Watcher.LinkHost` is no longer public: followed links reach the watcher through `Links.Host`, an interface of private functions, so nothing outside `add` can issue an id or register under one.
- `LOOKOUT_TRACE` lines go to `std.log` under the `lookout` scope at the info level instead of straight to standard error, so the program's log function and level decide where they land. The examples print through a buffered standard output writer.
- `Baseline` and `Checkpoint` signatures name their public error sets qualified, and the baseline and checkpoint `ParseError` sets are spelled out; their members are unchanged.
- Checkpoints retain a shared path revision instead of copying the tree on each capture; tokens keep the full resume baseline.
- Hash folded paths in blocks rather than one code point at a time; the values are unchanged.
- FSEvents `add` reads each entry's initial metadata with its directory listing, one `getattrlistbulk` call for many entries, and remembers it in one lookup, instead of an `lstat` and four lookups per entry.
- The README usage excerpt keeps the example calls without the surrounding commentary.
- `LOOKOUT_TRACE` traces the Windows backend too: each record a read
  carries, and what was made of it.
- `poll` is a `std.Io` cancellation point on every backend. It looks for a
  cancellation on entry and each time the backend's wait comes back, and
  returns `error.Canceled` for one requested before it was called or while
  it waited. It used to be one only where a file-system call happened to
  see it, which on a kernel backend blocked in the kernel was the first
  directory re-read after the next change.
- A `poll` that returns an error hands nothing out. What it had gathered
  is returned by the next `poll` rather than dropped with it.
- `add` looks for a cancellation once, on entry, and then registers the
  whole watch. A cancellation requested while it runs is left for the next
  cancellation point.
- `PollError`, `poll`, `wake`, the README and the module documentation now
  state the rule: cancellation is honoured on every backend, a blocked
  wait on the `poll` backend is ended by one, and a blocked wait on a
  kernel backend is ended by `wake`, a change or the timeout, with the
  cancellation reported then. `wake` gives the flag-and-wake recipe that
  stops a polling task on every backend.
- Depends on [aegis](https://github.com/pedronaugusto/aegis). The state the system's delivery thread shares with `poll`, and the retained path history that checkpoints lease from, sit beside their lock in an aegis `Guarded`, so a lock and what it guards can no longer be taken apart; history revisions and watch ids are distinct aegis id types; the limits on directory entries and followed links are aegis limits. Lease reclamation is unchanged.
- Pins aegis 0.1.0, airlock 0.2.0, sweep 0.2.0 and reactor 0.2.0.

### Removed

- The Windows workaround that marked a no-follow content handle nonblocking: Zig 0.17 opens it synchronously, and the flag would now be wrong.
- The test modules' `error_tracing = false`: Zig 0.17's fuzz runner builds with error return traces.

### Fixed

- On FSEvents, a watch taken on a folder above a recursive watch's subfolders -- one that does not recurse, or a pending watch parked there -- started each subfolder's entry count again without reading it, so the recursive watch counted those folders from nothing and was never told when one passed `Options.max_dir_entries`. A count is now started again only for a folder the walk reads.
- `Baseline.save` keeps the permissions of the file it replaces: a baseline made readable by its owner alone stays so after the next save.
- Glob patterns match in time proportional to the pattern and the name, however many `*` and `**` they hold. Each `*` used to retry the rest of the pattern at every position, so a file name chosen against a pattern such as `*a*a*a*a*b` could stall the watcher's thread for most of a minute.
- After an FSEvents resume, a path the checkpoint's baseline did not hold is reported `created` when the log names it, not `modified`.
- A pending watch whose ancestor the backend refuses to register fails its `add` with that error instead of returning an id that waits on nothing. Refused later, while stepping down to a folder that appeared, the watch stops waiting and reports `unwatched` against its path. An allocation failure while parking is returned rather than swallowed.
- A pending promotion whose checkpoint is refused no longer frees its path twice when resetting the checkpoint or parking again runs out of memory.
- The FSEvents wake pipe is closed on exec, as the other backends' descriptors are.
- Reading or writing a checkpoint token holds the path history's lock for one step at a time, not for the whole token, and releasing a checkpoint on another thread no longer frees through the watcher's allocator while the watcher runs; the watcher's thread frees what released revisions held on its next change.
- `Watcher.watches` lists the watches in the order they were added after a `remove` as well; removal reordered them.
- A checkpoint token that names one root twice is refused as `error.InvalidCheckpoint`: a watcher never writes one, and resuming it could reach an unreachable after a refused registration. The poll backend's `init` has an empty error set.
- FSEvents reports a known path whose removal arrives after the name is taken again as `removed`; a symbolic link replaced in two steps was not reported at all.
- Open the baseline parent with a syncable directory handle on Linux.
- The kqueue and poll backends find a watched path's node in one lookup and drop a removed directory at the cost of what was below it: adding a tree checked every file against every node, and each removal and rescan passed over every node and registration, quadratic in the tree (50,000 files took minutes to add). A name that comes back as another kind replaces its node.
- An include pattern with `**` inside a name, such as `a**/c`, walks to what it names: the directories it crosses were pruned and the files below them never reported.
- Correct the Windows no-follow file flag so polling content reads wait for completion without crashing.
- Compare racy polling entries by content on every platform so same-size writes within one timestamp tick are reported.
- Capture the FSEvents registration boundary before starting the stream so changes made immediately after `add` returns are reported.
- Device-relative FSEvents records naming a volume root retain its canonical spelling, so the root cannot acquire a second remembered name with a trailing separator.
- Pending watches propagate checkpoint identity refusal from `add`; a refusal during later reconciliation reports overflow and starts fresh instead of retrying the rejected snapshot forever.
- Recursive FSEvents scopes crossing a mounted volume keep live coverage through a host stream, report the registration gap as overflow and withhold checkpoints that cannot describe every device.
- An incomplete directory-budget reread keeps its prior names and reports uncertainty until a complete listing succeeds, instead of treating inaccessible entries as absent.
- FSEvents accepts replay completion as stream state before applying path scope, so a file watch can finish catching up when the sentinel names its parent.
- A paired rename releases the source path's settling or debounce hold after recording the destination, so the old name cannot later report a stale modification.
- Correct the baseline scope, polling registration count, recovery handout and minimum delivery-buffer descriptions.
- Removing an FSEvents registration releases its queued records and held rename half after callbacks finish, so a pending promotion or failed-add retry cannot inherit the old stream's delivery.
- FSEvents refuses and releases a watch when allocating its initial remembered names fails, instead of accepting a partial baseline and reporting existing files as new.
- Filter reconciliation registers newly admitted files in non-recursive kqueue watches and releases excluded file registrations even when their names could lead to an included descendant.
- Pending promotion transfers its registered path to the watch table before reporting, so later allocation failure cannot free it twice.
- Recovery notices remain pending until returned to the caller, including when reconciliation discards the ancestor events of a pending watch.
- Kqueue owns a table of accepted registrations and retries missing nodes before waiting, so a failed registration cannot leave scanned files quietly unwatched.
- Tree scans publish directory listings and file metadata after reporting succeeds, rolling back newly adopted nodes on failure so a retry sees the whole change.
- FSEvents moves remembered subtree names together only after every replacement path and map slot is ready.
- FSEvents retains a held rename and its pairing when reporting, replacement or rejoining fails.
- Tree adoption releases frontier and directory paths that failed registration has not taken.
- Windows retains held removals and rename paths until their batch transfer succeeds, so allocation failures leave them retryable.
- Polling releases a staged removal path when its removal list cannot grow, retaining the registration for retry.
- Failed tree registration releases its directory snapshot and any file nodes created before the failure.
- A tree walk releases its root path when allocating the initial frontier fails.
- A failed first budget count publishes no directory or partial listing, so cleanup and retry remain valid.
- Document polling's open directory handles, both backends that recurse in the kernel, and baseline retry and truncation behavior.
- Queued unwatched events, held changes and overflow notices remain pending until their transfer into the batch succeeds.
- FSEvents reports overflow when a path's existence cannot be checked, retaining known paths and refusing ambiguous rename pairs.
- A baseline reports a missing root once, until the root has been seen again.
- Truncated directory scans retain remembered entries and subtrees until a complete listing can establish what changed.
- Polling and kqueue tree scans retain registrations when listing or file metadata access fails instead of reporting removals.
- Document the FSEvents sink and buffer allocated at initialization and their allocator failures.
- Baseline diffs commit listings and returned paths together, so failed traversal or allocation leaves every change available to a retry.
- Baseline scans propagate directory access failures instead of reporting inaccessible paths as removed.
- Windows: a name renamed over from a name the watch does not see --
  outside it, or excluded by its filter -- is `created` there, and
  `renamed` from a name it does see, as on `inotify` and FSEvents. So a
  file saved by writing `settings.new` and renaming it over
  `settings.toml` is `created` for a watch filtered to `settings.toml`.
  `ReadDirectoryChangesW` writes the replaced entry's removal before the
  rename's own records, and the removal outranked the creation in the
  window, so the name was reported `removed` while a file stood there. A
  removal the next records follow with a move onto its name is now not
  reported; one that ends its read is held, for a grace of at most a
  hundred milliseconds, for the next read to say. A delete and a create
  of one name back to back are written the same way as a move onto it
  from another directory, and are reported as that move: `created`.
- Entry counts are read again from disk when changes are lost: the
  `inotify` queue overflowing, a Windows read the kernel could not hold
  (an empty read, `ERROR_NOTIFY_ENUM_DIR`, or one that cannot be
  followed), and FSEvents losing track or a delivery not fitting its
  buffer. The count was kept by adding up the changes reported, so the
  ones lost were in no count, and `Options.max_dir_entries` was off by
  them for as long as the watch lasted -- a folder could go past it with
  no `overflow`. What is read again is what the loss touched: on Windows
  and FSEvents, the folders the watch that lost them was counting, below
  where the loss was said.
- A watch on a file holds no entry budget for its folder, on every
  backend. Windows and FSEvents read the file's folder to see the file,
  and counted the folder through that watch: seeded from disk, then
  moved only when the file itself came or went. That count outlived the
  folder's own watch, and a watch taken on the folder again took it up
  stale, so the folder went past `Options.max_dir_entries` without an
  `overflow`. No backend tells a file watch about its folder's budget
  now, which is what `inotify`, `kqueue` and the `poll` backend already
  did. FSEvents also no longer counts a watched directory's own root
  against the folder above it, which no watch reports.
- A pending watch takes the path it waits for from the `add` on. A
  second `add` of that path was accepted until a `poll` promoted the
  first, and the promotion then registered the path a second time, so
  every change inside it was reported under two ids; two pending watches
  of one path did the same. Both are `PathAlreadyWatched` now, before the
  path appears and after, so the answer no longer depends on whether a
  `poll` came between. A path that, once there, turns out to lead through
  a symbolic link to a path another watch has is not registered again
  either: the pending watch stops waiting and reports `unwatched`.
- A folder several watches reach is counted once against
  `Options.max_dir_entries`. Windows and FSEvents hand every watch its
  own record of each change, and each record was counted, so a folder
  that two watches shared -- overlapping watches, or a pending watch
  parked in a folder another watch holds -- reported `overflow` at a
  fraction of its size. FSEvents also counted what was already in a
  folder once per watch taken on it. One record now counts, and every
  watch the change reached is told when the folder goes past. Removing
  one of the watches, including a pending watch leaving its folder when
  it is promoted, keeps the count the others still use; it was dropped
  and read again from disk, which counted changes still on their way a
  second time.
- A pending watch no longer takes the folder it is parked in. It recorded
  that ancestor as watched, so a later `add` of the same folder failed
  with `PathAlreadyWatched`, and a pending watch added after the folder
  was parked on nothing, found only when a `poll` happened to look. Only
  a watch registered on its own path counts now: the folder's watch and
  the parked one each report what they are about, the parked one still
  promotes when its path appears, and several may wait in one folder.
  Two things this brought out are fixed with it. `inotify` counted a
  folder's entries only through the first watch sharing its kernel
  watch, so when that was a parked one, whose filter leaves every other
  entry out, the folder's watch never reported `overflow`. `kqueue` and
  the `poll` backend dropped every watch's registrations under a path
  that went, so of two watches on it only the one the system reported
  first said `removed`.
- `kqueue`: an entry below a watch that could not be registered is
  dropped with everything under it. The drop compared each path against
  the entry's own, which it had just freed, so what was under it could
  be left registered.
- `wake` read the backend's state while the polling thread was writing
  it: finding which backend to poke loaded the whole backend union, and
  on the `poll` backend the polling thread's own loads of that union read
  the flag `wake` was storing. ThreadSanitizer reported both on Linux, in
  the two suite tests that wake a watcher from another thread. The
  backend now hands `init` a waker -- the pipe, the kernel queue, the
  completion port, the FSEvents sink -- and `wake` pokes that and touches
  nothing else; the `poll` backend's sleep reads the watcher's own flag.
  A `wake` that arrives during the coalescing tail now ends that `poll`
  rather than the next one.
- A rename between a name the filter keeps and one it excludes is
  reported by one rule on every backend that pairs renames: an excluded
  name is treated exactly as a name outside the watch. Only the new name
  kept is `created` there, only the old one kept is `removed` there, both
  kept is `renamed`, neither is nothing. FSEvents dropped the excluded
  half before pairing and then read the kept one on its flags alone, so a
  file saved by renaming an excluded temporary over a watched name was
  reported only when a modified flag happened to be coalesced into the
  record, and a watched file renamed to an excluded name was `modified`.
  `inotify`, for an excluded name its walk still enters, reported
  `renamed` with an excluded `from`, lost the removal when only the old
  name was kept, and reported an excluded name renamed out as `removed`.
  Windows skipped an excluded new name before pairing, so the kept old
  name stayed held for the next rename's new name: lost, or paired with
  the wrong one.
- FSEvents: a rename half with no partner, on a file that was already
  known, is checked for on disk. Renamed out of the watch, it is
  `removed`; it was reported `modified`, or nothing, from flags that
  carry no removal. Still there with nothing else in its flags,
  something was renamed over it from outside the watch, and it is
  `created`, as `inotify` and Windows report the same move; it was
  dropped.
- A pending watch whose path appeared while it moved down to a nearer
  ancestor — `mkdir -p` making both in one breath — was left parked on
  nothing, so a `poll` with no timeout waited until some other change. It
  is promoted at once. Seen once on Linux under load; the window is between
  a look and a registration and no test forces it.
- FSEvents: a file saved by renaming a new file over it and later deleted
  was reported gone only when some other change came along, so a `poll`
  with no timeout could wait for ever. FSEvents keeps a path's flags, so
  the deletion arrives as a rename half with no partner; a half alone is
  now decided once its pairing grace has passed, whatever the timeout.
- FSEvents: the stream a delivery reads is published to the delivery
  thread with a release and read with an acquire. The start ordered them
  already, inside the framework; a race detector now sees it too.
- A cancellation that arrived while a watcher was re-reading the tree was
  taken for the answer to the question being asked. A directory whose
  listing was cut short was reported `removed` and its subtree stopped
  being watched; a file whose `stat` was cut short was reported `removed`;
  a subdirectory whose open was cut short was reported `unwatched`. And
  since such a cancellation was consumed there, the task was never told
  of it. The re-reading now runs under cancel protection: the kernel
  backends' reading of what the kernel reported, the `poll` backend's
  scans, and the re-examination of parked watches.
- A cancellation during a recursive `add` was taken for a directory that
  could not be read. On `inotify` the directory and everything below it
  were left without a kernel watch, with nothing said; on FSEvents they
  were left out of what the watcher knew, so their next change read as a
  creation; on `kqueue` and the `poll` backend the directory was reported
  `unwatched`. `add` now runs to the end once it has begun.
- On Apple targets the polling thread no longer allocates while the system's delivery thread may be waiting on the lock they share: `poll` made the room for the bytes it takes before it takes them, and sizes it again if more arrived meanwhile, and the delivery thread signals its wake pipe after it has let go. An allocation, or a write to the pipe, under that spin lock held the system's thread for as long as it took.

## [0.3.0] - 2026-09-20

FSEvents drained without a filesystem query per record and honouring the
latency asked for, and the fixes a second reading found across the four
backends.

### Added

- A `check` build step compiles the complete backend-bearing test artifact for cross-target verification without trying to run it.

### Fixed

- FSEvents now drains ordinary creations and writes without a filesystem query per record, seeds directory budgets during its existing tree walk, and counts accumulated creation flags only when a path actually becomes known.
- FSEvents stream latency now follows `Options.latency_ms`, including a zero-second window when coalescing is disabled; the Apple default remains the rename-pairing backend, with the lower-latency small-tree choice documented explicitly.
- Removing a watch now discards changes still held by settling or debouncing.
- Moving an entry between separate inotify watches is reported to each watch independently.
- Overlapping watches now keep independent registrations, state, and events for shared paths.
- Watching a filesystem root now includes every descendant beneath its trailing separator.
- Saved FSEvents positions now stop at the last event the watcher actually drained.
- Windows now retires a silently renamed root before it can report child paths under the old name.
- FSEvents now reports a path removed and recreated in one delivery as removed.
- Timeouts larger than an operating system wait can represent are now completed in safe chunks.
- Baselines with an `only` filter now traverse excluded ancestors to reach matching descendants.
- Coalescing a rename into a stronger non-rename event now clears the obsolete source path.
- A pending watch promoted onto a file now reports the creation target as a file.
- Removing a directly watched file now reports a file target on every backend.
- Hitting the inotify watch limit below a recursive root now reports the unwatched subtree without rejecting the root.
- Polling now treats only an absent root as removed and returns other root stat errors.
- Retiring a Windows watch no longer allocates while cancellation still references its buffer.
- A pending path that appears during `add` now has one owner on every registration failure path.
- `max_events` now bounds paths held for settling or debouncing as well as ready events.
- A zero polling interval now sleeps for one millisecond between quiet scans instead of spinning.
- Position documentation now describes the host-wide FSEvents sequence used by the backend.
- Path comparison documentation now states that portable case folding is limited to ASCII and Latin-1.
- A watch on a single file now reports `overflow` when FSEvents loses track of the directory the file is in.

## [0.2.0] - 2026-09-19

ASCII and Latin-1 paths compared with filesystem-style folding, a rename that survives
the boundary of a read, and the three questions a watcher could not answer
about itself.

### Breaking

- **`Options.windows_buffer_bytes` is `Options.buffer_bytes`**, and it sizes
  both backends that are handed a buffer and find the changes in it.

- **`Kind` has another member, `unwatched`, and `Event` another field,
  `target`.** An exhaustive switch over either has to grow an arm.

- **`Filter` has another field, `only`, and a second question, `prunes`.**

- **`Options.max_events` puts a ceiling on a batch** where there was none.

### Added

- **`Kind.unwatched`** says that lookout is no longer watching a path, and
  that nothing under it will be reported. A subdirectory the operating system
  refused — unreadable, or past the per-user watch limit — was swallowed at
  five places, and the only sign of it was a part of the tree that never
  reported anything. It outranks `overflow`: one says look again, the other
  says looking again is the only way you will ever hear about this path.

- **`Watcher.position` and `Options.since`** are how a tool that runs, exits
  and runs again is told what it missed. The position is a short piece of text
  — `Position.token` writes it, `Position.parse` reads it back — and lookout
  persists nothing: the token is the caller's to keep. Only FSEvents can
  answer, because only it is backed by a persistent per-host log
  rather than by a queue that starts empty, and `tracksPosition` says so
  instead of pretending. A resumed watch reports what was created, changed
  and deleted while nothing was watching, resolved against the tree as it is
  now.

- **`Event.target`** says whether the path was a file or a directory. After a
  removal the path cannot be stat-ed to find out, so a caller keeping a model
  of a tree had no way to know what had just left it.

- **`Filter.only`** says what a watch *is* about, which no combination of
  exclusions could express, and `**` crosses a separator, so `src/**/*.zig` is
  a thing that can be written. An include list has to answer two questions
  rather than one — may this path be reported, and may lookout look inside
  this directory — because a list naming files at any depth still has to let
  the walk reach them.

- **`Watcher.wake`** makes a blocked `poll` come back from another thread. A
  program that wanted its thread back had to have left itself a timeout to
  discover that through, and `poll(null)` could not be interrupted at all.

- **`Watcher.watches`** enumerates what the watcher holds — the path, the
  recursion, and whether it is still parked on an ancestor waiting for its
  path to appear. `Watcher.stats` counted them and could not name them, so
  intent could not be diffed against reality.

- **The decoders are fuzzed.** The run of `struct inotify_event` one read
  brings back, the `FILE_NOTIFY_INFORMATION` chain a completed
  `ReadDirectoryChangesW` leaves, and the flags-and-paths buffer the
  FSEvents delivery thread fills are parsers over bytes lookout did not
  write; the matching that decides which two records of a delivery are
  the two halves of one rename is a parser over the records. They are out
  of the backends now, in files that compile on every target rather than
  only on the one whose kernel writes those bytes, each with a
  `std.testing.fuzz` target holding it to one contract: any input yields
  records or a named error, never a crash and never a read past the end
  of the input; every name lies inside the input it was decoded from; and
  the work and the memory are bounded by the input's length. The two over
  the FSEvents records hold one more, being the two that pair: the
  matching is symmetric, so if this record is that one's other half, that
  one is this one's. `zig build test --fuzz` runs them.

- **`Options.max_events`** is a ceiling on one batch. A process writing faster
  than the caller polls made the library grow without bound; past the ceiling
  the names stop being kept and `Kind.overflow` says so against the roots that
  lost them, which is the answer the caller already handles.

### Changed

- **`Options.buffer_bytes` defaults to four megabytes on the Apple backend**,
  where it sizes the buffer the delivery thread copies into and was fixed at
  64 KiB. At about a hundred and ten bytes a record that was room for some six
  hundred paths: ten thousand files created in one directory arrived as four
  hundred and sixty-five creations and one `overflow`, which is true and
  useless to a caller who wanted the names. Four megabytes holds that burst.
  The same option sizes the Windows read buffer, which had its own name before
  and the same job.

- **What a watcher costs is held to a budget.** How long after a change `poll`
  comes back, how much of a burst arrives, and how much memory a watched
  directory costs were each measured once; a measurement nothing checks is one
  that goes quietly wrong.

### Fixed

- **A record the operating system did not write no longer reads past the
  end of the buffer it came in.** All three backends that are handed
  bytes trusted the lengths in the records' own headers: an `inotify`
  event whose name ran past the read, a `FILE_NOTIFY_INFORMATION` whose
  `FileNameLength` ran past what the read transferred, and a chain whose
  `NextEntryOffset` pointed back into the record it followed were each an
  out-of-bounds read away. The Windows name was also loaded as `u16`
  where it lay, which a `NextEntryOffset` that is not even makes a
  misaligned load; it is copied and realigned now. A chain that cannot be
  followed is `Kind.overflow`, which is lookout saying it could not
  account for a read and is what the caller already handles.

- **`reportsRootMove` is absolute on the Apple backend.** It answers
  `removed` there, and a caller switches on it; the backend chose between
  `removed` and `renamed` by asking whether the watched path was there
  when the delivery was read. A root deleted and recreated inside one
  window is there, so it arrived as `renamed` — the one shape the
  predicate says this backend never gives, and the shape a caller
  therefore does not handle. FSEvents says the path to the root changed
  and does not say how, so there was nothing behind the question but a
  race. It is the rule coalescing already has for every other path: a
  path removed and recreated inside one window is `removed`, which means
  look at this path again.

- **ASCII and Latin-1 paths use filesystem-style folding.** lookout compared
  paths byte for byte, which on a volume that folds case is not a degradation
  but a silent total failure: a caller whose spelling differed from the one on
  disk had every event dropped, and nothing said why. An ignore pattern had it
  from the other side — `*.TMP` excluded nothing on a disk holding
  `notes.tmp`. Case and Latin-1 composition are now folded on the targets
  whose file systems fold them, and every comparison between two paths goes
  through one place: the watch root against the path an event names, a pattern
  against an entry, one node against the subtree it is removed with, and the
  key an event is coalesced under. Linux and the BSDs still compare bytes.

- **On Windows a buffer the caller sized for a local disk is no longer a watch
  that dies on a network share.** `ReadDirectoryChangesW` refuses a buffer over
  64 KiB on a remote directory rather than clamping it, and the failure was an
  unmapped error at the point where the watch was re-armed: the watch stopped
  reporting, with no error and no event. lookout comes down to the size a share
  takes by itself.

- **A rename is no longer split into a removal and a creation by the boundary
  of a read.** Both halves arrive together, but "together" is about the
  kernel's queue and not about the buffer lookout reads it into, and all three
  backends that pair renames decided at the end of each read. A half is now
  held until the whole wait is over. On the Apple backend the partner is also
  looked for anywhere in the delivery rather than only next door, because the
  directory the two names are in can be reported between them.

- **A write inside a renamed directory is a write.** The Apple backend tells a
  creation from a write by remembering every path it has seen, and renaming a
  directory left every path under the old name: the first write inside the new
  one looked new. Renaming re-keys the subtree, and a directory that arrives
  already holding a tree — an archive unpacked, or a rename that could not be
  paired — is walked and reported, which is what the backends that recurse
  themselves already did.

- **`max_dir_entries` is one directory's budget on every backend.** It is
  documented as the entries of one watched directory, and the Windows backend
  counted every creation anywhere under a recursive root against one number,
  so twenty directories of three hundred entries overflowed a budget none of
  them reached.

- **`settle_ms` measures the file as well as timing it.** The quiet window on
  its own is a guess about a writer nobody can see, and a kernel that coalesces
  several writes into one notification could leave the window closing over a
  file that was still growing — the exact failure the option exists to prevent.
  One `stat` at the moment the window closes; a file larger than it was starts
  the window again. A writer that stops for longer than the window and then
  starts again is still indistinguishable from one that has finished, and
  `Kind.closed` is the only real answer to that.

- **Six things the documents said that the code did not do.** `Kind.removed`
  said every backend reports a rename as a removal and a creation, which
  `pairsRenames` contradicts; `Kind.renamed` was described as two backends'
  when three produce it for entries; `Stats.registrations` said one per path
  scanned on `poll` when it is one per directory; the module header named three
  backends of five; and the polling backend called itself the one for Windows,
  which has had a backend of its own since 0.1.0. Where a statement can be
  asserted rather than written down, it now is: the suite holds
  `tracksPosition` and the entry budget the same way it already held
  `pairsRenames` and `reportsRootMove`.

## [0.1.1] - 2026-09-14

### Breaking

- **`reportsRootMove` answers with `RootMove` rather than with a boolean**,
  because there are three shapes and not two: `renamed` on `kqueue` and
  `inotify`, `removed` on FSEvents and polling, and `silent` on Windows, where
  the directory handle survives the rename and the rename itself happens in a
  directory the watch was never put on. The boolean said Windows reported
  `removed`, which it does not; a caller waiting for that event waited forever.

### Added

- **`Event.time`** says when lookout first saw the path change in this window,
  on the same clock a caller reads with `std.Io.Timestamp.now(io, .awake)`. An
  event that says only what happened leaves a caller unable to order two
  batches or to tell a change from a backlog.

- **`Options.debounce_ms`** is the third window, and it answers the question
  the other two cannot. `latency_ms` merges what arrives together and reports
  the most significant kind; `settle_ms` waits for a file's contents to stop
  changing. `debounce_ms` holds every kind until the path is quiet and then
  reports it once, carrying the kind seen **last** — so a path deleted and
  recreated inside one window is one `created`, which coalescing cannot say
  because `removed` outranks it.

- **`Watcher.stats()`** reports what a watcher holds: watches, registrations
  the operating system is keeping on its behalf, paths held back by a window,
  and the size of the last batch. The registration count is the one that runs
  into `max_user_watches` and the per-process descriptor limit, and there was
  no way to see it.

- **`Options.windows_buffer_bytes`** sets how much change the Windows kernel
  may hold for one watch between two reads. It was fixed at 64 KiB, which is
  the largest a network share takes and not always the right answer on a local
  disk: a busy tree polled infrequently overflowed and the caller had no way to
  buy headroom. Sizes are held between 4 KiB and 16 MiB and rounded down to a
  multiple of four.

- **`Kind.closed`** says that a file open for writing has been closed: the
  writing is over, from the operating system rather than inferred from a quiet
  window, which is what `Options.settle_ms` can only estimate. Only `inotify`
  is told this, through `IN_CLOSE_WRITE`, so `Options.report_closes` has to ask
  for it and `reportsCloses` says whether this backend will ever produce one —
  a kind that silently means nothing on four backends out of five is worse than
  no kind at all.

- **`Baseline`** answers what `Kind.overflow` could not. The watcher can say
  that its record of a tree is incomplete and not what was lost, because the
  names are gone by the time it knows. A baseline seeded where the watch is
  taken remembers the tree; `diff` re-reads it and returns the creations,
  modifications, attribute changes and removals that the lost events would have
  carried, spelled the way events are and on the same ownership terms as
  `Watcher.poll`. It is the listing comparison the `kqueue` and polling
  backends already made, kept for the caller instead of for the watcher.

- **`AddOptions.pending`** takes a watch on a path that does not exist yet
  instead of failing the `add` with `error.FileNotFound`. The watch is parked
  on the nearest existing ancestor, narrowed to the single entry that leads to
  the path asked for, steps down as the path appears, and is promoted to the
  real watch — recursion, filter and all — with the appearance reported as
  `Kind.created` against it. A tool watching a directory its own first run
  creates had to poll for it.

- **`AddOptions.filter`** says what a watch is not about: `Filter.ignore`, a
  list of path prefixes and simple globs, and `Filter.allow`, a predicate of
  the caller's, both asked about every ancestor of a path so that excluding a
  directory excludes its whole tree. It is applied where lookout does the
  recursion, so on `inotify`, `kqueue` and `poll` an excluded directory is
  never opened and never registered; FSEvents and `ReadDirectoryChangesW`
  recurse in the kernel, which cannot be told about a filter, so there the
  events are dropped and the work happens anyway. `prunesIgnored` is how a
  program asks which of the two it has. Before this, a recursive watch over a
  tree with a large build directory in it paid for every file in it.

- **`LOOKOUT_TRACE`** in the environment makes the Apple backend write what it
  did to standard error: every delivery the system made, every path in it with
  its event id and flags, and every decision that turned one into an event or
  dropped it, alongside each stream being created, started and stopped. It is
  read once per process and is compiled out where libc is not linked. An event
  that did not arrive was not investigable from outside the library.

- **`error.WatchLimitReached` is written down.** Every backend returns it when
  the operating system refuses another watch, and the README had never
  mentioned it.

### Fixed

- **An FSEvents watch no longer goes silent for the life of the program.** The
  backend unscheduled a stream from its dispatch queue before invalidating it,
  and `FSEventStreamInvalidate` requires the stream to still be scheduled: it
  failed its own assertion and did nothing, so every stream was released while
  the system still had it registered. The registrations accumulated, and
  roughly one stream in twenty-five after that was accepted and then never
  delivered anything. The same registration kept a pointer to memory the
  watcher had freed, which is the crash that came with it under a program that
  takes and drops watches quickly.

- **The watched path's own disappearance is reported by every backend.**
  Deleting it is `Kind.removed` everywhere; moving it is `Kind.renamed` where
  the backend watches the object rather than the name. Three backends were
  wrong before: FSEvents reported a deletion as a move, the polling backend saw
  neither because it lists a directory through a handle that outlives the name,
  and the Windows backend dropped the failed read that says the directory is
  gone.

- **`ERROR_NOTIFY_ENUM_DIR`**, the kernel's other spelling of a
  `ReadDirectoryChangesW` buffer overflow, is `Kind.overflow` like the
  zero-length read that says the same thing. It was previously taken for a
  watch going away, which lost the watch as well as the events.

- **A backend waits until the batch has *changed* rather than until it has
  *grown*.** Under `debounce_ms` a push produces no event for a while, and a
  backend watching the event count would have slept through its own deadline —
  with no timeout at all, forever.

- **A directory that appears under a recursive watch with files already inside
  it reports them.** The `kqueue` and polling backends registered such a
  directory by listing it and keeping that listing as the baseline, so
  everything already in it was taken for something that had always been there —
  and the directories among them were never registered, which left a whole
  unpacked tree unwatched below the first level. `inotify` already did this;
  now all three do.

- **A fresh FSEvents watch no longer reports the directory it was just put on
  as `Kind.created`.** The backend resolves a flag against the file system by
  asking whether it has seen the path before, and the walk that seeds that
  answer covered every path under the root and not the root itself. A
  directory's own `modified` and `attributes` flags are dropped too: a
  directory's times move whenever anything inside it moves, no other backend
  reports that, and FSEvents keeps these flags per path and never clears them.

- **`Event.path` is spelled with the platform's own separator** all the way
  down: `/` on POSIX, `\` on Windows, including the part below the watch root.
  The backends already did this; nothing said so, and a caller comparing an
  event against a path it pasted together with `/` matched nothing on Windows.

## [0.1.0] - 2026-09-13

First release.

### Added

- **`Watcher` over five backends behind one API**: FSEvents and `kqueue` on
  Apple platforms, `inotify` on Linux, `ReadDirectoryChangesW` on Windows, and
  a polling backend that needs nothing from the kernel and runs everywhere.
  `Options.backend` picks one; `supported` says which this target has.

- **Renames arrive whole where the kernel knows they are renames.**
  `Event.from` carries where a path came from, and `pairsRenames` says which
  backends can tell. Where they cannot — `kqueue` and polling compare directory
  listings, in which a rename and a delete-plus-create are the same thing — the
  removal and the creation are reported as themselves rather than guessed at.

- **`Options.settle_ms`** waits for a file to stop changing before reporting it
  as modified, which is the difference between reading a copied file and
  reading half of one. `latency_ms` merges the writes that arrive together;
  this waits for the writing to be over.

- **Events are coalesced per path within the `latency_ms` window**, so a file
  written in four chunks is one `modified` rather than four.

- **`Watcher.fd`** exposes the kernel descriptor, so a program with a wait loop
  of its own can wait on the watcher alongside its other descriptors. The
  library starts no threads and calls nothing back.

- **Recursive watches** are implemented by walking and registering each
  directory, and by registering directories created afterwards as they appear.

- **The suite runs once per backend the host can execute**, so the polling
  backend is held to the same contract as the kernel ones instead of to a
  weaker one of its own. `ci/linux.sh` runs it on Linux in Docker, so the
  `inotify` backend is executed rather than merely compiled from a machine that
  is not Linux.

[Unreleased]: https://github.com/pedronaugusto/lookout/compare/v0.13.0...HEAD
[0.13.0]: https://github.com/pedronaugusto/lookout/compare/v0.12.1...v0.13.0
[0.12.1]: https://github.com/pedronaugusto/lookout/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/pedronaugusto/lookout/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/pedronaugusto/lookout/compare/v0.10.1...v0.11.0
[0.8.2]: https://github.com/pedronaugusto/lookout/compare/v0.8.1...v0.8.2
[0.8.1]: https://github.com/pedronaugusto/lookout/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/pedronaugusto/lookout/compare/v0.7.4...v0.8.0
[0.7.4]: https://github.com/pedronaugusto/lookout/compare/v0.7.2...v0.7.4
[0.7.2]: https://github.com/pedronaugusto/lookout/compare/v0.7.0...v0.7.2
[0.7.0]: https://github.com/pedronaugusto/lookout/compare/v0.5.4...v0.7.0
[0.5.4]: https://github.com/pedronaugusto/lookout/compare/v0.5.3...v0.5.4
[0.5.3]: https://github.com/pedronaugusto/lookout/compare/v0.5.1...v0.5.3
[0.5.1]: https://github.com/pedronaugusto/lookout/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/pedronaugusto/lookout/compare/v0.4.2...v0.5.0
[0.4.2]: https://github.com/pedronaugusto/lookout/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/pedronaugusto/lookout/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/pedronaugusto/lookout/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/pedronaugusto/lookout/releases/tag/v0.3.0
[0.2.0]: https://github.com/pedronaugusto/lookout/releases/tag/v0.2.0
[0.1.1]: https://github.com/pedronaugusto/lookout/releases/tag/v0.1.1
[0.1.0]: https://github.com/pedronaugusto/lookout/tree/72e226adccd3b6490bf992d56ab9a0c4c8e6e8c2
