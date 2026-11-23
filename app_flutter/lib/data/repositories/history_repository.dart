import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/changed_file.dart';
import '../models/commit_meta.dart';
import '../models/graph_snapshot.dart';
import '../models/keyed_read_reply.dart';
import '../models/list_selection.dart';
import 'repo_identity.dart';
import 'repo_session_repository.dart';

/// The commit graph, selected out of [repoSessionProvider] -- see
/// branch_repository.dart's doc comment for why this is a thin `select()`
/// rather than its own controller.
final ProviderFamily<GraphSnapshotView, RepoIdentity> repoGraphProvider =
    Provider.family<GraphSnapshotView, RepoIdentity>((ref, identity) {
      return ref.watch(
        repoSessionProvider(identity).select((state) => state.graph),
      );
    });

final ProviderFamily<bool, RepoIdentity> repoIsRefreshingProvider =
    Provider.family<bool, RepoIdentity>((ref, identity) {
      return ref.watch(
        repoSessionProvider(identity).select((state) => state.isRefreshing),
      );
    });

/// Batch-fetched commit metadata (author/subject/date), keyed by oid -- see
/// [RepoSessionState.commitMetaCache]. Populated by [requestCommitMeta].
final ProviderFamily<Map<String, CommitMeta>, RepoIdentity> commitMetaProvider =
    Provider.family<Map<String, CommitMeta>, RepoIdentity>((ref, identity) {
      return ref.watch(
        repoSessionProvider(identity).select((state) => state.commitMetaCache),
      );
    });

/// Requests metadata for whichever of `oids` are not already in
/// [commitMetaProvider], answered as not found or failed, or in flight --
/// e.g. a commit list's newly-visible viewport rows. A failed or missing oid
/// is asked again only after the F5/focus sweep clears it.
/// Skipping already-cached oids here, not just relying on the cache to be
/// merged rather than replaced on the way back, is what keeps a fast scroll
/// from re-requesting the same handful of rows on every frame the viewport
/// shifts by one.
void requestCommitMeta(
  WidgetRef ref,
  RepoIdentity identity,
  List<String> oids,
) {
  final RepoSessionState state = ref.read(repoSessionProvider(identity));
  final RepoSessionController session = ref.read(
    repoSessionProvider(identity).notifier,
  );
  // Answered, failed (「不自動重讀」) or already on the way: not asked again.
  final Set<String> inFlight = session.commitMetaInFlight;
  final List<String> missing = oids
      .where(
        (oid) =>
            !state.commitMetaCache.containsKey(oid) &&
            !state.commitMetaNotFound.contains(oid) &&
            !state.commitMetaErrors.containsKey(oid) &&
            !inFlight.contains(oid),
      )
      .toList(growable: false);
  if (missing.isEmpty) return;
  session
    ..noteCommitMetaAsked(missing)
    ..requestCommitMeta(missing);
}

/// How many files each commit changed, keyed by oid -- see
/// [RepoSessionState.commitFileCountCache]. Populated by
/// [requestCommitFileCounts]. A commit absent from this map has not been
/// answered for; one present with 0 genuinely changed nothing.
final ProviderFamily<Map<String, int>, RepoIdentity> commitFileCountProvider =
    Provider.family<Map<String, int>, RepoIdentity>((ref, identity) {
      return ref.watch(
        repoSessionProvider(identity)
            .select((state) => state.commitFileCountCache),
      );
    });

