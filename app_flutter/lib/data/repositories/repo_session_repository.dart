import 'dart:collection';
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ffi/event_dispatcher.dart';
import '../ffi/gbm_bindings.dart';
import '../ffi/json_codec.dart';
import '../models/bisect_status.dart';
import '../models/branch_deletion_probe.dart';
import '../models/blame_result.dart';
import '../models/keyed_read_reply.dart';
import '../models/read_keys.dart';
import '../models/changed_file.dart';
import '../models/clean_entry.dart';
import '../models/commit_meta.dart';
import '../models/file_history_entry.dart';
import '../models/git_error.dart';
import '../models/git_identity.dart';
import '../models/graph_snapshot.dart';
import '../models/lfs_state.dart';
import '../models/line_history_chunk.dart';
import '../models/operation_choice.dart';
import '../models/app_log_events.dart';
import '../models/operation_record.dart';
import '../models/operation_record.dart' as log_rules show retractLogEntries;
import '../models/parsed_conflict_file.dart';
import '../models/parsed_diff.dart';
import '../models/rebase_todo_entry.dart';
import '../models/ref_snapshot.dart';
import '../models/refresh_timings.dart';
import '../models/remote_counterpart.dart';
import '../models/reflog_entry.dart';
import '../models/remote_info.dart';
import '../models/remote_prune_preview_entry.dart';
import '../models/repo_state.dart' as model;
import '../models/stash_entry.dart';
import '../models/submodule_info.dart';
import '../models/undo_entry.dart';
import '../models/working_copy_status.dart';
import '../models/worktree_info.dart';
import 'app_preferences_repository.dart';
import 'gbm_bindings_provider.dart';
import 'git_timeout_multiplier_sync.dart';
import 'pending_operation_tracker.dart';
import 'recents_repository.dart';
import 'open_repo_sessions.dart';
import 'repo_identity.dart';

/// Mirrors `gbm::ResetMode` (src/core/git/ops/ResetOps.h) -- ordinal order
/// matters, it is passed straight through to `gbm_reset_to`.
enum ResetMode { soft, mixed, hard }

/// Mirrors `gbm::MergeMode` (src/core/git/ops/MergeOps.h) -- ordinal order
/// matters, it is passed straight through to `gbm_merge_branch`.
enum MergeMode { fastForwardOnly, noFastForward, squash }

/// Mirrors `gbm::ConflictResolution` (src/core/git/ops/ConflictOps.h) --
/// ordinal order matters, it is passed straight through to
/// `gbm_resolve_conflict`.
enum ConflictResolution { takeOurs, takeTheirs, markResolved, writeResolved }

/// Reply to [RepoSessionController.requestDiff]: the diff plus which
/// path/staged pair it answers, so a caller that fired several diff
/// requests can tell which one just arrived -- mirrors
/// GBM_EVENT_WORKING_COPY_DIFF_READY's payload shape.
class WorkingCopyDiffReply {
  const WorkingCopyDiffReply({
    required this.path,
    required this.staged,
    required this.diff,
  });

  factory WorkingCopyDiffReply.fromJson(Map<String, dynamic> json) {
    return WorkingCopyDiffReply(
      path: json['path'] as String,
      staged: json['staged'] as bool,
      diff: ParsedDiff.fromJson(json['diff'] as Map<String, dynamic>),
    );
  }

  final String path;
  final bool staged;
  final ParsedDiff diff;
}

/// Key of one entry in [RepoSessionState.workingCopyDiffs].
///
/// Both halves are load-bearing: the same path has two independent diffs
/// (work tree vs index, index vs HEAD) and the Working Copy view shows them
/// at the same time, so a key that dropped `staged` would make the two
/// overwrite each other -- which is the single-slot behaviour this replaced.
String workingCopyDiffKey(String path, {required bool staged}) =>
    '$staged:$path';

/// Upper bound on [RepoSessionState.workingCopyDiffs]' size.
///
/// Before fix/refresh-ui-first-tiering this map was implicitly bounded by
/// every status publish clearing it outright -- see
/// [RepoSessionController.publishWorkingCopyStatus]'s doc comment for why
/// that clear is gone and what replaced it. Two entries cover the file
/// currently selected (its unstaged and staged side); four lets the user
/// click back to the file they were just looking at without a re-fetch.
const int kMaxCachedWorkingCopyDiffs = 4;

/// Upper bound on each read-only full-file map History and Compare keep
/// ([RepoSessionState.commitFileDiffs], whose entries are -U3 rather than
/// whole files, [RepoSessionState.commitFileFullDiffs],
/// [RepoSessionState.compareFileFullDiffs],
/// [RepoSessionState.compareWorkingCopyFileFullDiffs]): a whole file per
/// entry, so
/// small. Keys are request-shaped (see [commitFileFullDiffKey]) and every
/// distinct request is a distinct entry. Invalidated by nothing but this
/// bound and by a newer reply for the same key replacing the entry -- a
/// commit's content never changes. A miss only costs a re-read: the pane
/// draws the -U3 diff until the full one lands.
const int kMaxCachedFullDiffs = 4;

/// [RepoSessionState.commitFileDiffs]' and
/// [RepoSessionState.commitFileFullDiffs]' key: the commit and the path the
/// request named (a NUL cannot occur in either). Compare's map reuses
/// [CompareFileDiffResult.key].
String commitFileFullDiffKey(String oid, String path) => '$oid\u0000$path';

/// [RepoSessionState.compareWorkingCopyFileFullDiffs]' key: the ref and the
/// path the request named. Unlike History's and ref↔ref Compare's, this
/// entry's content moves with the work tree; Compare re-reads it on every
/// refresh sweep (plan S3-dv r1), and the newer reply replaces it.
String compareWorkingCopyFileFullDiffKey(String ref, String path) =>
    '$ref\u0000$path';

/// One fingerprint string per (path, side) key reachable from [status],
/// built from exactly the fields a diff *reply*'s content depends on.
///
/// [RepoSessionController.publishWorkingCopyStatus] compares this against
/// the previous status's fingerprints to decide which cached
/// [RepoSessionState.workingCopyDiffs] entries are still valid -- a changed
/// fingerprint (or a key absent from the new map entirely) means the old
/// reply may reference hunks or line numbers that no longer exist. "The
/// path is still present" is deliberately not the condition: staging one
/// hunk renumbers the *other* side's hunks too, so a survived path can
/// still carry a stale reply.
///
/// An untracked entry whose [WorkingCopyEntry.untrackedSize] and
/// [WorkingCopyEntry.untrackedMtimeTicks] are **both** 0 gets no key on the
/// unstaged side at all. That pair means "not measured" (see their own doc
/// comment) -- treating "not measured" as "unchanged" would keep a stale
/// diff for a file whose stat failed or whose size crossed the byte cap,
/// which is the same mistake `WorkingCopyStatus.h`'s "0 means not measured" warns against one
/// layer down.
@visibleForTesting
Map<String, String> workingCopyDiffFingerprints(WorkingCopyStatus status) {
  final Map<String, String> fingerprints = <String, String>{};
  for (final WorkingCopyEntry entry in status.entriesWithUnstagedSide) {
    if (entry.untracked &&
        entry.untrackedSize == 0 &&
        entry.untrackedMtimeTicks == 0) {
      continue;
    }
    fingerprints[workingCopyDiffKey(entry.path, staged: false)] = <Object>[
      entry.hasUnstagedChange,
      entry.untracked,
      entry.worktreeStatus.value,
      entry.unstagedAdded,
      entry.unstagedRemoved,
      entry.isConflicted,
      entry.conflict.value,
      entry.ancestorBlob,
      entry.oursBlob,
      entry.theirsBlob,
      entry.isSubmodule,
      entry.untrackedSize,
      entry.untrackedMtimeTicks,
    ].join('|');
  }
  for (final WorkingCopyEntry entry in status.staged) {
    fingerprints[workingCopyDiffKey(entry.path, staged: true)] = <Object>[
      entry.staged,
      entry.indexStatus.value,
      entry.stagedAdded,
      entry.stagedRemoved,
      entry.oldPath,
      entry.similarity,
      entry.isSubmodule,
    ].join('|');
  }
  return fingerprints;
}

/// Reply to [RepoSessionController.requestWorkingTreeContent]: mirrors
/// GBM_EVENT_WORKING_TREE_CONTENT_READY's payload shape.
class WorkingTreeContentReply {
  const WorkingTreeContentReply({
    required this.path,
    required this.content,
    required this.editable,
  });

  factory WorkingTreeContentReply.fromJson(Map<String, dynamic> json) {
    return WorkingTreeContentReply(
      path: json['path'] as String,
      content: json['content'] as String,
      editable: json['editable'] as bool,
    );
  }

  final String path;
  final String content;
  final bool editable;
}

/// Reply to [RepoSessionController.exportFileAtRevision]: mirrors
/// GBM_EVENT_FILE_AT_REVISION_EXPORTED's payload shape.
///
/// The three request parameters are echoed back by the capi so a listener
/// with several exports in flight can tell which one this is -- match on
/// [destPath], which the caller chose and is therefore unique per request,
/// rather than on [path], which repeats across revisions.
class FileAtRevisionExport {
  const FileAtRevisionExport({
    required this.revision,
    required this.path,
    required this.destPath,
    required this.succeeded,
    this.error,
  });

  factory FileAtRevisionExport.fromJson(Map<String, dynamic> json) {
    final Object? error = json['error'];
    return FileAtRevisionExport(
      revision: json['revision'] as String,
      path: json['path'] as String,
      destPath: json['destPath'] as String,
      succeeded: json['succeeded'] as bool,
      error: error is Map<String, dynamic> ? GitError.fromJson(error) : null,
    );
  }

  final String revision;
  final String path;

  /// Where the bytes were written. Only meaningful when [succeeded] --
  /// nothing is created on disk otherwise, so a caller must never hand this
  /// to the OS without checking.
  final String destPath;
  final bool succeeded;

  /// Why it failed, or null on success. Present rather than routed through
  /// `lastError` because a failed export is the answer to one specific
  /// request, not a repository-wide error state.
  final GitError? error;
}

/// A [RepoSessionController.requestPreparedMessage] reply: the commit
/// message git prepared for the merge or squash in progress, comment lines
/// already stripped by core (`PreparedMessageStore`).
class PreparedMessageReply {
  const PreparedMessageReply({required this.message, required this.failed});

  factory PreparedMessageReply.fromJson(Map<String, dynamic> json) =>
      PreparedMessageReply(
        message: json['message'] as String? ?? '',
        failed: json['error'] != null,
      );

  /// Empty when git prepared none, or when [failed].
  final String message;

  /// The read failed (the reason went to `lastError` through
  /// GBM_EVENT_ERROR_OCCURRED). Kept apart from an empty [message] because
  /// the Working Copy box replaces its text on a reply, and a failure must
  /// not clear it.
  final bool failed;
}

/// Reply to [RepoSessionController.requestSquashMessage]: mirrors
/// GBM_EVENT_SQUASH_MESSAGE_READY -- the text `git merge --squash <source>`
/// would write to SQUASH_MSG (merge-rebase-dialogs-spec.html 02-C, ruling ⑨).
///
/// **Not a cache.** The session keeps only the latest reply, and the Merge
/// dialog asks again on every open and every pick. What makes a reply usable
/// is [isCurrentFor]: the text lists the commits in `headOid..sourceOid`, so
/// it is right only while HEAD and the source still point there. Missing
/// that check writes the wrong commit list into a permanent commit message.
class SquashMessagePreview {
  const SquashMessagePreview({
    required this.source,
    required this.headOid,
    required this.sourceOid,
    required this.message,
    required this.failed,
  });

  factory SquashMessagePreview.fromJson(Map<String, dynamic> json) =>
      SquashMessagePreview(
        source: json['source'] as String? ?? '',
        headOid: json['headOid'] as String? ?? '',
        sourceOid: json['sourceOid'] as String? ?? '',
        message: json['message'] as String? ?? '',
        failed: json['error'] != null,
      );

  final String source;
  final String headOid;
  final String sourceOid;

  /// Empty when the source adds nothing to HEAD, or when [failed].
  final String message;

  /// The preview could not be built (an unknown source, a git failure).
  final bool failed;

  /// Whether this reply answers a request for [requestedRef] -- the full
  /// ref the dialog handed git, e.g. `refs/heads/x` -- against [refs] as
  /// they are now: same ref, and neither HEAD nor that ref's tip moved.
  bool isCurrentFor(String requestedRef, RefSnapshot refs) {
    if (failed || source != requestedRef) return false;
    if (headOid != refs.head.target) return false;
    for (final RefInfo ref in <RefInfo>[
      ...refs.localBranches,
      ...refs.remoteBranches,
    ]) {
      if (ref.fullName == requestedRef) return ref.target == sourceOid;
    }
    return false;
  }
}

/// Reply to [RepoSessionController.requestCompareRefs]: mirrors
/// GBM_EVENT_COMPARE_READY's payload shape. left/right/threeDot are echoed
/// back from the request, since several Compare tabs can be open at once
/// with different ref pairs -- see [key] for how a tab matches a reply back
/// to itself in [RepoSessionState.compareResults].
class CompareResult {
  const CompareResult({
    required this.left,
    required this.right,
    required this.threeDot,
    required this.mergeBase,
    required this.commits,
    required this.files,
  });

  factory CompareResult.fromJson(Map<String, dynamic> json) {
    return CompareResult(
      left: json['left'] as String,
      right: json['right'] as String,
      threeDot: json['threeDot'] as bool,
      mergeBase: json['mergeBase'] as String,
      commits: (json['commits'] as List<dynamic>).cast<String>().toList(
        growable: false,
      ),
      files: (json['files'] as List<dynamic>)
          .map((e) => DiffFile.fromJson(e as Map<String, dynamic>))
          .toList(growable: false),
    );
  }

  /// Composite lookup key into [RepoSessionState.compareResults] -- the same
  /// left/right/threeDot triple a Compare tab requested with.
  static String key(String left, String right, bool threeDot) =>
      '$left::$right::$threeDot';

  final String left;
  final String right;
  final bool threeDot;

  /// Empty when the two refs share no common ancestor -- a valid result
  /// (unrelated histories) to display, not an error.
  final String mergeBase;

  /// `git rev-list left..right`, newest first -- only what [right] has that
  /// [left] lacks, whatever [threeDot] says. Oids only: a row reads subject
  /// and author from [RepoSessionState.commitMetaCache], the cache History
  /// fills, so a refresh re-reads one source.
  final List<String> commits;
  final List<DiffFile> files;
}

/// Reply to [RepoSessionController.requestCompareFileDiff]: mirrors
/// GBM_EVENT_COMPARE_FILE_DIFF_READY's payload shape. Same echo-the-request
/// reasoning as [CompareResult].
class CompareFileDiffResult {
  const CompareFileDiffResult({
    required this.left,
    required this.right,
    required this.threeDot,
    required this.path,
    required this.diff,
  });

  factory CompareFileDiffResult.fromJson(Map<String, dynamic> json) {
    return CompareFileDiffResult(
      left: json['left'] as String,
      right: json['right'] as String,
      threeDot: json['threeDot'] as bool,
      path: json['path'] as String,
      diff: ParsedDiff.fromJson(json['diff'] as Map<String, dynamic>),
    );
  }

  /// Composite lookup key into [RepoSessionState.compareFileDiffResults].
  static String key(String left, String right, bool threeDot, String path) =>
      '$left::$right::$threeDot::$path';

  final String left;
  final String right;
  final bool threeDot;
  final String path;
  final ParsedDiff diff;
}

/// Which remotes a just-completed fetch should be asked to preview for
/// pruning, per spec page 02's three-stage gone flow (stage 1 and 2 mark,
/// stage 3 -- an explicit Remote -> Prune remote branches -- removes).
///
/// [fetchedRemote] is the name the fetch was submitted with; an empty string
/// is `git fetch --all` (`FetchOperation::run`, RemoteOps.cpp) and only then
/// does this fan out. Scoping matters because `git remote prune --dry-run`
/// contacts the network: previewing every remote after `fetch origin` would
/// fire round trips the user never asked for.
///
/// The fan-out derives remote names from [refs], **not** from
/// `RepoSessionState.remotes`: `RepoSessionController._open()` calls
/// `_readRepoState`/`refreshHistory`/`refreshWorkingCopy` and never
/// `refreshRemotes()`, so `remotes` is routinely empty and would silently
/// preview nothing. A named remote is returned even when the snapshot has no
/// refs for it -- a remote fetched for the first time has no remote-tracking
/// refs yet.
///
/// Order is stable (first appearance in the snapshot) so the resulting calls,
/// and any test asserting on them, are deterministic.
@visibleForTesting
List<String> remotesToPreviewAfterFetch(
  String fetchedRemote,
  RefSnapshot refs,
) {
  if (fetchedRemote.isNotEmpty) return <String>[fetchedRemote];
  final LinkedHashSet<String> names = LinkedHashSet<String>();
  for (final RefInfo ref in refs.remoteBranches) {
    final (String remote, String _) = remoteBranchParts(ref.fullName);
    if (remote.isNotEmpty) names.add(remote);
  }
  return names.toList(growable: false);
}

/// Reply to [RepoSessionController.requestRemotePrunePreview]: mirrors
/// GBM_EVENT_REMOTE_PRUNE_PREVIEW_READY's payload shape.
class RemotePrunePreview {
  const RemotePrunePreview({required this.remote, required this.refs});

  factory RemotePrunePreview.fromJson(Map<String, dynamic> json) {
    return RemotePrunePreview(
      remote: json['remote'] as String,
      refs: RemotePrunePreviewEntry.listFromJson(json['refs'] as List<dynamic>),
    );
  }

  final String remote;
  final List<RemotePrunePreviewEntry> refs;
}

/// Reply to [RepoSessionController.requestCompareWithWorkingCopy]: mirrors
/// GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY's payload shape -- the "compare
/// a ref with Working Copy" side of the Compare tab, distinct from
/// [CompareResult] because a working-tree diff has no second ref, no
/// threeDot toggle and no merge base.
class CompareWithWorkingCopyResult {
  const CompareWithWorkingCopyResult({
    required this.ref,
    required this.commits,
    required this.diff,
  });

  factory CompareWithWorkingCopyResult.fromJson(Map<String, dynamic> json) {
    return CompareWithWorkingCopyResult(
      ref: json['ref'] as String,
      commits: (json['commits'] as List<dynamic>).cast<String>().toList(
        growable: false,
      ),
      diff: ParsedDiff.fromJson(json['diff'] as Map<String, dynamic>),
    );
  }

  /// Composite lookup key into
  /// [RepoSessionState.compareWithWorkingCopyResults] -- just `ref`, since a
  /// Compare tab comparing against Working Copy has only one other side
  /// (unlike [CompareResult.key], which also needs `right`/`threeDot`).
  static String key(String ref) => ref;

  final String ref;

  /// `git rev-list ref..HEAD`, newest first; empty when HEAD is unborn.
  final List<String> commits;
  final ParsedDiff diff;
}

/// Default cap for how many [GbmLogEntry]s [RepoSessionState.operationLog]
/// keeps, used only when [RepoSessionController] isn't given an explicit
/// value. The real cap in normal operation comes from
/// [AppPreferences.logMemoryLimit] (spec page 10 LOGRULES: "記憶體中保留最近
/// 2,000 筆…上限寫在 Preferences，不隱藏") -- this constant is *not* mirroring
/// `OperationRunner.cpp`'s `kMaxUndoEntries` (that guards a different list,
/// `undoJournal_`, the one Undo Last reads; it has never been the same
/// number as this one, and changing it has no effect here). This value
/// matches [AppPreferences]'s own default so the two stay in sync absent an
/// explicit override.
const int _kDefaultMaxOperationLogEntries = 2000;

/// Caps how many entries [RepoSessionState.commitMetaCache] keeps. Unlike
/// [_kDefaultMaxOperationLogEntries], there is no core-side precedent to
/// mirror -- this cache has no cap at all today, so a long session that scrolls
/// through a very large repo's entire history grows it without bound. 5000
/// is generous enough that normal browsing (a viewport's worth of rows plus
/// scrollback) never hits it, while still bounding worst-case memory for a
/// session that never closes.
const int _kMaxCommitMetaCacheEntries = 5000;

/// The `"kind"` CommitOps.cpp's `CommitOperation::kind()` stamps on a commit
/// outcome. Not a [PendingOperationKind]: nothing queues a commit request to
/// match the outcome against -- [RepoSessionState.commitOutcomeSeq] counts.
const String _commitOutcomeKind = 'commit';

/// The `"kind"` WorktreeOps.cpp's `PruneWorktreesOperation::kind()` stamps.
/// Paired by queue order with [RepoSessionController]'s own record of which
/// prunes were automatic, since a prune carries no request identity.
const String _pruneWorktreesOutcomeKind = 'prune-worktrees';

/// Caps [RepoSessionState.commitFileCountCache], for the same reason and by
/// the same rule as [_kMaxCommitMetaCacheEntries] -- both are viewport-filled
/// caches with no natural bound. Deliberately the same number rather than a
/// separately-tuned one: the two are populated from the same rows, so a
/// different cap would only mean one of them evicting a commit the other
/// still remembers.
const int _kMaxCommitFileCountCacheEntries = 5000;

/// Everything the workspace shell (`features/workspace`), sidebar
/// (`features/sidebar`) and history graph (`features/history_graph`) read
/// for one open repository. Immutable; a new session event produces a new
/// `RepoSessionState` via [RepoSessionController.state] rather than mutating
/// this in place, matching gbm_capi's own "publish a new snapshot" discipline
/// (see docs/ARCHITECTURE.md's invariant 2).
class RepoSessionState {
  const RepoSessionState({
    this.isOpen = false,
    this.repoState,
    this.refs = RefSnapshot.empty,
    this.graph = GraphSnapshotView.empty,
    this.isRefreshing = false,
    this.lastError,
    this.workingCopyStatus = WorkingCopyStatus.empty,
    this.workingCopyDiffs = const <String, WorkingCopyDiffReply>{},
    this.workingCopyFullDiffs = const <String, WorkingCopyDiffReply>{},
    this.lastWorkingTreeContent,
    this.lastFileAtRevisionExport,
    this.stashes = const <StashEntry>[],
    this.stashesError,
    this.lastStashDiff,
    this.worktrees = const <WorktreeInfo>[],
    this.worktreesError,
    this.remotes = const <RemoteInfo>[],
    this.remotesError,
    this.credentialPrompt,
    this.operationLog = const <GbmLogEntry>[],
    this.operationLogRevision = 0,
    this.lastBlame,
    this.commitMetaCache = const <String, CommitMeta>{},
    this.commitMetaNotFound = const <String>{},
    this.commitMetaErrors = const <String, GitError>{},
    this.commitMetaInFlight = const <String>{},
    this.commitMetaReplySeq = 0,
    this.commitOutcomeSeq = 0,
    this.lastCommitSucceeded = false,
    this.refsEpoch = 0,
    this.refsCoverRequest = 0,
    this.commitFileCountCache = const <String, int>{},
    this.lastFileHistory,
    this.lastCommitFiles,
    this.commitFileDiffs = const <String, ParsedDiff>{},
    this.commitFileDiffErrors = const <String, GitError>{},
    this.commitFileFullDiffs = const <String, ParsedDiff>{},
    this.commitFileFullDiffErrors = const <String, GitError>{},
    this.lastLineHistory,
    this.lastReflog,
    this.undoJournal = const <UndoEntry>[],
    this.lastCleanPreview = const <CleanEntry>[],
    this.lastRebasePlan,
    this.submodules = const <SubmoduleInfo>[],
    this.submodulesError,
    this.bisectStatus = BisectStatus.empty,
    this.bisectError,
    this.lfsInstallation,
    this.lfsPatterns = const <String>[],
    this.lfsFiles = const <LfsFileInfo>[],
    this.lfsError,
    this.localIdentity = LocalIdentity.empty,
    this.effectiveIdentity = EffectiveIdentity.empty,
    this.hasCommitGraph = false,
    this.lastCommitGraphWriteSucceeded,
    this.checkoutChoices = const <OperationChoice>[],
    this.deleteBranchChoices = const <OperationChoice>[],
    this.deleteBranchRecoveryProbe,
    this.compareResults = const <String, CompareResult>{},
    this.compareErrors = const <String, GitError>{},
    this.compareFileDiffResults = const <String, CompareFileDiffResult>{},
    this.compareFileFullDiffs = const <String, ParsedDiff>{},
    this.compareFileDiffErrors = const <String, GitError>{},
    this.compareFileFullDiffErrors = const <String, GitError>{},
    this.compareWorkingCopyFileFullDiffs = const <String, ParsedDiff>{},
    this.compareWorkingCopyFileFullDiffErrors = const <String, GitError>{},
    this.lastRemotePrunePreview,
    this.gonePendingByRemote = const <String, List<String>>{},
    this.goneRefsDeferredByClaim = const <String, List<String>>{},
    this.compareWithWorkingCopyResults =
        const <String, CompareWithWorkingCopyResult>{},
    this.compareWithWorkingCopyErrors = const <String, GitError>{},
    this.originalOperationMessage,
    this.squashMessagePreview,
    this.preparedMessage,
    this.refreshTimings = const RefreshTimings(),
  });

  final bool isOpen;
  final model.RepoState? repoState;
  final RefSnapshot refs;
  final GraphSnapshotView graph;
  final bool isRefreshing;
  final GitError? lastError;
  final WorkingCopyStatus workingCopyStatus;

  /// Every working-copy diff fetched for the currently selected file,
  /// keyed by [workingCopyDiffKey] (`'<staged>:<path>'`).
  ///
  /// A map rather than the single `lastDiff` slot this replaced: the Working
  /// Copy view asks for **both** sides of a file at once and shows them side
  /// by side, and two replies to two in-flight requests race. Last-write-wins
  /// meant one of the two was always the one you could not see. Same shape,
  /// and the same reason, as [gonePendingByRemote].
  final Map<String, WorkingCopyDiffReply> workingCopyDiffs;

  /// The full-file view's second diff of the same (path, side): unlimited
  /// context, so its one hunk holds every line (`gbm_working_copy_full_diff`).
  /// Keyed, bounded and invalidated exactly like [workingCopyDiffs]. Display
  /// only -- every stage/unstage/discard still resolves against
  /// [workingCopyDiffs], whose hunk indices core recomputes at -U3.
  final Map<String, WorkingCopyDiffReply> workingCopyFullDiffs;
  final WorkingTreeContentReply? lastWorkingTreeContent;
  final FileAtRevisionExport? lastFileAtRevisionExport;
  final List<StashEntry> stashes;

  /// Why the last stash-list refresh failed, until one succeeds. [stashes]
  /// keeps the list it had (read-failure-states-spec.html, R class).
  final GitError? stashesError;
  final KeyedReadReply<StashDiffKey, ParsedDiff>? lastStashDiff;
  final List<WorktreeInfo> worktrees;

  /// Why the last worktree-list read failed -- a refresh's, or the
  /// pending-count pass's own `git worktree list` -- until one succeeds.
  /// [worktrees] keeps the list it had (read-failure-states-spec.html,
  /// R class).
  final GitError? worktreesError;
  final List<RemoteInfo> remotes;

  /// Why the last remote-list refresh failed, until one succeeds. [remotes]
  /// keeps the list it had (read-failure-states-spec.html, R class).
  final GitError? remotesError;

  /// The prompt text of a credential request currently awaiting
  /// [RepoSessionController.provideCredential]/[RepoSessionController.cancelCredential],
  /// or null if none is outstanding. Cleared by either of those calls, not
  /// by an event -- gbm_capi has no "prompt answered" event, since the
  /// answer is this side's own action.
  final String? credentialPrompt;

  /// Newest-last, capped at [RepoSessionController.maxOperationLogEntries]
  /// (sourced from [AppPreferences.logMemoryLimit]).
  final List<GbmLogEntry> operationLog;

  /// Moves on every change to [operationLog] -- an append *and* a running
  /// row replaced in place by its outcome. The status bar's unread badge
  /// compares this, not the log's length: a replacement leaves the length
  /// alone, and so does an append once the log is at its cap.
  final int operationLogRevision;

  /// The blame the panel last asked for, under its key: pending, its lines, or
  /// its failure (read-failure-states-spec.html).
  final KeyedReadReply<BlameKey, BlameResult>? lastBlame;

  /// Batch-fetched commit metadata (author/subject/body), keyed by oid and
  /// accumulated across every GBM_EVENT_COMMIT_META_READY reply rather than
  /// replaced -- unlike [lastBlame]/[lastFileHistory], a viewport scroll
  /// only ever asks for the newly-visible rows, so a later reply must add
  /// to this cache, not overwrite the rows fetched by an earlier one. See
  /// history_repository.dart's `commitMetaProvider`/`requestCommitMeta`.
  final Map<String, CommitMeta> commitMetaCache;

  /// Oids a GBM_EVENT_COMMIT_META_READY reply named as not in the object
  /// database, and oids it failed to read with the error it failed with --
  /// the two answers [commitMetaCache] has no room for
  /// (read-failure-states-spec.html §2c). A cache of answers like
  /// [commitMetaCache]: keyed by oid; a later reply that finds the oid
  /// removes it from both, and so does the F5/focus sweep
  /// (`refreshRepoStatus()`), which then asks again; a missed removal leaves
  /// a recovered commit saying it failed until the next sweep. Within one
  /// reply, failures with the same code and message share one [GitError]
  /// object, the one whose log line `Open log` opens. Both are capped at
  /// [_kMaxCommitMetaCacheEntries], oldest first, like the cache.
  final Set<String> commitMetaNotFound;

  /// See [commitMetaNotFound].
  final Map<String, GitError> commitMetaErrors;

  /// Oids a meta request was sent for and no reply has named yet -- every
  /// request, whoever sent it ([RepoSessionController.requestCommitMeta]
  /// records it). What lets a reader tell 「在讀」 from 「沒在讀」: an
  /// answer evicted from [commitMetaCache] leaves an oid with no answer and
  /// nothing on the way (read-failure-states-spec.html §2c, 2026-12-01).
  /// history_repository.dart's `requestCommitMeta` skips these oids, which
  /// is what stops a row rebuilt by scrolling back from being asked twice
  /// (S3a P3). Keyed by oid; emptied by [withCommitMetaOutcome] for every
  /// oid a reply names, and by an export that queued nothing, which answers
  /// through the same method. In state, not a controller field, so a reader
  /// rebuilds when it changes. Never stranded while the session lives: a
  /// queued read always replies, and the native side cancels reads only when
  /// the session closes; a missed removal would hold an oid at 「在讀」 and
  /// stop the viewport path from asking for it again.
  final Set<String> commitMetaInFlight;

