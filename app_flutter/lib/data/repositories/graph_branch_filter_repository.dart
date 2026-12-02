import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../theme/theme_mode_provider.dart';
import 'repo_identity.dart';

/// Persists the History graph's branch list, per repository: the branches the
/// user picked from the sidebar rows (design:
/// docs/claude-design-demo/sidebar-graph-branch-filter-spec.html R2-R10).
///
/// Full ref names (`refs/heads/main`, `refs/remotes/origin/askpass`), the
/// form `gbm_history_set_filter` takes, so a remote-only branch and a local
/// one of the same short name never collide.
///
/// Persisted, per repository, across restarts -- ruling 2026-12-03:
/// 「清單要跨repo、session記住」. This overrules the older judgement on the
/// search box (「a filter is something the user is doing now, not a
/// setting」): the search box is still that, this list is not.
class GraphBranchFilterRepository {
  GraphBranchFilterRepository(this._prefs);

  final SharedPreferences _prefs;

  /// Keyed by working directory, same scheme as `SidebarLocalOnlyRepository`.
  static String _key(RepoIdentity identity) =>
      'graphBranchFilter:${identity.workDir}';

  List<String> read(RepoIdentity identity) =>
      _prefs.getStringList(_key(identity)) ?? const <String>[];

  Future<void> write(RepoIdentity identity, List<String> fullNames) =>
      _prefs.setStringList(_key(identity), fullNames);
}

final Provider<GraphBranchFilterRepository>
graphBranchFilterRepositoryProvider = Provider<GraphBranchFilterRepository>(
  (ref) => GraphBranchFilterRepository(ref.watch(sharedPreferencesProvider)),
);

/// The list in the order the user built it, without duplicates. Every change
/// sets the state first, so the screen repaints on this frame, then writes
/// through.
class GraphBranchFilterNotifier extends StateNotifier<List<String>> {
  GraphBranchFilterNotifier(this._repo, this._identity)
    : super(List<String>.unmodifiable(_repo.read(_identity)));

  final GraphBranchFilterRepository _repo;
  final RepoIdentity _identity;

  Future<void> _set(List<String> next) async {
    state = List<String>.unmodifiable(next);
    await _repo.write(_identity, state);
  }

  /// The row button (R2): adds [fullName], or removes it when listed.
  Future<void> toggle(String fullName) => _set(
    state.contains(fullName)
        ? state.where((String n) => n != fullName).toList()
        : <String>[...state, fullName],
  );

  /// `Add N to graph` (R9): joins the list, never replaces it -- ruling
  /// 2026-12-03 「目前search到的一次加入filter清單」.
  Future<void> addAll(Iterable<String> fullNames) =>
      _set(<String>{...state, ...fullNames}.toList());

  /// `Clear` (R10).
  Future<void> clear() => _set(const <String>[]);

  /// Drops names that no longer exist (I8). Writes only when something
  /// went, so a refs refresh that changes nothing costs no disk write.
  Future<void> pruneTo(Set<String> existing) async {
    final List<String> kept = state.where(existing.contains).toList();
    if (kept.length == state.length) return;
    await _set(kept);
  }
}

/// Not autoDispose: the sidebar is hideable, and the History strip reads the
/// list too.
final StateNotifierProviderFamily<
  GraphBranchFilterNotifier,
  List<String>,
  RepoIdentity
>
graphBranchFilterProvider =
    StateNotifierProvider.family<
      GraphBranchFilterNotifier,
      List<String>,
      RepoIdentity
    >(
      (ref, identity) => GraphBranchFilterNotifier(
        ref.watch(graphBranchFilterRepositoryProvider),
        identity,
      ),
    );
