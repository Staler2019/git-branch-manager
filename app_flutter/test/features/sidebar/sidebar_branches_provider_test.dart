// sidebarBranchesProvider is the one answer to "which branches does the
// sidebar draw from", read by the sidebar and by History's filter
// convergence. The convergence case is the one that matters: with the
// "Local branches only" toggle on, a query that matches one local branch and
// one hidden remote-only branch shows the user exactly one row -- so the
// graph must collapse to it, as it would for any single visible match.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/data/repositories/branch_filter_repository.dart';
import 'package:gbm_flutter/data/repositories/branch_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/sidebar_local_only_repository.dart';
import 'package:gbm_flutter/features/history_graph/graph_filter_convergence.dart';
import 'package:gbm_flutter/features/sidebar/sidebar_branches_provider.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

RefInfo _ref(String fullName, String shortName, RefKind kind) => RefInfo(
  fullName: fullName,
  shortName: shortName,
  kind: kind,
  target: 'a' * 40,
  upstream: '',
  ahead: 0,
  behind: 0,
  hasTrackingInfo: false,
  isGone: false,
  isHead: false,
  isSymbolic: false,
  worktreePath: '',
);

final RefSnapshot _refs = RefSnapshot(
  head: HeadInfo(
    kind: HeadKind.branch,
    branchName: 'main',
    fullRef: 'refs/heads/main',
    target: 'a' * 40,
  ),
  refs: <RefInfo>[
    _ref('refs/heads/main', 'main', RefKind.localBranch),
    _ref('refs/heads/askpass-ui', 'askpass-ui', RefKind.localBranch),
    _ref('refs/remotes/origin/askpass', 'origin/askpass', RefKind.remoteBranch),
  ],
  refCountGuardTripped: false,
  totalRefCount: 3,
);

Future<ProviderContainer> _container() async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences prefs = await SharedPreferences.getInstance();
  final ProviderContainer c = ProviderContainer(
    overrides: <Override>[
      sharedPreferencesProvider.overrideWithValue(prefs),
      repoRefsProvider(_identity).overrideWithValue(_refs),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  test('off: local and remote-only branches, merged', () async {
    final ProviderContainer c = await _container();

    expect(c.read(sidebarBranchesProvider(_identity)).map((r) => r.fullName), [
      'refs/heads/main',
      'refs/heads/askpass-ui',
      'refs/remotes/origin/askpass',
    ]);
  });

  test('on: the remote-only branch is gone, and toggling is observed '
      'without rebuilding the container', () async {
    final ProviderContainer c = await _container();
    c.read(sidebarBranchesProvider(_identity));

    await c.read(sidebarLocalOnlyProvider(_identity).notifier).toggle();

    expect(c.read(sidebarBranchesProvider(_identity)).map((r) => r.fullName), [
      'refs/heads/main',
      'refs/heads/askpass-ui',
    ]);
  });

  test('off: a query matching a local and a remote-only branch leaves the '
      'graph unfiltered', () async {
    final ProviderContainer c = await _container();
    c.read(branchFilterQueryProvider(_identity).notifier).state = 'askpass';

    expect(
      c.read(historyFilterRequestProvider(_identity)),
      HistoryFilterRequest.none,
    );
  });

  test('on: the same query now shows one row, so the graph collapses to '
      'it', () async {
    final ProviderContainer c = await _container();
    await c.read(sidebarLocalOnlyProvider(_identity).notifier).toggle();
    c.read(branchFilterQueryProvider(_identity).notifier).state = 'askpass';

    expect(
      c.read(historyFilterRequestProvider(_identity)).includeRefs,
      <String>['refs/heads/askpass-ui'],
    );
  });
}