  /// One per GBM_EVENT_COMMIT_META_READY, an empty reply included -- the
  /// commit box's parent check (prepared-commit-message Slice D) reads "a
  /// reply after my request still lacks the oid" as "no answer coming", which
  /// [commitMetaCache] alone cannot say: a failed or cancelled read changes
  /// nothing in it.
  final int commitMetaReplySeq;

  /// One per working-copy outcome stamped `"kind":"commit"` (CommitOps.cpp),
  /// failed or not. The commit box settles its outstanding commit on this
  /// count moving, never on HEAD or [lastError]: an unrelated error is not
  /// the commit failing, and HEAD read before refs load is not a baseline.
  final int commitOutcomeSeq;

  /// The latest commit outcome's `succeeded`; meaningful once
  /// [commitOutcomeSeq] is above zero. Published together with that outcome's
  /// [lastError].
  final bool lastCommitSucceeded;

  /// One per [publishRefs], identical snapshots included, so a waiter can
  /// tell "refs re-read since I asked" even when HEAD did not move -- the
  /// in-app Abort case, where nothing else in the snapshot changes.
  final int refsEpoch;

  /// The highest [RepoSessionController.refreshHistory] request number any
  /// refs publish so far was read after (GBM_EVENT_REFS_UPDATED's
  /// `coversRequest`). Kept as a maximum: a walk superseded by a filter change
  /// can report after the newer one. Unlike [refsEpoch], this says whether
  /// the refs were read *for* a request, not merely published after it --
  /// the commit box's head check (prepared-commit-message Slice E) needs the
  /// former, since a load already running when it asked may predate the
  /// commit it is looking for.
  final int refsCoverRequest;

  /// How many files each commit changed, keyed by oid -- the History Changed
  /// files column's data. Merged rather than replaced on every reply, exactly
  /// like [commitMetaCache], and for the same reason: a viewport scroll only
  /// asks for the newly-visible rows.
  ///
  /// A commit git could not answer for is **absent**, never present with 0 --
  /// see GBM_EVENT_COMMIT_FILE_COUNTS_READY. Caching a 0 for an unanswerable
  /// oid would show "0 files" for the rest of the session.
  final Map<String, int> commitFileCountCache;

  /// The file history the panel last asked for, under its key: pending, its
  /// entries, or its failure (read-failure-states-spec.html).
  final KeyedReadReply<FileHistoryKey, List<FileHistoryEntry>>? lastFileHistory;

  /// The changed files History last asked for, under the commit's oid:
  /// pending, its files, or its failure (read-failure-states-spec.html, H1).
  final KeyedReadReply<String, List<ChangedFile>>? lastCommitFiles;

  /// One file's -U3 diff in a commit (GBM_EVENT_COMMIT_FILE_DIFF_READY),
  /// under [commitFileFullDiffKey], bounded by [kMaxCachedFullDiffs]. History's
  /// Commit detail and the File history panel each read their own key, so
  /// neither draws the other's file; a surface whose key is missing reads it
  /// again (ruling 「oid + path 快取，但因為有上限，所以沒有值需要重讀」).
  final Map<String, ParsedDiff> commitFileDiffs;

  /// [commitFileDiffs]' failures under the same key and bound: set by a
  /// failure reply or an export that queued nothing, cleared by a request
  /// for the key and by its success (read-failure-states-spec.html, H2).
  final Map<String, GitError> commitFileDiffErrors;

  /// History's full-file reads (GBM_EVENT_COMMIT_FILE_FULL_DIFF_READY),
  /// under [commitFileFullDiffKey], bounded by [kMaxCachedFullDiffs]. Apart
  /// from [commitFileDiffs] so a full reply never replaces a -U3 diff.
  final Map<String, ParsedDiff> commitFileFullDiffs;

  /// [commitFileFullDiffs]' failures, as [compareFileFullDiffErrors] is to
  /// [compareFileFullDiffs]: a failure also drops the key's full diff, so the
  /// banner never stands over a stale whole file.
  final Map<String, GitError> commitFileFullDiffErrors;

  /// The line history the panel last asked for, under its key: pending, its
  /// steps, or its failure (read-failure-states-spec.html).
  final KeyedReadReply<LineHistoryKey, List<LineHistoryChunk>>? lastLineHistory;

  /// Newest-first -- see gbm_request_reflog()'s doc comment in gbm_capi.h.
  /// The reflog the panel last asked for, under the ref as sent: pending, its
  /// entries (newest first), or its failure (read-failure-states-spec.html).
  final KeyedReadReply<ReflogKey, List<ReflogEntry>>? lastReflog;

  /// Oldest-first, refreshed after every operation that can be undone --
  /// see Session::refreshUndoJournalCache()'s doc comment in Session.cpp for
  /// why this only ever changes right after GBM_EVENT_OPERATION_FINISHED /
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED.
  final List<UndoEntry> undoJournal;
  final List<CleanEntry> lastCleanPreview;

  /// Oldest-first -- the order gbm_rebase_interactive_start()'s `todo`
  /// array is applied in, see RebasePlanner::plan()'s doc comment.
  /// The rebase plan the panel last asked for, under the upstream as sent:
  /// pending, its todo, or its failure (read-failure-states-spec.html).
  final KeyedReadReply<RebasePlanKey, List<RebaseTodoEntry>>? lastRebasePlan;
  final List<SubmoduleInfo> submodules;

  /// Why the last submodule-list refresh failed, until one succeeds.
  /// [submodules] keeps the list it had (read-failure-states-spec.html,
  /// R class).
  final GitError? submodulesError;
  final BisectStatus bisectStatus;

  /// Why the last bisect-status refresh failed, until one succeeds.
  /// [bisectStatus] keeps the status it had (read-failure-states-spec.html,
  /// R class).
  final GitError? bisectError;

  /// Null until [RepoSessionController.refreshLfs] has run once -- see
  /// gbm_lfs_installation_json()'s doc comment in gbm_capi.h.
  final LfsInstallation? lfsInstallation;
  final List<String> lfsPatterns;
  final List<LfsFileInfo> lfsFiles;

  /// Why the last LFS refresh failed, until one succeeds. [lfsInstallation],
  /// [lfsPatterns] and [lfsFiles] keep what they had, so a failed listing
  /// does not read as "no LFS" (read-failure-states-spec.html, R class).
  final GitError? lfsError;
  final LocalIdentity localIdentity;
  final EffectiveIdentity effectiveIdentity;

  /// Filesystem check, refreshed by [RepoSessionController.refreshHasCommitGraph]
  /// and again after [RepoSessionController.writeCommitGraph] succeeds.
  final bool hasCommitGraph;

  /// Null until the first gbm_write_commit_graph() reply arrives this
  /// session.
  final bool? lastCommitGraphWriteSucceeded;

  /// Recovery choices (e.g. "Stash changes and checkout") from the most
  /// recently attempted [RepoSessionController.checkout] call, if it failed
  /// with any -- empty otherwise. See RepoSessionController.checkout()'s
  /// doc comment for how these map back to a retried checkout.
  final List<OperationChoice> checkoutChoices;

  /// Recovery choices (e.g. "Force delete") from the most recently
  /// attempted [RepoSessionController.deleteBranch] call, if it failed with
  /// any -- empty otherwise. Mirrors [checkoutChoices]; see
  /// RepoSessionController.deleteBranch()'s doc comment for how these map
  /// back to a retried delete.
  final List<OperationChoice> deleteBranchChoices;

  /// The read taken when the delete behind [deleteBranchChoices] was
  /// refused: the counts the recovery dialog draws, and the tips "Delete
  /// anyway" sends. Null while that read is in flight and whenever no
  /// refusal is on record.
  final BranchDeletionProbeReply? deleteBranchRecoveryProbe;

  /// Every GBM_EVENT_COMPARE_READY reply received this session, keyed by
  /// [CompareResult.key] and accumulated across replies (like
  /// [commitMetaCache]) rather than replaced -- several Compare tabs can be
  /// open at once, each awaiting its own left/right/threeDot query, and a
  /// later-resolving tab's reply must not clobber an earlier tab's still
  /// on-screen result.
  final Map<String, CompareResult> compareResults;

  /// The failed GBM_EVENT_COMPARE_READY replies, under the same
  /// [CompareResult.key] as [compareResults]; a key is in at most one of the
  /// two. A request clears its key, a success clears it, and a failure
  /// removes the key from [compareResults] too, so a refresh that fails
  /// does not leave the last result under the banner
  /// (read-failure-states-spec.html, C1).
  final Map<String, GitError> compareErrors;

  /// Every GBM_EVENT_COMPARE_FILE_DIFF_READY reply received this session,
  /// keyed by [CompareFileDiffResult.key]. Same accumulate-not-replace
  /// reasoning as [compareResults].
  final Map<String, CompareFileDiffResult> compareFileDiffResults;

  /// Compare's full-file reads (GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY),
  /// under [CompareFileDiffResult.key], bounded by [kMaxCachedFullDiffs].
  /// Apart from [compareFileDiffResults] so a full reply never stands in for
  /// the -U3 diff.
  final Map<String, ParsedDiff> compareFileFullDiffs;

  /// The failed GBM_EVENT_COMPARE_FILE_DIFF_READY replies, under
  /// [CompareFileDiffResult.key]. A request and a success clear the key; the
  /// page reads this before [compareFileDiffResults], so an older diff left
  /// there is never drawn under the failure (read-failure-states-spec.html,
  /// C2).
  final Map<String, GitError> compareFileDiffErrors;

  /// The failed GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY replies, bounded as
  /// [compareFileFullDiffs]. A failure also drops that key's full diff: the
  /// pane draws any full diff it is given, so a re-read that fails after an
  /// earlier success would otherwise leave the old full file under the
  /// banner instead of the -U3 excerpt (ruling 「C2 banner，片段照留」).
  final Map<String, GitError> compareFileFullDiffErrors;

  /// Compare-with-Working-Copy's per-file full reads
  /// (GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY), under
  /// [compareWorkingCopyFileFullDiffKey], bounded by [kMaxCachedFullDiffs].
  final Map<String, ParsedDiff> compareWorkingCopyFileFullDiffs;

  /// The failed GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY replies,
  /// as [compareFileFullDiffErrors] is to [compareFileFullDiffs]: a failure
  /// also drops that key's full diff.
  final Map<String, GitError> compareWorkingCopyFileFullDiffErrors;

  /// The most recent GBM_EVENT_REMOTE_PRUNE_PREVIEW_READY reply -- a single
  /// "latest" field is enough here, unlike [compareResults]: only one Prune
  /// dialog can be open at a time.
  final RemotePrunePreview? lastRemotePrunePreview;

  /// Remote name -> the full ref names on that remote which `git remote
  /// prune --dry-run` says no longer exist upstream.
  ///
  /// Spec page 02's "遠端分支被刪除時怎麼看得到" is explicitly three-staged:
  /// a fetch marks the row (半透明 + 刪除線 + cloud-off, plus a pending count
  /// in the section header), the local branch tracking it gets a `gone`
  /// badge, and only an explicit Remote -> Prune remote branches actually
  /// removes the ref. Git will not report `[gone]` in `%(upstream:track)`
  /// until the remote-tracking ref is already deleted locally, so stage 1
  /// and 2 need a source of truth that does *not* delete anything -- which
  /// is what the dry-run preview is.
  ///
  /// Keyed per remote, and replaced per remote by [withGonePendingFor],
  /// because `git fetch --all` fires one preview per remote and the replies
  /// arrive independently: a whole-map overwrite would let the second reply
  /// erase the first. Distinct from [lastRemotePrunePreview], which stays a
  /// single last-write-wins field for the Prune dialog -- one dialog, one
  /// remote, no accumulation wanted there.
  final Map<String, List<String>> gonePendingByRemote;

  /// remote -> the subset of [gonePendingByRemote] that a **fetch-triggered**
  /// preview called gone and that a local branch still claimed, so the
  /// automatic prune left it alone.
  ///
  /// The seam between the two halves of the deferred prune
  /// ([DeferredPruneNotifier]'s doc): written only by this controller, which is
  /// the only thing that knows whether a preview reply was one it asked for
  /// after a fetch, and read only by `DeferredPruneNotifier`, which owns every
  /// rule about when a deferred decision comes due. What crosses is a *fact*,
  /// never a command -- the alternative, pushing the deferral into the
  /// notifier, needs the notifier's `pruneRemote` call back here and makes the
  /// provider graph circular.
  ///
  /// **Replaced per remote, wholesale**, by [withGoneRefsDeferredFor] --
  /// unlike [gonePendingByRemote], which accumulates. This one is the latest
  /// preview's *decision*, so a ref a newer preview no longer defers must stop
  /// being deferred.
  final Map<String, List<String>> goneRefsDeferredByClaim;

  /// Every gone-pending ref across all remotes, flattened -- the only thing
  /// UI code should read.
  Set<String> get gonePendingRefs =>
      gonePendingByRemote.values.expand((refs) => refs).toSet();

  /// Every GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY reply received this
  /// session, keyed by [CompareWithWorkingCopyResult.key]. Same
  /// accumulate-not-replace reasoning as [compareResults] -- several
  /// Compare tabs can each have Working Copy as one side, comparing against
  /// a different ref.
  final Map<String, CompareWithWorkingCopyResult> compareWithWorkingCopyResults;

  /// The failed GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY replies, under
  /// [CompareWithWorkingCopyResult.key]; kept as [compareErrors] keeps the
  /// ref-vs-ref ones (read-failure-states-spec.html, C1).
  final Map<String, GitError> compareWithWorkingCopyErrors;

  /// Git's own proposed commit message (MERGE_MSG / rebase-merge/message)
  /// for the commit currently stopped on in a conflicted cherry-pick or
  /// rebase -- the MSGS-table default the conflict resolve window's message
  /// step pre-fills with. Null until
  /// [RepoSessionController.requestOriginalOperationMessage]'s reply
  /// arrives; that call also nulls this first, so a null value while a
  /// request is in flight can't be mistaken for a stale previous reply.
  final String? originalOperationMessage;

  /// The latest [RepoSessionController.requestSquashMessage] reply -- see
  /// [SquashMessagePreview]'s doc comment for why it is never trusted
  /// without [SquashMessagePreview.isCurrentFor]. Nulled when a new request
  /// goes out.
  final SquashMessagePreview? squashMessagePreview;

  /// The latest [RepoSessionController.requestPreparedMessage] reply. Null
  /// while a request is in flight (the request clears it first) and before
  /// the first one.
  final PreparedMessageReply? preparedMessage;

  /// The current focus-regain sweep's stamps -- see [RefreshTimings]'s own
  /// doc comment. Reset to a fresh instance at the start of every
  /// [RepoSessionController.refreshRepoStatus] call.
  final RefreshTimings refreshTimings;

  /// Single source of truth for "is this repo in a conflict state" --
  /// every conflict-aware surface (banner, toolbar, branch switching,
  /// working copy's Conflicted section, commit box, status bar) must read
  /// this rather than re-deriving its own check, or they will drift.
  ///
  /// Mirrors `RepoState::isSequencerOperation()`'s own justification
  /// (src/core/git/RepoState.h) for why this is an OR of two independent
  /// signals, not just one: `isSequencerOperation` deliberately excludes a
  /// plain `Merge` flag, and a `git apply --3way` conflict leaves no
  /// sequencer state file at all -- so `workingCopyStatus.conflicted` is
  /// the only signal that catches those cases, while `isSequencerOperation`
  /// catches an interrupted rebase/cherry-pick/revert before any per-file
  /// conflict has necessarily been scanned yet.
  bool get conflictActive =>
      (repoState?.isSequencerOperation ?? false) ||
      workingCopyStatus.conflicted.isNotEmpty;

  RepoSessionState copyWith({
    bool? isOpen,
    model.RepoState? repoState,
    RefSnapshot? refs,
    GraphSnapshotView? graph,
    bool? isRefreshing,
    GitError? lastError,
    bool clearError = false,
    WorkingCopyStatus? workingCopyStatus,
    Map<String, WorkingCopyDiffReply>? workingCopyDiffs,
    Map<String, WorkingCopyDiffReply>? workingCopyFullDiffs,
    WorkingTreeContentReply? lastWorkingTreeContent,
    FileAtRevisionExport? lastFileAtRevisionExport,
    List<StashEntry>? stashes,
    GitError? stashesError,
    bool clearStashesError = false,
    KeyedReadReply<StashDiffKey, ParsedDiff>? lastStashDiff,
    List<WorktreeInfo>? worktrees,
    GitError? worktreesError,
    bool clearWorktreesError = false,
    List<RemoteInfo>? remotes,
    GitError? remotesError,
    bool clearRemotesError = false,
    String? credentialPrompt,
    bool clearCredentialPrompt = false,
    List<GbmLogEntry>? operationLog,
    int? operationLogRevision,
    KeyedReadReply<BlameKey, BlameResult>? lastBlame,
    Map<String, CommitMeta>? commitMetaCache,
    Set<String>? commitMetaNotFound,
    Map<String, GitError>? commitMetaErrors,
    Set<String>? commitMetaInFlight,
    int? commitMetaReplySeq,
    int? commitOutcomeSeq,
    bool? lastCommitSucceeded,
    int? refsEpoch,
    int? refsCoverRequest,
    Map<String, int>? commitFileCountCache,
    KeyedReadReply<FileHistoryKey, List<FileHistoryEntry>>? lastFileHistory,
    KeyedReadReply<String, List<ChangedFile>>? lastCommitFiles,
    Map<String, ParsedDiff>? commitFileDiffs,
    Map<String, GitError>? commitFileDiffErrors,
    Map<String, ParsedDiff>? commitFileFullDiffs,
    Map<String, GitError>? commitFileFullDiffErrors,
    KeyedReadReply<LineHistoryKey, List<LineHistoryChunk>>? lastLineHistory,
    KeyedReadReply<ReflogKey, List<ReflogEntry>>? lastReflog,
    List<UndoEntry>? undoJournal,
    List<CleanEntry>? lastCleanPreview,
    KeyedReadReply<RebasePlanKey, List<RebaseTodoEntry>>? lastRebasePlan,
    List<SubmoduleInfo>? submodules,
    GitError? submodulesError,
    bool clearSubmodulesError = false,
    BisectStatus? bisectStatus,
    GitError? bisectError,
    bool clearBisectError = false,
    LfsInstallation? lfsInstallation,
    List<String>? lfsPatterns,
    List<LfsFileInfo>? lfsFiles,
    GitError? lfsError,
    bool clearLfsError = false,
    LocalIdentity? localIdentity,
    EffectiveIdentity? effectiveIdentity,
    bool? hasCommitGraph,
    bool? lastCommitGraphWriteSucceeded,
    List<OperationChoice>? checkoutChoices,
    List<OperationChoice>? deleteBranchChoices,
    BranchDeletionProbeReply? deleteBranchRecoveryProbe,
    bool clearDeleteBranchRecoveryProbe = false,
    Map<String, CompareResult>? compareResults,
    Map<String, GitError>? compareErrors,
    Map<String, CompareFileDiffResult>? compareFileDiffResults,
    Map<String, ParsedDiff>? compareFileFullDiffs,
    Map<String, GitError>? compareFileDiffErrors,
    Map<String, GitError>? compareFileFullDiffErrors,
    Map<String, ParsedDiff>? compareWorkingCopyFileFullDiffs,
    Map<String, GitError>? compareWorkingCopyFileFullDiffErrors,
    RemotePrunePreview? lastRemotePrunePreview,
    Map<String, List<String>>? gonePendingByRemote,
    Map<String, List<String>>? goneRefsDeferredByClaim,
    Map<String, CompareWithWorkingCopyResult>? compareWithWorkingCopyResults,
    Map<String, GitError>? compareWithWorkingCopyErrors,
    String? originalOperationMessage,
    bool clearOriginalOperationMessage = false,
    SquashMessagePreview? squashMessagePreview,
    bool clearSquashMessagePreview = false,
    PreparedMessageReply? preparedMessage,
    bool clearPreparedMessage = false,
    RefreshTimings? refreshTimings,
  }) {
    return RepoSessionState(
      isOpen: isOpen ?? this.isOpen,
      repoState: repoState ?? this.repoState,
      refs: refs ?? this.refs,
      graph: graph ?? this.graph,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      lastError: clearError ? null : (lastError ?? this.lastError),
      workingCopyStatus: workingCopyStatus ?? this.workingCopyStatus,
      workingCopyDiffs: workingCopyDiffs ?? this.workingCopyDiffs,
      workingCopyFullDiffs: workingCopyFullDiffs ?? this.workingCopyFullDiffs,
      lastWorkingTreeContent:
          lastWorkingTreeContent ?? this.lastWorkingTreeContent,
      lastFileAtRevisionExport:
          lastFileAtRevisionExport ?? this.lastFileAtRevisionExport,
      stashes: stashes ?? this.stashes,
      stashesError: clearStashesError
          ? null
          : (stashesError ?? this.stashesError),
      lastStashDiff: lastStashDiff ?? this.lastStashDiff,
      worktrees: worktrees ?? this.worktrees,
      worktreesError: clearWorktreesError
          ? null
          : (worktreesError ?? this.worktreesError),
      remotes: remotes ?? this.remotes,
      remotesError: clearRemotesError
          ? null
          : (remotesError ?? this.remotesError),
      credentialPrompt: clearCredentialPrompt
          ? null
          : (credentialPrompt ?? this.credentialPrompt),
      operationLog: operationLog ?? this.operationLog,
      operationLogRevision: operationLogRevision ?? this.operationLogRevision,
      lastBlame: lastBlame ?? this.lastBlame,
      commitMetaCache: commitMetaCache ?? this.commitMetaCache,
      commitMetaNotFound: commitMetaNotFound ?? this.commitMetaNotFound,
      commitMetaErrors: commitMetaErrors ?? this.commitMetaErrors,
      commitMetaInFlight: commitMetaInFlight ?? this.commitMetaInFlight,
      commitMetaReplySeq: commitMetaReplySeq ?? this.commitMetaReplySeq,
      commitOutcomeSeq: commitOutcomeSeq ?? this.commitOutcomeSeq,
      lastCommitSucceeded: lastCommitSucceeded ?? this.lastCommitSucceeded,
      refsEpoch: refsEpoch ?? this.refsEpoch,
      refsCoverRequest: refsCoverRequest ?? this.refsCoverRequest,
      commitFileCountCache: commitFileCountCache ?? this.commitFileCountCache,
      lastFileHistory: lastFileHistory ?? this.lastFileHistory,
      lastCommitFiles: lastCommitFiles ?? this.lastCommitFiles,
      commitFileDiffs: commitFileDiffs ?? this.commitFileDiffs,
      commitFileDiffErrors: commitFileDiffErrors ?? this.commitFileDiffErrors,
      commitFileFullDiffs: commitFileFullDiffs ?? this.commitFileFullDiffs,
      commitFileFullDiffErrors:
          commitFileFullDiffErrors ?? this.commitFileFullDiffErrors,
      lastLineHistory: lastLineHistory ?? this.lastLineHistory,
      lastReflog: lastReflog ?? this.lastReflog,
      undoJournal: undoJournal ?? this.undoJournal,
      lastCleanPreview: lastCleanPreview ?? this.lastCleanPreview,
      lastRebasePlan: lastRebasePlan ?? this.lastRebasePlan,
      submodules: submodules ?? this.submodules,
      submodulesError: clearSubmodulesError
          ? null
          : (submodulesError ?? this.submodulesError),
      bisectStatus: bisectStatus ?? this.bisectStatus,
      bisectError: clearBisectError ? null : (bisectError ?? this.bisectError),
      lfsInstallation: lfsInstallation ?? this.lfsInstallation,
      lfsPatterns: lfsPatterns ?? this.lfsPatterns,
      lfsFiles: lfsFiles ?? this.lfsFiles,
      lfsError: clearLfsError ? null : (lfsError ?? this.lfsError),
      localIdentity: localIdentity ?? this.localIdentity,
      effectiveIdentity: effectiveIdentity ?? this.effectiveIdentity,
      hasCommitGraph: hasCommitGraph ?? this.hasCommitGraph,
      lastCommitGraphWriteSucceeded:
          lastCommitGraphWriteSucceeded ?? this.lastCommitGraphWriteSucceeded,
      checkoutChoices: checkoutChoices ?? this.checkoutChoices,
      deleteBranchChoices: deleteBranchChoices ?? this.deleteBranchChoices,
      deleteBranchRecoveryProbe: clearDeleteBranchRecoveryProbe
          ? null
          : (deleteBranchRecoveryProbe ?? this.deleteBranchRecoveryProbe),
      compareResults: compareResults ?? this.compareResults,
      compareErrors: compareErrors ?? this.compareErrors,
      compareFileDiffResults:
          compareFileDiffResults ?? this.compareFileDiffResults,
      compareFileFullDiffs: compareFileFullDiffs ?? this.compareFileFullDiffs,
      compareFileDiffErrors:
          compareFileDiffErrors ?? this.compareFileDiffErrors,
      compareFileFullDiffErrors:
          compareFileFullDiffErrors ?? this.compareFileFullDiffErrors,
      compareWorkingCopyFileFullDiffs:
          compareWorkingCopyFileFullDiffs ??
          this.compareWorkingCopyFileFullDiffs,
      compareWorkingCopyFileFullDiffErrors:
          compareWorkingCopyFileFullDiffErrors ??
          this.compareWorkingCopyFileFullDiffErrors,
      lastRemotePrunePreview:
          lastRemotePrunePreview ?? this.lastRemotePrunePreview,
      gonePendingByRemote: gonePendingByRemote ?? this.gonePendingByRemote,
      goneRefsDeferredByClaim:
          goneRefsDeferredByClaim ?? this.goneRefsDeferredByClaim,
      compareWithWorkingCopyResults:
          compareWithWorkingCopyResults ?? this.compareWithWorkingCopyResults,
      compareWithWorkingCopyErrors:
          compareWithWorkingCopyErrors ?? this.compareWithWorkingCopyErrors,
      originalOperationMessage: clearOriginalOperationMessage
          ? null
          : (originalOperationMessage ?? this.originalOperationMessage),
      squashMessagePreview: clearSquashMessagePreview
          ? null
          : (squashMessagePreview ?? this.squashMessagePreview),
      preparedMessage: clearPreparedMessage
          ? null
          : (preparedMessage ?? this.preparedMessage),
      refreshTimings: refreshTimings ?? this.refreshTimings,
    );
  }

  /// Merges [metas] into [commitMetaCache] keyed by oid -- see that field's
  /// doc comment for why a reply must add to the cache rather than replace
  /// it -- then caps the result at [_kMaxCommitMetaCacheEntries] by
  /// dropping the oldest entries in insertion order, the same sublist
  /// pattern [operationLog]'s cap uses (though that one's cap is
  /// configurable via [AppPreferences.logMemoryLimit]; this one is not).
  /// Replaces [remote]'s slice of [gonePendingByRemote] with [entries],
  /// normalised to full ref names via [RemotePrunePreviewEntry.fullRefName].
  ///
  /// An empty [entries] drops the remote from the map instead of storing an
  /// empty list: a ref the user pruned in a terminal must stop being marked,
  /// and a remote that contributes nothing should not keep an entry that
  /// later reads as "this remote has been checked".
  RepoSessionState withGonePendingFor(
    String remote,
    List<RemotePrunePreviewEntry> entries,
  ) {
    final Map<String, List<String>> next = <String, List<String>>{
      ...gonePendingByRemote,
    };
    if (entries.isEmpty) {
      next.remove(remote);
    } else {
      next[remote] = entries.map((e) => e.fullRefName).toList(growable: false);
    }
    return copyWith(
      gonePendingByRemote: Map<String, List<String>>.unmodifiable(next),
    );
  }

  /// Replaces [remote]'s slice of [goneRefsDeferredByClaim] with [refs].
  ///
  /// Wholesale per remote, and an empty [refs] drops the remote entirely --
  /// see that field's doc comment. The difference from [withGonePendingFor] is
  /// the difference between a decision and an observation: a newer preview
  /// that defers nothing means nothing is deferred, whereas gone *marking*
  /// accumulates because `fetch --all`'s per-remote replies race.
  RepoSessionState withGoneRefsDeferredFor(String remote, Set<String> refs) {
    final Map<String, List<String>> next = <String, List<String>>{
      ...goneRefsDeferredByClaim,
    };
    if (refs.isEmpty) {
      next.remove(remote);
    } else {
      next[remote] = refs.toList(growable: false);
    }
    return copyWith(
      goneRefsDeferredByClaim: Map<String, List<String>>.unmodifiable(next),
    );
  }

  /// Drops [refs] from [remote]'s slice of [gonePendingByRemote] -- what a
  /// *successful* `pruneRemote` means for the marking.
  ///
  /// Removal rather than a whole-slice clear because the Prune dialog lets
  /// the user deselect entries: the refs actually pruned are a subset of
  /// what was previewed, and the ones left behind are still gone-pending.
  ///
  /// [refs] is normalised through [fullRemoteRefName] because the call
  /// sites disagree on form -- `prune_remote_branches_dialog.dart` sends
  /// git's short names, `sidebar_panel.dart` sends full ones -- and this
  /// map stores full names. Comparing without normalising would silently
  /// no-op for every dialog-initiated prune.
  ///
  /// A real prune also makes git start reporting `[gone]` in
  /// `%(upstream:track)`, so the existing [RefInfo.isGone] path takes over
  /// the display for any local branch that tracked one of these refs; that
  /// is why this removes rather than leaving both sources lit at once.
  RepoSessionState withGonePendingRemoved(String remote, List<String> refs) {
    final List<String>? current = gonePendingByRemote[remote];
    if (current == null) return this;
    final Set<String> removed = refs.map(fullRemoteRefName).toSet();
    final List<String> kept = current
        .where((String ref) => !removed.contains(ref))
        .toList(growable: false);
    if (kept.length == current.length) return this;
    final Map<String, List<String>> next = <String, List<String>>{
      ...gonePendingByRemote,
    };
    if (kept.isEmpty) {
      next.remove(remote);
    } else {
      next[remote] = kept;
    }
    return copyWith(
      gonePendingByRemote: Map<String, List<String>>.unmodifiable(next),
    );
  }

  RepoSessionState withCommitMeta(List<CommitMeta> metas) {
    final Map<String, CommitMeta> merged = <String, CommitMeta>{
      ...commitMetaCache,
      for (final CommitMeta meta in metas) meta.oid: meta,
    };
    final Map<String, CommitMeta> capped =
        merged.length <= _kMaxCommitMetaCacheEntries
        ? merged
        : Map<String, CommitMeta>.fromEntries(
            merged.entries.skip(merged.length - _kMaxCommitMetaCacheEntries),
          );
    return copyWith(commitMetaCache: capped);
  }