/// Requests changed-file counts for whichever of `oids` are not already
/// cached, exactly as [requestCommitMeta] does for metadata.
///
/// Only called when the Changed files column is switched on: it is off by
/// default (spec's own GRAPH_COLS), so a user who never turns it on pays no
/// git process for it at all.
void requestCommitFileCounts(
  WidgetRef ref,
  RepoIdentity identity,
  List<String> oids,
) {
  final Map<String, int> cached = ref.read(commitFileCountProvider(identity));
  final RepoSessionController session = ref.read(
    repoSessionProvider(identity).notifier,
  );
  // A failed batch is not re-asked until the sweep -- see
  // [RepoSessionController.commitFileCountsFailed].
  final Set<String> failed = session.commitFileCountsFailed;
  final List<String> missing = oids
      .where((oid) => !cached.containsKey(oid) && !failed.contains(oid))
      .toList(growable: false);
  if (missing.isEmpty) return;
  session.requestCommitFileCounts(missing);
}

/// [RepoSessionState.lastCommitFiles] while it is for the selected commit;
/// null while no read for that commit has been sent (another commit's
/// reply, or none), which [ChangedFilesPanel] answers with
/// [RepoSessionController.ensureCommitFiles].
final ProviderFamily<KeyedReadReply<String, List<ChangedFile>>?, RepoIdentity>
commitFilesReplyProvider =
    Provider.family<KeyedReadReply<String, List<ChangedFile>>?, RepoIdentity>((
      ref,
      identity,
    ) {
      final String? oid = ref.watch(selectedCommitProvider(identity));
      final KeyedReadReply<String, List<ChangedFile>>? reply = ref.watch(
        repoSessionProvider(identity).select((state) => state.lastCommitFiles),
      );
      return oid != null && reply?.key == oid ? reply : null;
    });

/// The selected commit's changed files; empty until they arrive, and after a
/// failed read (read-failure-states-spec.html, H1).
final ProviderFamily<List<ChangedFile>, RepoIdentity> commitFilesProvider =
    Provider.family<List<ChangedFile>, RepoIdentity>((ref, identity) {
      return ref.watch(commitFilesReplyProvider(identity))?.value ??
          const <ChangedFile>[];
    });

void requestCommitFiles(WidgetRef ref, RepoIdentity identity, String oid) {
  ref.read(repoSessionProvider(identity).notifier).requestCommitFiles(oid);
}

void requestCommitFileDiff(
  WidgetRef ref,
  RepoIdentity identity,
  String oid,
  String path, {
  required String oldPath,
}) {
  ref
      .read(repoSessionProvider(identity).notifier)
      .requestCommitFileDiff(oid, path, oldPath: oldPath);
}

/// [requestCommitFileDiff] unless the key is cached, failed or in flight; see
/// [RepoSessionController.ensureCommitFileDiff].
void ensureCommitFileDiff(
  WidgetRef ref,
  RepoIdentity identity,
  String oid,
  String path, {
  required String oldPath,
}) {
  ref
      .read(repoSessionProvider(identity).notifier)
      .ensureCommitFileDiff(oid, path, oldPath: oldPath);
}

/// [requestCommitFileDiff] with unlimited context, for the commit detail's
/// Full file view.
void requestCommitFileFullDiff(
  WidgetRef ref,
  RepoIdentity identity,
  String oid,
  String path, {
  required String oldPath,
}) {
  ref
      .read(repoSessionProvider(identity).notifier)
      .requestCommitFileFullDiff(oid, path, oldPath: oldPath);
}

/// The History commit list's multi-selection, per repository -- family-scoped
/// like every other per-repo provider here, rather than a single global
/// `StateProvider`, so selection in one open repository never leaks into
/// another. Spec page 13 also keeps selections from bleeding *between lists*
/// (「選取狀態跨 scope 不混用」), which is why the sidebar's branch tree holds
/// its own [ListSelection] rather than sharing this one.
///
/// Holds oid hex strings. Selection is expressed against the *unfiltered*
/// graph snapshot, so a range taken while a filter is active is still
/// judged for contiguity against real history -- see
/// [ListSelection.isContiguousIn].
final StateProviderFamily<ListSelection<String>, RepoIdentity>
commitSelectionProvider =
    StateProvider.family<ListSelection<String>, RepoIdentity>(
      (ref, identity) => const ListSelection<String>(),
    );

