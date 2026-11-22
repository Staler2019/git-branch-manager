#pragma once

#include "core/base/CancellationToken.h"
#include "core/base/Error.h"
#include "core/base/ObjectId.h"
#include "core/git/IProcessRunner.h"
#include "core/git/RepoPaths.h"
#include "core/git/UnifiedDiffParser.h"

#include <cstdint>
#include <list>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

namespace gbm {

/// One entry in a commit's changed-file list, from `diff-tree --raw` plus a
/// second `diff-tree --numstat` pass for the line counts.
///
/// No file *content* is read either way -- both are summaries -- but the
/// numstat pass does make git compute the diff, so this is no longer as close
/// to free as the raw pass alone was. `fileListCache_` covers the repeat cost
/// of clicking back to a commit already visited.
struct ChangedFile {
    std::string path;
    std::string oldPath;  ///< Set for renames and copies.
    FileChangeKind kind = FileChangeKind::Modified;
    std::string oldMode;
    std::string newMode;
    std::string oldBlob;
    std::string newBlob;
    int similarity = 0;

    /// Spec page 02 item 10's "+12" badge. Both stay 0 for a binary blob,
    /// which numstat reports as "-" rather than a number -- no badge is the
    /// honest rendering for something that has no lines.
    std::uint32_t addedLines = 0;
    std::uint32_t removedLines = 0;
};

/// How many files one commit changed. The Changed files column's whole
/// payload -- deliberately not a `ChangedFile` list, because the column shows
/// a number and a viewport's worth of full lists is a great deal of string.
struct CommitFileCount {
    ObjectId commit;
    std::uint32_t fileCount = 0;
};

struct DiffOptions {
    /// Options for a diff whose single hunk is the whole file: context lines
    /// set to git's largest accepted `-U` value. The full-file view fills the
    /// rows between the -U3 cards from it; every stage/unstage/discard still
    /// resolves against the -U3 diff (StageOps recomputes that one).
    ///
    /// INT32_MAX rather than UINT32_MAX: git parses `-U` into an int. Measured
    /// on git 2.56.0: `-U2147483647` on a 50-line file with edits at lines 5
    /// and 45 prints one `@@ -1,50 +1,50 @@` hunk.
    static DiffOptions fullFile() {
        DiffOptions options;
        options.contextLines = 2147483647u;
        return options;
    }

    std::uint32_t contextLines = 3;
    bool ignoreWhitespace = false;
    bool ignoreEolOnly = false;  ///< Hides CRLF-only noise, common on Windows.
    bool detectRenames = true;
    /// For merges: diff against the first parent (`--diff-merges=first-parent`,
    /// needs git 2.31+). Without it git's default applies and `diff-tree`
    /// prints *nothing at all* for a merge -- an empty changed-file list and
    /// an empty patch, which is what this repo shipped before.
    ///
    /// Note `--first-parent` is **not** the flag: `diff-tree` accepts it and
    /// silently ignores it. Measured here on merge `d2010dd`: with
    /// `--first-parent` the raw output is empty, with
    /// `--diff-merges=first-parent` it is the same 19 paths
    /// `git diff <first-parent> <merge>` reports. `git log` is the command
    /// that honours `--first-parent`; see `HistoryProvider`'s own flag, which
    /// is a different setting on a different command.
    ///
    /// Setting this false does not switch to "show every parent" -- it
    /// restores git's default, i.e. the empty-for-merges behaviour above. No
    /// caller sets it false; a caller that wanted both sides would need
    /// `--diff-merges=separate` and a consumer prepared for one path to
    /// appear once per parent.
    bool firstParentOnly = true;

    /// Rename detection is quadratic in changed paths; above this many it is
    /// switched off so a sweeping refactor commit still opens.
    std::uint32_t renameDetectionLimit = 2000;

    std::uint64_t hash() const;
};

/// Bounded-by-bytes LRU. Sizing by entry count is the wrong knob here: one
/// 2 MB diff and ten thousand three-line diffs are not interchangeable.
template <class Key, class Value, class Hasher = std::hash<Key>>
class LruByBytes {
public:
    explicit LruByBytes(std::size_t budgetBytes) : budget_(budgetBytes) {}