  /// One meta reply's three answers, merged: [found] goes through
  /// [withCommitMeta] and leaves [commitMetaNotFound]/[commitMetaErrors];
  /// [notFound] and [failed] enter them, each oid in one place only. Both
  /// are capped like the cache, oldest first. Every named oid leaves
  /// [commitMetaInFlight].
  ///
  /// A meta in the cache is the only answer for its oid: a not-found or
  /// failed answer for it -- in the same reply, when a request named it
  /// twice and the second read broke, or in a later one, since reflog and
  /// blame ask on every selection -- is dropped. Otherwise the next F5 would
  /// ask again for a commit already on screen.
  RepoSessionState withCommitMetaOutcome({
    List<CommitMeta> found = const <CommitMeta>[],
    Iterable<String> notFound = const <String>[],
    Map<String, GitError> failed = const <String, GitError>{},
  }) {
    final RepoSessionState cached = found.isEmpty
        ? this
        : withCommitMeta(found);
    final Set<String> answered = <String>{
      for (final CommitMeta meta in found) meta.oid,
      ...notFound,
      ...failed.keys,
    };
    bool uncached(String oid) => !cached.commitMetaCache.containsKey(oid);
    final Set<String> missing = <String>{
      ...commitMetaNotFound.where((String oid) => !answered.contains(oid)),
      ...notFound.where(uncached),
    };
    final Map<String, GitError> errors = <String, GitError>{
      for (final MapEntry<String, GitError> e in commitMetaErrors.entries)
        if (!answered.contains(e.key)) e.key: e.value,
      for (final MapEntry<String, GitError> e in failed.entries)
        if (uncached(e.key)) e.key: e.value,
    };
    return cached.copyWith(
      commitMetaInFlight: Set<String>.unmodifiable(
        commitMetaInFlight.where((String oid) => !answered.contains(oid)),
      ),
      commitMetaNotFound: Set<String>.unmodifiable(
        missing.skip(
          missing.length > _kMaxCommitMetaCacheEntries
              ? missing.length - _kMaxCommitMetaCacheEntries
              : 0,
        ),
      ),
      commitMetaErrors: Map<String, GitError>.unmodifiable(
        Map<String, GitError>.fromEntries(
          errors.entries.skip(
            errors.length > _kMaxCommitMetaCacheEntries
                ? errors.length - _kMaxCommitMetaCacheEntries
                : 0,
          ),
        ),
      ),
    );
  }

  /// Merges [counts] into [commitFileCountCache], then caps the result at
  /// [_kMaxCommitFileCountCacheEntries] the same way [withCommitMeta] does.
  RepoSessionState withCommitFileCounts(Map<String, int> counts) {
    final Map<String, int> merged = <String, int>{
      ...commitFileCountCache,
      ...counts,
    };
    final Map<String, int> capped =
        merged.length <= _kMaxCommitFileCountCacheEntries
        ? merged
        : Map<String, int>.fromEntries(
            merged.entries.skip(
              merged.length - _kMaxCommitFileCountCacheEntries,
            ),
          );
    return copyWith(commitFileCountCache: capped);
  }

  /// Appends [record] to [operationLog], then evicts the oldest entries
  /// (sublist from the tail) once over [maxEntries] -- the same shape as
  /// [withCommitMeta]'s eviction, extracted here (rather than left inline in
  /// [RepoSessionController]'s event handler) so the cap logic is
  /// unit-testable against a plain [RepoSessionState] without a live FFI
  /// session. [maxEntries] is a parameter, not a class constant, because the
  /// real cap is [RepoSessionController.maxOperationLogEntries] (sourced
  /// from [AppPreferences.logMemoryLimit]), which this pure state class has
  /// no way to read for itself.
  ///
  /// A git invocation's outcome replaces its own running row where it stands
  /// (same non-zero [OperationRecord.id]), so a slow command is one row that
  /// changes rather than two. When the cap has already trimmed that running
  /// row, the outcome is appended like any other record -- never dropped.
  /// Either way [operationLogRevision] moves.
  RepoSessionState withOperationRecord(
    GbmLogEntry record, {
    required int maxEntries,
  }) => copyWith(
    operationLog: appendLogEntry(operationLog, record, maxEntries: maxEntries),
    operationLogRevision: operationLogRevision + 1,
  );
}

/// Runtime-settable behaviour flags for the refresh pipeline -- the
/// Developer tab's two toggles (`appPrefs.keepDiffDuringRefresh`,
/// `appPrefs.tieredRefresh`). Both default to the new behaviour; turning
/// either off reproduces what shipped before fix/refresh-ui-first-tiering,
/// for an on-machine A/B.
class RefreshFlags {
  const RefreshFlags({
    this.keepDiffDuringRefresh = true,
    this.tieredRefresh = true,
  });

  final bool keepDiffDuringRefresh;
  final bool tieredRefresh;

  factory RefreshFlags.fromPreferences(AppPreferences prefs) => RefreshFlags(
    keepDiffDuringRefresh: prefs.keepDiffDuringRefresh,
    tieredRefresh: prefs.tieredRefresh,
  );
}

/// How long [RepoSessionController.refreshRepoStatus] waits for
/// `GBM_EVENT_WORKING_COPY_STATUS_UPDATED` before dispatching tier 2 anyway.
/// Safety net for the path that never sends that event -- a failed status
/// read reports `GBM_EVENT_ERROR_OCCURRED` instead
/// (the "every terminal path" lesson of Session::dispatchRefresh()'s
/// ScopeExit) -- not a
/// schedule: on the normal path the real reply lands well inside this and
/// [publishWorkingCopyStatus] cancels it before it ever fires.
///
/// No relationship to `kFocusRefreshThrottle` (`workspace_screen.dart`, 2s)
/// is required or asserted: each [refreshRepoStatus] call arms its own
/// fresh copy of this timer via [_armTier2Fallback], which cancels whatever
/// was pending first, so a throttled-away bounce never even calls
/// [refreshRepoStatus] and a genuine new sweep always starts this timer from
/// zero regardless of how long the previous one had left to run. An earlier
/// draft of this round's plan asserted `kDeferredRefreshFallback <
/// kFocusRefreshThrottle` as a unit-test invariant; there is no correctness
/// reason for that relationship (see above), it contradicted the plan's own
/// prose value of 3 seconds, and it is not implemented -- corrected in place
/// per the ledger rather than carried into a test asserting a made-up
/// constraint.
const Duration kDeferredRefreshFallback = Duration(seconds: 3);

/// One fetch of this session finishing, as [RepoSessionController.fetchFinished]
/// reports it. [errorCodeName] is `GitError.codeName`, null on success.
typedef FetchFinished = ({
  bool background,
  bool succeeded,
  String? errorCodeName,
});

