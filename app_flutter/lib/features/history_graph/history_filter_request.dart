import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/ref_snapshot.dart';
import '../../data/repositories/branch_repository.dart';
import '../../data/repositories/graph_branch_filter_repository.dart';
import '../../data/repositories/repo_identity.dart';

/// How long the dispatcher waits after the last keystroke before starting a
/// walk. Long enough that typing a branch name is one `git rev-list` rather
/// than one per character, short enough to feel immediate.
const Duration kHistoryFilterDebounce = Duration(milliseconds: 250);

/// What the History graph asks `gbm_history_set_filter` for.
///
/// A value rather than three loose arguments so the dispatcher can compare it
/// against the last request it sent and skip an identical one — an unrelated
/// rebuild must not restart a history walk.
class HistoryFilterRequest {
  const HistoryFilterRequest({
    required this.includeRefs,
    this.firstParentOnly = false,
    required this.noMerges,
  });

  /// The unfiltered walk: every ref, merges and parallel lanes included.
  static const HistoryFilterRequest none = HistoryFilterRequest(
    includeRefs: <String>[],
    noMerges: false,
  );

  /// Full ref names ('refs/heads/main'), never short ones — see
  /// gbm_history_set_filter()'s doc comment.
  final List<String> includeRefs;

  /// Kept on the request, and on the capi, even though nothing in the app sets
  /// it: `HistoryQuery` has the field and the entry point is a general filter,
  /// not a private channel for this one screen. `--first-parent` discards
  /// everything that landed through a merge (442 rows to 3 on this project's
  /// own `main`), which is why no filter here sets it.
  final bool firstParentOnly;

  /// Kept for the same reason as [firstParentOnly]: nothing in the app sets it
  /// to true. Its one setter was the retired single-match convergence (the
  /// 「一條直線」 walk); with one ref it makes `HistoryQuery::isLinearWalk()`
  /// bridge the graph into a line, which [historyFilterRequestFor] must never
  /// do (使用者裁定 2026-12-03: keep the field, comment it).
  final bool noMerges;

  @override
  bool operator ==(Object other) =>
      other is HistoryFilterRequest &&
      other.firstParentOnly == firstParentOnly &&
      other.noMerges == noMerges &&
      other.includeRefs.length == includeRefs.length &&
      _sameRefs(other.includeRefs);

  bool _sameRefs(List<String> other) {
    for (int i = 0; i < includeRefs.length; i++) {
      if (other[i] != includeRefs[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(includeRefs), firstParentOnly, noMerges);

  @override
  String toString() =>
      'HistoryFilterRequest(${includeRefs.join(',')}, '
      'firstParentOnly: $firstParentOnly, noMerges: $noMerges)';
}

/// The walk for the graph branch list [picked] (full ref names, in the order
/// the user built it): every listed branch plus the upstream it tracks, each
/// once, merges and parallel lanes kept.
///
/// Spec sidebar-graph-branch-filter-spec.html R3/R4, rulings 2026-12-02:
/// 「對，本機＋upstream」 and, on dropping the single-line walk, 「b，這才是我
/// 想要的樣子」. So `noMerges` is never set -- with one ref and `noMerges`,
/// `HistoryQuery::isLinearWalk()` would bridge the graph into one line again.
///
/// A listed name missing from [refs] is still sent: the core drops names
/// that no longer exist (`gbm_history_set_filter`), and the list itself is
/// pruned by `WorkspaceScreen`. An empty list is [HistoryFilterRequest.none].
HistoryFilterRequest historyFilterRequestFor(
  List<String> picked,
  List<RefInfo> refs,
) {
  if (picked.isEmpty) return HistoryFilterRequest.none;
  final Map<String, RefInfo> byName = <String, RefInfo>{
    for (final RefInfo r in refs) r.fullName: r,
  };
  // A Set literal keeps insertion order, so the request is stable and its
  // equality skips a resend when nothing changed.
  final Set<String> walk = <String>{};
  for (final String name in picked) {
    walk.add(name);
    final String upstream = byName[name]?.upstream ?? '';
    if (upstream.isNotEmpty) walk.add(upstream);
  }
  return HistoryFilterRequest(
    includeRefs: List<String>.unmodifiable(walk),
    noMerges: false,
  );
}

/// What the History graph is filtered to: [historyFilterRequestFor] over the
/// persisted branch list and the live refs.
///
/// Not derived from the sidebar's search box or its "Local branches only"
/// toggle: 「search只做查詢，不做filter」 (2026-12-02) and 「local branch icon不影響
/// 顯示 commit graph」 (spec R1, R5). The old single-match convergence and its
/// 「一條直線」 ruling are retired.
///
/// `WorkspaceScreen` is what listens and dispatches; see its
/// `_dispatchHistoryFilter`.
final ProviderFamily<HistoryFilterRequest, RepoIdentity>
historyFilterRequestProvider =
    Provider.family<HistoryFilterRequest, RepoIdentity>(
      (ref, identity) => historyFilterRequestFor(
        ref.watch(graphBranchFilterProvider(identity)),
        ref.watch(repoRefsProvider(identity)).refs,
      ),
    );
