import 'package:flutter_riverpod/flutter_riverpod.dart';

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

/// What the History graph is filtered to.
///
/// No longer derived from the sidebar's search box: 「search只做查詢，不做filter」
/// (2026-12-02, docs/claude-design-demo/sidebar-graph-branch-filter-spec.html
/// R1). The single-match convergence and its 「一條直線」 ruling are retired;
/// the graph filter is the list the user builds from the branch rows, which
/// is not wired yet, so the walk is unfiltered.
///
/// `WorkspaceScreen` is what listens and dispatches; see its
/// `_dispatchHistoryFilter`.
final ProviderFamily<HistoryFilterRequest, RepoIdentity>
historyFilterRequestProvider =
    Provider.family<HistoryFilterRequest, RepoIdentity>(
      (ref, identity) => HistoryFilterRequest.none,
    );
