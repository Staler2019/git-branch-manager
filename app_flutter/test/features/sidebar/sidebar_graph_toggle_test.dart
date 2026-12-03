// The graph buttons wired into the real SidebarPanel: which rows get one,
// what they write to the graph branch list, and that "Local branches only"
// leaves the list alone.
//
// Also the shared 24px slot under the filter box (G10-A): the graph bar's
// Add N to graph / Clear, and the multi-select bar taking the slot over.
//
// Design: docs/claude-design-demo/sidebar-graph-branch-filter-spec.html R2,
// R9, R10, G10
// (branch rows, local / remote-only / HEAD), R5 (「點擊local branch icon也不清除
// remote only branch 的filter狀態」), I5 (no button on tags or stashes).
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/list_selection.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/data/models/stash_entry.dart';
import 'package:gbm_flutter/data/repositories/branch_repository.dart';
import 'package:gbm_flutter/data/repositories/branch_selection_repository.dart';
import 'package:gbm_flutter/data/repositories/graph_branch_filter_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/features/sidebar/sidebar_panel.dart';
import 'package:gbm_flutter/features/sidebar/widgets/branch_tree_item.dart';
import 'package:gbm_flutter/features/sidebar/widgets/graph_branch_list_bar.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_repo_session.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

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

const StashEntry _stash = StashEntry(
  index: 0,
  message: 'WIP on main',
  oid: 'b',
  timestamp: 0,
);

