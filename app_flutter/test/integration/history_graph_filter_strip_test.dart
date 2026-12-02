// History's graph filter strip wired into the real CommitGraphView: shown
// while the graph branch list has anything in it, chips built from the live
// refs, × and Clear writing back to the list.
//
// Design: docs/claude-design-demo/sidebar-graph-branch-filter-spec.html R6
// (「Sidebar 隱藏、或選中的分支被篩掉時，這一列是唯一看得到「graph 正在過濾」的地方」),
// R10, G3, G8, I3.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/commit_meta.dart';
import 'package:gbm_flutter/data/models/graph_snapshot.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/data/models/signature.dart';
import 'package:gbm_flutter/data/repositories/branch_repository.dart';
import 'package:gbm_flutter/data/repositories/graph_branch_filter_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/features/history_graph/commit_graph_view.dart';
import 'package:gbm_flutter/features/history_graph/widgets/graph_branch_filter_strip.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/gbm_tag_chip.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_repo_session.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');
const String _oid = 'abc12345def67890abc12345def67890abc12345';
const String _author = 'Ada Lovelace';

RepoSessionState _state() => RepoSessionState(
  isOpen: true,
  graph: const GraphSnapshotView(
    rows: <GraphRow>[
      GraphRow(
        parentOffset: 0,
        edgeOffset: 0,
        commitTime: 0,
        lane: 0,
        color: 0,
        flags: 0,
      ),
    ],
    oidsHex: <String>[_oid],
    parentPool: <int>[],
    laneCount: 1,
    complete: true,
    truncated: false,
    edges: <GraphEdge>[],
  ),
  commitMetaCache: <String, CommitMeta>{
    _oid: const CommitMeta(
      oid: _oid,
      tree: 'b',
      parents: <String>[],
      author: Signature(
        name: _author,
        email: 'a@b.c',
        when: 0,
        tzOffsetMinutes: 0,
      ),
      committer: Signature(
        name: _author,
        email: 'a@b.c',
        when: 0,
        tzOffsetMinutes: 0,
      ),
      subject: 'A commit',
      body: '',
      signedCommit: false,
    ),
  },
);

RefInfo _ref(String name, RefKind kind, {bool isHead = false}) {
  final String fullName = switch (kind) {
    RefKind.localBranch => 'refs/heads/$name',
    RefKind.remoteBranch => 'refs/remotes/origin/$name',
    _ => 'refs/tags/$name',
  };
  return RefInfo(
    fullName: fullName,
    shortName: kind == RefKind.remoteBranch ? 'origin/$name' : name,
    kind: kind,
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
}

/// Two local branches, two remote-only ones, one tag, one stash.
final RefSnapshot _mixed = RefSnapshot(
  head: HeadInfo(
    kind: HeadKind.branch,
    branchName: 'main',
    fullRef: 'refs/heads/main',
    target: 'a' * 40,
  ),
  refs: <RefInfo>[
    _ref('main', RefKind.localBranch, isHead: true),
    _ref('wip', RefKind.localBranch),
    _ref('askpass', RefKind.remoteBranch),
    _ref('hotfix', RefKind.remoteBranch),
    _ref('v1', RefKind.tag),
  ],
  refCountGuardTripped: false,
  totalRefCount: 5,
);

Future<ProviderContainer> _pump(
  WidgetTester tester, {
  List<String> graph = const <String>[],
}) async {
  tester.view.physicalSize = const Size(1400, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  SharedPreferences.setMockInitialValues(<String, Object>{
    'graphBranchFilter:${_identity.workDir}': graph,
  });
  final SharedPreferences prefs = await SharedPreferences.getInstance();
  final ProviderContainer container = ProviderContainer(
    overrides: <Override>[
      sharedPreferencesProvider.overrideWithValue(prefs),
      repoRefsProvider(_identity).overrideWithValue(_mixed),
      repoSessionProvider(
        _identity,
      ).overrideWith((ref) => FakeRepoSessionController(_identity, _state())),
    ],
  );
  addTearDown(container.dispose);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
        home: Scaffold(body: CommitGraphView(identity: _identity)),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

List<String> _list(ProviderContainer c) =>
    c.read(graphBranchFilterProvider(_identity));

Finder _chip(String label) => find.descendant(
  of: find.byType(GraphBranchFilterStrip),
  matching: find.ancestor(
    of: find.text(label),
    matching: find.byType(GbmTagChip),
  ),
);

void main() {
  testWidgets('an empty list: no strip', (tester) async {
    await _pump(tester);

    expect(find.byType(GraphBranchFilterStrip), findsNothing);
  });

  testWidgets('a listed branch: the strip sits right under the search row '
      '(G3)', (tester) async {
    await _pump(tester, graph: <String>['refs/heads/wip']);

    expect(
      tester.getRect(find.byType(GraphBranchFilterStrip)).top,
      tester
          .getRect(find.byKey(const ValueKey<String>('history-search-field')))
          .bottom,
    );
  });

  testWidgets('the count is listed over every branch, local and remote-only '
      '(G8)', (tester) async {
    await _pump(tester, graph: <String>['refs/heads/wip']);

    expect(find.text('1/4'), findsOneWidget);
  });

  testWidgets('chips take their label and colour from the refs: remote keeps '
      'origin/, HEAD is current, in list order (I3)', (tester) async {
    await _pump(
      tester,
      graph: <String>['refs/remotes/origin/askpass', 'refs/heads/main'],
    );

    final GbmTagChip remote = tester.widget<GbmTagChip>(
      _chip('origin/askpass'),
    );
    final GbmTagChip head = tester.widget<GbmTagChip>(_chip('main'));
    expect(remote.kind, RefKind.remoteBranch);
    expect(head.isCurrent, isTrue);
    expect(
      tester.getTopLeft(_chip('origin/askpass')).dx,
      lessThan(tester.getTopLeft(_chip('main')).dx),
    );
  });

  testWidgets('× takes one branch out of the list', (tester) async {
    final ProviderContainer c = await _pump(
      tester,
      graph: <String>['refs/heads/main', 'refs/heads/wip'],
    );

    await tester.tap(
      find.descendant(of: _chip('wip'), matching: find.text('×')),
    );
    await tester.pumpAndSettle();

    expect(_list(c), <String>['refs/heads/main']);
  });

  testWidgets('Clear empties the list and the strip goes (R10)', (
    tester,
  ) async {
    final ProviderContainer c = await _pump(
      tester,
      graph: <String>['refs/heads/main', 'refs/heads/wip'],
    );

    await tester.tap(
      find.descendant(
        of: find.byType(GraphBranchFilterStrip),
        matching: find.text('Clear'),
      ),
    );
    await tester.pumpAndSettle();

    expect(_list(c), isEmpty);
    expect(find.byType(GraphBranchFilterStrip), findsNothing);
  });

  testWidgets('a listed name the refs no longer hold still gets a chip, from '
      'its own name, until the prune takes it out (I8)', (tester) async {
    await _pump(
      tester,
      graph: <String>['refs/heads/gone', 'refs/remotes/origin/old'],
    );

    expect(find.text('2/4'), findsOneWidget);
    expect(tester.widget<GbmTagChip>(_chip('gone')).kind, RefKind.localBranch);
    expect(
      tester.widget<GbmTagChip>(_chip('origin/old')).kind,
      RefKind.remoteBranch,
    );
  });
}