/// Owns one `gbm_capi` session handle end to end: opens it, subscribes to
/// its events, and closes it on dispose. One instance per open repository
/// (`workspaceScreen`'s route scope owns the provider lifetime -- see the
/// routing table in the plan).
class RepoSessionController extends StateNotifier<RepoSessionState>
    implements ClosableRepoSession {
  RepoSessionController(
    this._bindings,
    this._identity,
    this._recents, {
    this.maxOperationLogEntries = _kDefaultMaxOperationLogEntries,
    this._openSessions,
  }) : super(const RepoSessionState()) {
    _openSessions?.register(this);
    _open();
  }

  /// Null in tests that do not care. Registration happens before
  /// [_open] so a session that fails to open is still unregistered by
  /// [dispose] rather than lingering in the registry forever.
  final OpenRepoSessions? _openSessions;

  final GbmBindings _bindings;
  final RepoIdentity _identity;
  final RecentsRepository _recents;

  /// Cap for [RepoSessionState.operationLog], read once at construction from
  /// [AppPreferences.logMemoryLimit] by [repoSessionProvider] (via
  /// `ref.read`, deliberately not `ref.watch` -- watching would rebuild this
  /// whole controller, tearing down and reopening the live `gbm_capi`
  /// session, every time the user changes the Preferences slider). A
  /// preference change takes effect the next time a repository is opened,
  /// not retroactively on an already-open session. Not underscore-prefixed
  /// like this class's other fields, since it doubles as a test seam --
  /// tests that need a small cap to exercise eviction pass it explicitly
  /// instead of feeding thousands of events.
  final int maxOperationLogEntries;

  /// See [RefreshFlags]. Deliberately a plain settable field, not a
  /// constructor parameter read once: the Developer tab has to reach an
  /// already-open session live, so `repoSessionProvider` sets this once
  /// right after construction and again on every `appPreferencesProvider`
  /// change via `ref.listen` -- `ref.read` alone would miss the value
  /// already present when the listener registers
  /// ([FLU-listen-misses-the-current-value]).
  RefreshFlags refreshFlags = const RefreshFlags();

  /// Whether [cherryPick] adds `-x` (spec page 07's MSGS table, Cherry-pick
  /// row). Settable for the same reason as [refreshFlags]: Preferences has
  /// to reach an already-open session.
  bool cherryPickRecordsOrigin = true;
  Pointer<Void> _session = nullptr;
  GbmSessionEvents? _events;
  StreamSubscription<GbmEvent>? _subscription;

  /// The one live timer for tier 2 of the current sweep -- either the
  /// fallback armed by [refreshRepoStatus], or the fast dispatch armed by
  /// [publishWorkingCopyStatus] once the status reply lands (which cancels
  /// and replaces the fallback). Never two timers at once: every arming
  /// site cancels this one first, which is also what makes repeated F5
  /// coalesce into a single tier-2 dispatch -- see [_armTier2Fallback].
  Timer? _tier2Timer;

  /// Whether tier 2 has already been dispatched for the sweep currently in
  /// flight (or, with no sweep in flight, for the last one that finished).
  /// Starts `true` so `_open()`'s direct `refreshWorkingCopy()` call --
  /// which bypasses [refreshRepoStatus] entirely -- cannot arm a tier-2
  /// dispatch from [publishWorkingCopyStatus] on session open, and so an
  /// ordinary stage/unstage/discard/commit's own status reply cannot either:
  /// [refreshRepoStatus] is the only place this is set back to `false`, so
  /// [publishWorkingCopyStatus] only arms tier 2 while a sweep it started is
  /// still waiting on one. This is also what stops a late status reply
  /// arriving after the fallback already fired (a very slow repository,
  /// past [kDeferredRefreshFallback]) from dispatching a second time in the
  /// same sweep -- [publishWorkingCopyStatus] finds this already `true` and
  /// arms nothing, so [_dispatchTier2Members] itself needs no guard of its
  /// own against being entered twice.
  bool _tier2DispatchedThisSweep = true;

  /// Attributes each GBM_EVENT_OPERATION_FINISHED outcome to the
  /// checkout()/deleteBranch() call that produced it, keyed by the "kind"
  /// the C++ side stamps on the outcome (OperationRunner::Operation::kind()).
  /// This exists because `queue_` on the C++ side (OperationRunner.h) is a
  /// `std::deque` that can hold more than one operation at a time -- FIFO
  /// completion order is guaranteed, but *which* completion answers *which*
  /// request is not implied by order alone once anything else on the shared
  /// submitOperation channel (roughly thirty other methods: mergeBranch,
  /// resetTo, cherryPick*, *Rebase, pruneRemote, *Bisect, *Import, ...) is
  /// submitted in between. See [PendingOperationTracker]'s doc comment.
  final PendingOperationTracker _pending = PendingOperationTracker();

  /// Synchronous, so a listener sees the outcome in the same event turn as
  /// the state it changed.
  final StreamController<FetchFinished> _fetchFinished =
      StreamController<FetchFinished>.broadcast(sync: true);

  /// Every fetch of this session as it finishes, attributed to its own
  /// request -- the auto fetch scheduler's in-flight flag and Auth/HostKey
  /// pause (`AutoFetchScheduler.onFetchFinished`) read it.
  Stream<FetchFinished> get fetchFinished => _fetchFinished.stream;

  /// The most recent *failed* checkout/deleteBranch request, kept around so
  /// a recovery choice picked from [RepoSessionState.checkoutChoices] /
  /// [RepoSessionState.deleteBranchChoices] can resubmit that exact request
  /// with `stashFirst`/`force` set -- mirrors `MainWindow::checkoutBranch()`'s
  /// own `[this, request]` retry closure in the Qt app. Populated when
  /// [_handleOperationOutcome] pops a matching request off [_pending] and
  /// the outcome failed; cleared on success or once a retry/dismiss consumes
  /// it.
  PendingCheckoutRequest? _lastFailedCheckoutRequest;
  PendingDeleteBranchRequest? _lastFailedDeleteBranchRequest;

  /// The read taken when [_lastFailedDeleteBranchRequest] failed; "Delete
  /// anyway" sends its tips. Null for a remote delete, which has none.
  Future<BranchDeletionProbeReply>? _lastFailedDeleteBranchProbe;

  void _open() {
    final Pointer<Utf8> workDir = _identity.workDir.toNativeUtf8();
    final Pointer<Utf8> gitDir = _identity.gitDir.toNativeUtf8();
    final Pointer<Utf8> commonDir = _identity.commonDir.toNativeUtf8();
    try {
      _session = _bindings.sessionOpen(workDir, gitDir, commonDir);
    } finally {
      malloc.free(workDir);
      malloc.free(gitDir);
      malloc.free(commonDir);
    }

    if (_session == nullptr) {
      state = state.copyWith(lastError: _decodeLastError());
      return;
    }

    final GbmSessionEvents events = GbmSessionEvents(_bindings, _session);
    if (!events.registered) {
      // Read before the close, which may stage a result of its own. A session
      // that cannot reach us would leave every reply-awaiting surface waiting
      // for good, so this is a failed open like the null handle above.
      final GitError? error = _decodeLastError();
      closeNativeSession();
      events.dispose();
      state = state.copyWith(lastError: error);
      return;
    }
    _events = events;
    _subscription = events.events.listen(_onEvent);

    state = state.copyWith(isOpen: true);
    // LOGRULES 記什麼 lists 「開啟 repo」 alongside git invocations. Emitted
    // here rather than in the provider, because this is the point at which
    // the handle is genuinely allocated -- every earlier return in this
    // method is an open that did not happen.
    _appendAppLog(
      AppLogEvents.repositoryOpened(
        _identity.workDir,
        atEpochMs: _nowEpochMs(),
      ),
    );
    _readRepoState();
    refreshHistory();
    refreshWorkingCopy();
    // Read here, once, rather than in [refreshRepoStatus]'s sweep: identity
    // moves only when someone edits git config, and its one always-on-screen
    // reader is the commit graph's "my commits" email. Repository Settings
    // re-reads both when it opens, and set/clear re-read them on completion.
    refreshLocalIdentity();
    refreshEffectiveIdentity();

    // Record this repo as recently opened (fire-and-forget)
    unawaited(_recents.recordOpen(_identity.workDir));
  }

  /// Both UTF-8 decoders this reducer reaches are strict --
  /// `decodeEventPayload` for an event's own payload, `readLastResultJson`
  /// for the staging buffer a handler reads after a no-payload event. A
  /// FormatException from either used to escape into the stream's zone,
  /// which dropped that one event and left no trace anywhere: the git row,
  /// the worktree list, the working copy simply never arrived. It now leaves
  /// an error row instead. Anything else still propagates.
  void _onEvent(GbmEvent event) {
    try {
      _handleEvent(event);
    } on FormatException {
      state = state.withOperationRecord(
        AppLogEvents.eventUndecodable(
          eventType: event.type,
          atEpochMs: _nowEpochMs(),
        ),
        maxEntries: maxOperationLogEntries,
      );
    }
  }

  void _handleEvent(GbmEvent event) {
    switch (event.type) {
      case GbmEventType.refsUpdated:
        final Object? payload = decodeEventPayload(event.payload);
        final Object? covers = payload is Map<String, dynamic>
            ? payload['coversRequest']
            : null;
        _readRefs(coversRequest: covers is int ? covers : null);
      case GbmEventType.graphUpdated:
        final Object? payload = decodeEventPayload(event.payload);
        final bool complete = payload is Map<String, dynamic>
            ? payload['complete'] as bool? ?? false
            : false;
        state = state.copyWith(
          graph: readGraphSnapshot(_bindings, _session),
          isRefreshing: !complete,
        );
      case GbmEventType.errorOccurred:
        final Object? payload = decodeEventPayload(event.payload);
        final GitError? error = payload is Map<String, dynamic>
            ? GitError.fromJson(payload)
            : null;
        // Suppression means "do not write", not "write null": an unrelated
        // failure already on screen must survive a background preview
        // failing behind it.
        if (error != null && _isSuppressedAutoPrunePreviewError(error)) {
          state = state.copyWith(isRefreshing: false);
        } else if (error != null &&
            error.codeName == 'NotCancellable' &&
            _autoFetchCancelRefusals > 0) {
          _autoFetchCancelRefusals--;
          state = state
              .copyWith(isRefreshing: false)
              .withOperationRecord(
                AppLogEvents.errorOccurred(
                  codeName: error.codeName,
                  message: error.message,
                  atEpochMs: _nowEpochMs(),
                  level: OperationLogLevel.warning,
                ),
                maxEntries: maxOperationLogEntries,
              );
        } else {
          state = state.copyWith(isRefreshing: false, lastError: error);
          if (error != null) {
            state = state.withOperationRecord(
              AppLogEvents.errorOccurred(
                codeName: error.codeName,
                message: error.message,
                atEpochMs: _nowEpochMs(),
              ),
              maxEntries: maxOperationLogEntries,
            );
          }
        }
      case GbmEventType.operationFinished:
        _readRepoState();
        _readUndoJournal();
        final Object? decoded = decodeEventPayload(event.payload);
        final Map<String, dynamic>? payload = decoded is Map<String, dynamic>
            ? decoded
            : null;
        _handleOperationOutcome(payload);
      case GbmEventType.workingCopyStatusUpdated:
        _readWorkingCopyStatus();
      case GbmEventType.workingCopyOperationFinished:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final bool succeeded = payload['succeeded'] != false;
          final Object? error = payload['error'];
          final bool isCommit = payload['kind'] == _commitOutcomeKind;
          // Peeked before _handleWorkingCopyOutcomeKind pops it: 背景作業
          // （自動 fetch）失敗一律不彈窗 (spec page 10), so its failure
          // reaches only the log and the status bar's error summary, through
          // its own operation record.
          final bool backgroundFetch =
              payload['kind'] == PendingOperationKind.fetch.wireName &&
              (_pending.peekFetch()?.background ?? false);
          // Popped for every prune outcome, success included: one left behind
          // would be paired with the next prune. Suppression means "do not
          // write", not "write null": an unrelated failure already on screen
          // survives a background prune failing behind it.
          final bool automaticPrune =
              payload['kind'] == _pruneWorktreesOutcomeKind &&
              _worktreePrunesQueued.isNotEmpty &&
              _worktreePrunesQueued.removeAt(0);
          // One publish for the error and the commit count: a waiter on the
          // count must see the failure in the same state (see
          // [RepoSessionState.commitOutcomeSeq]). Before RepoState is
          // re-read below, so the commit is settled before its merge ends.
          if ((!succeeded && !backgroundFetch && !automaticPrune) || isCommit) {
            final GitError? failure =
                succeeded || error is! Map<String, dynamic>
                ? null
                : GitError.fromJson(error);
            state = state.copyWith(
              lastError: _isUserCancel(failure) ? null : failure,
              commitOutcomeSeq: isCommit ? state.commitOutcomeSeq + 1 : null,
              lastCommitSucceeded: isCommit ? succeeded : null,
            );
          }
          _handleWorkingCopyOutcomeKind(payload);
        }
        // A commit finishes here, not on operationFinished, and a commit is
        // what concludes a merge or a squash: without this read `isMerging`
        // stayed true until the next focus or F5. Cheap -- gbm_repo_state_json
        // only stats a handful of paths.
        _readRepoState();
        _readUndoJournal();
      case GbmEventType.workingCopyDiffReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final WorkingCopyDiffReply reply = WorkingCopyDiffReply.fromJson(
            payload,
          );
          // Merged, never replaced wholesale: the other side of the same
          // file is usually in flight at the same moment and dropping it
          // here is exactly the race the map exists to end. Bounded, least
          // recently answered first -- see [_mergedDiffReply].
          final bool isFirstStampOfSweep =
              state.refreshTimings.firstDiffAt == null;
          final RefreshTimings timings = state.refreshTimings
              .stampFirstDiffIfAbsent(DateTime.now());
          state = state.copyWith(
            workingCopyDiffs: _mergedDiffReply(state.workingCopyDiffs, reply),
            refreshTimings: timings,
          );
          if (isFirstStampOfSweep && refreshTimingsLabel(timings).isNotEmpty) {
            debugPrint('refresh timings: ${refreshTimingsLabel(timings)}');
          }
        }
      case GbmEventType.workingCopyFullDiffReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          state = state.copyWith(
            workingCopyFullDiffs: _mergedDiffReply(
              state.workingCopyFullDiffs,
              WorkingCopyDiffReply.fromJson(payload),
            ),
          );
        }
      case GbmEventType.fileAtRevisionExported:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          state = state.copyWith(
            lastFileAtRevisionExport: FileAtRevisionExport.fromJson(payload),
          );
        }

      case GbmEventType.workingTreeContentReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          state = state.copyWith(
            lastWorkingTreeContent: WorkingTreeContentReply.fromJson(payload),
          );
        }
      case GbmEventType.stashesUpdated:
        if (_refreshFailure(event) case final GitError error) {
          state = state.copyWith(stashesError: error);
        } else {
          _readStashes();
          state = state.copyWith(clearStashesError: true);
        }
      case GbmEventType.stashDiffReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final StashDiffKey key = StashDiffKey.fromJson(payload);
          final Object? diff = payload['diff'];
          final Object? error = payload['error'];
          _applyKeyedReply<StashDiffKey, ParsedDiff>(
            current: state.lastStashDiff,
            reply: error is Map<String, dynamic>
                ? KeyedReadReply<StashDiffKey, ParsedDiff>.failed(
                    key,
                    GitError.fromJson(error),
                  )
                : KeyedReadReply<StashDiffKey, ParsedDiff>.succeeded(
                    key,
                    ParsedDiff.fromJson(diff! as Map<String, dynamic>),
                  ),
            write: (KeyedReadReply<StashDiffKey, ParsedDiff> r) =>
                state = state.copyWith(lastStashDiff: r),
          );
        }
      case GbmEventType.worktreesUpdated:
        if (_refreshFailure(event) case final GitError error) {
          state = state.copyWith(worktreesError: error);
        } else {
          _readWorktrees();
          state = state.copyWith(clearWorktreesError: true);
        }
      case GbmEventType.remotesUpdated:
        if (_refreshFailure(event) case final GitError error) {
          state = state.copyWith(remotesError: error);
        } else {
          _readRemotes();
          state = state.copyWith(clearRemotesError: true);
        }
      case GbmEventType.credentialRequested:
        final Object? payload = decodeEventPayload(event.payload);
        state = state.copyWith(
          credentialPrompt: payload is Map<String, dynamic>
              ? payload['prompt'] as String? ?? ''
              : '',
        );
      case GbmEventType.operationLogRecord:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          // The running half is a RUNNING row until its outcome replaces it.
          state = state.withOperationRecord(
            OperationRecord.fromJson(payload),
            maxEntries: maxOperationLogEntries,
          );
        }
      case GbmEventType.blameReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final BlameKey key = BlameKey.fromJson(payload);
          final Object? result = payload['result'];
          final Object? error = payload['error'];
          _applyKeyedReply<BlameKey, BlameResult>(
            current: state.lastBlame,
            reply: error is Map<String, dynamic>
                ? KeyedReadReply<BlameKey, BlameResult>.failed(
                    key,
                    GitError.fromJson(error),
                  )
                : KeyedReadReply<BlameKey, BlameResult>.succeeded(
                    key,
                    BlameResult.fromJson(result! as Map<String, dynamic>),
                  ),
            write: (KeyedReadReply<BlameKey, BlameResult> r) =>
                state = state.copyWith(lastBlame: r),
          );
        }
      case GbmEventType.commitMetaReady:
        // Counted even when empty, and even when the payload cannot be
        // decoded (the FormatException still reaches [_onEvent]'s log row):
        // a waiter compares this count with [commitMetaRequestSeq], and one
        // reply going uncounted would leave it waiting for good. See
        // [RepoSessionState.commitMetaReplySeq].
        RepoSessionState? merged;
        try {
          final Object? payload = decodeEventPayload(event.payload);
          if (payload is Map<String, dynamic>) {
            // Before reading [state]: logging a failure writes it.
            final Map<String, GitError> failed = _commitMetaFailures(
              payload['failed'] as List<dynamic>? ?? const <dynamic>[],
            );
            final List<CommitMeta> found = CommitMeta.listFromJson(
              payload['commits'] as List<dynamic>? ?? const <dynamic>[],
            );
            final List<String> notFound = <String>[
              for (final Object? oid
                  in payload['notFound'] as List<dynamic>? ?? const <dynamic>[])
                if (oid is String && oid.isNotEmpty) oid,
            ];
            merged = state.withCommitMetaOutcome(
              found: found,
              notFound: notFound,
              failed: failed,
            );
          }
        } finally {
          state = (merged ?? state).copyWith(
            commitMetaReplySeq: state.commitMetaReplySeq + 1,
          );
        }
      case GbmEventType.commitFileCountsReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          // A failed batch: logged once, nothing drawn (「只寫 log，不加
          // banner」), and its oids are not asked for again until the sweep.
          final Object? error = payload['error'];
          if (error is Map<String, dynamic>) {
            _logReadFailure(GitError.fromJson(error));
          }
          _commitFileCountsFailed.addAll(<String>[
            for (final Object? oid
                in payload['oids'] as List<dynamic>? ?? const <dynamic>[])
              if (oid is String && oid.isNotEmpty) oid,
          ]);
        } else if (payload is List<dynamic>) {
          final Map<String, int> counts = <String, int>{};
          for (final Object? entry in payload) {
            if (entry is! Map<String, dynamic>) continue;
            final Object? oid = entry['oid'];
            final Object? count = entry['fileCount'];
            if (oid is String && oid.isNotEmpty && count is int) {
              counts[oid] = count;
            }
          }
          if (counts.isNotEmpty) {
            state = state.withCommitFileCounts(counts);
          }
        }
      case GbmEventType.commitFilesReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final String oid = payload['oid'] as String;
          final Object? files = payload['files'];
          final Object? error = payload['error'];
          _applyKeyedReply<String, List<ChangedFile>>(
            current: state.lastCommitFiles,
            reply: error is Map<String, dynamic>
                ? KeyedReadReply<String, List<ChangedFile>>.failed(
                    oid,
                    GitError.fromJson(error),
                  )
                : KeyedReadReply<String, List<ChangedFile>>.succeeded(
                    oid,
                    ChangedFile.listFromJson(files! as List<dynamic>),
                  ),
            write: (KeyedReadReply<String, List<ChangedFile>> r) =>
                state = state.copyWith(lastCommitFiles: r),
          );
        }
      case GbmEventType.commitFileDiffReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final String key = commitFileFullDiffKey(
            payload['oid'] as String,
            payload['path'] as String,
          );
          _commitFileDiffsInFlight.remove(key);
          if (payload['error'] case final Map<String, dynamic> json) {
            final GitError error = GitError.fromJson(json);
            state = state.copyWith(
              commitFileDiffs: <String, ParsedDiff>{...state.commitFileDiffs}
                ..remove(key),
              commitFileDiffErrors: _mergedBounded(
                state.commitFileDiffErrors,
                key,
                error,
              ),
            );
            _logReadFailure(error);
          } else {
            state = state.copyWith(
              commitFileDiffs: _mergedBounded(
                state.commitFileDiffs,
                key,
                ParsedDiff.fromJson(payload['diff'] as Map<String, dynamic>),
              ),
              commitFileDiffErrors: <String, GitError>{
                ...state.commitFileDiffErrors,
              }..remove(key),
            );
          }
        }
      case GbmEventType.commitFileFullDiffReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final String key = commitFileFullDiffKey(
            payload['oid'] as String,
            payload['path'] as String,
          );
          if (payload['error'] case final Map<String, dynamic> json) {
            final GitError error = GitError.fromJson(json);
            state = state.copyWith(
              commitFileFullDiffs: <String, ParsedDiff>{
                ...state.commitFileFullDiffs,
              }..remove(key),
              commitFileFullDiffErrors: _mergedBounded(
                state.commitFileFullDiffErrors,
                key,
                error,
              ),
            );
            _logReadFailure(error);
          } else {
            state = state.copyWith(
              commitFileFullDiffs: _mergedBounded(
                state.commitFileFullDiffs,
                key,
                ParsedDiff.fromJson(payload['diff'] as Map<String, dynamic>),
              ),
              commitFileFullDiffErrors: <String, GitError>{
                ...state.commitFileFullDiffErrors,
              }..remove(key),
            );
          }
        }
      case GbmEventType.compareReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final String key = CompareResult.key(
            payload['left'] as String,
            payload['right'] as String,
            payload['threeDot'] as bool,
          );
          if (payload['error'] case final Map<String, dynamic> json) {
            final GitError error = GitError.fromJson(json);
            state = state.copyWith(
              compareResults: <String, CompareResult>{...state.compareResults}
                ..remove(key),
              compareErrors: <String, GitError>{
                ...state.compareErrors,
                key: error,
              },
            );
            _logReadFailure(error);
          } else {
            state = state.copyWith(
              compareResults: <String, CompareResult>{
                ...state.compareResults,
                key: CompareResult.fromJson(payload),
              },
              compareErrors: <String, GitError>{...state.compareErrors}
                ..remove(key),
            );
          }
        }
      case GbmEventType.compareFileFullDiffReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final String key = _compareFileDiffKeyOf(payload);
          if (payload['error'] case final Map<String, dynamic> json) {
            final GitError error = GitError.fromJson(json);
            state = state.copyWith(
              compareFileFullDiffs: <String, ParsedDiff>{
                ...state.compareFileFullDiffs,
              }..remove(key),
              compareFileFullDiffErrors: _mergedBounded(
                state.compareFileFullDiffErrors,
                key,
                error,
              ),
            );
            _logReadFailure(error);
          } else {
            state = state.copyWith(
              compareFileFullDiffs: _mergedBounded(
                state.compareFileFullDiffs,
                key,
                CompareFileDiffResult.fromJson(payload).diff,
              ),
              compareFileFullDiffErrors: <String, GitError>{
                ...state.compareFileFullDiffErrors,
              }..remove(key),
            );
          }
        }
      case GbmEventType.compareFileDiffReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final String key = _compareFileDiffKeyOf(payload);
          if (payload['error'] case final Map<String, dynamic> json) {
            final GitError error = GitError.fromJson(json);
            state = state.copyWith(
              compareFileDiffErrors: <String, GitError>{
                ...state.compareFileDiffErrors,
                key: error,
              },
            );
            _logReadFailure(error);
          } else {
            state = state.copyWith(
              compareFileDiffResults: <String, CompareFileDiffResult>{
                ...state.compareFileDiffResults,
                key: CompareFileDiffResult.fromJson(payload),
              },
              compareFileDiffErrors: <String, GitError>{
                ...state.compareFileDiffErrors,
              }..remove(key),
            );
          }
        }
      case GbmEventType.branchDeletionProbeReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          _branchDeletionProbes
              .remove(payload['requestId'] as int)
              ?.complete(BranchDeletionProbeReply.fromJson(payload));
        }
      case GbmEventType.remotePrunePreviewReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final RemotePrunePreview preview = RemotePrunePreview.fromJson(
            payload,
          );
          // Two consumers with different lifetimes, both written here:
          // lastRemotePrunePreview is the Prune dialog's last-write-wins
          // view of one remote, gonePendingByRemote accumulates across
          // remotes so the sidebar can mark rows without deleting any ref
          // (spec page 02's three-stage gone flow, stages 1 and 2).
          final bool wasAutomatic = _consumeAutoPrunePreview(preview.remote);
          _logNewlyGoneRefs(preview);
          state = state
              .copyWith(lastRemotePrunePreview: preview)
              .withGonePendingFor(preview.remote, preview.refs);
          // Only a preview this class asked for after a fetch. A
          // dialog-initiated one must change nothing but the marks above:
          // pruning here would empty the very list the Prune dialog is
          // showing, and the user's own Prune button would then run against
          // refs that no longer exist.
          if (wasAutomatic) {
            _autoPruneUnclaimedRefs(preview);
          }
        }
      case GbmEventType.compareWorkingCopyFileFullDiffReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final String key = compareWorkingCopyFileFullDiffKey(
            payload['ref'] as String,
            payload['path'] as String,
          );
          if (payload['error'] case final Map<String, dynamic> json) {
            final GitError error = GitError.fromJson(json);
            state = state.copyWith(
              compareWorkingCopyFileFullDiffs: <String, ParsedDiff>{
                ...state.compareWorkingCopyFileFullDiffs,
              }..remove(key),
              compareWorkingCopyFileFullDiffErrors: _mergedBounded(
                state.compareWorkingCopyFileFullDiffErrors,
                key,
                error,
              ),
            );
            _logReadFailure(error);
          } else if (payload['diff'] case final Map<String, dynamic> diff) {
            state = state.copyWith(
              compareWorkingCopyFileFullDiffs: _mergedBounded(
                state.compareWorkingCopyFileFullDiffs,
                key,
                ParsedDiff.fromJson(diff),
              ),
              compareWorkingCopyFileFullDiffErrors: <String, GitError>{
                ...state.compareWorkingCopyFileFullDiffErrors,
              }..remove(key),
            );
          }
        }
      case GbmEventType.compareWithWorkingCopyReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final String key = CompareWithWorkingCopyResult.key(
            payload['ref'] as String,
          );
          if (payload['error'] case final Map<String, dynamic> json) {
            final GitError error = GitError.fromJson(json);
            state = state.copyWith(
              compareWithWorkingCopyResults:
                  <String, CompareWithWorkingCopyResult>{
                    ...state.compareWithWorkingCopyResults,
                  }..remove(key),
              compareWithWorkingCopyErrors: <String, GitError>{
                ...state.compareWithWorkingCopyErrors,
                key: error,
              },
            );
            _logReadFailure(error);
          } else {
            state = state.copyWith(
              compareWithWorkingCopyResults:
                  <String, CompareWithWorkingCopyResult>{
                    ...state.compareWithWorkingCopyResults,
                    key: CompareWithWorkingCopyResult.fromJson(payload),
                  },
              compareWithWorkingCopyErrors: <String, GitError>{
                ...state.compareWithWorkingCopyErrors,
              }..remove(key),
            );
          }
        }
      case GbmEventType.originalOperationMessageReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          state = state.copyWith(
            originalOperationMessage: payload['message'] as String? ?? '',
          );
        }
      case GbmEventType.preparedMessageReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          state = state.copyWith(
            preparedMessage: PreparedMessageReply.fromJson(payload),
          );
        }
      case GbmEventType.squashMessageReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          publishSquashMessagePreview(SquashMessagePreview.fromJson(payload));
        }
      case GbmEventType.fileHistoryReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final FileHistoryKey key = FileHistoryKey.fromJson(payload);
          final Object? entries = payload['entries'];
          final Object? error = payload['error'];
          _applyKeyedReply<FileHistoryKey, List<FileHistoryEntry>>(
            current: state.lastFileHistory,
            reply: error is Map<String, dynamic>
                ? KeyedReadReply<FileHistoryKey, List<FileHistoryEntry>>.failed(
                    key,
                    GitError.fromJson(error),
                  )
                : KeyedReadReply<
                    FileHistoryKey,
                    List<FileHistoryEntry>
                  >.succeeded(
                    key,
                    FileHistoryEntry.listFromJson(entries! as List<dynamic>),
                  ),
            write: (KeyedReadReply<FileHistoryKey, List<FileHistoryEntry>> r) =>
                state = state.copyWith(lastFileHistory: r),
          );
        }
      case GbmEventType.lineHistoryReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final LineHistoryKey key = LineHistoryKey.fromJson(payload);
          final Object? entries = payload['entries'];
          final Object? error = payload['error'];
          _applyKeyedReply<LineHistoryKey, List<LineHistoryChunk>>(
            current: state.lastLineHistory,
            reply: error is Map<String, dynamic>
                ? KeyedReadReply<LineHistoryKey, List<LineHistoryChunk>>.failed(
                    key,
                    GitError.fromJson(error),
                  )
                : KeyedReadReply<
                    LineHistoryKey,
                    List<LineHistoryChunk>
                  >.succeeded(
                    key,
                    LineHistoryChunk.listFromJson(entries! as List<dynamic>),
                  ),
            write: (KeyedReadReply<LineHistoryKey, List<LineHistoryChunk>> r) =>
                state = state.copyWith(lastLineHistory: r),
          );
        }
      case GbmEventType.reflogReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final ReflogKey key = ReflogKey.fromJson(payload);
          final Object? entries = payload['entries'];
          final Object? error = payload['error'];
          _applyKeyedReply<ReflogKey, List<ReflogEntry>>(
            current: state.lastReflog,
            reply: error is Map<String, dynamic>
                ? KeyedReadReply<ReflogKey, List<ReflogEntry>>.failed(
                    key,
                    GitError.fromJson(error),
                  )
                : KeyedReadReply<ReflogKey, List<ReflogEntry>>.succeeded(
                    key,
                    ReflogEntry.listFromJson(entries! as List<dynamic>),
                  ),
            write: (KeyedReadReply<ReflogKey, List<ReflogEntry>> r) =>
                state = state.copyWith(lastReflog: r),
          );
        }
      case GbmEventType.rebasePlanReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is Map<String, dynamic>) {
          final RebasePlanKey key = RebasePlanKey.fromJson(payload);
          final Object? entries = payload['entries'];
          final Object? error = payload['error'];
          _applyKeyedReply<RebasePlanKey, List<RebaseTodoEntry>>(
            current: state.lastRebasePlan,
            reply: error is Map<String, dynamic>
                ? KeyedReadReply<RebasePlanKey, List<RebaseTodoEntry>>.failed(
                    key,
                    GitError.fromJson(error),
                  )
                : KeyedReadReply<
                    RebasePlanKey,
                    List<RebaseTodoEntry>
                  >.succeeded(
                    key,
                    RebaseTodoEntry.listFromJson(entries! as List<dynamic>),
                  ),
            write: (KeyedReadReply<RebasePlanKey, List<RebaseTodoEntry>> r) =>
                state = state.copyWith(lastRebasePlan: r),
          );
        }
      case GbmEventType.submodulesUpdated:
        if (_refreshFailure(event) case final GitError error) {
          state = state.copyWith(submodulesError: error);
        } else {
          _readSubmodules();
          state = state.copyWith(clearSubmodulesError: true);
        }
      case GbmEventType.bisectStatusUpdated:
        if (_refreshFailure(event) case final GitError error) {
          state = state.copyWith(bisectError: error);
        } else {
          _readBisectStatus();
          state = state.copyWith(clearBisectError: true);
        }
      case GbmEventType.lfsUpdated:
        if (_refreshFailure(event) case final GitError error) {
          state = state.copyWith(lfsError: error);
        } else {
          _readLfsState();
          state = state.copyWith(clearLfsError: true);
        }
      case GbmEventType.cleanPreviewReady:
        final Object? payload = decodeEventPayload(event.payload);
        if (payload is List<dynamic>) {
          state = state.copyWith(
            lastCleanPreview: CleanEntry.listFromJson(payload),
          );
        }
      case GbmEventType.localIdentityUpdated:
        _readLocalIdentity();
      case GbmEventType.effectiveIdentityUpdated:
        _readEffectiveIdentity();
      case GbmEventType.commitGraphWriteFinished:
        final Object? payload = decodeEventPayload(event.payload);
        final bool succeeded = payload is Map<String, dynamic>
            ? payload['succeeded'] as bool? ?? false
            : false;
        state = state.copyWith(
          lastCommitGraphWriteSucceeded: succeeded,
          hasCommitGraph: succeeded ? true : state.hasCommitGraph,
        );
    }
  }

  void _readRepoState() {
    if (_bindings.repoStateJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          repoState: model.RepoState.fromJson(
            jsonDecode(json) as Map<String, dynamic>,
          ),
        );
      }
    }
  }

  void _readRefs({int? coversRequest}) {
    if (_bindings.refsJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        publishRefs(
          RefSnapshot.fromJson(jsonDecode(json) as Map<String, dynamic>),
          coversRequest: coversRequest,
        );
      }
    }
  }

  /// Publishes [refs] and stamps [RefreshTimings.refsAt] -- see
  /// [publishWorkingCopyStatus]'s doc comment for why this is split out of
  /// [_readRefs] the same way [publishWorktrees] is split out of
  /// [_readWorktrees]: everything above this line is the FFI read, which the
  /// fake seam can never exercise, and everything below is real state and
  /// therefore real to test.
  @visibleForTesting
  void publishRefs(RefSnapshot refs, {int? coversRequest}) {
    final bool isFirstStampOfSweep = state.refreshTimings.refsAt == null;
    final RefreshTimings timings = state.refreshTimings.stampRefsIfAbsent(
      DateTime.now(),
    );
    state = state.copyWith(
      refs: refs,
      refreshTimings: timings,
      refsEpoch: state.refsEpoch + 1,
      refsCoverRequest:
          coversRequest != null && coversRequest > state.refsCoverRequest
          ? coversRequest
          : null,
    );
    // One line per sweep, not per event -- stampRefsIfAbsent silently no-ops
    // on a later refs publish within the same sweep, and printing then would
    // just repeat the same numbers. See refreshTimingsLabel's doc comment
    // for why this is the same formatter the status bar paints. Gated on a
    // non-empty label too: session-open calls refreshHistory()/
    // refreshWorkingCopy() directly, without going through
    // refreshRepoStatus(), so focusAt is null and the label would otherwise
    // be an empty "refresh timings: " line.
    if (isFirstStampOfSweep && refreshTimingsLabel(timings).isNotEmpty) {
      debugPrint('refresh timings: ${refreshTimingsLabel(timings)}');
    }
  }

  /// Reads the new status and republishes it via [publishWorkingCopyStatus],
  /// which decides -- per (path, side) fingerprint, not "is the path still
  /// present" -- which of [RepoSessionState.workingCopyDiffs]' entries
  /// survive. See that function's own doc comment for the retention rule.
  void _readWorkingCopyStatus() {
    if (_bindings.workingCopyStatusJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        publishWorkingCopyStatus(
          WorkingCopyStatus.fromJson(jsonDecode(json) as Map<String, dynamic>),
        );
      }
    }
  }

  /// Publishes [next], stamps [RefreshTimings.statusAt], and decides which
  /// of the previous [RepoSessionState.workingCopyDiffs] survive.
  ///
  /// Cache, per [CULT-cache-documents-three-things]:
  /// - Key: [workingCopyDiffKey], one entry per (path, side).
  /// - Invalidated by: [workingCopyDiffFingerprints] disagreeing between
  ///   the previous status and [next] for that key -- not by the path
  ///   merely leaving the status, and not by
  ///   `GBM_EVENT_WORKING_COPY_STATUS_UPDATED` alone the way every publish
  ///   used to invalidate the whole map. Also bounded to
  ///   [kMaxCachedWorkingCopyDiffs], enforced where a fresh reply is merged
  ///   in (the `workingCopyDiffReady` case in [_onEvent]).
  /// - Symptom if invalidation is missed: the pane keeps painting a diff
  ///   whose hunk indices point at lines that no longer exist there, so the
  ///   next "Stage 3 lines" stages three different lines.
  ///
  /// Consumes `refreshFlags.keepDiffDuringRefresh` -- off reproduces the
  /// wholesale clear this replaced, for an on-machine A/B.
  ///
  /// Also consumes `refreshFlags.tieredRefresh`: this is
  /// `GBM_EVENT_WORKING_COPY_STATUS_UPDATED`'s handler, and tier 2 of
  /// [refreshRepoStatus] is event-chained off exactly this method rather
  /// than off the `workingCopyStatusUpdated` case in [_onEvent] -- the fake
  /// seam's `emit()` bypasses `_onEvent()` entirely, so consuming it there
  /// would make a test that drives this method believe it is exercising the
  /// event path when it is really exercising the fallback timer instead.
  /// Arming is gated on [_tier2DispatchedThisSweep] being still `false`,
  /// which is only true while a sweep [refreshRepoStatus] started is still
  /// waiting on tier 2 -- an ordinary stage/unstage/discard/commit's own
  /// status reply, with no sweep in flight, arms nothing.
  ///
  /// Split out of [_readWorkingCopyStatus] for the same reason
  /// [publishWorktrees] is split out of [_readWorktrees]: everything above
  /// that line is the FFI read, which the fake seam can never exercise, and
  /// everything below is real state and therefore real to test.
  @visibleForTesting
  void publishWorkingCopyStatus(WorkingCopyStatus next) {
    final bool isFirstStampOfSweep = state.refreshTimings.statusAt == null;
    final RefreshTimings timings = state.refreshTimings.stampStatusIfAbsent(
      DateTime.now(),
    );
    Map<String, WorkingCopyDiffReply> retained(
      Map<String, WorkingCopyDiffReply> current,
    ) => refreshFlags.keepDiffDuringRefresh
        ? _retainedWorkingCopyDiffs(
            current,
            previous: state.workingCopyStatus,
            next: next,
          )
        : const <String, WorkingCopyDiffReply>{};
    state = state.copyWith(
      workingCopyStatus: next,
      workingCopyDiffs: retained(state.workingCopyDiffs),
      // Same key, same fingerprint, same rule: a full diff whose -U3 sibling
      // went stale is stale too.
      workingCopyFullDiffs: retained(state.workingCopyFullDiffs),
      refreshTimings: timings,
    );
    if (isFirstStampOfSweep && refreshTimingsLabel(timings).isNotEmpty) {
      debugPrint('refresh timings: ${refreshTimingsLabel(timings)}');
    }
    // Deliberately after the state publish above: the diff pane's own
    // `ref.listen` reacts to *that* copyWith synchronously and re-requests
    // its two diffs via `postFront()` ([CPP-interactive-reads-go-to-the-front]),
    // which queues them before this schedules anything. Timer.zero, not a
    // bare microtask, is what actually delays tier 2 behind that -- both
    // fire on the event loop rather than the microtask queue, so ordering
    // between them is real queue order, not a race against Riverpod's own
    // listener-notification timing.
    if (refreshFlags.tieredRefresh && !_tier2DispatchedThisSweep) {
      _tier2Timer?.cancel();
      _tier2Timer = Timer(Duration.zero, _dispatchTier2Members);
    }
  }

  /// Which entries of [current] (`state.workingCopyDiffs` or
  /// `state.workingCopyFullDiffs`) survive a status transition
  /// from [previous] to [next] -- every key whose fingerprint (see
  /// [workingCopyDiffFingerprints]) is present and identical in both. A key
  /// absent from either side's fingerprint map is dropped rather than
  /// treated as "no evidence of change": the untracked-both-zero case in
  /// particular means "not measured", never "unchanged".
  Map<String, WorkingCopyDiffReply> _retainedWorkingCopyDiffs(
    Map<String, WorkingCopyDiffReply> current, {
    required WorkingCopyStatus previous,
    required WorkingCopyStatus next,
  }) {
    if (current.isEmpty) return current;
    final Map<String, String> oldFingerprints = workingCopyDiffFingerprints(
      previous,
    );
    final Map<String, String> newFingerprints = workingCopyDiffFingerprints(
      next,
    );
    final Map<String, WorkingCopyDiffReply> retained =
        <String, WorkingCopyDiffReply>{};
    for (final MapEntry<String, WorkingCopyDiffReply> entry
        in current.entries) {
      final String? oldFingerprint = oldFingerprints[entry.key];
      if (oldFingerprint != null &&
          oldFingerprint == newFingerprints[entry.key]) {
        retained[entry.key] = entry.value;
      }
    }
    return retained;
  }

  void _readStashes() {
    if (_bindings.stashesJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          stashes: StashEntry.listFromJson(jsonDecode(json) as List<dynamic>),
        );
      }
    }
  }

  void _readWorktrees() {
    if (_bindings.worktreesJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        publishWorktrees(
          WorktreeInfo.listFromJson(jsonDecode(json) as List<dynamic>),
        );
      }
    }
  }

  /// Publishes [worktrees] and decides whether any of them should be pruned
  /// in the background.
  ///
  /// Split out of [_readWorktrees] so a test drives the **real** decision
  /// rather than a stand-in for it: everything above this line is the FFI
  /// read, which the fake seam can never exercise, and everything below is
  /// the reducer, which is what the auto-prune rule lives in.
  @visibleForTesting
  void publishWorktrees(List<WorktreeInfo> worktrees) {
    state = state.copyWith(worktrees: worktrees);
    _autoPruneWorktrees(worktrees);
  }

  /// Paths this session has already dispatched an automatic prune for.
  ///
  /// **This is the loop guard, and it is keyed on the path rather than on
  /// current prunability for a reason.** A prune re-publishes the worktree
  /// list, and anything the prune could not remove — a locked entry, or a
  /// failure — is *still prunable* in that new snapshot. A gate reading
  /// 「something is prunable」 therefore re-dispatches forever. A gate reading
  /// 「some path has never been tried」 terminates on every branch, including
  /// the failure one, which is the same lesson as writing `failed` into the
  /// panel's `path@headOid` count cache (`worktrees_panel.dart`).
  final Set<String> _autoPrunedWorktreePaths = <String>{};

  /// One entry per worktree prune dispatched and queued, oldest first: `true`
  /// for one this class started in the background, whose outcome must stay
  /// out of [RepoSessionState.lastError]. A queue rather than a count because
  /// the runner is one FIFO and every queued prune answers with exactly one
  /// `prune-worktrees` outcome in that order, so the front entry is always the
  /// prune an outcome belongs to -- a count cannot tell a user's prune queued
  /// first from an automatic one.
  final List<bool> _worktreePrunesQueued = <bool>[];

  /// [REF-fetch-auto-prunes] applied to worktrees: a refresh that discovers a
  /// worktree whose directory is gone prunes it without telling anyone.
  /// 使用者裁定 —— 「prune 是背景做掉，所以使用者不需要知道」, the same ruling
  /// that governs remote-tracking refs after a fetch.
  ///
  /// **A locked worktree is never touched**, which is both git's own
  /// behaviour (it refuses) and the right meaning: a lock is the user saying
  /// 「keep this」 about a path that may only be temporarily absent, an
  /// unmounted volume being the obvious case. That is the sole guard against
  /// this method discarding a worktree that was coming back — `git worktree
  /// prune` takes no `--expire`, unlike the one `git gc` runs.
  void _autoPruneWorktrees(List<WorktreeInfo> worktrees) {
    final List<String> fresh = <String>[
      for (final WorktreeInfo w in worktrees)
        if (w.isPrunable &&
            !w.isLocked &&
            !_autoPrunedWorktreePaths.contains(w.path))
          w.path,
    ];
    if (fresh.isEmpty) return;
    // Recorded *before* dispatching, so a re-entrant publish cannot queue a
    // second prune for the same path.
    _autoPrunedWorktreePaths.addAll(fresh);
    pruneWorktrees(automatic: true);
  }

  void _readRemotes() {
    if (_bindings.remotesJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          remotes: RemoteInfo.listFromJson(jsonDecode(json) as List<dynamic>),
        );
      }
    }
  }

  void _readSubmodules() {
    if (_bindings.submodulesJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          submodules: SubmoduleInfo.listFromJson(
            jsonDecode(json) as List<dynamic>,
          ),
        );
      }
    }
  }

  void _readBisectStatus() {
    if (_bindings.bisectStatusJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          bisectStatus: BisectStatus.fromJson(
            jsonDecode(json) as Map<String, dynamic>,
          ),
        );
      }
    }
  }

  /// Reads whichever of installation/patterns/files gbm_lfs_refresh() ended
  /// up publishing -- patterns/files stay as they were (or unset) when
  /// `available` is false, see Session::refreshLfs()'s doc comment in
  /// Session.cpp, so each of the three is read independently rather than
  /// failing this whole helper when one of them has nothing published yet.
  void _readLfsState() {
    if (_bindings.lfsInstallationJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          lfsInstallation: LfsInstallation.fromJson(
            jsonDecode(json) as Map<String, dynamic>,
          ),
        );
      }
    }
    if (_bindings.lfsPatternsJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          lfsPatterns: (jsonDecode(json) as List<dynamic>).cast<String>(),
        );
      }
    }
    if (_bindings.lfsFilesJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          lfsFiles: LfsFileInfo.listFromJson(jsonDecode(json) as List<dynamic>),
        );
      }
    }
  }

  void _readLocalIdentity() {
    if (_bindings.localIdentityJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          localIdentity: LocalIdentity.fromJson(
            jsonDecode(json) as Map<String, dynamic>,
          ),
        );
      }
    }
  }

  void _readEffectiveIdentity() {
    if (_bindings.effectiveIdentityJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          effectiveIdentity: EffectiveIdentity.fromJson(
            jsonDecode(json) as Map<String, dynamic>,
          ),
        );
      }
    }
  }

  /// Builds a [GitError] to surface for a failed [OperationOutcome] payload,
  /// falling back to `summary` (a synthetic `code`/`codeName`/`exitCode`)
  /// when the outcome carries no formal `error` -- see the doc comment
  /// where this is called from [_onEvent]'s `operationFinished` case.
  GitError? _errorFromOutcomePayload(Map<String, dynamic> payload) {
    final Object? error = payload['error'];
    if (error is Map<String, dynamic>) {
      return GitError.fromJson(error);
    }
    final String summary = payload['summary'] as String? ?? '';
    if (summary.isEmpty) return null;
    return GitError(
      code: -1,
      codeName: 'OperationFailed',
      message: summary,
      detail: '',
      argv: const <String>[],
      exitCode: -1,
    );
  }

  /// Derives `succeeded`/`choices` from a GBM_EVENT_OPERATION_FINISHED
  /// payload and, when the payload's "kind" matches a request recorded in
  /// [_pending] (see [PendingOperationTracker]'s doc comment for why
  /// attribution has to go through "kind" rather than "whichever event
  /// arrives next"), updates [RepoSessionState.checkoutChoices] /
  /// [RepoSessionState.deleteBranchChoices] for that specific request. A
  /// "kind" with no matching pending request (or no "kind" at all --
  /// every operation other than checkout/deleteBranch) leaves those fields
  /// untouched.
  void _handleOperationOutcome(Map<String, dynamic>? payload) {
    bool succeeded = true;
    List<OperationChoice> choices = const <OperationChoice>[];
    // Held rather than written straight away: the pruneRemote arm below is
    // the only thing that knows whether this failure belongs to a background
    // write, and a background write must not raise the banner.
    GitError? error;
    if (payload != null) {
      succeeded = payload['succeeded'] as bool? ?? true;
      if (!succeeded) {
        final Object? choicesJson = payload['choices'];
        if (choicesJson is List<dynamic>) {
          choices = OperationChoice.listFromJson(choicesJson);
        }
        // Not every failure carries a formal GitError -- BranchOps'
        // "not fully merged" path (see refineSummaryFromRemoteRefs in
        // core/git/ops/BranchOps.cpp) only sets `summary` + `choices`,
        // deliberately preferring a friendlier message over a raw Git
        // error. Falling back to `summary` here is the only way that
        // message (or any other choices-only failure) reaches the UI.
        error = _errorFromOutcomePayload(payload);
      }
    }

    final PendingOperationKind? kind = PendingOperationKind.fromWireName(
      payload?['kind'] as String? ?? '',
    );
    switch (kind) {
      case PendingOperationKind.checkout:
        final PendingCheckoutRequest? request = _pending.takeCheckout();
        if (request == null) break;
        _lastFailedCheckoutRequest = succeeded ? null : request;
        state = state.copyWith(
          checkoutChoices: succeeded ? const <OperationChoice>[] : choices,
        );
        // LOGRULES 記什麼: 「切分支」. Only on success -- a refused checkout
        // already produces a git record carrying the reason, and claiming
        // HEAD moved when it did not is worse than saying nothing.
        if (succeeded) {
          _appendAppLog(
            AppLogEvents.branchCheckedOut(
              target: request.target,
              detach: request.detach,
              createBranch: request.createBranch,
              newBranchName: request.newBranchName,
              atEpochMs: _nowEpochMs(),
            ),
          );
        }
      case PendingOperationKind.deleteBranch:
        final PendingDeleteBranchRequest? request = _pending.takeDeleteBranch();
        if (request == null) break;
        _lastFailedDeleteBranchRequest = succeeded ? null : request;
        // Read now, while the recovery dialog opens, not when its button is
        // pressed: the count it shows and the tip "Delete anyway" sends must
        // come from the same read, or a branch moved in between is deleted
        // past a number that no longer describes it.
        final Future<BranchDeletionProbeReply>? read =
            !succeeded && choices.isNotEmpty && !request.isRemote
            ? probeBranchDeletion(request.names)
            : null;
        _lastFailedDeleteBranchProbe = read;
        state = state.copyWith(
          deleteBranchChoices: succeeded ? const <OperationChoice>[] : choices,
          clearDeleteBranchRecoveryProbe: true,
        );
        if (read != null) unawaited(_publishRecoveryProbe(read));
        if (succeeded) {
          for (final RemoteBranchDeletion remote in request.thenDeleteRemote) {
            deleteBranch(
              entries: <DeleteBranchEntry>[
                for (final String name in remote.names)
                  DeleteBranchEntry.plain(name),
              ],
              isRemote: true,
              remoteName: remote.remoteName,
            );
          }
        }
      case PendingOperationKind.fetch:
        // Unreachable, and the exhaustiveness check is what keeps it that
        // way. Fetch goes through Session::submitWorkingCopyOperation, so
        // its outcome arrives on GBM_EVENT_WORKING_COPY_OPERATION_FINISHED
        // and is consumed there -- popping the fetch queue *here* as well
        // would double-pop and misattribute the next fetch. If the capi
        // ever moves fetch onto this channel, this arm is where the change
        // has to be made deliberately rather than absorbed by a default.
        break;
      case PendingOperationKind.pruneRemote:
        final PendingPruneRemoteRequest? request = _pending.takePruneRemote();
        if (request == null) break;
        if (!succeeded) {
          // Suppressed, not swallowed: the git record for the failed
          // invocation is already in the operation log with its exit code.
          if (request.automatic) error = null;
          break;
        }
        state = state.withGonePendingRemoved(request.remoteName, request.refs);
        // LOGRULES 記什麼: 「prune 掉哪些 ref」 -- which ones, not just that
        // a prune happened. Skipped for an empty list so a no-op prune does
        // not produce a line saying nothing was removed.
        if (request.refs.isNotEmpty) {
          _appendAppLog(
            AppLogEvents.refsPruned(
              remote: request.remoteName,
              refs: request.refs,
              atEpochMs: _nowEpochMs(),
            ),
          );
        }
      case null:
        break;
    }

    if (error != null && !_isUserCancel(error)) {
      state = state.copyWith(lastError: error);
    }
  }

  /// A cancelled operation is not a refused one: spec page 10 LOGRULES keeps
  /// error for a refusal, and the log already carries the CANCELLED row, so a
  /// user's Cancel must not raise the error banner. The opposite case -- core
  /// refusing the cancel (NotCancellable) -- arrives on errorOccurred and is
  /// shown, because it is how the user hears the operation kept running.
  static bool _isUserCancel(GitError? error) => error?.codeName == 'Cancelled';

  /// Remote name -> how many automatic post-fetch prune previews for that
  /// remote are still awaiting a reply.
  ///
  /// A count rather than a set because `fetch --all` on a repository with the
  /// same remote previewed twice in quick succession would otherwise have one
  /// reply clear a marker that still covers another request in flight.
  final Map<String, int> _autoPrunePreviewsInFlight = <String, int>{};

  /// True when [error] is a failed `git remote prune --dry-run` for a remote
  /// this class asked about itself, in which case it must not reach
  /// [RepoSessionState.lastError] -- `workspace_screen.dart` renders that as
  /// a banner, and a background task the user did not initiate has no
  /// business interrupting them (spec page 10). Consumes one in-flight
  /// marker, so a *second* failure for the same remote (the Prune dialog's)
  /// still surfaces.
  ///
  /// Matched on [GitError.argv] because that is the only discriminator the
  /// capi provides: GBM_EVENT_ERROR_OCCURRED carries no request identity.
  /// Per remote, not "any preview is in flight" -- opening the Prune dialog
  /// for `upstream` during a post-fetch preview of `origin` must still show
  /// the dialog's own failure.
  ///
  /// Known limit, recorded rather than papered over: an automatic and a
  /// dialog-initiated preview of the *same* remote overlapping produce
  /// identical argv, so the dialog's failure would be swallowed once.
  /// Fixing that properly means the capi carrying a request origin, which is
  /// out of scope here.
  bool _isSuppressedAutoPrunePreviewError(GitError error) {
    if (_autoPrunePreviewsInFlight.isEmpty) return false;
    final List<String> argv = error.argv;
    if (!argv.contains('remote') ||
        !argv.contains('prune') ||
        !argv.contains('--dry-run')) {
      return false;
    }
    for (final String remote in _autoPrunePreviewsInFlight.keys) {
      if (!argv.contains(remote)) continue;
      _consumeAutoPrunePreview(remote);
      return true;
    }
    return false;
  }

  /// Appends one app-level log line, honouring the same memory cap git
  /// records go through -- `LOGRULES` 保留 caps the log, not each kind of
  /// entry separately.
  void _appendAppLog(AppLogEntry entry) {
    state = state.withOperationRecord(
      entry,
      maxEntries: maxOperationLogEntries,
    );
  }

  /// Appends a line an `AppActionRunner` composed. Bound as the runner's
  /// sink before the action's first await.
  /// A no-op once this controller is disposed: an action can outlive the
  /// session it was started from (security review F7).
  @override
  void recordAppLog(AppLogEntry entry) {
    if (!mounted) return;
    _appendAppLog(entry);
  }

  /// Appends any line produced outside this session's own events -- a clone
  /// job's git record or running row. A no-op once disposed, as
  /// [recordAppLog] is.
  void recordLogEntry(GbmLogEntry entry) {
    if (!mounted) return;
    state = state.withOperationRecord(
      entry,
      maxEntries: maxOperationLogEntries,
    );
  }

  /// Takes back the git records with these ids: a successful clone started
  /// here moves its rows to the new repository's Log (R12).
  void retractLogEntries(Set<int> ids) {
    if (!mounted) return;
    state = state.copyWith(
      operationLog: log_rules.retractLogEntries(state.operationLog, ids),
      operationLogRevision: state.operationLogRevision + 1,
    );
  }

  /// Logs that the commit box's draft could not be saved before a commit was
  /// sent -- [submitCommit]'s one failure path that reaches no other screen.
  void recordDraftNotSaved() =>
      _appendAppLog(AppLogEvents.draftNotSaved(atEpochMs: _nowEpochMs()));

  /// Logs that the auto fetch paused itself after an Auth/HostKey failure
  /// ([codeName]) -- `AutoFetchScheduler`'s onPaused. An error, so the status
  /// bar's summary shows it. A no-op once disposed.
  void recordAutoFetchPaused(String codeName) {
    if (!mounted) return;
    _appendAppLog(
      AppLogEvents.autoFetchPaused(codeName, atEpochMs: _nowEpochMs()),
    );
  }

  /// Wall-clock for an app-level entry. Named so the one non-deterministic
  /// input in these four call sites is visible rather than inlined five
  /// times.
  int _nowEpochMs() => DateTime.now().millisecondsSinceEpoch;

  /// Logs page 10's gone-marking row, once per ref, for the refs this
  /// preview newly marks.
  ///
  /// Must be called *before* the state is updated, and must diff rather than
  /// log every ref in the preview: an automatic preview runs after every
  /// fetch (see [_remotesToPreviewAfterFetch]), so logging the whole list
  /// would repeat the same warning on every fetch until the user pruned,
  /// which is exactly the kind of noise `LOGRULES` 只有一套 is guarding
  /// against elsewhere.
  void _logNewlyGoneRefs(RemotePrunePreview preview) {
    final Set<String> known =
        (state.gonePendingByRemote[preview.remote] ?? const <String>[]).toSet();
    for (final RemotePrunePreviewEntry entry in preview.refs) {
      if (known.contains(entry.fullRefName)) continue;
      _appendAppLog(
        AppLogEvents.remoteRefGone(entry.ref, atEpochMs: _nowEpochMs()),
      );
    }
  }

  /// Returns true when [remote] really had an automatic preview outstanding,
  /// i.e. this reply is one the app asked for rather than one the Prune
  /// dialog did. Callers must not treat "a preview arrived" as "the app
  /// asked for it": `prune_remote_branches_dialog.dart` requests previews
  /// too, and auto-pruning off the back of that one would delete the refs
  /// out from under the list the user is looking at.
  bool _consumeAutoPrunePreview(String remote) {
    final int outstanding = _autoPrunePreviewsInFlight[remote] ?? 0;
    if (outstanding <= 0) return false;
    if (outstanding == 1) {
      _autoPrunePreviewsInFlight.remove(remote);
    } else {
      _autoPrunePreviewsInFlight[remote] = outstanding - 1;
    }
    return true;
  }

  /// Deletes the remote-tracking refs this preview reports gone **that no
  /// local branch corresponds to**, without asking.
  ///
  /// The user's ruling: 「delete 不要讓使用者知道 prune，背景做掉」, scoped to
  /// 「僅限無本機分支者」. A ref whose local branch still exists is left
  /// alone and keeps its cloud-off marking, because the user can push it back
  /// up -- deleting the tracking ref there would throw away the only thing
  /// telling them the branch used to be on the remote.
  ///
  /// Counterparts are resolved with [RemoteBranchIndex], the same rule the
  /// sidebar draws from, so a row marked gone-and-still-yours and a ref left
  /// unpruned cannot disagree.
  ///
  /// Must be called *after* the state is updated: the refs it does not prune
  /// stay in `gonePendingByRemote`, and the ones it does are removed from
  /// there by the prune's own success path.
  void _autoPruneUnclaimedRefs(RemotePrunePreview preview) {
    if (preview.refs.isEmpty) {
      // Not a no-op, and it used to be one. An empty preview says nothing on
      // this remote is gone, so any deferral recorded for it is stale and must
      // be dropped -- otherwise a ref that came back and later went away again
      // arrives as a deferral `DeferredPruneNotifier` still remembers having
      // tried. While the table was this class's own field, dropping it fell out
      // of the sweep's own 「still in `gonePendingByRemote`」 condition, which
      // *removed* the entry; the notifier can only skip, so the clearing has to
      // happen here (`DeferredPruneNotifier`'s doc).
      state = state.withGoneRefsDeferredFor(preview.remote, const <String>{});
      return;
    }
    final Set<String> claimed = claimedRemoteCounterparts(state.refs);

    final List<String> unclaimed = <String>[];
    final Set<String> deferred = <String>{};
    for (final RemotePrunePreviewEntry entry in preview.refs) {
      if (claimed.contains(entry.fullRefName)) {
        deferred.add(entry.fullRefName);
      } else {
        unclaimed.add(entry.fullRefName);
      }
    }

    // The claimed half is published rather than forgotten. Wholesale for this
    // remote, the empty case included: this preview's answer supersedes the
    // previous one's, so a ref it no longer defers must stop being deferred.
    // What comes due, and when, is `DeferredPruneNotifier`'s
    // (`DeferredPruneNotifier`'s doc).
    state = state.withGoneRefsDeferredFor(preview.remote, deferred);

    if (unclaimed.isEmpty) return;
    // Full names in, short names out: pruneRemote normalises at the wire.
    pruneRemote(preview.remote, unclaimed, automatic: true);
  }

  /// Consumes the `kind` stamp on a working-copy completion outcome.
  ///
  /// Separate from [_handleOperationOutcome] because the two ride different
  /// capi events (GBM_EVENT_WORKING_COPY_OPERATION_FINISHED vs
  /// GBM_EVENT_OPERATION_FINISHED) even though one `OperationRunner` queue
  /// feeds both -- popping a queue from the wrong handler would double-pop.
  void _handleWorkingCopyOutcomeKind(Map<String, dynamic> payload) {
    final PendingOperationKind? kind = PendingOperationKind.fromWireName(
      payload['kind'] as String? ?? '',
    );
    if (kind != PendingOperationKind.fetch) return;

    // Popped whether or not the fetch succeeded: the queue tracks
    // submissions, so skipping it on failure would hand this request's
    // outcome to the next fetch.
    final PendingFetchRequest? request = _pending.takeFetch();
    if (request == null) return;
    final Object? error = payload['error'];
    _fetchFinished.add((
      background: request.background,
      succeeded: payload['succeeded'] == true,
      errorCodeName: error is Map<String, dynamic>
          ? error['codeName'] as String?
          : null,
    ));
    if (payload['succeeded'] != true) return;
    // A background fetch that moved nothing cannot have made a ref gone, and
    // each preview below is a network round trip per remote, every interval.
    if (request.background && payload['refsMoved'] == false) return;

    // Spec page 02 is explicit that a fetch must not silently remove a
    // remote-tracking ref, so this asks `git remote prune --dry-run` what a
    // real prune *would* remove and marks those rows instead. Two costs,
    // recorded rather than hidden: the dry run contacts the remote (one
    // round trip per remote, 30s timeout each), and
    // `Session::requestRemotePrunePreview` posts with `postFront`, so these
    // jump ahead of queued viewport reads on the shared read pool. Both are
    // acceptable for something the user triggered by pressing Fetch.
    for (final String remote in remotesToPreviewAfterFetch(
      request.remoteName,
      state.refs,
    )) {
      _autoPrunePreviewsInFlight[remote] =
          (_autoPrunePreviewsInFlight[remote] ?? 0) + 1;
      requestRemotePrunePreview(remote);
    }
  }

  /// Test-only: records a pending fetch request without going through
  /// [fetchRemote], which `FakeRepoSessionController` overrides to log the
  /// call instead of reaching this class's implementation. Same reason
  /// [debugRecordCheckout] exists.
  @visibleForTesting
  void debugRecordFetch({String remoteName = '', bool background = false}) =>
      _pending.recordFetch(
        PendingFetchRequest(remoteName: remoteName, background: background),
      );

  /// Test-only: records a pending prune-remote request without going through
  /// [pruneRemote], for the same reason [debugRecordFetch] exists.
  @visibleForTesting
  void debugRecordPruneRemote({
    required String remoteName,
    required List<String> refs,
    bool automatic = false,
  }) => _pending.recordPruneRemote(
    PendingPruneRemoteRequest(
      remoteName: remoteName,
      refs: refs,
      automatic: automatic,
    ),
  );

  /// Test-only entry point to [_onEvent], so a reducer-level test can feed a
  /// real native event payload without an open session. Takes the event in
  /// its wire form (raw JSON bytes) deliberately -- a hook that accepted an
  /// already-decoded map would skip [decodeEventPayload] and could not
  /// catch a payload-shape mismatch, which is most of what such a test is
  /// for.
  @visibleForTesting
  void debugHandleEvent(GbmEvent event) => _onEvent(event);

  /// Test-only entry point to [_handleOperationOutcome], for a reducer-level
  /// regression test that can't drive the real GBM_EVENT_OPERATION_FINISHED
  /// path (no native session in a widget/unit test). See
  /// [debugRecordCheckout]/[debugRecordDeleteBranch] for arranging the
  /// pending-request precondition this depends on.
  @visibleForTesting
  void debugHandleOperationOutcome(Map<String, dynamic> payload) =>
      _handleOperationOutcome(payload);

  /// Test-only: records a pending checkout request without going through
  /// [checkout] itself. Needed because `FakeRepoSessionController`
  /// (test/support/fake_repo_session.dart) overrides [checkout] to log the
  /// call instead of reaching this class's implementation, so a test can't
  /// arrange "a checkout is in flight" by calling the fake's [checkout].
  @visibleForTesting
  void debugRecordCheckout({
    required String target,
    bool detach = false,
    bool createBranch = false,
    String newBranchName = '',
  }) => _pending.recordCheckout(
    PendingCheckoutRequest(
      target: target,
      detach: detach,
      createBranch: createBranch,
      newBranchName: newBranchName,
    ),
  );

  /// Test-only counterpart to [debugRecordCheckout], for deleteBranch.
  @visibleForTesting
  void debugRecordDeleteBranch({
    required List<String> names,
    bool isRemote = false,
    String remoteName = '',
    List<RemoteBranchDeletion> thenDeleteRemote =
        const <RemoteBranchDeletion>[],
  }) => _pending.recordDeleteBranch(
    PendingDeleteBranchRequest(
      entries: <DeleteBranchEntry>[
        for (final String name in names) DeleteBranchEntry.plain(name),
      ],
      isRemote: isRemote,
      remoteName: remoteName,
      thenDeleteRemote: thenDeleteRemote,
    ),
  );

  /// Synchronously re-reads the undo journal cache -- unlike the other
  /// `_read*` helpers this has no dedicated event; Session refreshes its
  /// cache as part of every operation's completion callback (see
  /// Session::refreshUndoJournalCache()'s doc comment), so this is called
  /// right after GBM_EVENT_OPERATION_FINISHED / GBM_EVENT_WORKING_COPY_OPERATION_FINISHED.
  void _readUndoJournal() {
    // The `_session == nullptr` guard every other `_read*` carries, and
    // which this one was missing. Unreachable in production (events only
    // arrive on an open session), but it is the guard the fake session seam
    // relies on: FakeGbmBindings throws via noSuchMethod on anything it
    // does not implement, so without this any reducer test driving a real
    // event through _onEvent dies here rather than on its own assertion.
    if (_session == nullptr) return;
    if (_bindings.undoJournalJson(_session) == 0) {
      final String json = readLastResultJson(_bindings);
      if (json.isNotEmpty) {
        state = state.copyWith(
          undoJournal: UndoEntry.listFromJson(
            jsonDecode(json) as List<dynamic>,
          ),
        );
      }
    }
  }

  GitError? _decodeLastError() {
    final String json = readLastResultJson(_bindings);
    return json.isEmpty
        ? null
        : GitError.fromJson(jsonDecode(json) as Map<String, dynamic>);
  }

  /// Everything about this repository that can move behind the app's back,
  /// re-read in one call. The single source of truth for "refresh the git
  /// status": both the focus-regain sweep and View -> Refresh call this, so
  /// neither maintains its own list of what that means.
  ///
  /// Membership is a rule, not a hand-picked list: **every zero-argument
  /// `refresh*` on this controller**, ~~full stop~~ except those whose state
  /// has a reader that already reads it at its own moment and nothing else
  /// on screen -- [refreshLocalIdentity] and [refreshEffectiveIdentity] are
  /// read once in [_open] (the commit graph's "my commits" email) and again
  /// when Repository Settings opens; identity moves only when someone edits
  /// git config, which a focus regain does not imply. [refreshLfs],
  /// [refreshSubmodules] and [refreshBisectStatus] each feed exactly one
  /// panel, which reads on mount and re-reads on every new sweep while it is
  /// open (`listenToRefreshSweep`), so an alt-tab with none of them on
  /// screen runs no `git lfs`, `git submodule` or `git bisect`. That makes "does the
  /// new one belong here" a question with an answer rather than something
  /// rediscovered by the next audit. The `request*` methods are all excluded because they
  /// are keyed to a user selection (a path, an oid, a ref, a stash index)
  /// that need not exist when the window comes back; the three with no
  /// required argument are excluded for their own reasons --
  /// [requestReflog] is fetched per tab by the panel itself,
  /// [requestCleanPreview] walks the entire work tree to feed one dialog,
  /// and [requestOriginalOperationMessage] only means anything mid-conflict.
  ///
  /// **Every one of these is a local read.** The one refresh-shaped call
  /// that reaches the network -- [requestRemotePrunePreview], which backs
  /// gone-marking -- is deliberately not here.
  ///
  /// No git-level judgement is made here either, such as "does this
  /// repository have submodules". Any such predicate is a guess at what git
  /// would have answered, and a guess in Dart is the same mistake as a guess
  /// in core. `git submodule status` costs ~79ms even with zero submodules
  /// (git-submodule is a POSIX shell script, so it is fork + shell startup,
  /// not repository size) -- ~~but it runs on the shared read pool with
  /// nothing on screen waiting for it, so it runs unconditionally like the
  /// rest~~. It is out of the sweep now, but because its panel is its only
  /// reader, not because of that cost and not by guessing whether the
  /// repository has submodules. Measurements are in docs/ledger.md.
  void refreshRepoStatus() {
    // A fresh sweep starts a fresh timing record -- see [RefreshTimings]'s
    // own doc comment for why the later stamps are "first one wins": without
    // this reset, a stamp from the *previous* sweep would still be sitting
    // there and `stamp*IfAbsent` would refuse to overwrite it with this
    // sweep's real timing.
    state = state.copyWith(
      refreshTimings: RefreshTimings(focusAt: DateTime.now()),
    );
    _commitFileCountsFailed.clear();
    // 「不自動重讀，F5／回到視窗時清掉再問（建議）」: clear what failed or
    // was missing and ask for exactly that again, here -- most readers ask
    // only on a user action, and would otherwise sit at pending for good.
    // What is still in flight is asked for too (「F5 也重問在讀的（建議）」):
    // a reply that cannot be decoded names no oid, so nothing else would
    // ever take its oids out of flight. One still on its way is merely sent
    // twice; the second reply merges like the first.
    final List<String> retry = <String>{
      ...state.commitMetaNotFound,
      ...state.commitMetaErrors.keys,
      ...state.commitMetaInFlight,
    }.toList(growable: false);
    if (retry.isNotEmpty) {
      state = state.copyWith(
        commitMetaNotFound: const <String>{},
        commitMetaErrors: const <String, GitError>{},
      );
      requestCommitMeta(retry);
    }
    // The two synchronous ones go first: they publish through copyWith
    // rather than waiting on an event, so the conflict badge corrects on
    // this very frame instead of after ten git subprocesses return.
    refreshRepoState();
    refreshHasCommitGraph();
    refreshHistory();
    refreshWorkingCopy();
    if (!refreshFlags.tieredRefresh) {
      // Off reproduces exactly what shipped before tiering: ~~all twelve~~
      // the whole sweep,
      // inline, in the same order they always ran in. No timer, no
      // [RefreshTimings.backgroundDoneAt] stamp -- that field stays null,
      // which is the pre-tiering behaviour this flag exists to restore.
      _callTier2Members();
      return;
    }
    // Tier 2 does not run here. It waits for
    // GBM_EVENT_WORKING_COPY_STATUS_UPDATED (consumed in
    // [publishWorkingCopyStatus], one microtask/Timer.zero after it lands --
    // see that method's own doc comment for why), with this fallback as the
    // safety net for the path that never fires that event: a failed status
    // read reports GBM_EVENT_ERROR_OCCURRED instead
    // (the "every terminal path" lesson of Session::dispatchRefresh(), one
    // layer up).
    _tier2DispatchedThisSweep = false;
    _armTier2Fallback();
  }

  /// Arms (or re-arms) the tier-2 fallback timer -- cancels whatever timer
  /// is currently pending for this sweep and replaces it with a fresh
  /// [kDeferredRefreshFallback]-long one. Repeated F5 before the status
  /// reply lands therefore keeps re-cancelling and re-arming this same
  /// single timer rather than queuing a second one, which is what keeps
  /// three rapid sweeps down to one eventual tier-2 dispatch.
  void _armTier2Fallback() {
    _tier2Timer?.cancel();
    _tier2Timer = Timer(kDeferredRefreshFallback, _dispatchTier2Members);
  }

  /// The ~~eight~~ tier-2 refreshes, in the same relative order they always ran
  /// in before tiering. Bare list with no stamping or dispatch bookkeeping
  /// of its own -- both the untiered fallback in [refreshRepoStatus] and the
  /// real tiered path in [_dispatchTier2Members] call this, so there is one
  /// place that names ~~the eight~~ them rather than two lists that can drift apart.
  void _callTier2Members() {
    refreshStashes();
    refreshWorktrees();
    refreshRemotes();
  }

  /// Actually dispatches tier 2 for the sweep in flight, from whichever
  /// timer got there first -- the fast one armed by
  /// [publishWorkingCopyStatus], or, on a very slow repository, the
  /// fallback armed by [refreshRepoStatus] itself. No early-return guard of
  /// its own: [_tier2Timer] is a single field and every arming site cancels
  /// it before replacing it ([_armTier2Fallback], and
  /// [publishWorkingCopyStatus]'s own arming), so there is structurally
  /// never more than one live timer aimed at this method for a given sweep
  /// -- a guard here would be defensive code with no reachable path to
  /// exercise it, which is what an earlier draft of this method had before
  /// its own test proved unable to tell it apart from removing it.
  /// [_tier2DispatchedThisSweep] does the real work of preventing a second
  /// dispatch: it is what [publishWorkingCopyStatus] itself checks before
  /// arming again, so a late status reply arriving after the fallback
  /// already fired finds that check `true` and arms nothing at all.
  ///
  /// Stamps [RefreshTimings.backgroundDoneAt] at *dispatch*, not at
  /// completion of the ~~eight~~ replies it triggers -- a true per-member
  /// completion signal would need a generation-scoped counter distinguishing
  /// this sweep's own ~~eight~~ replies from an unrelated manual refresh (e.g.
  /// `Tools -> Worktrees` while a sweep is also in flight) landing on the
  /// same session, which is out of this round's scope. So the stamp answers
  /// "tier 2 has been asked for", not "tier 2's data has all arrived".
  void _dispatchTier2Members() {
    _tier2DispatchedThisSweep = true;
    _tier2Timer = null;
    _callTier2Members();
    state = state.copyWith(
      refreshTimings: state.refreshTimings.stampBackgroundDoneIfAbsent(
        DateTime.now(),
      ),
    );
  }

  /// Re-reads which multi-step git operation, if any, is part-way through.
  ///
  /// **Synchronous, unlike almost every other `refresh*` here**: the others
  /// post to a background pool and fill [state] in later from a GBM event,
  /// while gbm_repo_state_json() populates the staging buffer on this thread
  /// and this method publishes immediately. It can afford to be: the C++
  /// side is `RepoState::read(paths_)`, which stats a handful of paths
  /// inside .git/ and spawns no subprocess, and it recomputes on every call
  /// rather than caching.
  ///
  /// Worth having as a public entry point because [RepoSessionState.repoState]
  /// is the half of [RepoSessionState.conflictActive] that
  /// [refreshWorkingCopy] does not cover -- a rebase begun, continued or
  /// aborted from a terminal changes .git/ and emits no GBM event at all.
  void refreshRepoState() {
    if (_session == nullptr) return;
    _readRepoState();
  }

  /// Requests a refs + history refresh -- see gbm_history_refresh()'s doc
  /// comment in gbm_capi.h. Async: [state] updates as GBM_EVENT_* events
  /// arrive through [_onEvent].
  ///
  /// Returns core's number for this request, 0 when no session is open (nothing
  /// was sent): refs read for it are the first publish whose
  /// [RepoSessionState.refsCoverRequest] reaches it.
  int refreshHistory() {
    if (_session == nullptr) return 0;
    state = state.copyWith(isRefreshing: true, clearError: true);
    return _bindings.historyRefresh(_session);
  }

  /// Narrows every subsequent history walk. See gbm_history_set_filter()'s
  /// doc comment in gbm_capi.h -- notably that `includeRefs` are *full* ref
  /// names, that the filter is session state so an operation-driven refresh
  /// keeps it, and that an empty list clears it.
  ///
  /// Triggers a walk on its own, so callers must not follow it with
  /// [refreshHistory].
  void setHistoryFilter({
    required List<String> includeRefs,
    bool firstParentOnly = false,
    bool noMerges = false,
  }) {
    if (_session == nullptr) return;
    state = state.copyWith(isRefreshing: true, clearError: true);
    if (includeRefs.isEmpty) {
      // _withNativeStringArray on an empty list would still allocate; the
      // capi reads nothing when the count is 0, so pass a null array.
      _bindings.historySetFilter(
        _session,
        nullptr,
        0,
        firstParentOnly ? 1 : 0,
        noMerges ? 1 : 0,
      );
      return;
    }
    _withNativeStringArray(
      includeRefs,
      (array, count) => _bindings.historySetFilter(
        _session,
        array,
        count,
        firstParentOnly ? 1 : 0,
        noMerges ? 1 : 0,
      ),
    );
  }

  /// `git switch`/`git checkout`. See gbm_branch_checkout()'s doc comment in
  /// gbm_capi.h for the target/createBranch/newBranchName relationship. A
  /// checkout refused because the work tree is dirty is not itself an
  /// error: it reports `succeeded: false` with recovery
  /// [OperationChoice]s (e.g. stash-and-retry) in
  /// [RepoSessionState.checkoutChoices] instead -- see
  /// [retryCheckoutWithChoice] for how a chosen one resubmits this same
  /// call with `stashFirst`/`force` set.
  void checkout({
    required String target,
    bool detach = false,
    bool createBranch = false,
    String newBranchName = '',
    bool force = false,
    bool stashFirst = false,
    bool recurseSubmodules = false,
  }) {
    if (_session == nullptr) return;
    _pending.recordCheckout(
      PendingCheckoutRequest(
        target: target,
        detach: detach,
        createBranch: createBranch,
        newBranchName: newBranchName,
      ),
    );
    final Pointer<Utf8> targetPtr = target.toNativeUtf8();
    final Pointer<Utf8> newBranchPtr = newBranchName.toNativeUtf8();
    try {
      final int queued = _bindings.branchCheckout(
        _session,
        targetPtr,
        detach ? 1 : 0,
        createBranch ? 1 : 0,
        newBranchPtr,
        force ? 1 : 0,
        stashFirst ? 1 : 0,
        recurseSubmodules ? 1 : 0,
      );
      // 0: nothing was queued and no outcome will come. The native error
      // channel has already put the exception in the Log.
      if (queued == 0) _pending.dropLastCheckout();
    } finally {
      malloc.free(targetPtr);
      malloc.free(newBranchPtr);
    }
  }

  /// Best-effort: see `gbm_operation_remove_stale_index_lock()`'s doc
  /// comment in gbm_capi.h. The bool it returns is deliberately not
  /// surfaced to either caller below -- both always resubmit the original
  /// request afterwards regardless of what this returned, and let that
  /// resubmission's own `preflight()` re-arbitrate against whatever is on
  /// disk right now: gone -> proceeds; still fresh -> refuses again with a
  /// freshly re-offered (and now accurate) choice set. One path, correct
  /// either way, rather than a second "keep the stale choices around and
  /// hope" branch that duplicates what preflight() already does for free.
  void _removeStaleIndexLock() {
    if (_session == nullptr) return;
    _bindings.removeStaleIndexLock(_session);
  }

  /// A user's Cancel of the queued operation [queuedOperationId] names (an
  /// [OperationRecord.queuedOperationId]). Core decides per capi unit --
  /// 使用者裁定 2026-10-15, see gbm_cancel_operation()'s doc comment -- and
  /// its answer comes back unchanged: 1 cancelled, 0 not found, -1 refused.
  /// A refusal also arrives as GBM_EVENT_ERROR_OCCURRED (NotCancellable),
  /// which is how the user hears about it.
  ///
  /// 0 is never sent: to the capi it means "every operation in the session",
  /// the session-close path, and a record with no queued id names nothing.
  ///
  /// A refused Cancel of an auto fetch is the exception: 使用者裁定
  /// 2026-10-24 「拒絕訊息只進 log」, so [_autoFetchCancelRefusals] marks the
  /// NotCancellable that follows for the log alone. Counted here, where the
  /// refused unit is known, because the error carries no argv.
  int cancelOperation(int queuedOperationId) {
    if (_session == nullptr || queuedOperationId == 0) return 0;
    final int answer = _bindings.cancelOperation(_session, queuedOperationId);
    if (answer == -1 && _isRunningAutoFetch(queuedOperationId)) {
      _autoFetchCancelRefusals++;
    }
    return answer;
  }

  /// Refused Cancels of an auto fetch whose NotCancellable has not arrived
  /// yet. The event is emitted inside gbm_cancel_operation but delivered
  /// through the event port, so it always lands after the count goes up.
  int _autoFetchCancelRefusals = 0;

  bool _isRunningAutoFetch(int queuedOperationId) => state.operationLog.any(
    (GbmLogEntry e) =>
        e is OperationRecord &&
        e.running &&
        e.queuedOperationId == queuedOperationId &&
        e.isAutoFetch,
  );

  /// Resubmits the checkout request that produced the current
  /// [RepoSessionState.checkoutChoices] with the flag [kind] implies
  /// (stash-and-retry -> `stashFirst`, force-discard -> `force`; retry and
  /// remove-lock both resubmit unmodified, the latter after attempting
  /// [_removeStaleIndexLock] first); `abort` just dismisses the choices --
  /// it means "cancel, stay put" on every path that produces it here (a
  /// dirty-tree refusal's own Abort, or preflight's benign "don't retry"),
  /// never "abort the in-progress sequencer operation" itself, which stays
  /// the conflict banner's job ([ACT-availability]'s "the banner's
  /// Abort/Skip/Continue/Resolve… stay the only way forward"). A no-op if
  /// no failed checkout is on record -- see [_lastFailedCheckoutRequest].
  void retryCheckoutWithChoice(OperationChoiceKind kind) {
    final PendingCheckoutRequest? request = _lastFailedCheckoutRequest;
    _lastFailedCheckoutRequest = null;
    state = state.copyWith(checkoutChoices: const <OperationChoice>[]);
    if (request == null) return;
    switch (kind) {
      case OperationChoiceKind.stashAndRetry:
        checkout(
          target: request.target,
          detach: request.detach,
          createBranch: request.createBranch,
          newBranchName: request.newBranchName,
          stashFirst: true,
        );
      case OperationChoiceKind.forceDiscard:
        checkout(
          target: request.target,
          detach: request.detach,
          createBranch: request.createBranch,
          newBranchName: request.newBranchName,
          force: true,
        );
      case OperationChoiceKind.retry:
        checkout(
          target: request.target,
          detach: request.detach,
          createBranch: request.createBranch,
          newBranchName: request.newBranchName,
        );
      case OperationChoiceKind.removeLock:
        _removeStaleIndexLock();
        checkout(
          target: request.target,
          detach: request.detach,
          createBranch: request.createBranch,
          newBranchName: request.newBranchName,
        );
      case OperationChoiceKind.abort:
        break;
    }
  }

  /// Dismisses [RepoSessionState.checkoutChoices] without retrying --
  /// the explicit Cancel action.
  void dismissCheckoutChoices() {
    _lastFailedCheckoutRequest = null;
    state = state.copyWith(checkoutChoices: const <OperationChoice>[]);
  }

  /// `git branch <name> [<startPoint>] --no-track`, optionally checking it
  /// out. Never sets an upstream: that is [pushChanges] with `setUpstream`.
  /// `startPoint` empty means HEAD. Async: a failure surfaces through
  /// [RepoSessionState.lastError], and on success this refreshes refs (and
  /// history, if [checkoutAfter] moved HEAD).
  void createBranch({
    required String name,
    String startPoint = '',
    bool checkoutAfter = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> namePtr = name.toNativeUtf8();
    final Pointer<Utf8> startPointPtr = startPoint.toNativeUtf8();
    try {
      _bindings.branchCreate(
        _session,
        namePtr,
        startPointPtr,
        checkoutAfter ? 1 : 0,
      );
    } finally {
      malloc.free(namePtr);
      malloc.free(startPointPtr);
    }
  }

  /// `git branch -m <from> <to>` (`-M` when [force]). Async, refreshes refs
  /// on success.
  ///
  /// [renameRemote] carries the rename through to [remoteName] afterwards
  /// (`push --set-upstream` then `push --delete`); leaving it false unsets
  /// the branch's upstream instead, because `git branch -m` keeps the
  /// tracking config and would otherwise leave the renamed branch pointing
  /// at the old remote branch. Either way the remote work happens in core
  /// as one operation, not as a chain of calls from here -- see
  /// `gbm_branch_rename`'s doc comment.
  void renameBranch({
    required String from,
    required String to,
    bool force = false,
    bool renameRemote = false,
    String remoteName = '',
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> fromPtr = from.toNativeUtf8();
    final Pointer<Utf8> toPtr = to.toNativeUtf8();
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    try {
      _bindings.branchRename(
        _session,
        fromPtr,
        toPtr,
        force ? 1 : 0,
        renameRemote ? 1 : 0,
        remotePtr,
      );
    } finally {
      malloc.free(fromPtr);
      malloc.free(toPtr);
      malloc.free(remotePtr);
    }
  }

  /// `git branch -d`/`-D` over [entries] (one operation however many --
  /// a multi-select delete is one operation, not N), or `git push --delete`
  /// against `remoteName` when [isRemote]. A [DeleteBranchEntry.forced]
  /// entry deletes even when not fully merged, and only while the branch
  /// still points at its `expectedTipOid` (a [probeBranchDeletion] reply's
  /// tip); core refuses a moved branch with `StaleBranchTip`. Async,
  /// refreshes refs on success; when Git refuses because a branch is not
  /// fully merged, the friendly summary core already computes (see
  /// BranchOps.cpp's `refineSummaryFromRemoteRefs`) lands in
  /// [RepoSessionState.lastError] and a "Force delete" choice lands in
  /// [RepoSessionState.deleteBranchChoices] -- see
  /// [retryDeleteBranchWithChoice].
  ///
  /// [thenDeleteRemote] is sent only after this local delete succeeds --
  /// immediately, or after a [retryDeleteBranchWithChoice] that does.
  void deleteBranch({
    required List<DeleteBranchEntry> entries,
    bool isRemote = false,
    String remoteName = '',
    List<RemoteBranchDeletion> thenDeleteRemote =
        const <RemoteBranchDeletion>[],
  }) {
    if (_session == nullptr || entries.isEmpty) return;
    _pending.recordDeleteBranch(
      PendingDeleteBranchRequest(
        entries: List<DeleteBranchEntry>.unmodifiable(entries),
        isRemote: isRemote,
        remoteName: remoteName,
        thenDeleteRemote: List<RemoteBranchDeletion>.unmodifiable(
          thenDeleteRemote,
        ),
      ),
    );
    final Pointer<Utf8> remoteNamePtr = remoteName.toNativeUtf8();
    final Pointer<Int32> forces = malloc<Int32>(entries.length);
    try {
      for (int i = 0; i < entries.length; i++) {
        forces[i] = entries[i].force ? 1 : 0;
      }
      final int queued = _withNativeStringArray(
        <String>[for (final DeleteBranchEntry e in entries) e.name],
        (names, count) => _withNativeStringArray(
          <String>[for (final DeleteBranchEntry e in entries) e.expectedTipOid],
          (tips, _) => _bindings.branchDelete(
            _session,
            names,
            count,
            forces,
            tips,
            isRemote ? 1 : 0,
            remoteNamePtr,
          ),
        ),
      );
      // Same as checkout().
      if (queued == 0) _pending.dropLastDeleteBranch();
    } finally {
      malloc.free(forces);
      malloc.free(remoteNamePtr);
    }
  }

  /// What deleting each local branch in [names] would lose against its own
  /// upstream, read before the user confirms (`gbm_request_branch_deletion_probe`).
  /// Completes when the matching `GBM_EVENT_BRANCH_DELETION_PROBE_READY`
  /// arrives; a failed read completes with [BranchDeletionProbeReply.error]
  /// set, never by throwing.
  Future<BranchDeletionProbeReply> probeBranchDeletion(List<String> names) {
    if (_session == nullptr || names.isEmpty) {
      return Future<BranchDeletionProbeReply>.value(
        const BranchDeletionProbeReply(probes: <BranchDeletionProbe>[]),
      );
    }
    final int requestId = ++_lastBranchDeletionProbeId;
    final Completer<BranchDeletionProbeReply> reply =
        Completer<BranchDeletionProbeReply>();
    _branchDeletionProbes[requestId] = reply;
    _withNativeStringArray(
      names,
      (array, count) => _bindings.requestBranchDeletionProbe(
        _session,
        requestId,
        array,
        count,
      ),
    );
    return reply.future;
  }

  int _lastBranchDeletionProbeId = 0;
  final Map<int, Completer<BranchDeletionProbeReply>> _branchDeletionProbes =
      <int, Completer<BranchDeletionProbeReply>>{};

  /// Resubmits the deleteBranch request that produced the current
  /// [RepoSessionState.deleteBranchChoices] with `force` set when [kind] is
  /// [OperationChoiceKind.forceDiscard]; retry and remove-lock both
  /// resubmit unmodified (the latter after attempting
  /// [_removeStaleIndexLock] first -- see [retryCheckoutWithChoice]'s doc
  /// comment for why neither branches on the removal's own result); any
  /// other kind just dismisses the choices. A no-op if no failed delete is
  /// on record -- see [_lastFailedDeleteBranchRequest].
  void retryDeleteBranchWithChoice(OperationChoiceKind kind) {
    final PendingDeleteBranchRequest? request = _lastFailedDeleteBranchRequest;
    final Future<BranchDeletionProbeReply>? probe =
        _lastFailedDeleteBranchProbe;
    _lastFailedDeleteBranchRequest = null;
    _lastFailedDeleteBranchProbe = null;
    state = state.copyWith(
      deleteBranchChoices: const <OperationChoice>[],
      clearDeleteBranchRecoveryProbe: true,
    );
    if (request == null) return;
    switch (kind) {
      case OperationChoiceKind.forceDiscard:
        unawaited(_forceDeleteAfterProbe(request, probe));
      case OperationChoiceKind.retry:
        deleteBranch(
          entries: request.entries,
          isRemote: request.isRemote,
          remoteName: request.remoteName,
          thenDeleteRemote: request.thenDeleteRemote,
        );
      case OperationChoiceKind.removeLock:
        _removeStaleIndexLock();
        deleteBranch(
          entries: request.entries,
          isRemote: request.isRemote,
          remoteName: request.remoteName,
          thenDeleteRemote: request.thenDeleteRemote,
        );
      case OperationChoiceKind.stashAndRetry:
      case OperationChoiceKind.abort:
        break;
    }
  }

  /// "Delete anyway": a `-D` needs a tip, and the refused request may not
  /// carry one (a plain `-d` never does). The tip is [probe], the read taken
  /// when the refusal arrived -- the one the recovery dialog shows -- so a
  /// branch moved since is refused by core (`StaleBranchTip`) rather than
  /// deleted past a stale count. A name the first pass already deleted
  /// comes back [ProbeNotFound] and is dropped; a failed read deletes
  /// nothing.
  Future<void> _forceDeleteAfterProbe(
    PendingDeleteBranchRequest request,
    Future<BranchDeletionProbeReply>? probe,
  ) async {
    // A remote delete has no local tip to check and no unmerged refusal to
    // force past; core never offers this choice for one.
    if (request.isRemote) return;
    final BranchDeletionProbeReply reply =
        await (probe ?? probeBranchDeletion(request.names));
    final GitError? error = reply.error;
    if (error != null) {
      state = state.copyWith(lastError: error);
      return;
    }
    final List<DeleteBranchEntry> entries = <DeleteBranchEntry>[
      for (final BranchDeletionProbe probe in reply.probes)
        if (probe
            case ProbeNoReference(:final String tipOid) ||
                ProbeCounted(:final String tipOid))
          DeleteBranchEntry.forced(probe.name, expectedTipOid: tipOid),
    ];
    // Every name already gone: the local side is done, so the remote half
    // the user confirmed goes out now, as it would after a local success.
    if (entries.isEmpty) {
      for (final RemoteBranchDeletion remote in request.thenDeleteRemote) {
        deleteBranch(
          entries: <DeleteBranchEntry>[
            for (final String name in remote.names)
              DeleteBranchEntry.plain(name),
          ],
          isRemote: true,
          remoteName: remote.remoteName,
        );
      }
      return;
    }
    deleteBranch(
      entries: entries,
      isRemote: request.isRemote,
      remoteName: request.remoteName,
      thenDeleteRemote: request.thenDeleteRemote,
    );
  }

  /// Dismisses [RepoSessionState.deleteBranchChoices] without retrying --
  /// the explicit Cancel action.
  void dismissDeleteBranchChoices() {
    _lastFailedDeleteBranchRequest = null;
    _lastFailedDeleteBranchProbe = null;
    state = state.copyWith(
      deleteBranchChoices: const <OperationChoice>[],
      clearDeleteBranchRecoveryProbe: true,
    );
  }

  /// Publishes [read] for the recovery dialog -- unless a retry, a Cancel or
  /// a newer refusal has replaced it by the time it lands.
  Future<void> _publishRecoveryProbe(
    Future<BranchDeletionProbeReply> read,
  ) async {
    final BranchDeletionProbeReply reply = await read;
    if (!mounted || !identical(_lastFailedDeleteBranchProbe, read)) return;
    state = state.copyWith(deleteBranchRecoveryProbe: reply);
  }

  /// `git reset --soft|--mixed|--hard <target>`. `target` empty means HEAD.
  /// See gbm_reset_to()'s doc comment in gbm_capi.h: on success also
  /// refreshes history and the working copy.
  void resetTo(String target, ResetMode mode) {
    if (_session == nullptr) return;
    final Pointer<Utf8> targetPtr = target.toNativeUtf8();
    try {
      _bindings.resetTo(_session, targetPtr, mode.index);
    } finally {
      malloc.free(targetPtr);
    }
  }

  /// `git merge`. See gbm_merge_branch()'s doc comment in gbm_capi.h: a
  /// conflicting merge is reported through [state].lastError like any other
  /// outcome (error.code == conflict), not thrown -- the working copy is
  /// always refreshed so conflicted paths show up, history only on success.
  void mergeBranch(
    String target,
    MergeMode mode, {
    String message = '',
    bool stashFirst = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> targetPtr = target.toNativeUtf8();
    final Pointer<Utf8> messagePtr = message.toNativeUtf8();
    try {
      _bindings.mergeBranch(
        _session,
        targetPtr,
        mode.index,
        messagePtr,
        stashFirst ? 1 : 0,
      );
    } finally {
      malloc.free(targetPtr);
      malloc.free(messagePtr);
    }
  }

  /// `git merge --abort`.
  void mergeAbort() {
    if (_session == nullptr) return;
    _bindings.mergeAbort(_session);
  }

  /// `git cherry-pick`. `commitHexes` is oldest-first, the order commits are
  /// applied in. See gbm_cherry_pick()'s doc comment in gbm_capi.h: stops at
  /// the first conflict, leaving the rest queued for [cherryPickContinue]/
  /// [cherryPickSkip]/[cherryPickAbort].
  void cherryPick(
    List<String> commitHexes, {
    int mainline = 0,
    bool noCommit = false,
    bool stashFirst = false,
  }) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      commitHexes,
      (array, count) => _bindings.cherryPick(
        _session,
        array,
        count,
        mainline,
        noCommit ? 1 : 0,
        stashFirst ? 1 : 0,
        cherryPickRecordsOrigin ? 1 : 0,
      ),
    );
  }

  void cherryPickContinue() {
    if (_session == nullptr) return;
    _bindings.cherryPickContinue(_session);
  }

  /// Same as [cherryPickContinue], except `message` overwrites MERGE_MSG
  /// first -- see gbm_cherry_pick_continue_with_message()'s doc comment in
  /// gbm_capi.h. `message` typically comes from the conflict resolve
  /// window's MSGS-table step, pre-filled from
  /// [requestOriginalOperationMessage]'s reply and edited by the user.
  void cherryPickContinueWithMessage(String message) {
    if (_session == nullptr) return;
    final Pointer<Utf8> messagePtr = message.toNativeUtf8();
    try {
      _bindings.cherryPickContinueWithMessage(_session, messagePtr);
    } finally {
      malloc.free(messagePtr);
    }
  }

  /// Async: fires GBM_EVENT_ORIGINAL_OPERATION_MESSAGE_READY into
  /// [RepoSessionState.originalOperationMessage]. Nulls that field first so
  /// a still-in-flight request can't be mistaken for a stale previous
  /// reply -- see the field's doc comment.
  void requestOriginalOperationMessage() {
    if (_session == nullptr) return;
    state = state.copyWith(clearOriginalOperationMessage: true);
    _bindings.requestOriginalOperationMessage(_session);
  }

  /// Async: fires GBM_EVENT_PREPARED_MESSAGE_READY into
  /// [RepoSessionState.preparedMessage], which this nulls first so a request
  /// in flight cannot be mistaken for the previous reply.
  void requestPreparedMessage() {
    if (_session == nullptr) return;
    state = state.copyWith(clearPreparedMessage: true);
    _bindings.requestPreparedMessage(_session);
  }

  /// The source of the latest [requestSquashMessage]. Replies are posted to
  /// the front of a multi-worker pool, so two quick picks can answer out of
  /// order; a reply for any other source is an earlier pick answering late.
  String? _awaitedSquashSource;

  /// Records which source the next squash reply must be for, and clears the
  /// previous reply. Shared with the test fake, whose request never reaches
  /// FFI but whose replies go through the same [publishSquashMessagePreview].
  @protected
  void noteSquashMessageRequested(String source) {
    _awaitedSquashSource = source;
    state = state.copyWith(clearSquashMessagePreview: true);
  }

  /// Async: fires GBM_EVENT_SQUASH_MESSAGE_READY into
  /// [RepoSessionState.squashMessagePreview], nulled first so an in-flight
  /// request is never answered by the previous reply.
  void requestSquashMessage(String source) {
    if (_session == nullptr) return;
    noteSquashMessageRequested(source);
    final Pointer<Utf8> sourcePtr = source.toNativeUtf8();
    try {
      _bindings.requestSquashMessage(_session, sourcePtr);
    } finally {
      malloc.free(sourcePtr);
    }
  }

  /// The FFI-free half of the squash reply, split out so tests can drive it.
  @visibleForTesting
  void publishSquashMessagePreview(SquashMessagePreview preview) {
    if (preview.source != _awaitedSquashSource) return;
    state = state.copyWith(squashMessagePreview: preview);
  }

  void cherryPickSkip() {
    if (_session == nullptr) return;
    _bindings.cherryPickSkip(_session);
  }

  void cherryPickAbort() {
    if (_session == nullptr) return;
    _bindings.cherryPickAbort(_session);
  }

  /// `git revert`. Same `commitHexes` convention as [cherryPick]. No
  /// continue/skip/abort entry point -- see gbm_revert()'s doc comment.
  void revert(
    List<String> commitHexes, {
    bool noCommit = false,
    bool stashFirst = false,
  }) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      commitHexes,
      (array, count) => _bindings.revert(
        _session,
        array,
        count,
        noCommit ? 1 : 0,
        stashFirst ? 1 : 0,
      ),
    );
  }

  /// Resolves one conflicted path. See gbm_resolve_conflict()'s doc comment
  /// in gbm_capi.h for how `resolvedContent`/the blob-missing flags apply
  /// per [ConflictResolution] value. Async: fires
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED and refreshes the working
  /// copy on success.
  void resolveConflict(
    String path,
    ConflictResolution resolution, {
    bool oursBlobMissing = false,
    bool theirsBlobMissing = false,
    String resolvedContent = '',
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> resolvedContentPtr = resolvedContent.toNativeUtf8();
    try {
      _bindings.resolveConflict(
        _session,
        pathPtr,
        resolution.index,
        oursBlobMissing ? 1 : 0,
        theirsBlobMissing ? 1 : 0,
        resolvedContentPtr,
      );
    } finally {
      malloc.free(pathPtr);
      malloc.free(resolvedContentPtr);
    }
  }

  /// Reads a conflicted path's raw on-disk content (conflict markers and
  /// all) for the resolve editor. Async: see
  /// gbm_request_working_tree_content()'s doc comment in gbm_capi.h --
  /// [RepoSessionState.lastWorkingTreeContent] updates on reply.
  /// Writes `path` as it was at `revision` to `destPath`, for 05-K's "Open
  /// file at this revision" / "Save this revision as...". Async: the outcome
  /// arrives as [RepoSessionState.lastFileAtRevisionExport], echoing all
  /// three arguments back so a listener can match it to this call.
  void exportFileAtRevision({
    required String revision,
    required String path,
    required String destPath,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> revisionPtr = revision.toNativeUtf8();
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> destPtr = destPath.toNativeUtf8();
    try {
      _bindings.exportFileAtRevision(_session, revisionPtr, pathPtr, destPtr);
    } finally {
      malloc.free(revisionPtr);
      malloc.free(pathPtr);
      malloc.free(destPtr);
    }
  }

  /// [exportFileAtRevision] as a Future of its reply, matched by
  /// [destPath], for an action that has to log the outcome.
  ///
  /// Listens *before* requesting, because a reply can arrive synchronously
  /// (it does under the test fake). Never completes if this controller is
  /// disposed or has no native session before the reply arrives -- there is
  /// then no Log left to write the outcome to.
  Future<FileAtRevisionExport> exportFileAtRevisionAwaiting({
    required String revision,
    required String path,
    required String destPath,
  }) {
    final Completer<FileAtRevisionExport> reply =
        Completer<FileAtRevisionExport>();
    final RemoveListener stop = addListener((RepoSessionState s) {
      final FileAtRevisionExport? export = s.lastFileAtRevisionExport;
      if (export != null && export.destPath == destPath && !reply.isCompleted) {
        reply.complete(export);
      }
    }, fireImmediately: false);
    exportFileAtRevision(revision: revision, path: path, destPath: destPath);
    return reply.future.whenComplete(stop);
  }

  void requestWorkingTreeContent(String path) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    try {
      _bindings.requestWorkingTreeContent(_session, pathPtr);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Splits `content` (typically a [requestWorkingTreeContent] reply) into
  /// plain-text and per-region conflict segments. Synchronous and
  /// session-independent -- see gbm_parse_conflict_markers()'s doc comment
  /// in gbm_capi.h -- so this returns its result directly rather than going
  /// through [state].
  ParsedConflictFile parseConflictMarkers(String content) {
    final Pointer<Utf8> contentPtr = content.toNativeUtf8();
    try {
      _bindings.parseConflictMarkers(contentPtr);
    } finally {
      malloc.free(contentPtr);
    }
    final String json = readLastResultJson(_bindings);
    return json.isEmpty
        ? ParsedConflictFile.empty
        : ParsedConflictFile.fromJson(jsonDecode(json) as Map<String, dynamic>);
  }

  /// Re-reads `git status`. See gbm_working_copy_refresh()'s doc comment in
  /// gbm_capi.h. Async: [state].workingCopyStatus updates when
  /// GBM_EVENT_WORKING_COPY_STATUS_UPDATED arrives.
  void refreshWorkingCopy() {
    if (_session == nullptr) return;
    _bindings.workingCopyRefresh(_session);
  }

  /// The original path of a staged rename whose new path is [path], or `''`.
  ///
  /// Every staged request that the core answers by diffing the index --
  /// [requestDiff], [requestFullDiff], [unstageHunk], [unstageLines] -- needs
  /// it: with only the new path in the pathspec, git cannot pair the two
  /// halves and a staged `git mv` reads as a whole-file add. Looked up here
  /// rather than passed in because none of their callers holds the entry,
  /// only its path, and one lookup cannot disagree with itself
  /// ([CULT-single-source-of-truth]).
  ///
  /// A rename only: a staged copy (`status.renames=copies`) also carries its
  /// source in `oldPath`, but the source still exists, so a rebuild over both
  /// paths finds an Added file and the core refuses every line or hunk
  /// unstage as "no longer exists". Same rule as `ChangedFile.renamedFrom`.
  String _stagedOldPath(String path) {
    for (final WorkingCopyEntry entry in state.workingCopyStatus.staged) {
      if (entry.path == path) {
        return entry.indexStatus == FileChangeKind.renamed ? entry.oldPath : '';
      }
    }
    return '';
  }

  /// Diff of one path: work tree vs index (staged=false) or index vs HEAD
  /// (staged=true). Async: [state].workingCopyDiffs gains an entry under
  /// [workingCopyDiffKey] when GBM_EVENT_WORKING_COPY_DIFF_READY arrives.
  void requestDiff(String path, {bool staged = false}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = (staged ? _stagedOldPath(path) : '')
        .toNativeUtf8();
    try {
      _bindings.workingCopyDiff(_session, pathPtr, oldPathPtr, staged ? 1 : 0);
    } finally {
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
    }
  }

  /// [requestDiff] with unlimited context. Async: [state].workingCopyFullDiffs
  /// gains an entry under [workingCopyDiffKey] when
  /// GBM_EVENT_WORKING_COPY_FULL_DIFF_READY arrives.
  void requestFullDiff(String path, {bool staged = false}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = (staged ? _stagedOldPath(path) : '')
        .toNativeUtf8();
    try {
      _bindings.workingCopyFullDiff(
        _session,
        pathPtr,
        oldPathPtr,
        staged ? 1 : 0,
      );
    } finally {
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
    }
  }

  /// Asks again for both diffs of one side -- the -U3 one and the full one,
  /// together -- because the two disagree on which lines changed (the file
  /// moved between the two git invocations). Returns whether it asked.
  ///
  /// At most once per (path, side, fingerprint): a file that keeps changing
  /// would otherwise refetch in a loop. A disagreement that survives the one
  /// refetch waits for the next fingerprint change; until then the pane
  /// stays in excerpt mode.
  bool refetchDisagreeingDiffs(String path, {required bool staged}) {
    final String key = workingCopyDiffKey(path, staged: staged);
    final String fingerprint =
        workingCopyDiffFingerprints(state.workingCopyStatus)[key] ?? '';
    if (_disagreementRefetchedAt[key] == fingerprint) return false;
    _disagreementRefetchedAt[key] = fingerprint;
    requestDiff(path, staged: staged);
    requestFullDiff(path, staged: staged);
    return true;
  }

  /// The fingerprint each (path, side) key was last refetched under by
  /// [refetchDisagreeingDiffs]. Never cleared: a stale entry only ever
  /// compares unequal to a newer fingerprint, which is the case it allows.
  final Map<String, String> _disagreementRefetchedAt = <String, String>{};

  /// [current] with [reply] merged in under its [workingCopyDiffKey], never
  /// replaced wholesale, bounded to [kMaxCachedWorkingCopyDiffs]. Removing
  /// the key before re-inserting it moves it to the end of the
  /// insertion-ordered map, so the eviction drops the least recently
  /// answered entry.
  /// [current] with [value] under [key], bounded to [kMaxCachedFullDiffs]
  /// the way [_mergedDiffReply] is: re-inserting moves the key to the
  /// newest end, and the oldest answered entry is dropped first.
  static Map<String, T> _mergedBounded<T>(
    Map<String, T> current,
    String key,
    T value,
  ) {
    final Map<String, T> merged = <String, T>{...current}
      ..remove(key)
      ..[key] = value;
    while (merged.length > kMaxCachedFullDiffs) {
      merged.remove(merged.keys.first);
    }
    return merged;
  }

  static Map<String, WorkingCopyDiffReply> _mergedDiffReply(
    Map<String, WorkingCopyDiffReply> current,
    WorkingCopyDiffReply reply,
  ) {
    final String key = workingCopyDiffKey(reply.path, staged: reply.staged);
    final Map<String, WorkingCopyDiffReply> merged =
        <String, WorkingCopyDiffReply>{...current}
          ..remove(key)
          ..[key] = reply;
    while (merged.length > kMaxCachedWorkingCopyDiffs) {
      merged.remove(merged.keys.first);
    }
    return merged;
  }

  /// `git add -- <paths>`. Async: fires GBM_EVENT_WORKING_COPY_OPERATION_FINISHED
  /// and (on success) a working-copy refresh, both reflected in [state].
  void stageFiles(List<String> paths) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      paths,
      (array, count) => _bindings.stageFiles(_session, array, count),
    );
  }

  /// `git restore --staged -- <paths>`. Same event/refresh contract as
  /// [stageFiles].
  void unstageFiles(List<String> paths) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      paths,
      (array, count) => _bindings.unstageFiles(_session, array, count),
    );
  }

  /// Stages a single hunk (0-based `hunkIndex`, in the order the most recent
  /// unstaged diff for `path` listed them) via `git apply --cached` against
  /// a freshly-recomputed diff -- see gbm_stage_hunk()'s doc comment in
  /// gbm_capi.h. Same event/refresh contract as [stageFiles]; a `hunkIndex`
  /// that no longer exists (the file changed since it was last diffed)
  /// surfaces as a failed outcome through [RepoSessionState.lastError].
  void stageHunk(String path, int hunkIndex) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    try {
      _bindings.stageHunk(_session, pathPtr, hunkIndex);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// The reverse of [stageHunk]: `hunkIndex` indexes into `path`'s *staged*
  /// diff instead. Same event/refresh contract as [stageFiles].
  void unstageHunk(String path, int hunkIndex) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = _stagedOldPath(path).toNativeUtf8();
    try {
      _bindings.unstageHunk(_session, pathPtr, oldPathPtr, hunkIndex);
    } finally {
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
    }
  }

  /// Like [stageHunk], but stages only a subset of that hunk's added/
  /// removed lines -- `lineIndices` index into the hunk's `lines` array
  /// (context and no-newline-marker lines always pass through regardless).
  /// Same event/refresh contract as [stageFiles].
  void stageLines(String path, int hunkIndex, List<int> lineIndices) {
    if (_session == nullptr || lineIndices.isEmpty) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Int32> indices = malloc<Int32>(lineIndices.length);
    try {
      for (int i = 0; i < lineIndices.length; i++) {
        indices[i] = lineIndices[i];
      }
      _bindings.stageLines(
        _session,
        pathPtr,
        hunkIndex,
        indices,
        lineIndices.length,
      );
    } finally {
      malloc.free(pathPtr);
      malloc.free(indices);
    }
  }

  /// The reverse of [stageLines]: `hunkIndex`/`lineIndices` index into
  /// `path`'s *staged* diff instead. Same event/refresh contract as
  /// [stageFiles].
  void unstageLines(String path, int hunkIndex, List<int> lineIndices) {
    if (_session == nullptr || lineIndices.isEmpty) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = _stagedOldPath(path).toNativeUtf8();
    final Pointer<Int32> indices = malloc<Int32>(lineIndices.length);
    try {
      for (int i = 0; i < lineIndices.length; i++) {
        indices[i] = lineIndices[i];
      }
      _bindings.unstageLines(
        _session,
        pathPtr,
        oldPathPtr,
        hunkIndex,
        indices,
        lineIndices.length,
      );
    } finally {
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
      malloc.free(indices);
    }
  }

  /// Discards a subset of a hunk's lines from the *work tree* -- context
  /// menu 05-G's "Discard N lines…". Unlike [unstageLines], which moves the
  /// index and leaves the file on disk alone, this rewrites the file and
  /// leaves the index alone. Destructive and not recoverable from the
  /// reflog or the stash, so callers route through the discard-changes
  /// confirmation dialog rather than calling this straight from a menu.
  /// Same event/refresh contract as [stageFiles].
  void discardLines(String path, int hunkIndex, List<int> lineIndices) {
    if (_session == nullptr || lineIndices.isEmpty) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Int32> indices = malloc<Int32>(lineIndices.length);
    try {
      for (int i = 0; i < lineIndices.length; i++) {
        indices[i] = lineIndices[i];
      }
      _bindings.discardLines(
        _session,
        pathPtr,
        hunkIndex,
        indices,
        lineIndices.length,
      );
    } finally {
      malloc.free(pathPtr);
      malloc.free(indices);
    }
  }

  /// `git commit` / `git commit --amend`. Async: fires
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on success also
  /// refreshes both the working copy and the history graph (the new commit
  /// needs to appear there).
  void commit(String message, {bool amend = false, bool signOff = false}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> messagePtr = message.toNativeUtf8();
    try {
      _bindings.commitChanges(
        _session,
        messagePtr,
        amend ? 1 : 0,
        signOff ? 1 : 0,
      );
    } finally {
      malloc.free(messagePtr);
    }
  }

  /// Async: see gbm_stash_refresh()'s doc comment in gbm_capi.h.
  void refreshStashes() {
    if (_session == nullptr) return;
    if (_bindings.stashRefresh(_session) == 0) {
      state = state.copyWith(stashesError: _stagedNativeError());
    }
  }

  /// `git stash push`. `paths` restricts the stash to those paths, like
  /// [stageFiles]; empty stashes every changed path. Async: fires
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on success refreshes
  /// both the working copy and the stash list.
  void saveStash(
    String message, {
    bool includeUntracked = false,
    bool keepIndex = false,
    List<String> paths = const <String>[],
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> messagePtr = message.toNativeUtf8();
    try {
      _withNativeStringArray(
        paths,
        (array, count) => _bindings.stashSave(
          _session,
          messagePtr,
          includeUntracked ? 1 : 0,
          keepIndex ? 1 : 0,
          array,
          count,
        ),
      );
    } finally {
      malloc.free(messagePtr);
    }
  }

  /// `git stash apply` (pop=false) or `git stash pop` (pop=true). See
  /// gbm_stash_apply()'s doc comment: the working copy is always refreshed,
  /// the stash list only on success.
  void applyStash(int index, {bool pop = false}) {
    if (_session == nullptr) return;
    _bindings.stashApply(_session, index, pop ? 1 : 0);
  }

  /// `git stash drop stash@{index}`.
  void dropStash(int index) {
    if (_session == nullptr) return;
    _bindings.stashDrop(_session, index);
  }

  /// `git stash branch`. See gbm_stash_branch()'s doc comment: on success
  /// refreshes the working copy, the stash list, and history.
  void branchFromStash(int index, String branchName) {
    if (_session == nullptr) return;
    final Pointer<Utf8> branchPtr = branchName.toNativeUtf8();
    try {
      _bindings.stashBranch(_session, index, branchPtr);
    } finally {
      malloc.free(branchPtr);
    }
  }

  /// `git stash show -p --include-untracked stash@{index}`. Async:
  /// GBM_EVENT_STASH_DIFF_READY answers into [RepoSessionState.lastStashDiff]
  /// under this index, on success and on failure.
  void requestStashDiff(int index) {
    if (_session == nullptr) return;
    final StashDiffKey key = StashDiffKey(index);
    state = state.copyWith(
      lastStashDiff: KeyedReadReply<StashDiffKey, ParsedDiff>.pending(key),
    );
    if (_bindings.stashRequestDiff(_session, index) == 0) {
      state = state.copyWith(
        lastStashDiff: KeyedReadReply<StashDiffKey, ParsedDiff>.failed(
          key,
          _stagedNativeError(),
        ),
      );
    }
  }

  /// `git tag`. `target` empty means HEAD; `message` non-empty makes it
  /// annotated. Async: fires GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and
  /// on success refreshes history (refs).
  void createTag(
    String name, {
    String target = '',
    String message = '',
    bool force = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> namePtr = name.toNativeUtf8();
    final Pointer<Utf8> targetPtr = target.toNativeUtf8();
    final Pointer<Utf8> messagePtr = message.toNativeUtf8();
    try {
      _bindings.tagCreate(
        _session,
        namePtr,
        targetPtr,
        messagePtr,
        force ? 1 : 0,
      );
    } finally {
      malloc.free(namePtr);
      malloc.free(targetPtr);
      malloc.free(messagePtr);
    }
  }

  /// `git tag -d`, optionally followed by a remote delete when
  /// `alsoRemote` is set (routed through the same credential prompt as
  /// [fetchRemote] -- see [RepoSessionState.credentialPrompt]).
  void deleteTag(
    String name, {
    bool alsoRemote = false,
    String remoteName = '',
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> namePtr = name.toNativeUtf8();
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    try {
      _bindings.tagDelete(_session, namePtr, alsoRemote ? 1 : 0, remotePtr);
    } finally {
      malloc.free(namePtr);
      malloc.free(remotePtr);
    }
  }

  /// `git push <remoteName> <name>`, or every tag when `name` is empty.
  void pushTag(String remoteName, {String name = ''}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    final Pointer<Utf8> namePtr = name.toNativeUtf8();
    try {
      _bindings.tagPush(_session, remotePtr, namePtr);
    } finally {
      malloc.free(remotePtr);
      malloc.free(namePtr);
    }
  }

  /// Async: see gbm_worktree_refresh()'s doc comment in gbm_capi.h.
  void refreshWorktrees() {
    if (_session == nullptr) return;
    if (_bindings.worktreeRefresh(_session) == 0) {
      state = state.copyWith(worktreesError: _stagedNativeError());
    }
  }

  /// Measures 待提交數 for every worktree -- one `git status` per worktree,
  /// then one WORKTREES_UPDATED carrying the whole list back.
  ///
  /// **`request*`, not `refresh*`, and the name is the point.**
  /// [refreshRepoStatus]'s doc makes membership of the focus-regain / F5
  /// sweep a *rule* rather than a list: every zero-argument `refresh*` on
  /// this controller is in it, bar the exceptions that doc names. This call is keyed to the worktrees panel
  /// being open -- a selection that need not still exist when the window
  /// comes back -- so it belongs to the excluded `request*` family, and
  /// naming it that way makes the exclusion structural instead of a comment
  /// the next round has to happen to read. `refreshWorktrees()` above is
  /// untouched and stays in the sweep; it is the counts that are opt-in.
  void requestWorktreePendingCounts() {
    if (_session == nullptr) return;
    if (_bindings.worktreeRequestPendingCounts(_session) == 0) {
      state = state.copyWith(worktreesError: _stagedNativeError());
    }
  }

  /// `git worktree add`. See gbm_worktree_add()'s doc comment: on success
  /// refreshes the worktree list. With [createBranch], [track] decides the
  /// new branch's upstream outright (`--track` / `--no-track`).
  void addWorktree(
    String path, {
    String branch = '',
    bool createBranch = false,
    String newBranchName = '',
    bool detach = false,
    bool force = false,
    bool track = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> branchPtr = branch.toNativeUtf8();
    final Pointer<Utf8> newBranchPtr = newBranchName.toNativeUtf8();
    try {
      _bindings.worktreeAdd(
        _session,
        pathPtr,
        branchPtr,
        createBranch ? 1 : 0,
        newBranchPtr,
        detach ? 1 : 0,
        force ? 1 : 0,
        track ? 1 : 0,
      );
    } finally {
      malloc.free(pathPtr);
      malloc.free(branchPtr);
      malloc.free(newBranchPtr);
    }
  }

  void removeWorktree(String path, {bool force = false}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    try {
      _bindings.worktreeRemove(_session, pathPtr, force ? 1 : 0);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// `git worktree prune`. [automatic] marks one this class started in the
  /// background ([_autoPruneWorktrees]), whose failure stays out of
  /// [RepoSessionState.lastError]; the panel's Prune button is not automatic.
  void pruneWorktrees({bool automatic = false}) {
    if (_session == nullptr) return;
    _worktreePrunesQueued.add(automatic);
    // 0: nothing was queued, so no outcome will come for this entry.
    if (_bindings.worktreePrune(_session) == 0) {
      _worktreePrunesQueued.removeLast();
    }
  }

  void lockWorktree(String path, {String reason = ''}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> reasonPtr = reason.toNativeUtf8();
    try {
      _bindings.worktreeLock(_session, pathPtr, reasonPtr);
    } finally {
      malloc.free(pathPtr);
      malloc.free(reasonPtr);
    }
  }

  void unlockWorktree(String path) {
    if (_session == nullptr) return;
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    try {
      _bindings.worktreeUnlock(_session, pathPtr);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Async: see gbm_remote_refresh()'s doc comment in gbm_capi.h.
  void refreshRemotes() {
    if (_session == nullptr) return;
    if (_bindings.remoteRefresh(_session) == 0) {
      state = state.copyWith(remotesError: _stagedNativeError());
    }
  }

  /// `git fetch`. `remoteName` empty fetches every remote. Routes
  /// credential prompts through [RepoSessionState.credentialPrompt] -- see
  /// gbm_remote_fetch()'s doc comment in gbm_capi.h. Async: fires
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on success also
  /// refreshes history.
  /// [refs] restricts the fetch to those specific refs under [remoteName]
  /// (e.g. one branch, or every branch under a folder prefix) instead of
  /// everything the remote's default refspec would bring in -- empty
  /// fetches everything, the original behavior. See gbm_remote_fetch()'s
  /// doc comment: a non-empty [refs] with an empty [remoteName] is
  /// rejected (no well-defined "these refs from every remote").
  void fetchRemote({
    String remoteName = '',
    List<String> refs = const <String>[],
    bool prune = false,
    bool tags = false,
    bool background = false,
  }) {
    if (_session == nullptr) return;
    // Recorded before the call, so the outcome that comes back on
    // GBM_EVENT_WORKING_COPY_OPERATION_FINISHED can be attributed to *this*
    // request rather than to whichever fetch happens to be at the head of
    // the queue. See PendingOperationTracker's doc comment.
    _pending.recordFetch(
      PendingFetchRequest(remoteName: remoteName, background: background),
    );
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    try {
      final int queued = _withNativeStringArray(
        refs,
        (array, count) => _bindings.remoteFetch(
          _session,
          remotePtr,
          array,
          count,
          prune ? 1 : 0,
          tags ? 1 : 0,
          background ? 1 : 0,
        ),
      );
      // Same as checkout().
      if (queued == 0) _pending.dropLastFetch();
    } finally {
      malloc.free(remotePtr);
    }
  }

  /// `git pull` (merge, or `--rebase` when `rebase` is set). `remoteName`
  /// empty uses the branch's configured upstream. See gbm_pull()'s doc
  /// comment: the working copy is always refreshed, history only on
  /// success.
  void pullChanges({
    String remoteName = '',
    String branch = '',
    bool rebase = false,
    bool stashFirst = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    final Pointer<Utf8> branchPtr = branch.toNativeUtf8();
    try {
      _bindings.pull(
        _session,
        remotePtr,
        branchPtr,
        rebase ? 1 : 0,
        stashFirst ? 1 : 0,
      );
    } finally {
      malloc.free(remotePtr);
      malloc.free(branchPtr);
    }
  }

  /// `git push`, with `--force-with-lease` when `forceWithLease` is set --
  /// there is no plain `--force` (see gbm_push()'s doc comment).
  ///
  /// [branches] empty pushes the current branch. More than one is a
  /// multi-select push: it becomes a single `git push <remote> a b c`, not N
  /// calls, so the whole batch is one background task (spec page 10) and
  /// git's own per-ref reporting supplies "carry on past a ref that failed".
  void pushChanges({
    String remoteName = '',
    List<String> branches = const <String>[],
    bool setUpstream = false,
    bool pushTags = false,
    bool forceWithLease = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    try {
      _withNativeStringArray(
        branches,
        (array, count) => _bindings.push(
          _session,
          remotePtr,
          array,
          count,
          setUpstream ? 1 : 0,
          pushTags ? 1 : 0,
          forceWithLease ? 1 : 0,
        ),
      );
    } finally {
      malloc.free(remotePtr);
    }
  }

  /// Answers the credential prompt in [RepoSessionState.credentialPrompt],
  /// if any, and clears it. A `git` subprocess can ask more than once per
  /// invocation (e.g. a password after a username), in which case
  /// [RepoSessionState.credentialPrompt] is set again for the follow-up.
  void provideCredential(String secret) {
    if (_session == nullptr) return;
    final Pointer<Utf8> secretPtr = secret.toNativeUtf8();
    try {
      _bindings.provideCredential(_session, secretPtr);
    } finally {
      malloc.free(secretPtr);
    }
    state = state.copyWith(clearCredentialPrompt: true);
  }

  /// Dismisses the outstanding credential prompt, if any, and clears it;
  /// the blocked `git` subprocess fails cleanly.
  void cancelCredential() {
    if (_session == nullptr) return;
    _bindings.cancelCredential(_session);
    state = state.copyWith(clearCredentialPrompt: true);
  }

  /// Installs [reply] through [write] when it answers [current]'s request,
  /// and drops it otherwise: the surface has asked for something else since.
  /// A failure is logged as the session-wide `ERROR_OCCURRED` handler logs
  /// one, without writing [RepoSessionState.lastError] -- these reads show
  /// their failure on their own surface (read-failure-states-spec.html).
  void _applyKeyedReply<K extends Object, V extends Object>({
    required KeyedReadReply<K, V>? current,
    required KeyedReadReply<K, V> reply,
    required void Function(KeyedReadReply<K, V>) write,
  }) {
    if (current == null || current.key != reply.key) return;
    write(reply);
    if (reply.error case final GitError error) _logReadFailure(error);
  }

  /// The [CompareFileDiffResult.key] a COMPARE_FILE_DIFF_READY or
  /// COMPARE_FILE_FULL_DIFF_READY payload answers, read from the request
  /// fields both shapes echo.
  static String _compareFileDiffKeyOf(Map<String, dynamic> payload) =>
      CompareFileDiffResult.key(
        payload['left'] as String,
        payload['right'] as String,
        payload['threeDot'] as bool,
        payload['path'] as String,
      );

  /// A read's failure reply, logged as the session-wide `ERROR_OCCURRED`
  /// handler logs one, without [RepoSessionState.lastError].
  void _logReadFailure(GitError error) {
    final GbmLogEntry entry = AppLogEvents.errorOccurred(
      codeName: error.codeName,
      message: error.message,
      atEpochMs: _nowEpochMs(),
    );
    _readFailureLogLines[error] = entry;
    state = state.withOperationRecord(
      entry,
      maxEntries: maxOperationLogEntries,
    );
  }

  /// The log line a read failure wrote, keyed by the very [GitError] object
  /// the failure stored in state -- which is the one its banner draws, so
  /// `Open log` can open the drawer at that line rather than the newest error
  /// (read-failure-states-spec.html §2d). Null for an error never logged:
  /// an export that returned 0 stages its error, and the native error channel
  /// logs that one instead. An [Expando] so a failure state dropped from
  /// [state] takes its entry with it.
  final Expando<GbmLogEntry> _readFailureLogLines = Expando<GbmLogEntry>();

  /// See [_readFailureLogLines]. The caller still has to check the entry is
  /// in [RepoSessionState.operationLog]: the cap may have trimmed it.
  GbmLogEntry? logEntryFor(GitError error) => _readFailureLogLines[error];

  /// The error a refreshed list's `*_UPDATED` event carries when the refresh
  /// failed, logged as the session-wide `ERROR_OCCURRED` handler logs one
  /// (without [RepoSessionState.lastError]); null for the empty payload that
  /// means "re-read" (read-failure-states-spec.html, R class).
  GitError? _refreshFailure(GbmEvent event) {
    final Object? payload = decodeEventPayload(event.payload);
    if (payload is! Map<String, dynamic>) return null;
    final Object? json = payload['error'];
    if (json is! Map<String, dynamic>) return null;
    final GitError error = GitError.fromJson(json);
    _logReadFailure(error);
    return error;
  }

  /// What a read export that returned 0 staged: nothing was queued, so no
  /// reply will come. The native error channel has already logged it, so
  /// the caller adds no log line ([branchCheckout]'s convention).
  GitError _stagedNativeError() {
    final String staged = readLastResultJson(_bindings);
    final Object? json = staged.isEmpty ? null : jsonDecode(staged);
    return json is Map<String, dynamic>
        ? GitError.fromJson(json)
        : const GitError(
            code: 1,
            codeName: 'Unknown',
            message: 'The read could not be started',
            detail: '',
            argv: <String>[],
            exitCode: -1,
          );
  }

  /// `git blame`. `revision` empty blames from the working copy; `startLine`/
  /// `endLine` both 0 blames the whole file. Async: GBM_EVENT_BLAME_READY
  /// answers into [RepoSessionState.lastBlame] under this request's key, on
  /// success and on failure. A newer call supersedes an older still-queued
  /// one (see gbm_request_blame()'s doc comment in gbm_capi.h).
  void requestBlame(
    String path, {
    String revision = '',
    int startLine = 0,
    int endLine = 0,
  }) {
    if (_session == nullptr) return;
    final BlameKey key = BlameKey(
      path: path,
      revision: revision,
      startLine: startLine,
      endLine: endLine,
    );
    state = state.copyWith(
      lastBlame: KeyedReadReply<BlameKey, BlameResult>.pending(key),
    );
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> revisionPtr = revision.toNativeUtf8();
    try {
      final int queued = _bindings.requestBlame(
        _session,
        pathPtr,
        revisionPtr,
        startLine,
        endLine,
      );
      if (queued == 0) {
        state = state.copyWith(
          lastBlame: KeyedReadReply<BlameKey, BlameResult>.failed(
            key,
            _stagedNativeError(),
          ),
        );
      }
    } finally {
      malloc.free(pathPtr);
      malloc.free(revisionPtr);
    }
  }

  int _commitMetaRequestSeq = 0;

  /// See [RepoSessionState.commitMetaInFlight].
  Set<String> get commitMetaInFlight => state.commitMetaInFlight;

  /// Records [oids] as asked for; see [RepoSessionState.commitMetaInFlight].
  /// [requestCommitMeta] calls it, and so does the test fake's override.
  void noteCommitMetaAsked(Iterable<String> oids) {
    if (oids.every(state.commitMetaInFlight.contains)) return;
    state = state.copyWith(
      commitMetaInFlight: Set<String>.unmodifiable(<String>{
        ...state.commitMetaInFlight,
        ...oids,
      }),
    );
  }

  /// A meta reply's `failed` list, oid to error. Failures with the same code
  /// and message share one [GitError] object and one log line: a broken
  /// cat-file fails a whole viewport at once, and sixty identical lines would
  /// bury the one that matters (read-failure-states-spec.html §2c).
  Map<String, GitError> _commitMetaFailures(List<dynamic> entries) {
    final Map<(String, String), GitError> shared =
        <(String, String), GitError>{};
    final Map<String, GitError> failed = <String, GitError>{};
    for (final Object? entry in entries) {
      if (entry is! Map<String, dynamic>) continue;
      final Object? oid = entry['oid'];
      final Object? error = entry['error'];
      if (oid is! String || oid.isEmpty || error is! Map<String, dynamic>) {
        continue;
      }
      final GitError parsed = GitError.fromJson(error);
      failed[oid] = shared.putIfAbsent((parsed.codeName, parsed.message), () {
        _logReadFailure(parsed);
        return parsed;
      });
    }
    return failed;
  }

  /// How many [requestCommitMeta] calls reached core. Each gets exactly one
  /// GBM_EVENT_COMMIT_META_READY (Session::requestCommitMeta always emits,
  /// a cancelled read included), but replies are unordered and carry no
  /// request id -- so "every request answered" is
  /// `state.commitMetaReplySeq >= commitMetaRequestSeq`, which is how the
  /// commit box's parent check tells "no answer is coming" from "the reply
  /// so far was someone else's" (prepared-commit-message Slice E, D1).
  ///
  /// A field, not [RepoSessionState]: requests come from viewport
  /// callbacks, and a state write per request would republish the session.
  int get commitMetaRequestSeq => _commitMetaRequestSeq;

  /// Batch commit metadata for `oids` (e.g. a commit list's visible range).
  /// Async: fires GBM_EVENT_COMMIT_META_READY, merged into
  /// [RepoSessionState.commitMetaCache] rather than replacing it -- see that
  /// field's doc comment. Prefer history_repository.dart's
  /// `requestCommitMeta`, which dedupes against oids already cached before
  /// calling this.
  void requestCommitMeta(List<String> oids) {
    if (_session == nullptr || oids.isEmpty) return;
    _commitMetaRequestSeq++;
    noteCommitMetaAsked(oids);
    final int queued = _withNativeStringArray(
      oids,
      (array, count) => _bindings.requestCommitMeta(_session, array, count),
    );
    if (queued != 0) return;
    // Nothing was queued and no reply will come: answer here, as a reply
    // would -- every oid failed, under the staged error the native channel
    // has already logged -- and count it, or a waiter comparing
    // commitMetaReplySeq with commitMetaRequestSeq waits for good.
    final GitError error = _stagedNativeError();
    state = state
        .withCommitMetaOutcome(
          failed: <String, GitError>{for (final String oid in oids) oid: error},
        )
        .copyWith(commitMetaReplySeq: state.commitMetaReplySeq + 1);
  }

  /// Batch changed-file counts for `oids` -- the History Changed files
  /// column, which is off by default, so this is only ever called for a user
  /// who switched it on. Async: fires GBM_EVENT_COMMIT_FILE_COUNTS_READY,
  /// merged into [RepoSessionState.commitFileCountCache]. Prefer
  /// history_repository.dart's `requestCommitFileCounts`, which dedupes
  /// against already-cached oids first.
  void requestCommitFileCounts(List<String> oids) {
    if (_session == nullptr || oids.isEmpty) return;
    final int queued = _withNativeStringArray(
      oids,
      (array, count) =>
          _bindings.requestCommitFileCounts(_session, array, count),
    );
    // Nothing queued, no reply coming: remembered as failed like a failed
    // reply, unlogged since the native channel logged it -- or History's next
    // scroll tick would call the export, and log, again.
    if (queued == 0) _commitFileCountsFailed.addAll(oids);
  }

  /// Oids a file-count read failed for, by reply or by an export that queued
  /// nothing. history_repository.dart's `requestCommitFileCounts` skips them:
  /// one `git log --no-walk` answers a whole viewport, so one bad oid fails
  /// all of it, and History re-asks on every scroll tick and rebuild -- one
  /// failing viewport would otherwise write a log line per tick. Keyed by oid;
  /// cleared by the F5/focus sweep ([refreshRepoStatus]), after which History's
  /// next rebuild asks again; a missed clear leaves those rows' column blank
  /// until the next sweep. A field, not [RepoSessionState]: nothing draws it.
  final Set<String> _commitFileCountsFailed = <String>{};

  /// See [_commitFileCountsFailed].
  Set<String> get commitFileCountsFailed =>
      Set<String>.unmodifiable(_commitFileCountsFailed);

  /// Async: fires GBM_EVENT_COMMIT_FILES_READY into
  /// [RepoSessionState.lastCommitFiles], which goes pending under [oid] at
  /// once so the previous commit's files are gone the moment the selection
  /// moves.
  void requestCommitFiles(String oid) {
    if (_session == nullptr) return;
    state = state.copyWith(
      lastCommitFiles: KeyedReadReply<String, List<ChangedFile>>.pending(oid),
    );
    final Pointer<Utf8> oidPtr = oid.toNativeUtf8();
    try {
      if (_bindings.requestCommitFiles(_session, oidPtr) == 0) {
        state = state.copyWith(
          lastCommitFiles: KeyedReadReply<String, List<ChangedFile>>.failed(
            oid,
            _stagedNativeError(),
          ),
        );
      }
    } finally {
      malloc.free(oidPtr);
    }
  }

  /// [requestCommitFiles] unless [RepoSessionState.lastCommitFiles] is
  /// already for [oid] -- pending, answered or failed. For a surface that
  /// finds a commit selected without a read behind it (Blame's and Line
  /// history's "Go to commit", a History re-mount); a failed oid is retried
  /// only by selecting it again, never by a rebuild.
  void ensureCommitFiles(String oid) {
    if (state.lastCommitFiles?.key == oid) return;
    requestCommitFiles(oid);
  }

  /// Async: fires GBM_EVENT_COMMIT_FILE_DIFF_READY into
  /// [RepoSessionState.commitFileDiffs], or its failure into
  /// [RepoSessionState.commitFileDiffErrors], under [commitFileFullDiffKey].
  ///
  /// [oldPath] is the file's name before the commit when the commit renamed
  /// it (`''` otherwise): without it git sees only the new name and diffs the
  /// rename as a whole-file add. Required, so a caller cannot forget it.
  void requestCommitFileDiff(
    String oid,
    String path, {
    required String oldPath,
  }) {
    if (_session == nullptr) return;
    final String key = commitFileFullDiffKey(oid, path);
    state = state.copyWith(
      commitFileDiffErrors: <String, GitError>{...state.commitFileDiffErrors}
        ..remove(key),
    );
    final Pointer<Utf8> oidPtr = oid.toNativeUtf8();
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = oldPath.toNativeUtf8();
    try {
      final int queued = _bindings.requestCommitFileDiff(
        _session,
        oidPtr,
        pathPtr,
        oldPathPtr,
      );
      if (queued == 0) {
        state = state.copyWith(
          commitFileDiffErrors: _mergedBounded(
            state.commitFileDiffErrors,
            key,
            _stagedNativeError(),
          ),
        );
      } else {
        _commitFileDiffsInFlight.add(key);
      }
    } finally {
      malloc.free(oidPtr);
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
    }
  }

  /// [requestCommitFileDiff] unless the key is cached, failed or already
  /// asked for: for a surface that finds its file selected with nothing
  /// behind it -- evicted by [kMaxCachedFullDiffs], or never read for this
  /// surface. A failed key is read again only by asking for it, never by a
  /// rebuild.
  void ensureCommitFileDiff(
    String oid,
    String path, {
    required String oldPath,
  }) {
    final String key = commitFileFullDiffKey(oid, path);
    if (state.commitFileDiffs.containsKey(key) ||
        state.commitFileDiffErrors.containsKey(key) ||
        _commitFileDiffsInFlight.contains(key)) {
      return;
    }
    requestCommitFileDiff(oid, path, oldPath: oldPath);
  }

  /// The [requestCommitFileDiff] keys sent and not yet answered, so
  /// [ensureCommitFileDiff] does not send a second read for one.
  final Set<String> _commitFileDiffsInFlight = <String>{};

  /// [requestCommitFileDiff] with unlimited context, for History's full-file
  /// view. Async: fires GBM_EVENT_COMMIT_FILE_FULL_DIFF_READY into
  /// [RepoSessionState.commitFileFullDiffs], or its failure into
  /// [RepoSessionState.commitFileFullDiffErrors], under
  /// [commitFileFullDiffKey].
  void requestCommitFileFullDiff(
    String oid,
    String path, {
    required String oldPath,
  }) {
    if (_session == nullptr) return;
    final String key = commitFileFullDiffKey(oid, path);
    state = state.copyWith(
      commitFileFullDiffErrors: <String, GitError>{
        ...state.commitFileFullDiffErrors,
      }..remove(key),
    );
    final Pointer<Utf8> oidPtr = oid.toNativeUtf8();
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = oldPath.toNativeUtf8();
    try {
      final int queued = _bindings.requestCommitFileFullDiff(
        _session,
        oidPtr,
        pathPtr,
        oldPathPtr,
      );
      if (queued == 0) {
        state = state.copyWith(
          commitFileFullDiffErrors: _mergedBounded(
            state.commitFileFullDiffErrors,
            key,
            _stagedNativeError(),
          ),
        );
      }
    } finally {
      malloc.free(oidPtr);
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
    }
  }

  /// Merge-base + the commit lists unique to each side + the changed-file
  /// summary for two refs, in one round trip. `threeDot` true: `left...right`
  /// (symmetric difference off the merge base, GitHub's PR-diff semantics).
  /// False: `left..right` (only what right has that left doesn't). Async:
  /// fires GBM_EVENT_COMPARE_READY into [RepoSessionState.compareResults],
  /// keyed by [CompareResult.key], or its failure into
  /// [RepoSessionState.compareErrors] under the same key -- also when the
  /// export queued nothing.
  void requestCompareRefs(
    String leftRef,
    String rightRef, {
    bool threeDot = true,
  }) {
    if (_session == nullptr) return;
    final String key = CompareResult.key(leftRef, rightRef, threeDot);
    state = state.copyWith(
      compareErrors: <String, GitError>{...state.compareErrors}..remove(key),
    );
    final Pointer<Utf8> leftPtr = leftRef.toNativeUtf8();
    final Pointer<Utf8> rightPtr = rightRef.toNativeUtf8();
    try {
      final int queued = _bindings.requestCompareRefs(
        _session,
        leftPtr,
        rightPtr,
        threeDot ? 1 : 0,
      );
      if (queued == 0) {
        state = state.copyWith(
          compareErrors: <String, GitError>{
            ...state.compareErrors,
            key: _stagedNativeError(),
          },
        );
      }
    } finally {
      malloc.free(leftPtr);
      malloc.free(rightPtr);
    }
  }

  /// One file's full diff between two refs. Async: fires
  /// GBM_EVENT_COMPARE_FILE_DIFF_READY into
  /// [RepoSessionState.compareFileDiffResults], keyed by
  /// [CompareFileDiffResult.key], or its failure into
  /// [RepoSessionState.compareFileDiffErrors] under the same key -- also
  /// when the export queued nothing.
  ///
  /// [oldPath] is the file's left-side name when the range renamed it (`''`
  /// otherwise) -- see [requestCommitFileDiff]'s, which it mirrors.
  void requestCompareFileDiff(
    String leftRef,
    String rightRef,
    String path, {
    required String oldPath,
    bool threeDot = true,
  }) {
    if (_session == nullptr) return;
    final String key = CompareFileDiffResult.key(
      leftRef,
      rightRef,
      threeDot,
      path,
    );
    state = state.copyWith(
      compareFileDiffErrors: <String, GitError>{...state.compareFileDiffErrors}
        ..remove(key),
    );
    final Pointer<Utf8> leftPtr = leftRef.toNativeUtf8();
    final Pointer<Utf8> rightPtr = rightRef.toNativeUtf8();
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = oldPath.toNativeUtf8();
    try {
      final int queued = _bindings.requestCompareFileDiff(
        _session,
        leftPtr,
        rightPtr,
        threeDot ? 1 : 0,
        pathPtr,
        oldPathPtr,
      );
      if (queued == 0) {
        state = state.copyWith(
          compareFileDiffErrors: <String, GitError>{
            ...state.compareFileDiffErrors,
            key: _stagedNativeError(),
          },
        );
      }
    } finally {
      malloc.free(leftPtr);
      malloc.free(rightPtr);
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
    }
  }

  /// [requestCompareFileDiff] with unlimited context, for Compare's
  /// full-file view. Async: fires GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY into
  /// [RepoSessionState.compareFileFullDiffs] under [CompareFileDiffResult.key],
  /// or its failure into [RepoSessionState.compareFileFullDiffErrors].
  void requestCompareFileFullDiff(
    String leftRef,
    String rightRef,
    String path, {
    required String oldPath,
    bool threeDot = true,
  }) {
    if (_session == nullptr) return;
    final String key = CompareFileDiffResult.key(
      leftRef,
      rightRef,
      threeDot,
      path,
    );
    state = state.copyWith(
      compareFileFullDiffErrors: <String, GitError>{
        ...state.compareFileFullDiffErrors,
      }..remove(key),
    );
    final Pointer<Utf8> leftPtr = leftRef.toNativeUtf8();
    final Pointer<Utf8> rightPtr = rightRef.toNativeUtf8();
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = oldPath.toNativeUtf8();
    try {
      final int queued = _bindings.requestCompareFileFullDiff(
        _session,
        leftPtr,
        rightPtr,
        threeDot ? 1 : 0,
        pathPtr,
        oldPathPtr,
      );
      if (queued == 0) {
        state = state.copyWith(
          compareFileFullDiffErrors: _mergedBounded(
            state.compareFileFullDiffErrors,
            key,
            _stagedNativeError(),
          ),
        );
      }
    } finally {
      malloc.free(leftPtr);
      malloc.free(rightPtr);
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
    }
  }

  /// The diff between `ref` and the live working tree (uncommitted changes
  /// included) -- the "compare a ref with Working Copy" side of the
  /// Compare tab, distinct from [requestCompareRefs]/[requestCompareFileDiff]
  /// because a working-tree diff has no second ref, no threeDot toggle and
  /// no merge base. `ref` may be any revision expression git accepts
  /// (branch, tag, oid, HEAD~N, ...). Async: fires
  /// GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY into
  /// [RepoSessionState.compareWithWorkingCopyResults], keyed by
  /// [CompareWithWorkingCopyResult.key], or its failure into
  /// [RepoSessionState.compareWithWorkingCopyErrors] under the same key --
  /// also when the export queued nothing.
  void requestCompareWithWorkingCopy(String ref) {
    if (_session == nullptr) return;
    final String key = CompareWithWorkingCopyResult.key(ref);
    state = state.copyWith(
      compareWithWorkingCopyErrors: <String, GitError>{
        ...state.compareWithWorkingCopyErrors,
      }..remove(key),
    );
    final Pointer<Utf8> refPtr = ref.toNativeUtf8();
    try {
      final int queued = _bindings.requestCompareWithWorkingCopy(
        _session,
        refPtr,
      );
      if (queued == 0) {
        state = state.copyWith(
          compareWithWorkingCopyErrors: <String, GitError>{
            ...state.compareWithWorkingCopyErrors,
            key: _stagedNativeError(),
          },
        );
      }
    } finally {
      malloc.free(refPtr);
    }
  }

  /// One file of [requestCompareWithWorkingCopy]'s diff with unlimited
  /// context, for Compare's full-file view. Async: fires
  /// GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY into
  /// [RepoSessionState.compareWorkingCopyFileFullDiffs] under
  /// [compareWorkingCopyFileFullDiffKey], or its failure into
  /// [RepoSessionState.compareWorkingCopyFileFullDiffErrors] -- also when
  /// the export queued nothing. [oldPath] as for [requestCommitFileDiff].
  void requestCompareWithWorkingCopyFileFullDiff(
    String ref,
    String path, {
    required String oldPath,
  }) {
    if (_session == nullptr) return;
    final String key = compareWorkingCopyFileFullDiffKey(ref, path);
    state = state.copyWith(
      compareWorkingCopyFileFullDiffErrors: <String, GitError>{
        ...state.compareWorkingCopyFileFullDiffErrors,
      }..remove(key),
    );
    final Pointer<Utf8> refPtr = ref.toNativeUtf8();
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> oldPathPtr = oldPath.toNativeUtf8();
    try {
      final int queued = _bindings.requestCompareWithWorkingCopyFileFullDiff(
        _session,
        refPtr,
        pathPtr,
        oldPathPtr,
      );
      if (queued == 0) {
        state = state.copyWith(
          compareWorkingCopyFileFullDiffErrors: _mergedBounded(
            state.compareWorkingCopyFileFullDiffErrors,
            key,
            _stagedNativeError(),
          ),
        );
      }
    } finally {
      malloc.free(refPtr);
      malloc.free(pathPtr);
      malloc.free(oldPathPtr);
    }
  }

  /// `git remote prune <remoteName> --dry-run`: what [pruneRemote] would
  /// remove, without removing anything. Async: fires
  /// GBM_EVENT_REMOTE_PRUNE_PREVIEW_READY into
  /// [RepoSessionState.lastRemotePrunePreview].
  void requestRemotePrunePreview(String remoteName) {
    if (_session == nullptr) return;
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    try {
      _bindings.requestRemotePrunePreview(_session, remotePtr);
    } finally {
      malloc.free(remotePtr);
    }
  }

  /// Deletes exactly the remote-tracking refs in `refs` (typically a
  /// user-edited subset of a prior [requestRemotePrunePreview] reply) via
  /// `git branch --delete --remotes`. Async: fires
  /// GBM_EVENT_OPERATION_FINISHED (same channel as [deleteBranch], not
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED -- pruning remote-tracking
  /// refs never touches the working tree or index), and on success also
  /// refreshes history.
  void pruneRemote(
    String remoteName,
    List<String> refs, {
    bool automatic = false,
  }) {
    if (_session == nullptr || refs.isEmpty) return;
    // git's `branch -r -d` only accepts short names, and this method's two
    // producers disagree on form -- see pruneRefArguments() for the measured
    // failure and why the normalisation lives at the wire rather than at each
    // call site. The tracker gets the same normalised list, which stays
    // correct because withGonePendingRemoved() re-expands to full names
    // before comparing against the pending set.
    final List<String> args = pruneRefArguments(refs);
    // Recorded before the call so the outcome can be attributed to *this*
    // request -- see PendingOperationTracker's doc comment. Only a
    // successful prune clears the gone-pending marks it answers for.
    _pending.recordPruneRemote(
      PendingPruneRemoteRequest(
        remoteName: remoteName,
        refs: args,
        automatic: automatic,
      ),
    );
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    try {
      final int queued = _withNativeStringArray(
        args,
        (array, count) =>
            _bindings.remotePrune(_session, remotePtr, array, count),
      );
      // Same as checkout().
      if (queued == 0) _pending.dropLastPruneRemote();
    } finally {
      malloc.free(remotePtr);
    }
  }

  /// `git remote add`. Async: fires GBM_EVENT_OPERATION_FINISHED, and on
  /// success also refreshes the remote list (same event
  /// gbm_remote_refresh() would fire).
  void addRemote(String name, String url) {
    if (_session == nullptr) return;
    final Pointer<Utf8> namePtr = name.toNativeUtf8();
    final Pointer<Utf8> urlPtr = url.toNativeUtf8();
    try {
      _bindings.remoteAdd(_session, namePtr, urlPtr);
    } finally {
      malloc.free(namePtr);
      malloc.free(urlPtr);
    }
  }

  /// `git remote remove`. Async: fires GBM_EVENT_OPERATION_FINISHED, and on
  /// success also refreshes the remote list.
  void removeRemote(String name) {
    if (_session == nullptr) return;
    final Pointer<Utf8> namePtr = name.toNativeUtf8();
    try {
      _bindings.remoteRemove(_session, namePtr);
    } finally {
      malloc.free(namePtr);
    }
  }

  /// `git log --follow` for one file. `startRevision` empty starts from
  /// HEAD. Async: GBM_EVENT_FILE_HISTORY_READY answers into
  /// [RepoSessionState.lastFileHistory] under this request's key, on success
  /// and on failure.
  void requestFileHistory(String path, {String startRevision = ''}) {
    if (_session == nullptr) return;
    final FileHistoryKey key = FileHistoryKey(
      path: path,
      startRevision: startRevision,
    );
    state = state.copyWith(
      lastFileHistory:
          KeyedReadReply<FileHistoryKey, List<FileHistoryEntry>>.pending(key),
    );
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> startRevisionPtr = startRevision.toNativeUtf8();
    try {
      final int queued = _bindings.requestFileHistory(
        _session,
        pathPtr,
        startRevisionPtr,
      );
      if (queued == 0) {
        state = state.copyWith(
          lastFileHistory:
              KeyedReadReply<FileHistoryKey, List<FileHistoryEntry>>.failed(
                key,
                _stagedNativeError(),
              ),
        );
      }
    } finally {
      malloc.free(pathPtr);
      malloc.free(startRevisionPtr);
    }
  }

  /// `git log -L startLine,endLine:path`. `startRevision` empty starts from
  /// HEAD. Async: GBM_EVENT_LINE_HISTORY_READY answers into
  /// [RepoSessionState.lastLineHistory] under this request's key, on success
  /// and on failure.
  void requestLineHistory(
    String path,
    int startLine,
    int endLine, {
    String startRevision = '',
  }) {
    if (_session == nullptr) return;
    final LineHistoryKey key = LineHistoryKey(
      path: path,
      startLine: startLine,
      endLine: endLine,
      startRevision: startRevision,
    );
    state = state.copyWith(
      lastLineHistory:
          KeyedReadReply<LineHistoryKey, List<LineHistoryChunk>>.pending(key),
    );
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> startRevisionPtr = startRevision.toNativeUtf8();
    try {
      final int queued = _bindings.requestLineHistory(
        _session,
        pathPtr,
        startLine,
        endLine,
        startRevisionPtr,
      );
      if (queued == 0) {
        state = state.copyWith(
          lastLineHistory:
              KeyedReadReply<LineHistoryKey, List<LineHistoryChunk>>.failed(
                key,
                _stagedNativeError(),
              ),
        );
      }
    } finally {
      malloc.free(pathPtr);
      malloc.free(startRevisionPtr);
    }
  }

  /// `git reflog show <ref>`. `ref` empty means HEAD. Async:
  /// GBM_EVENT_REFLOG_READY answers into [RepoSessionState.lastReflog] under
  /// the ref as sent, on success and on failure.
  void requestReflog({String ref = ''}) {
    if (_session == nullptr) return;
    final ReflogKey key = ReflogKey(ref);
    state = state.copyWith(
      lastReflog: KeyedReadReply<ReflogKey, List<ReflogEntry>>.pending(key),
    );
    final Pointer<Utf8> refPtr = ref.toNativeUtf8();
    try {
      final int queued = _bindings.requestReflog(_session, refPtr);
      if (queued == 0) {
        state = state.copyWith(
          lastReflog: KeyedReadReply<ReflogKey, List<ReflogEntry>>.failed(
            key,
            _stagedNativeError(),
          ),
        );
      }
    } finally {
      malloc.free(refPtr);
    }
  }

  /// Reverts the most recent entry in [RepoSessionState.undoJournal] (a
  /// no-op if it is empty). See gbm_undo_last()'s doc comment in
  /// gbm_capi.h: fires GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on
  /// success refreshes both the working copy and history.
  void undoLast() {
    if (_session == nullptr) return;
    _bindings.undoLast(_session);
  }

  /// `git restore`. `staged` (--staged): resets the index from `source`
  /// (default HEAD) without touching the work tree -- "unstage". Not
  /// staged: overwrites the work tree from `source` (default the index) --
  /// "discard changes", destructive exactly like [resetTo]'s hard mode
  /// restricted to these paths. Async: fires
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on success refreshes
  /// the working copy.
  void restorePaths(
    List<String> paths, {
    bool staged = false,
    String source = '',
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> sourcePtr = source.toNativeUtf8();
    try {
      _withNativeStringArray(
        paths,
        (array, count) => _bindings.restorePaths(
          _session,
          array,
          count,
          staged ? 1 : 0,
          sourcePtr,
        ),
      );
    } finally {
      malloc.free(sourcePtr);
    }
  }

  /// Read-only `git clean -n[x]`. Async: fires
  /// GBM_EVENT_CLEAN_PREVIEW_READY into [RepoSessionState.lastCleanPreview].
  void requestCleanPreview({bool includeIgnored = false}) {
    if (_session == nullptr) return;
    _bindings.cleanPreview(_session, includeIgnored ? 1 : 0);
  }

  /// `git clean -fd[x]`. `paths` empty means the whole work tree. Async:
  /// fires GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on success
  /// refreshes the working copy.
  void cleanUntracked({
    List<String> paths = const <String>[],
    bool includeIgnored = false,
  }) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      paths,
      (array, count) => _bindings.cleanUntracked(
        _session,
        array,
        count,
        includeIgnored ? 1 : 0,
      ),
    );
  }

  /// Builds the todo list a plain `git rebase -i <upstream>` would start
  /// from -- read-only, for the caller to show and let the user edit before
  /// calling [startInteractiveRebase]. Async: GBM_EVENT_REBASE_PLAN_READY
  /// answers into [RepoSessionState.lastRebasePlan] under the upstream as
  /// sent, on success and on failure.
  void requestRebasePlan(String upstream) {
    if (_session == nullptr) return;
    final RebasePlanKey key = RebasePlanKey(upstream);
    state = state.copyWith(
      lastRebasePlan:
          KeyedReadReply<RebasePlanKey, List<RebaseTodoEntry>>.pending(key),
    );
    final Pointer<Utf8> upstreamPtr = upstream.toNativeUtf8();
    try {
      final int queued = _bindings.requestRebasePlan(_session, upstreamPtr);
      if (queued == 0) {
        state = state.copyWith(
          lastRebasePlan:
              KeyedReadReply<RebasePlanKey, List<RebaseTodoEntry>>.failed(
                key,
                _stagedNativeError(),
              ),
        );
      }
    } finally {
      malloc.free(upstreamPtr);
    }
  }

  /// `git rebase -i`, with `todo` supplied by the caller (typically
  /// [RepoSessionState.lastRebasePlan], reordered/edited/dropped) instead of
  /// through an interactive editor. `onto` empty means onto `upstream`
  /// itself. Async: fires GBM_EVENT_OPERATION_FINISHED; stops at the first
  /// conflict or `edit` line exactly like `git rebase -i`, leaving the rest
  /// queued for [continueRebase]/[skipRebase]/[abortRebase] -- the working
  /// copy is always refreshed, history only on success.
  void startInteractiveRebase(
    String upstream,
    List<RebaseTodoEntry> todo, {
    String onto = '',
    bool stashFirst = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> upstreamPtr = upstream.toNativeUtf8();
    final Pointer<Utf8> ontoPtr = onto.toNativeUtf8();
    final Pointer<Int32> actions = malloc<Int32>(todo.length);
    final Pointer<Pointer<Utf8>> oids = malloc<Pointer<Utf8>>(todo.length);
    final Pointer<Pointer<Utf8>> subjects = malloc<Pointer<Utf8>>(todo.length);
    try {
      for (int i = 0; i < todo.length; i++) {
        actions[i] = todo[i].action.index;
        oids[i] = todo[i].oid.toNativeUtf8();
        subjects[i] = todo[i].subject.toNativeUtf8();
      }
      _bindings.rebaseInteractiveStart(
        _session,
        upstreamPtr,
        ontoPtr,
        actions,
        oids,
        subjects,
        todo.length,
        stashFirst ? 1 : 0,
      );
    } finally {
      for (int i = 0; i < todo.length; i++) {
        malloc.free(oids[i]);
        malloc.free(subjects[i]);
      }
      malloc.free(actions);
      malloc.free(oids);
      malloc.free(subjects);
      malloc.free(upstreamPtr);
      malloc.free(ontoPtr);
    }
  }

  /// Plain, non-interactive `git rebase`: replays every commit unchanged.
  /// Same event/refresh contract as [startInteractiveRebase].
  ///
  /// [rebaseMerges] is `--rebase-merges`, [autosquash] is `--autosquash` --
  /// both work on this plain call with no `-i` of our own (see
  /// RebaseOps.cpp's measurement comment for why).
  void startRebase(
    String upstream, {
    String onto = '',
    bool stashFirst = false,
    bool rebaseMerges = false,
    bool autosquash = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> upstreamPtr = upstream.toNativeUtf8();
    final Pointer<Utf8> ontoPtr = onto.toNativeUtf8();
    try {
      _bindings.rebaseStart(
        _session,
        upstreamPtr,
        ontoPtr,
        stashFirst ? 1 : 0,
        rebaseMerges ? 1 : 0,
        autosquash ? 1 : 0,
      );
    } finally {
      malloc.free(upstreamPtr);
      malloc.free(ontoPtr);
    }
  }

  void continueRebase() {
    if (_session == nullptr) return;
    _bindings.rebaseContinue(_session);
  }

  /// Same as [continueRebase], except `message` overwrites
  /// rebase-merge/message first -- see
  /// gbm_rebase_continue_with_message()'s doc comment in gbm_capi.h.
  void continueRebaseWithMessage(String message) {
    if (_session == nullptr) return;
    final Pointer<Utf8> messagePtr = message.toNativeUtf8();
    try {
      _bindings.rebaseContinueWithMessage(_session, messagePtr);
    } finally {
      malloc.free(messagePtr);
    }
  }

  void skipRebase() {
    if (_session == nullptr) return;
    _bindings.rebaseSkip(_session);
  }

  void abortRebase() {
    if (_session == nullptr) return;
    _bindings.rebaseAbort(_session);
  }

  /// Async: see gbm_submodule_refresh()'s doc comment in gbm_capi.h.
  void refreshSubmodules() {
    if (_session == nullptr) return;
    if (_bindings.submoduleRefresh(_session) == 0) {
      state = state.copyWith(submodulesError: _stagedNativeError());
    }
  }

  /// `git submodule add [-b <branch>] <url> [<path>]`. `path` empty lets
  /// git derive it from the URL. Async: fires
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on success refreshes
  /// both the working copy and the submodule list. Routes credential
  /// prompts through [RepoSessionState.credentialPrompt] like
  /// [fetchRemote], since this can clone over the network.
  void addSubmodule(String url, {String path = '', String branch = ''}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> urlPtr = url.toNativeUtf8();
    final Pointer<Utf8> pathPtr = path.toNativeUtf8();
    final Pointer<Utf8> branchPtr = branch.toNativeUtf8();
    try {
      _bindings.submoduleAdd(_session, urlPtr, pathPtr, branchPtr);
    } finally {
      malloc.free(urlPtr);
      malloc.free(pathPtr);
      malloc.free(branchPtr);
    }
  }

  /// `git submodule init [--] <paths...>`. `paths` empty means every
  /// submodule.
  void initSubmodules({
    List<String> paths = const <String>[],
    bool recursive = false,
  }) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      paths,
      (array, count) =>
          _bindings.submoduleInit(_session, array, count, recursive ? 1 : 0),
    );
  }

  /// `git submodule update [--init] [--recursive] [--remote] [--] <paths...>`.
  /// Same credential-prompt routing as [addSubmodule].
  void updateSubmodules({
    List<String> paths = const <String>[],
    bool recursive = false,
    bool init = false,
    bool remote = false,
  }) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      paths,
      (array, count) => _bindings.submoduleUpdate(
        _session,
        array,
        count,
        recursive ? 1 : 0,
        init ? 1 : 0,
        remote ? 1 : 0,
      ),
    );
  }

  /// `git submodule sync [--recursive] [--] <paths...>`.
  void syncSubmodules({
    List<String> paths = const <String>[],
    bool recursive = false,
  }) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      paths,
      (array, count) =>
          _bindings.submoduleSync(_session, array, count, recursive ? 1 : 0),
    );
  }

  /// `git submodule deinit [-f] [--] <paths...>`.
  void deinitSubmodules({
    List<String> paths = const <String>[],
    bool force = false,
  }) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      paths,
      (array, count) =>
          _bindings.submoduleDeinit(_session, array, count, force ? 1 : 0),
    );
  }

  /// Async: see gbm_bisect_refresh()'s doc comment in gbm_capi.h.
  void refreshBisectStatus() {
    if (_session == nullptr) return;
    if (_bindings.bisectRefresh(_session) == 0) {
      state = state.copyWith(bisectError: _stagedNativeError());
    }
  }

  /// `git bisect start [<bad> [<good>...]] [--] [<paths>...]`. `badRef`
  /// empty together with an empty `goodRefs` is valid (waits for
  /// [markBisect] afterward). Async: fires GBM_EVENT_OPERATION_FINISHED,
  /// and on success also refreshes both history (a bisect start checks out
  /// a commit) and [RepoSessionState.bisectStatus].
  void startBisect({
    String badRef = '',
    List<String> goodRefs = const <String>[],
    List<String> paths = const <String>[],
    bool noCheckout = false,
  }) {
    if (_session == nullptr) return;
    final Pointer<Utf8> badRefPtr = badRef.toNativeUtf8();
    try {
      _withNativeStringArray(
        goodRefs,
        (goodArray, goodCount) => _withNativeStringArray(
          paths,
          (pathArray, pathCount) => _bindings.bisectStart(
            _session,
            badRefPtr,
            goodArray,
            goodCount,
            pathArray,
            pathCount,
            noCheckout ? 1 : 0,
          ),
        ),
      );
    } finally {
      malloc.free(badRefPtr);
    }
  }

  /// `git bisect good|bad [<ref>]`. `ref` empty means HEAD. May conclude
  /// the bisect, in which case the outcome's summary carries git's own
  /// "is the first bad commit" message verbatim -- see
  /// [RepoSessionState.operationLog]/`workingCopyOperationFinished`'s
  /// payload for that summary.
  void markBisect({required bool good, String ref = ''}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> refPtr = ref.toNativeUtf8();
    try {
      _bindings.bisectMark(_session, good ? 1 : 0, refPtr);
    } finally {
      malloc.free(refPtr);
    }
  }

  /// `git bisect skip [<refs...>]`. Empty `refs` skips HEAD.
  void skipBisect({List<String> refs = const <String>[]}) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      refs,
      (array, count) => _bindings.bisectSkip(_session, array, count),
    );
  }

  /// `git bisect reset [<target>]`. `target` empty returns to whatever
  /// [startBisect] was run from.
  void resetBisect({String target = ''}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> targetPtr = target.toNativeUtf8();
    try {
      _bindings.bisectReset(_session, targetPtr);
    } finally {
      malloc.free(targetPtr);
    }
  }

  /// Detects `git-lfs` (once per session, cached) and re-reads tracked
  /// patterns and file status. Async: fires GBM_EVENT_LFS_UPDATED.
  void refreshLfs() {
    if (_session == nullptr) return;
    if (_bindings.lfsRefresh(_session) == 0) {
      state = state.copyWith(lfsError: _stagedNativeError());
    }
  }

  /// `git lfs install --local`.
  void installLfs() {
    if (_session == nullptr) return;
    _bindings.lfsInstall(_session);
  }

  /// `git lfs track "<pattern>"`. Editing `.gitattributes` further
  /// (staging, committing) is left to the caller.
  void trackLfsPattern(String pattern) {
    if (_session == nullptr) return;
    final Pointer<Utf8> patternPtr = pattern.toNativeUtf8();
    try {
      _bindings.lfsTrack(_session, patternPtr);
    } finally {
      malloc.free(patternPtr);
    }
  }

  /// `git lfs untrack "<pattern>"`.
  void untrackLfsPattern(String pattern) {
    if (_session == nullptr) return;
    final Pointer<Utf8> patternPtr = pattern.toNativeUtf8();
    try {
      _bindings.lfsUntrack(_session, patternPtr);
    } finally {
      malloc.free(patternPtr);
    }
  }

  /// `git lfs pull [<remote>]`. `remoteName` empty uses the default remote.
  /// Same credential-prompt routing as [fetchRemote].
  void pullLfs({String remoteName = ''}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    try {
      _bindings.lfsPull(_session, remotePtr);
    } finally {
      malloc.free(remotePtr);
    }
  }

  /// `git lfs fetch [<remote>]`: downloads objects without touching the
  /// work tree. Same credential-prompt routing as [fetchRemote].
  void fetchLfs({String remoteName = ''}) {
    if (_session == nullptr) return;
    final Pointer<Utf8> remotePtr = remoteName.toNativeUtf8();
    try {
      _bindings.lfsFetch(_session, remotePtr);
    } finally {
      malloc.free(remotePtr);
    }
  }

  /// `git lfs prune [--dry-run]`.
  void pruneLfs({bool dryRun = false}) {
    if (_session == nullptr) return;
    _bindings.lfsPrune(_session, dryRun ? 1 : 0);
  }

  /// `git format-patch -1 <commit> --start-number <n> -o <dir>`, once per
  /// commit in `commitHexes` (oldest first, same convention as
  /// [cherryPick]). Async: fires GBM_EVENT_WORKING_COPY_OPERATION_FINISHED;
  /// nothing in the repository changes, so no further refresh follows.
  void exportPatches(List<String> commitHexes, String outputDir) {
    if (_session == nullptr) return;
    final Pointer<Utf8> outputDirPtr = outputDir.toNativeUtf8();
    try {
      _withNativeStringArray(
        commitHexes,
        (array, count) =>
            _bindings.patchExport(_session, array, count, outputDirPtr),
      );
    } finally {
      malloc.free(outputDirPtr);
    }
  }

  /// `git apply`: applies a plain diff without creating a commit.
  /// `threeWay` falls back to a merge (leaving conflict markers) instead of
  /// refusing outright when the patch does not apply cleanly; `updateIndex`
  /// also stages the result. Async: fires
  /// GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on success refreshes
  /// the working copy.
  void applyPatchFiles(
    List<String> patchFiles, {
    bool threeWay = false,
    bool updateIndex = false,
  }) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      patchFiles,
      (array, count) => _bindings.patchApplyFiles(
        _session,
        array,
        count,
        threeWay ? 1 : 0,
        updateIndex ? 1 : 0,
      ),
    );
  }

  /// `git am`: applies one or more `format-patch`-style patches as commits,
  /// preserving author/date/message. Async: fires
  /// GBM_EVENT_OPERATION_FINISHED; a patch that does not apply stops the
  /// sequence exactly like [cherryPick], leaving the rest queued for
  /// [continueImport]/[skipImport]/[abortImport].
  void importPatches(List<String> patchFiles, {bool threeWay = false}) {
    if (_session == nullptr) return;
    _withNativeStringArray(
      patchFiles,
      (array, count) =>
          _bindings.patchImport(_session, array, count, threeWay ? 1 : 0),
    );
  }

  void continueImport() {
    if (_session == nullptr) return;
    _bindings.patchImportContinue(_session);
  }

  void skipImport() {
    if (_session == nullptr) return;
    _bindings.patchImportSkip(_session);
  }

  void abortImport() {
    if (_session == nullptr) return;
    _bindings.patchImportAbort(_session);
  }

  /// Async: see gbm_local_identity_refresh()'s doc comment in gbm_capi.h.
  void refreshLocalIdentity() {
    if (_session == nullptr) return;
    _bindings.localIdentityRefresh(_session);
  }

  /// Async: see gbm_effective_identity_refresh()'s doc comment.
  void refreshEffectiveIdentity() {
    if (_session == nullptr) return;
    _bindings.effectiveIdentityRefresh(_session);
  }

  /// `git config --local user.name <name>` then `user.email <email>`.
  /// Async: fires GBM_EVENT_WORKING_COPY_OPERATION_FINISHED, and on success
  /// refreshes both [RepoSessionState.localIdentity] and
  /// [RepoSessionState.effectiveIdentity].
  void setLocalIdentity(String name, String email) {
    if (_session == nullptr) return;
    final Pointer<Utf8> namePtr = name.toNativeUtf8();
    final Pointer<Utf8> emailPtr = email.toNativeUtf8();
    try {
      _bindings.setLocalIdentity(_session, namePtr, emailPtr);
    } finally {
      malloc.free(namePtr);
      malloc.free(emailPtr);
    }
  }

  /// `git config --local --unset user.name`/`user.email`, best-effort. Same
  /// event/refresh contract as [setLocalIdentity].
  void clearLocalIdentity() {
    if (_session == nullptr) return;
    _bindings.clearLocalIdentity(_session);
  }

  /// Filesystem check only, no subprocess -- see gbm_has_commit_graph()'s
  /// doc comment in gbm_capi.h. Synchronous; updates
  /// [RepoSessionState.hasCommitGraph] immediately.
  void refreshHasCommitGraph() {
    if (_session == nullptr) return;
    state = state.copyWith(
      hasCommitGraph: _bindings.hasCommitGraph(_session) != 0,
    );
  }

  /// `git commit-graph write --reachable [--changed-paths] [--split]`.
  /// Async: fires GBM_EVENT_COMMIT_GRAPH_WRITE_FINISHED into
  /// [RepoSessionState.lastCommitGraphWriteSucceeded].
  void writeCommitGraph() {
    if (_session == nullptr) return;
    _bindings.writeCommitGraph(_session);
  }

  /// Marshals `paths` into a native `const char* const*` for the lifetime of
  /// `body`, then frees every string and the array itself. Returns what
  /// `body` returns.
  T _withNativeStringArray<T>(
    List<String> paths,
    T Function(Pointer<Pointer<Utf8>> array, int count) body,
  ) {
    final Pointer<Pointer<Utf8>> array = malloc<Pointer<Utf8>>(paths.length);
    try {
      for (int i = 0; i < paths.length; i++) {
        array[i] = paths[i].toNativeUtf8();
      }
      return body(array, paths.length);
    } finally {
      for (int i = 0; i < paths.length; i++) {
        malloc.free(array[i]);
      }
      malloc.free(array);
    }
  }

  /// Releases the `gbm_capi` handle without tearing down this notifier.
  ///
  /// Separate from [dispose] because the self-install flow needs the native
  /// side released while the widget tree is still standing -- disposing a
  /// notifier that is still being watched would be a different, worse
  /// problem. Idempotent, so the registry and [dispose] can both call it.
  @override
  void closeNativeSession() {
    if (_session == nullptr) return;
    _bindings.sessionClose(_session);
    _session = nullptr;
  }

  @override
  void dispose() {
    _openSessions?.unregister(this);
    unawaited(_subscription?.cancel());
    // Session first: closing it drains core, and a read still running then
    // may emit one last event, which must find a live callback -- calling a
    // closed NativeCallable aborts the app. Nothing emits once it returns.
    closeNativeSession();
    _events?.dispose();
    // No reply can arrive now, so a probe still awaited would never complete:
    // answer it the way a failed read is answered, with `error` set.
    for (final Completer<BranchDeletionProbeReply> probe
        in _branchDeletionProbes.values) {
      probe.complete(
        const BranchDeletionProbeReply(
          probes: <BranchDeletionProbe>[],
          error: GitError(
            code: -1,
            codeName: 'Cancelled',
            message: 'The repository was closed',
            detail: '',
            argv: <String>[],
            exitCode: -1,
          ),
        ),
      );
    }
    _branchDeletionProbes.clear();
    // Without this, a pending fallback or fast-dispatch timer would fire
    // after disposal and write to `state` on a StateNotifier that is gone --
    // the guard each refresh* member already has
    // (`if (_session == nullptr) return;`) is the backstop, not the fix,
    // since `state =` inside [_dispatchTier2Members] itself runs first.
    _tier2Timer?.cancel();
    // No further GBM_EVENT_OPERATION_FINISHED events will arrive to consume
    // whatever is still pending.
    _pending.clear();
    _autoPrunePreviewsInFlight.clear();
    _worktreePrunesQueued.clear();
    unawaited(_fetchFinished.close());
    super.dispose();
  }
}