/// The currently-selected commit's oid in [CommitGraphView] -- the single
/// target every one-commit surface reads (the commit detail panel, the
/// changed-files panel).
///
/// **Derived, not independently writable**: it is exactly
/// [commitSelectionProvider]'s anchor. Before multi-select this was its own
/// `StateProvider` that call sites wrote to directly; keeping that alongside
/// a selection set would have meant two selection states that could disagree,
/// so the anchor is now the one source of truth and this is a read-only view
/// of it. Write through [commitSelectionProvider] instead.
/// The id History's uncommitted-changes row selects itself under.
///
/// It shares [commitSelectionProvider] rather than living in a provider of its
/// own, because two providers would be two selection states that could disagree
/// about what is highlighted -- the same reason `selectedCommitProvider` stopped
/// being independently writable when multi-select arrived.
///
/// **It cannot collide with a real selection.** Every other member of that set
/// is an oid: 40 or 64 lowercase hex characters. This is neither.
const String kWorkingCopySelectionId = 'working-copy';

final ProviderFamily<String?, RepoIdentity> selectedCommitProvider =
    Provider.family<String?, RepoIdentity>((ref, identity) {
      final String? anchor = ref
          .watch(commitSelectionProvider(identity))
          .anchor;
      // The uncommitted row is not a commit, and this is what the two
      // one-commit *panels* gate on -- the commit detail panel and the
      // changed-files panel, which are its only readers under lib/.
      //
      // It is **not** what disables Cherry-pick, Revert or Reset here: those
      // are 05-E items built from a callback the right-clicked row supplies
      // with its own oid (`commit_menu_items.dart`), and nothing about them
      // reads this provider. An earlier comment here claimed otherwise and
      // listed them; correcting it in place rather than deleting the claim,
      // because the wrong version is what a later round would re-derive.
      // What the uncommitted row really has no access to is every 05-K
      // action, since the changed-files list they hang off is replaced by a
      // pointer at the Working Copy tab -- user-ratified: under this row
      // 05-K gets no dialog and no functionality, to be designed if a need
      // for it ever appears.
      return anchor == kWorkingCopySelectionId ? null : anchor;
    });

/// Whether History's uncommitted-changes row is the current selection.
///
/// Derived from the same anchor as [selectedCommitProvider], so exactly one of
/// the two can be non-null/true at a time by construction.
///
/// **The anchor alone is not enough.** The row is drawn only while the working
/// copy is dirty, so discarding every change deletes the row out from under a
/// selection still anchored on it -- and every surface gating on this provider
/// would go on drawing an uncommitted summary (「0 changed files」, and a button
/// offering to open the Working Copy) for a working copy that is now clean.
/// Requiring the row to exist here rather than clearing the selection from a
/// widget keeps it a pure derivation: no provider write from `build()`
/// (see `sidebar_panel.dart`'s `_pruneSelection`), and no second predicate
/// a later surface could forget to add ([CULT-single-source-of-truth]).
///
/// Deliberately **not** gated on the commit search that also hides the row.
/// A filter hiding a row does not make the summary untrue, and a selection
/// surviving a filter is what every commit row already does.
final ProviderFamily<bool, RepoIdentity> workingCopyRowSelectedProvider =
    Provider.family<bool, RepoIdentity>(
      (ref, identity) =>
          ref.watch(commitSelectionProvider(identity)).anchor ==
              kWorkingCopySelectionId &&
          ref.watch(
            repoSessionProvider(
              identity,
            ).select((state) => state.workingCopyStatus.pendingChangeCount > 0),
          ),
    );

/// The currently-selected file path within the selected commit's changed files.
/// Null means show commit metadata; non-null means show the diff for that file.
final StateProviderFamily<String?, RepoIdentity>
selectedCommitFilePathProvider = StateProvider.family<String?, RepoIdentity>(
  (ref, identity) => null,
);
