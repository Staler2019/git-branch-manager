// A branch deleted or pruned while it sits in the graph list leaves the list
// (spec sidebar-graph-branch-filter-spec.html I8), including one deleted
// while the app was closed -- which is why WorkspaceScreen prunes on mount
// as well as on every refs change.
//
// It must not prune against refs that are not loaded yet: a session starts
// at RefSnapshot.empty, and pruning to that would wipe the stored list on
// every launch.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/data/repositories/branch_repository.dart';
import 'package:gbm_flutter/data/repositories/graph_branch_filter_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';

import '../support/pump_workspace.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');
final String _key = 'graphBranchFilter:${_identity.workDir}';

RefInfo _branch(String shortName, {bool isHead = false}) => RefInfo(
  fullName: 'refs/heads/$shortName',
  shortName: shortName,
  kind: RefKind.localBranch,
  target: 'a' * 40,
  upstream: '',
  ahead: 0,
  behind: 0,
  hasTrackingInfo: false,
  isGone: false,
  isHead: isHead,
  isSymbolic: false,
  worktreePath: '',
);

RefSnapshot _snapshot(List<RefInfo> refs) => RefSnapshot(
  head: HeadInfo(
    kind: HeadKind.branch,
    branchName: 'main',
    fullRef: 'refs/heads/main',
    target: 'a' * 40,
  ),
  refs: refs,
  refCountGuardTripped: false,
  totalRefCount: refs.length,
);

/// Drives the refs the screen sees, so a test can change them mid-run.
final StateProvider<RefSnapshot> _refs = StateProvider<RefSnapshot>(
  (ref) => RefSnapshot.empty,
);

Future<PumpedWorkspace> _pump(
  WidgetTester tester, {
  required RefSnapshot refs,
  required List<String> stored,
}) => pumpWorkspace(
  tester,
  identity: _identity,
  initialPrefs: <String, Object>{_key: stored},
  overrides: <Override>[
    _refs.overrideWith((ref) => refs),
    repoRefsProvider(_identity).overrideWith((Ref ref) => ref.watch(_refs)),
  ],
);

void main() {
  testWidgets('a stored branch that no longer exists is dropped on mount', (
    tester,
  ) async {
    final PumpedWorkspace pumped = await _pump(
      tester,
      refs: _snapshot(<RefInfo>[_branch('main', isHead: true), _branch('wip')]),
      stored: <String>['refs/heads/gone', 'refs/heads/wip'],
    );
    await tester.pump();

    expect(
      pumped.container.read(graphBranchFilterProvider(_identity)),
      <String>['refs/heads/wip'],
    );
  });

  testWidgets('a branch deleted while the screen is open is dropped', (
    tester,
  ) async {
    final PumpedWorkspace pumped = await _pump(
      tester,
      refs: _snapshot(<RefInfo>[_branch('main', isHead: true), _branch('wip')]),
      stored: <String>['refs/heads/main', 'refs/heads/wip'],
    );
    await tester.pump();

    pumped.container.read(_refs.notifier).state = _snapshot(<RefInfo>[
      _branch('main', isHead: true),
    ]);
    await tester.pump();

    expect(
      pumped.container.read(graphBranchFilterProvider(_identity)),
      <String>['refs/heads/main'],
    );
  });

  testWidgets('refs not loaded yet leave the stored list alone', (
    tester,
  ) async {
    final PumpedWorkspace pumped = await _pump(
      tester,
      refs: RefSnapshot.empty,
      stored: <String>['refs/heads/main', 'refs/heads/wip'],
    );
    await tester.pump();

    expect(
      pumped.container.read(graphBranchFilterProvider(_identity)),
      <String>['refs/heads/main', 'refs/heads/wip'],
    );
  });
}