    std::shared_ptr<const Value> get(const Key& key) {
        std::lock_guard<std::mutex> lock(mutex_);
        const auto it = map_.find(key);
        if (it == map_.end()) {
            return nullptr;
        }
        order_.splice(order_.begin(), order_, it->second.position);
        return it->second.value;
    }

    void put(const Key& key, std::shared_ptr<const Value> value, std::size_t bytes) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (const auto existing = map_.find(key); existing != map_.end()) {
            used_ -= existing->second.bytes;
            order_.erase(existing->second.position);
            map_.erase(existing);
        }
        order_.push_front(key);
        map_.emplace(key, Entry{std::move(value), bytes, order_.begin()});
        used_ += bytes;

        while (used_ > budget_ && !order_.empty()) {
            const Key& oldest = order_.back();
            if (const auto victim = map_.find(oldest); victim != map_.end()) {
                used_ -= victim->second.bytes;
                map_.erase(victim);
            }
            order_.pop_back();
        }
    }

    void clear() {
        std::lock_guard<std::mutex> lock(mutex_);
        map_.clear();
        order_.clear();
        used_ = 0;
    }

    std::size_t usedBytes() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return used_;
    }

    std::size_t size() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return map_.size();
    }

private:
    struct Entry {
        std::shared_ptr<const Value> value;
        std::size_t bytes = 0;
        typename std::list<Key>::iterator position;
    };

    mutable std::mutex mutex_;
    std::size_t budget_;
    std::size_t used_ = 0;
    std::list<Key> order_;
    std::unordered_map<Key, Entry, Hasher> map_;
};

/// Produces diffs by running `git diff`/`git diff-tree` and parsing the output.
///
/// Two caches make clicking through history feel instant: the changed-file list
/// per commit, and the parsed diff per blob pair. Neither is ever persisted to
/// disk — a stale on-disk cache of object data would produce *wrong* diffs, and
/// wrong is worse than slow.
class DiffService {
public:
    /// Byte budget for parsed diffs.
    static constexpr std::size_t kDiffCacheBytes = 48u * 1024u * 1024u;
    /// Changed-file lists are small; this many covers a long browsing session.
    static constexpr std::size_t kFileListCacheEntries = 512;

    DiffService(IProcessRunner& runner, RepoPaths paths);

    using ChangedFilesPtr = std::shared_ptr<const std::vector<ChangedFile>>;
    using ParsedDiffPtr = std::shared_ptr<const ParsedDiff>;

    /// Changed files for a commit. For a merge, defaults to the first-parent diff
    /// (what a reviewer usually wants) with the combined diff available on demand.
    GitResult<ChangedFilesPtr> changedFiles(const ObjectId& commit,
                                            const DiffOptions& options,
                                            CancellationToken token);

    /// Changed-file counts for many commits in a single git invocation.
    ///
    /// The History column needs one number per visible row, and calling
    /// [changedFiles] per row would be one process per row. This is one
    /// `git log --no-walk --raw` over the whole viewport instead.
    ///
    /// Its answer must equal `changedFiles(c).size()` for every commit, or
    /// the column and the panel it opens contradict each other on screen.
    /// Two things are load-bearing for that and neither is obvious:
    ///
    ///  * The rename flag is always passed explicitly, from the same
    ///    [rawRenameFlag] both paths call. `git log` is porcelain and honours
    ///    `diff.renames` (default *true* since git 2.9, and settable per
    ///    repository); `diff-tree` is plumbing and ignores it. Omitting the
    ///    flag would therefore make the two disagree on every rename commit,
    ///    and would additionally let a user's own `diff.renames = false` move
    ///    one of them and not the other.
    ///  * The `--raw` records are parsed by the same code, not by a second
    ///    reader written to the same spec.
    ///
    /// Commits are returned keyed by oid and **not** in the order given:
    /// `git log --no-walk` sorts by commit date unless asked not to. A commit
    /// git does not report at all is absent from the result rather than
    /// present with zero, so a caller can tell "no files" from "not
    /// answered".
    GitResult<std::vector<CommitFileCount>> commitFileCounts(const std::vector<ObjectId>& commits,
                                                             const DiffOptions& options,
                                                             CancellationToken token);