/// Re-reads every local git fact this app tracks for [identity].
///
/// The one entry point for "refresh the git status" -- see
/// [RepoSessionController.refreshRepoStatus] for what that covers and why
/// membership is a rule rather than a list. Both the focus-regain sweep in
/// WorkspaceScreen and View -> Refresh route through here, so the two cannot
/// drift into refreshing different things.
void refreshRepoStatus(WidgetRef ref, RepoIdentity identity) {
  ref.read(repoSessionProvider(identity).notifier).refreshRepoStatus();
}

final StateNotifierProviderFamily<
  RepoSessionController,
  RepoSessionState,
  RepoIdentity
>
repoSessionProvider =
    StateNotifierProvider.family<
      RepoSessionController,
      RepoSessionState,
      RepoIdentity
    >((ref, identity) {
      final GbmBindings bindings = ref.watch(gbmBindingsProvider);
      final RecentsRepository recents = ref.watch(recentsRepositoryProvider);
      // `ref.read`, not `ref.watch`: this cap only needs to be current as of
      // the moment the session opens. Watching would rebuild the whole
      // controller -- tearing down and reopening the live `gbm_capi` session
      // -- every time the user moves the Preferences slider.
      final int maxOperationLogEntries = ref
          .read(appPreferencesProvider)
          .logMemoryLimit;
      // Before the controller exists, because its constructor opens the
      // session and the open starts the first reads: a multiplier pushed
      // after that leaves the very reads a slow machine times out on at 1x.
      // ~~Process-wide in core, so the last session to open (or the listener
      // below) simply re-asserts the same value.~~ The push is the app's
      // (gitTimeoutMultiplierSyncProvider, which GbmApp watches); reading it
      // here only guarantees it has happened before this session opens.
      ref.read(gitTimeoutMultiplierSyncProvider);
      final RepoSessionController controller = RepoSessionController(
        bindings,
        identity,
        recents,
        maxOperationLogEntries: maxOperationLogEntries,
        openSessions: ref.read(openRepoSessionsProvider),
      );
      // Same reasoning as `maxOperationLogEntries` above for reading rather
      // than watching -- but this value has to keep tracking Preferences for
      // the whole life of the session (the Developer tab's point is a live
      // A/B), so the one-time read is paired with a `ref.listen` that never
      // rebuilds this provider, only pushes into the already-open controller.
      final AppPreferences prefs = ref.read(appPreferencesProvider);
      controller.refreshFlags = RefreshFlags.fromPreferences(prefs);
      controller.cherryPickRecordsOrigin = prefs.cherryPickAddsSourceLine;
      ref.listen<AppPreferences>(appPreferencesProvider, (
        AppPreferences? previous,
        AppPreferences next,
      ) {
        controller.refreshFlags = RefreshFlags.fromPreferences(next);
        controller.cherryPickRecordsOrigin = next.cherryPickAddsSourceLine;
      });
      return controller;
    });
