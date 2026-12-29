//! Which paths under a watch the caller wants, and which are not worth
//! watching at all.
//!
//! A filter is things a caller can combine: a list of patterns
//! naming what to leave out, a list naming what to keep and nothing
//! else, a predicate of their own for everything a pattern cannot
//! say, and how far below the root to go. The first three answer the same question -- is this path part of the
//! watch -- and the patterns to leave out and the predicate are asked
//! about every ancestor of a path, so excluding a directory excludes
//! everything below it without naming any of it.
//!
//! Where lookout does the recursion itself -- `inotify`, `kqueue` and
//! `poll` -- an excluded directory is never opened and never registered,
//! so it costs neither a kernel watch nor a descriptor. Where the kernel
//! recurses -- FSEvents and `ReadDirectoryChangesW` -- the work is the
//! kernel's and the filter can only save the caller the event. That
//! difference is `lookout.prunesIgnored`.
//!
//! An excluded path is treated exactly as a path outside the watch. A
//! rename between a name the filter keeps and one it excludes is
//! reported as a rename in or out of the watch would be: `created` at the
//! kept new name, `removed` at the kept old one. See
//! `lookout.pairsRenames`.
//!
//! Name matching follows the measured directory policy unless the caller
//! sets `case` or `normalization`. Sweep owns the glob grammar and Unicode.

const sweep = @import("sweep");
const identity = @import("identity.zig");
const IgnoreState = @import("IgnoreState.zig");
const Filter = @This();

/// Explicit filter preference; null follows the directory policy.
case: ?sweep.Case = null,
/// Explicit scalar normalization preference, separate from identity.
normalization: ?identity.Policy.Normalization = null,

/// Patterns naming what this watch is not about, matched against each
/// path below the watch root.
///
/// A pattern is matched against the path relative to the watch root,
/// unless it is itself absolute, in which case it is matched against the
/// absolute path. The syntax is git's, as in a `.gitignore` line, matched
/// by [sweep](https://github.com/pedronaugusto/sweep):
///
/// * `*` matches any run of characters within one path component, `?`
///   exactly one character, and `[a-z]` or `[!a-z]` one character from a
///   set or outside it. None of them matches a separator.
/// * `**` standing as a whole component matches any number of
///   components, none included: `build/**` is everything below `build`,
///   and `src/**/*.zig` covers `src/main.zig` as well as
///   `src/deep/main.zig`. Anywhere else, as in `a**b`, it is `*`.
/// * `\` makes the character after it literal, except on Windows, where
///   it is a separator like `/`.
/// * A pattern holding no separator is matched against the final
///   component at any depth, so `node_modules` excludes one wherever it
///   is and `*.tmp` excludes the temporary files wherever they are
///   written.
/// * A pattern that matches a directory excludes everything below it,
///   because every ancestor of a path is tested as well as the path.
///
/// A pattern git would refuse -- an unclosed `[`, an unknown `[:class:]`,
/// a trailing `\` -- makes `lookout.Watcher.add` return
/// `error.InvalidPattern`. Empty patterns are ignored.
///
/// Borrowed only for the duration of `lookout.Watcher.add`, which copies
/// what it keeps.
ignore: []const []const u8 = &.{},

/// Patterns naming what this watch *is* about, in the same syntax. Empty,
/// the default, means everything the other two allow.
///
/// A path is reported when it matches one of these, and a directory is
/// walked into when a pattern could still match something inside it --
/// otherwise `only = &.{"src/**/*.zig"}` would exclude `src` and take
/// the files under it with it. So an include list narrows the events
/// without narrowing the walk further than it has to.
///
/// `ignore` wins: a path named by both is excluded.
only: []const []const u8 = &.{},