    /// Diff of one file within a commit. `oldPath` (empty for none) is the
    /// file's name before the commit when the commit renamed it: it joins
    /// the pathspec, or git never sees the deleted half and reports the new
    /// name as a whole-file add.
    ///
    /// Cached. Key: commit, `oldPath`, `path` and `options.hash()` -- the
    /// same file asked for with and without its old path is two different
    /// diffs (a rename vs an add), so both paths are in the key. Invalidated
    /// by nothing: a commit's content never changes. Missing `oldPath` from
    /// the key would hand a rename request the cached whole-file add.
    GitResult<ParsedDiffPtr> commitFileDiff(const ObjectId& commit,
                                            const std::string& path,
                                            const std::string& oldPath,
                                            const DiffOptions& options,
                                            CancellationToken token);

    /// Whole-commit diff. Subject to the parser's size cap.
    GitResult<ParsedDiffPtr> commitDiff(const ObjectId& commit,
                                        const DiffOptions& options,
                                        CancellationToken token);

    /// Unstaged (work tree vs index) or staged (index vs HEAD) changes.
    ///
    /// **An untracked file is answered too, and only `git diff` cannot see
    /// it.** The path is in neither the index nor HEAD, so `git diff` prints
    /// nothing at all for it -- the same asymmetry `WorkingCopyEntry`'s line
    /// counts already work around by reading the file. When exactly one path
    /// is asked for on the unstaged side and the plain diff came back empty,
    /// [untrackedFileDiff] takes over. The multi-path and whole-work-tree
    /// forms deliberately do not: enumerating the untracked set is
    /// `git status`'s job, not this one's, and every production caller passes
    /// a single path.
    GitResult<ParsedDiffPtr> workingTreeDiff(bool staged,
                                             const std::vector<std::string>& paths,
                                             const DiffOptions& options,
                                             CancellationToken token);

    /// Work tree vs an arbitrary past commit -- "Compare with working copy".
    /// Deliberately uncached, like workingTreeDiff: the work tree changes
    /// under us, and the only honest cache key would have to include every
    /// file's mtime and size.
    ///
    /// `paths` (empty: the whole tree) narrows it to a pathspec -- Compare's
    /// per-file full read passes a renamed file's old and new names so git
    /// can pair them ([GIT-rename-pathspec-needs-both-paths]).
    GitResult<ParsedDiffPtr> commitVsWorkingTree(const ObjectId& commit,
                                                 const DiffOptions& options,
                                                 CancellationToken token,
                                                 const std::vector<std::string>& paths = {});

    /// `git stash show -p stash@{N}`. Shells out to git's own stash-show
    /// rather than re-deriving the diff from a stash commit's parents (HEAD,
    /// index, and optionally a third untracked-files parent): matching git's
    /// own output exactly is safer than hand-rolling that merge-diff logic.
    /// Deliberately uncached, like commitVsWorkingTree: `stash@{N}` is a
    /// moving reference (N means "Nth most recent"), so a cache keyed on the
    /// index alone would go stale the moment an earlier stash is dropped.
    GitResult<ParsedDiffPtr> stashDiff(int stashIndex,
                                       bool includeUntracked,
                                       const DiffOptions& options,
                                       CancellationToken token);

    void clearCaches();

    std::size_t diffCacheBytes() const { return diffCache_.usedBytes(); }

private:
    std::vector<std::string> diffFlags(const DiffOptions& options) const;

    /// True when [path] exists in the index. One `git ls-files` -- git's own
    /// answer, not a guess reconstructed from the work tree. A failure leaves
    /// the question unanswered; the caller treats that as "assume tracked",
    /// which is the conservative side (it declines to synthesise a diff).
    GitResult<bool> isPathInIndex(const std::string& path, CancellationToken token);

    /// `git diff --no-index -- /dev/null <path>`: the whole file as one
    /// added-lines diff. Only reached for a path [workingTreeDiff] has
    /// already established is untracked.
    GitResult<ParsedDiffPtr> untrackedFileDiff(const std::string& path,
                                               const DiffOptions& options,
                                               CancellationToken token);

    IProcessRunner& runner_;
    RepoPaths paths_;

    LruByBytes<std::string, ParsedDiff> diffCache_{kDiffCacheBytes};
    LruByBytes<std::string, std::vector<ChangedFile>> fileListCache_{kFileListCacheEntries * 4096};
};

}  // namespace gbm
