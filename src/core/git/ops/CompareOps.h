#pragma once

#include "core/base/CancellationToken.h"
#include "core/base/Error.h"
#include "core/base/ObjectId.h"
#include "core/git/IProcessRunner.h"
#include "core/git/RepoPaths.h"
#include "core/git/UnifiedDiffParser.h"

#include <string>
#include <vector>

namespace gbm {

struct CompareRequest {
    std::string leftRef;
    std::string rightRef;
    /// The file list's range. true: `left...right`, right's changes since the
    /// merge base -- the GitHub-style "compare branches" view. false:
    /// `left..right`, the two tips diffed directly. The commit list ignores it
    /// (see CompareResult::commits).
    bool threeDot = true;
};

struct CompareResult {
    /// Null (`ObjectId::isNull()`) when the two refs share no common
    /// ancestor -- unrelated histories are a valid state to display, not an
    /// error (see CompareOps.cpp's readMergeBase for how git signals this).
    ObjectId mergeBase;
    /// `git rev-list left..right`, newest first: only the commits the right
    /// side has and the left lacks, in either range mode (user ruling, 2026-11:
    /// 「不會包含我這邊多出來的commit」). Oids only -- the Compare tab reads
    /// subject/author from the commit-meta cache History shares.
    std::vector<ObjectId> commits;
    /// File-level summary only (kind, paths, line counts) -- no hunks. Use
    /// compareFileDiff() for one file's full diff.
    std::vector<DiffFile> files;
};

struct CompareFileDiffRequest {
    std::string leftRef;
    std::string rightRef;
    bool threeDot = true;
    std::string path;
    /// The file's name on the left side when the range renamed it (the
    /// compare file list's `oldPath`), or empty. It joins the pathspec so git
    /// can pair the rename instead of reporting a whole-file add.
    std::string oldPath;
    /// Unlimited context (DiffOptions::fullFile()), so the one hunk is the
    /// whole file: the full-file view's read. False leaves git's default.
    bool fullFile = false;
};

/// Runs the read-only two-ref comparison queries backing the M6 Compare tab
/// (spec page 12): merge-base, the commits only the right side has, the
/// changed-file summary, and a single file's full diff.
///
/// All of them are reads via `git diff`/`git rev-list`/`git merge-base` -- there is
/// no `Operation` subclass here because nothing mutates the repository, the
/// same reasoning as RefStore/RemoteStore. Unlike RemoteStore::list() (which
/// publishes one "current" snapshot), a Compare tab's inputs are two
/// user-chosen refs and the UI allows several tabs open at once with
/// different ref pairs -- so this is consumed through the capi layer's
/// per-request "echo the query params back" pattern
/// (Session::requestCommitFileDiff is the existing precedent), not the
/// single-published-state pattern.
class CompareStore {
public:
    CompareStore(IProcessRunner& runner, RepoPaths paths);

    /// mergeBase + commits + files together: opening a Compare tab always
    /// wants all three, so this is one call rather than three round trips.
    GitResult<CompareResult> compare(CompareRequest request, CancellationToken token);

    /// `git rev-list base..tip`, newest first: the commits reachable from tip
    /// but not from base. Also the Working Copy compare's list (`ref..HEAD`).
    GitResult<std::vector<ObjectId>> commitsOnlyIn(const std::string& base,
                                                   const std::string& tip,
                                                   CancellationToken token);

    /// A single file's full diff between the two refs, via
    /// UnifiedDiffParser -- see CompareOps.cpp for why this doesn't go
    /// through DiffService.
    GitResult<ParsedDiff> compareFileDiff(CompareFileDiffRequest request, CancellationToken token);

private:
    IProcessRunner& runner_;
    RepoPaths paths_;
};

}  // namespace gbm
