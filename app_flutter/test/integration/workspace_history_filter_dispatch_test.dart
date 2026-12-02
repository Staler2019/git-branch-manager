// The seam from historyFilterRequestProvider to gbm_history_set_filter:
// WorkspaceScreen's debounced dispatcher -> the controller, plus the one
// thing that must *not* reach it: the sidebar's search box.
//
// Design: docs/claude-design-demo/sidebar-graph-branch-filter-spec.html R1
// (「search只做查詢，不做filter」, 2026-12-02). The dispatcher tests drive the
// request directly through [_request], so they hold whatever later feeds the
// provider.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/data/repositories/branch_filter_repository.dart';
import 'package:gbm_flutter/data/repositories/branch_repository.dart';
import 'package:gbm_flutter/data/repositories/graph_branch_filter_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/features/history_graph/graph_filter_convergence.dart';

import '../support/fake_repo_session.dart';
import '../support/pump_workspace.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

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

final RefSnapshot _refs = RefSnapshot(
  head: HeadInfo(
    kind: HeadKind.branch,
    branchName: 'main',
    fullRef: 'refs/heads/main',
    target: 'a' * 40,
  ),
  refs: <RefInfo>[
    _branch('main', isHead: true),
    _branch('feature/graph-lanes'),
    _branch('feature/graph-columns'),
  ],
  refCountGuardTripped: false,
  totalRefCount: 3,
);

/// Every setHistoryFilter the controller actually received.
List<FakeCommand> _filterCalls(FakeRepoSessionController controller) =>
    controller.commandLog
        .where((FakeCommand c) => c.name == 'setHistoryFilter')
        .toList();

const HistoryFilterRequest _lanes = HistoryFilterRequest(
  includeRefs: <String>['refs/heads/feature/graph-lanes'],
  noMerges: false,
);
const HistoryFilterRequest _columns = HistoryFilterRequest(
  includeRefs: <String>['refs/heads/feature/graph-columns'],
  noMerges: false,
);

/// Stands in for whatever feeds [historyFilterRequestProvider].
final StateProvider<HistoryFilterRequest> _request =
    StateProvider<HistoryFilterRequest>((ref) => HistoryFilterRequest.none);

Future<PumpedWorkspace> _pumpReal(WidgetTester tester) => pumpWorkspace(
  tester,
  identity: _identity,
  overrides: <Override>[repoRefsProvider(_identity).overrideWithValue(_refs)],
);

Future<PumpedWorkspace> _pump(
  WidgetTester tester, {
  HistoryFilterRequest initial = HistoryFilterRequest.none,
}) => pumpWorkspace(
  tester,
  identity: _identity,
  overrides: <Override>[
    repoRefsProvider(_identity).overrideWithValue(_refs),
    _request.overrideWith((ref) => initial),
    historyFilterRequestProvider(_identity)
        .overrideWith((Ref ref) => ref.watch(_request)),
  ],
);

/// One change, with no time for the debounce to elapse.
Future<void> _setWithoutSettling(
  WidgetTester tester,
  PumpedWorkspace pumped,
  HistoryFilterRequest request,
) async {
  pumped.container.read(_request.notifier).state = request;
  await tester.pump(const Duration(milliseconds: 20));
}

/// Sets the request and lets the debounce elapse.
Future<void> _set(
  WidgetTester tester,
  PumpedWorkspace pumped,
  HistoryFilterRequest request,
) async {
  pumped.container.read(_request.notifier).state = request;
  await tester.pump();
  await tester.pump(kHistoryFilterDebounce + const Duration(milliseconds: 1));
}

Future<void> _type(
  WidgetTester tester,
  PumpedWorkspace pumped,
  String query,
) async {
  pumped.container.read(branchFilterQueryProvider(_identity).notifier).state =
      query;
  await tester.pump();
  await tester.pump(kHistoryFilterDebounce + const Duration(milliseconds: 1));
}