Future<ProviderContainer> _pump(
  WidgetTester tester, {
  RefSnapshot? refs,
  bool storedOn = false,
  List<String> graph = const <String>[],
  double width = 260,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    if (storedOn) 'sidebarLocalOnly:${_identity.workDir}': true,
    'graphBranchFilter:${_identity.workDir}': graph,
  });
  final SharedPreferences prefs = await SharedPreferences.getInstance();
  final ProviderContainer container = ProviderContainer(
    overrides: <Override>[
      sharedPreferencesProvider.overrideWithValue(prefs),
      repoRefsProvider(_identity).overrideWithValue(refs ?? _mixed),
      repoSessionProvider(_identity).overrideWith(
        (ref) => FakeRepoSessionController(
          _identity,
          const RepoSessionState(isOpen: true, stashes: <StashEntry>[_stash]),
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              height: 700,
              child: SidebarPanel(identity: _identity, filterFocusNode: null),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

Finder _rowOf(String name) =>
    find.ancestor(of: find.text(name), matching: find.byType(BranchTreeItem));

Finder _buttonIn(String name, String tooltip) =>
    find.descendant(of: _rowOf(name), matching: find.byTooltip(tooltip));

Future<void> _hoverAndClick(WidgetTester tester, String name) async {
  final TestGesture mouse = await tester.createGesture(
    kind: PointerDeviceKind.mouse,
  );
  addTearDown(mouse.removePointer);
  await mouse.addPointer(location: tester.getCenter(find.text(name)));
  await tester.pumpAndSettle();
  final Offset at = tester.getCenter(_buttonIn(name, 'Show in graph'));
  await mouse.moveTo(at);
  await mouse.down(at);
  await mouse.up();
  await tester.pumpAndSettle();
}

List<String> _list(ProviderContainer c) =>
    c.read(graphBranchFilterProvider(_identity));

void main() {
  testWidgets('a local row adds its full ref name', (tester) async {
    final ProviderContainer c = await _pump(tester);
    await _hoverAndClick(tester, 'wip');

    expect(_list(c), <String>['refs/heads/wip']);
  });

  testWidgets('a remote-only row adds the remote ref, not the short name', (
    tester,
  ) async {
    final ProviderContainer c = await _pump(tester);
    await _hoverAndClick(tester, 'askpass');

    expect(_list(c), <String>['refs/remotes/origin/askpass']);
  });

  testWidgets('the HEAD row has one too (R2)', (tester) async {
    final ProviderContainer c = await _pump(tester);
    await _hoverAndClick(tester, 'main');

    expect(_list(c), <String>['refs/heads/main']);
  });

  testWidgets('a listed row says Remove, and clicking it takes it out', (
    tester,
  ) async {
    final ProviderContainer c = await _pump(
      tester,
      graph: <String>['refs/heads/wip', 'refs/heads/main'],
    );
    expect(_buttonIn('wip', 'Remove from graph'), findsOneWidget);

    await tester.tap(_buttonIn('wip', 'Remove from graph'));
    await tester.pumpAndSettle();

    expect(_list(c), <String>['refs/heads/main']);
  });

  testWidgets('tag rows get no button (I5)', (tester) async {
    await _pump(tester);

    expect(_buttonIn('v1', 'Show in graph'), findsNothing);
  });

  testWidgets('Local branches only hides a listed remote-only row and keeps '
      'it in the list (R5)', (tester) async {
    final ProviderContainer c = await _pump(
      tester,
      graph: <String>['refs/remotes/origin/askpass'],
      storedOn: true,
    );

    expect(find.text('askpass'), findsNothing);
    expect(_list(c), <String>['refs/remotes/origin/askpass']);
  });

  group('the shared slot (G10-A)', () {
    // The panel at a width where the bar's full `Add N to graph` fits in
    // test-font terms (every glyph fontSize wide); the 180px case is
    // graph_branch_list_bar_test.dart's.
    const double wide = 420;

    Future<void> type(WidgetTester tester, String query) async {
      await tester.enterText(find.byType(TextField), query);
      await tester.pumpAndSettle();
    }

    Future<void> tapText(WidgetTester tester, String text) async {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    testWidgets('nothing narrowed and an empty list: no graph bar', (
      tester,
    ) async {
      await _pump(tester, width: wide);

      expect(find.byType(GraphBranchListBar), findsNothing);
    });

    testWidgets('the bar sits in the slot, so showing it does not move the '
        'tree', (tester) async {
      await _pump(tester, width: wide);
      final double before = tester.getTopLeft(find.text('wip')).dy;

      await _pump(tester, width: wide, graph: <String>['refs/heads/wip']);
      expect(find.byType(GraphBranchListBar), findsOneWidget);
      expect(tester.getTopLeft(find.text('wip')).dy, before);
      expect(
        tester.getRect(find.byType(GraphBranchListBar)),
        tester.getRect(find.byKey(SidebarPanel.selectionSlotKey)),
      );
    });

    testWidgets('a search shows Add N for the rows it hits; HEAD, pinned or '
        'not, is not a hit (R9)', (tester) async {
      final ProviderContainer c = await _pump(tester, width: wide);
      await type(tester, 'wip');

      expect(find.text('0/4'), findsOneWidget);
      await tapText(tester, 'Add 1 to graph');

      expect(_list(c), <String>['refs/heads/wip']);
    });

    testWidgets('Add joins the list, never replaces it (R9 更正)', (
      tester,
    ) async {
      final ProviderContainer c = await _pump(
        tester,
        width: wide,
        graph: <String>['refs/heads/main'],
      );
      await type(tester, 'wip');
      await tapText(tester, 'Add 1 to graph');

      expect(_list(c), <String>['refs/heads/main', 'refs/heads/wip']);
    });

    testWidgets('hits already in the list are not counted; none left, no '
        'Add', (tester) async {
      await _pump(tester, width: wide, graph: <String>['refs/heads/wip']);
      await type(tester, 'wip');

      expect(find.textContaining('Add'), findsNothing);
      expect(find.text('1/4'), findsOneWidget);
    });

    testWidgets('Local branches only alone counts as narrowed: Add takes every '
        'local row (ruling 2026-12-03 「local 開關打開可見沒問題」)', (tester) async {
      final ProviderContainer c = await _pump(
        tester,
        width: wide,
        storedOn: true,
      );
      // The denominator is every branch, not the 2 rows the toggle leaves
      // (G8).
      expect(find.text('0/4'), findsOneWidget);
      await tapText(tester, 'Add 2 to graph');

      expect(_list(c), <String>['refs/heads/main', 'refs/heads/wip']);
    });

    testWidgets('Clear empties the list (R10)', (tester) async {
      final ProviderContainer c = await _pump(
        tester,
        width: wide,
        graph: <String>['refs/heads/main', 'refs/remotes/origin/askpass'],
      );
      await tapText(tester, 'Clear');

      expect(_list(c), isEmpty);
      expect(find.byType(GraphBranchListBar), findsNothing);
    });

    testWidgets('a multi-selection takes the slot over; clearing it brings '
        'the graph bar back (02b ③)', (tester) async {
      final ProviderContainer c = await _pump(
        tester,
        width: wide,
        graph: <String>['refs/heads/main'],
      );
      c.read(branchSelectionProvider(_identity).notifier).state =
          const ListSelection<String>().selectAll(<String>['main', 'wip']);
      await tester.pumpAndSettle();

      expect(find.text('2 selected'), findsOneWidget);
      expect(find.byType(GraphBranchListBar), findsNothing);

      c.read(branchSelectionProvider(_identity).notifier).state =
          const ListSelection<String>();
      await tester.pumpAndSettle();
      expect(find.byType(GraphBranchListBar), findsOneWidget);
    });
  });

  group('menus (G6, G7)', () {
    Future<void> rightClick(WidgetTester tester, String name) async {
      final TestGesture g = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      addTearDown(g.removePointer);
      await g.down(tester.getCenter(find.text(name)));
      await g.up();
      await tester.pumpAndSettle();
    }

    Future<void> tapText(WidgetTester tester, String text) async {
      await tester.tap(find.text(text).last);
      await tester.pumpAndSettle();
    }

    testWidgets('a local row: More actions → Show in graph adds it', (
      tester,
    ) async {
      final ProviderContainer c = await _pump(tester);
      await rightClick(tester, 'wip');
      await tapText(tester, 'More actions');
      await tapText(tester, 'Show in graph');

      expect(_list(c), <String>['refs/heads/wip']);
    });

    testWidgets('a listed local row: More actions → Remove from graph', (
      tester,
    ) async {
      final ProviderContainer c = await _pump(
        tester,
        graph: <String>['refs/heads/wip'],
      );
      await rightClick(tester, 'wip');
      await tapText(tester, 'More actions');
      await tapText(tester, 'Remove from graph');

      expect(_list(c), isEmpty);
    });

    testWidgets('a remote-only row: Show in graph on the top level adds the '
        'remote ref', (tester) async {
      final ProviderContainer c = await _pump(tester);
      await rightClick(tester, 'askpass');
      await tapText(tester, 'Show in graph');

      expect(_list(c), <String>['refs/remotes/origin/askpass']);
    });

    testWidgets('a multi-selection: More actions → Show in graph adds every '
        'selected branch, joining the list', (tester) async {
      final ProviderContainer c = await _pump(
        tester,
        graph: <String>['refs/remotes/origin/askpass'],
      );
      c.read(branchSelectionProvider(_identity).notifier).state =
          const ListSelection<String>().selectAll(<String>['main', 'wip']);
      await tester.pumpAndSettle();
      await rightClick(tester, 'wip');
      await tapText(tester, 'More actions');
      await tapText(tester, 'Show in graph');

      expect(_list(c), <String>[
        'refs/remotes/origin/askpass',
        'refs/heads/main',
        'refs/heads/wip',
      ]);
    });
  });
}