/// The caller's own answer, asked for every path a pattern did not
/// already exclude, and for each of its ancestors. Returning `false`
/// excludes the path, and with it everything below it when the path is a
/// directory.
///
/// It is asked about a directory before that directory is registered,
/// as the patterns are, so where lookout does the recursion a directory
/// it excludes is never opened and never costs a kernel watch or a
/// descriptor. A predicate backed by a repository's ignore rules prunes
/// the ignored trees exactly as `ignore` would. It is not told whether
/// the path is a directory; a rule that applies only to directories
/// has to look.
///
/// `path` is absolute, and is the path as lookout spells it. The `Allow`
/// is the caller's, embedded in whatever answers; keeping it alive for the
/// life of the watch is the caller's too.
allow: ?*const Allow = null,

/// How many components below the root the watch goes: 1 is the root's own
/// entries, 2 theirs as well. Null, the default, is all the way down, and 0 is
/// the root alone.
///
/// An entry further down is excluded. A directory at the limit is told as any
/// entry is, and never looked into: where lookout does the recursion it is not
/// opened or registered, and elsewhere the system still reads what happens in it
/// and lookout drops it. It narrows a recursive watch; one that is not recursive
/// has a depth of 1 whatever this says above that. A path a followed link leads
/// to is as deep as it is spelled, under the link.
///
/// A directory moved nearer the root brings entries into the watch. They are told
/// `created` where lookout looks into it, and on `windows` its `renamed` stands
/// for them, as for any directory moved.
max_depth: ?usize = null,

/// The ignore files under the watch, read as git reads a repository's
/// `.gitignore` files: each directory's file speaks for the paths below
/// it, a deeper one overrides a shallower one, and a `!` line brings back
/// what an earlier line left out -- except below a directory already left
/// out, where git reads nothing and neither does lookout. Null, the
/// default, reads none.
///
/// A path the files exclude is excluded as an `ignore` pattern excludes
/// it, ancestors included, so where lookout does the recursion an ignored
/// tree is never opened or registered. `ignore`, `only` and `allow` are
/// asked first and win: a `!` line cannot bring back what `ignore`
/// excludes.
///
/// The files are read when a path below them is first asked about, and
/// read again when an event names one of them anywhere under the watch:
/// the watch is then refiltered (`lookout.Watcher.refilter`) against
/// what they now say. A directory made at a name, or moved to it, is asked
/// for its own files, whatever was read there before. A `Kind.overflow` reads them again as well, since
/// the change to one may be among what was lost. A file that is there and
/// cannot be read counts as absent, as git warns and goes on, and is listed
/// by `lookout.Watcher.unreadIgnoreFiles`. A read that runs out of memory
/// is the failure of the `poll`, `add` or `refilter` that asked.
///
/// A line for directories alone (`build/`) says nothing of a path that is
/// gone, which can no longer be looked at to see what it was. So the removal
/// of a directory such a line left out is reported by `inotify`, `kqueue`,
/// `windows` and `poll`, and not by `fsevents`, which reports the removal of
/// the paths it knew alone.
///
/// `lookout.Baseline` reads no ignore files: a filter with them is
/// `error.UnsupportedBaselineFilter` there, as one with `allow` is.
ignore_files: ?IgnoreFiles = null,

/// A predicate on paths, embedded in what answers it: `allowFn` is given
/// the `Allow` it was asked through, and finds its owner from it with
/// `@fieldParentPtr`.
pub const Allow = struct {
    allowFn: *const fn (allow: *const Allow, path: []const u8) bool,

    /// Whether `path` is allowed.
    pub fn admits(a: *const Allow, path: []const u8) bool {
        return a.allowFn(a, path);
    }
};

/// Which files hold a watch's ignore rules (`ignore_files`).
pub const IgnoreFiles = struct {
    /// The names of a directory's ignore files, read in order: a later
    /// name's lines win over an earlier one's in the same directory.
    /// Borrowed only for the duration of `lookout.Watcher.add` or
    /// `refilter`, which copy them.
    names: []const []const u8 = &.{".gitignore"},
    /// Private: the watch's reading of the files, which the watcher sets
    /// on the copy it hands its backends. Null in a filter a caller makes.
    state: ?*IgnoreState = null,
};

/// A filter that excludes nothing, which is what a watch has unless the
/// caller says otherwise.
pub const none: Filter = .{};