void main() {
  testWidgets('picking a branch sends it with its upstream, merges kept '
      '(R4)', (tester) async {
    final RefInfo tracked = RefInfo(
      fullName: 'refs/heads/main',
      shortName: 'main',
      kind: RefKind.localBranch,
      target: 'a' * 40,
      upstream: 'refs/remotes/origin/main',
      ahead: 0,
      behind: 1,
      hasTrackingInfo: true,
      isGone: false,
      isHead: true,
      isSymbolic: false,
      worktreePath: '',
    );
    final PumpedWorkspace pumped = await pumpWorkspace(
      tester,
      identity: _identity,
      overrides: <Override>[
        repoRefsProvider(_identity).overrideWithValue(
          RefSnapshot(
            head: _refs.head,
            refs: <RefInfo>[tracked, _branch('feature/graph-lanes')],
            refCountGuardTripped: false,
            totalRefCount: 2,
          ),
        ),
      ],
    );
    await pumped.container
        .read(graphBranchFilterProvider(_identity).notifier)
        .toggle('refs/heads/main');
    await tester.pump();
    await tester.pump(kHistoryFilterDebounce + const Duration(milliseconds: 1));

    expect(_filterCalls(pumped.controller).length, 1);
    final FakeCommand call = _filterCalls(pumped.controller).single;
    expect(call.args['includeRefs'], <String>[
      'refs/heads/main',
      'refs/remotes/origin/main',
    ]);
    expect(call.args['noMerges'], isFalse);
  });

  testWidgets('a query matching exactly one branch leaves the graph alone '
      '(R1)', (tester) async {
    final PumpedWorkspace pumped = await _pumpReal(tester);
    await _type(tester, pumped, 'graph-lanes');
    await _type(tester, pumped, 'graph');
    await _type(tester, pumped, '');

    expect(_filterCalls(pumped.controller), isEmpty);
  });

  testWidgets('a query that outlived its session sends nothing on mount (R1)', (
    tester,
  ) async {
    await pumpWorkspace(
      tester,
      identity: _identity,
      overrides: <Override>[
        repoRefsProvider(_identity).overrideWithValue(_refs),
        branchFilterQueryProvider(_identity)
            .overrideWith((Ref ref) => 'graph-lanes'),
      ],
    ).then((PumpedWorkspace pumped) async {
      await tester.pump();
      expect(_filterCalls(pumped.controller), isEmpty);
    });
  });

  testWidgets('a new request is sent once, as given', (tester) async {
    final PumpedWorkspace pumped = await _pump(tester);
    await _set(tester, pumped, _lanes);

    expect(_filterCalls(pumped.controller).length, 1);
    final FakeCommand call = _filterCalls(pumped.controller).single;
    expect(call.args['includeRefs'], <String>[
      'refs/heads/feature/graph-lanes',
    ]);
    expect(call.args['firstParentOnly'], isFalse);
    expect(call.args['noMerges'], isFalse);
  });

  testWidgets('going back to none is sent, so the walk widens again', (
    tester,
  ) async {
    final PumpedWorkspace pumped = await _pump(tester);
    await _set(tester, pumped, _lanes);
    await _set(tester, pumped, HistoryFilterRequest.none);

    expect(_filterCalls(pumped.controller).length, 2);
    expect(_filterCalls(pumped.controller).last.args['includeRefs'], isEmpty);
  });

  testWidgets('a rapid A -> B -> A is one walk, not three', (tester) async {
    // What the debounce is for: three *different* values each reach the
    // listener, so only the timer can collapse them.
    final PumpedWorkspace pumped = await _pump(tester);
    for (final HistoryFilterRequest r in <HistoryFilterRequest>[
      _lanes,
      _columns,
      _lanes,
    ]) {
      await _setWithoutSettling(tester, pumped, r);
    }
    await tester.pump(kHistoryFilterDebounce + const Duration(milliseconds: 1));

    expect(_filterCalls(pumped.controller).length, 1);
    expect(_filterCalls(pumped.controller).single.args['includeRefs'], <String>[
      'refs/heads/feature/graph-lanes',
    ]);
  });

  testWidgets('a round trip back to the filter in force sends nothing new', (
    tester,
  ) async {
    // The comparison against the last request *sent* is what stops this one:
    // `ref.listen` fired twice with two different values.
    final PumpedWorkspace pumped = await _pump(tester);
    await _set(tester, pumped, _lanes);
    for (final HistoryFilterRequest r in <HistoryFilterRequest>[
      _columns,
      _lanes,
    ]) {
      await _setWithoutSettling(tester, pumped, r);
    }
    await tester.pump(kHistoryFilterDebounce + const Duration(milliseconds: 1));

    expect(_filterCalls(pumped.controller).length, 1);
  });

  testWidgets('none on mount never dispatches at all', (tester) async {
    // A session opens unfiltered; sending none would restart the walk that
    // just finished.
    final PumpedWorkspace pumped = await _pump(tester);
    await tester.pump(kHistoryFilterDebounce + const Duration(milliseconds: 1));

    expect(_filterCalls(pumped.controller), isEmpty);
  });

  testWidgets('a request already in force at mount is sent', (tester) async {
    // `ref.listen` never fires for the value present when it registers, and a
    // fresh C++ session starts unfiltered -- so a filter that outlived its
    // session has to be re-sent by _syncHistoryFilter.
    final PumpedWorkspace pumped = await _pump(tester, initial: _lanes);
    await tester.pump();

    expect(_filterCalls(pumped.controller).length, 1);
    expect(_filterCalls(pumped.controller).single.args['includeRefs'], <String>[
      'refs/heads/feature/graph-lanes',
    ]);
  });
}
