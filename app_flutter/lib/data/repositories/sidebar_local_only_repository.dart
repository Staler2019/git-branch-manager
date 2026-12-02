import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../theme/theme_mode_provider.dart';
import 'repo_identity.dart';

/// Persists the sidebar's "Local branches only" toggle, per repository
/// (design: docs/claude-design-demo/sidebar-local-only-filter-spec.html).
///
/// Persisted, unlike `branchFilterQueryProvider`: the query is something the
/// user is doing now, while this is a standing preference -- a repository
/// with hundreds of remote branches is one the user wants filtered every time
/// it opens (ruling 2026-12-02: 「每個 repo、跨重開 app 保存」). That is also why
/// Esc in the filter box clears the query and leaves this alone (ruling D4).
///
/// Per repository rather than app-wide, so turning it on for a busy
/// repository does not hide the remote branches of a quiet one.
class SidebarLocalOnlyRepository {
  SidebarLocalOnlyRepository(this._prefs);

  final SharedPreferences _prefs;

  /// Keyed by working directory, same scheme as `WorkingCopyDraftRepository`.
  static String _key(RepoIdentity identity) =>
      'sidebarLocalOnly:${identity.workDir}';

  bool read(RepoIdentity identity) => _prefs.getBool(_key(identity)) ?? false;

  Future<void> write(RepoIdentity identity, bool localOnly) =>
      _prefs.setBool(_key(identity), localOnly);
}

final Provider<SidebarLocalOnlyRepository> sidebarLocalOnlyRepositoryProvider =
    Provider<SidebarLocalOnlyRepository>(
      (ref) => SidebarLocalOnlyRepository(ref.watch(sharedPreferencesProvider)),
    );

class SidebarLocalOnlyNotifier extends StateNotifier<bool> {
  SidebarLocalOnlyNotifier(this._repo, this._identity)
    : super(_repo.read(_identity));

  final SidebarLocalOnlyRepository _repo;
  final RepoIdentity _identity;

  /// Flips the state first, so the sidebar repaints on this frame, then
  /// writes through.
  Future<void> toggle() async {
    final bool next = !state;
    state = next;
    await _repo.write(_identity, next);
  }
}

/// Not autoDispose: the sidebar is hideable, and the value must outlive it
/// without a disk round-trip on every re-show.
final StateNotifierProviderFamily<SidebarLocalOnlyNotifier, bool, RepoIdentity>
sidebarLocalOnlyProvider =
    StateNotifierProvider.family<SidebarLocalOnlyNotifier, bool, RepoIdentity>(
      (ref, identity) => SidebarLocalOnlyNotifier(
        ref.watch(sidebarLocalOnlyRepositoryProvider),
        identity,
      ),
    );
