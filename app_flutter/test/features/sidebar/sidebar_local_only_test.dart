// The sidebar's "Local branches only" toggle, at the panel seam.
//
// Design: docs/claude-design-demo/sidebar-local-only-filter-spec.html (R1-R10,
// rulings D1-D4 of 2026-12-02). Each test pumps the real SidebarPanel against
// real providers; the toggle state is the persisted
// `sidebarLocalOnlyProvider`, seeded through SharedPreferences where a test
// needs it on at mount.
//
// Branch names are flat (no `/`) on purpose: a slash folds a row into a
// folder, folders start collapsed, and then "the row is not on screen" would
// prove the folder rule instead of the toggle.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/list_selection.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/data/models/stash_entry.dart';
import 'package:gbm_flutter/data/repositories/branch_repository.dart';
import 'package:gbm_flutter/data/repositories/branch_selection_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/data/repositories/sidebar_local_only_repository.dart';
import 'package:gbm_flutter/features/sidebar/sidebar_panel.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_repo_session.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');
const String _tooltip = 'Local branches only';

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

/// A fresh clone with HEAD detached: remote-only branches and a tag, no local
/// branch at all.
final RefSnapshot _remoteOnly = RefSnapshot(
  head: HeadInfo(
    kind: HeadKind.detached,
    branchName: '',
    fullRef: '',
    target: 'a' * 40,
  ),
  refs: <RefInfo>[
    _ref('askpass', RefKind.remoteBranch),
    _ref('v1', RefKind.tag),
  ],
  refCountGuardTripped: false,
  totalRefCount: 2,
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
  double width = 260,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    if (storedOn) 'sidebarLocalOnly:${_identity.workDir}': true,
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

Finder get _toggle => find.byTooltip(_tooltip);

Future<void> _tapToggle(WidgetTester tester) async {
  await tester.tap(_toggle);
  await tester.pumpAndSettle();
}

Future<void> _type(WidgetTester tester, String query) async {
  await tester.enterText(find.byType(TextField), query);
  await tester.pumpAndSettle();
}

ColorFilter? _iconFilter(WidgetTester tester) => tester
    .widget<SvgPicture>(
      find.descendant(of: _toggle, matching: find.byType(SvgPicture)),
    )
    .colorFilter;

ColorFilter _paint(Color c) => ColorFilter.mode(c, BlendMode.srcIn);

void main() {
  testWidgets('off by default: the toggle is there and remote-only rows are '
      'drawn', (tester) async {
    await _pump(tester);

    expect(_toggle, findsOneWidget);
    expect(find.text('askpass'), findsOneWidget);
    expect(find.text('wip'), findsOneWidget);
  });

  testWidgets('tapping it hides remote-only rows and keeps local ones, and '
      'records the choice', (tester) async {
    final ProviderContainer c = await _pump(tester);

    await _tapToggle(tester);

    expect(find.text('askpass'), findsNothing);
    expect(find.text('hotfix'), findsNothing);
    expect(find.text('wip'), findsOneWidget);
    expect(find.text('main'), findsOneWidget);
    expect(c.read(sidebarLocalOnlyProvider(_identity)), isTrue);
  });

  testWidgets('a stored "on" applies at mount, with no tap', (tester) async {
    await _pump(tester, storedOn: true);

    expect(find.text('askpass'), findsNothing);
    expect(find.text('wip'), findsOneWidget);
  });

  testWidgets('hits/total leaves the hidden rows out of the total (D2)', (
    tester,
  ) async {
    // 'wip' matches the branch and the stash message; nothing else.
    await _pump(tester);
    await _type(tester, 'wip');
    expect(find.text('2/6'), findsOneWidget);

    await _tapToggle(tester);
    expect(find.text('2/4'), findsOneWidget);
  });

  testWidgets('Esc clears the query and leaves the toggle on (D4)', (
    tester,
  ) async {
    final ProviderContainer c = await _pump(tester, storedOn: true);
    await _type(tester, 'wip');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(find.text('main'), findsOneWidget, reason: 'query cleared');
    expect(c.read(sidebarLocalOnlyProvider(_identity)), isTrue);
    expect(find.text('askpass'), findsNothing);
  });

  testWidgets('on with no local branch: "No local branches", and tags still '
      'show (R8)', (tester) async {
    await _pump(tester, refs: _remoteOnly, storedOn: true);

    expect(find.text('No local branches'), findsOneWidget);
    expect(find.text('No branches'), findsNothing);
    expect(find.text('v1'), findsOneWidget);
  });

  testWidgets('off, the same repository draws its remote-only row and no '
      'empty-state line', (tester) async {
    await _pump(tester, refs: _remoteOnly);

    expect(find.text('askpass'), findsOneWidget);
    expect(find.text('No local branches'), findsNothing);
  });

  testWidgets('the icon paints accent when on and textSecondary when off '
      '(.gbm-iconbtn / .active)', (tester) async {
    await _pump(tester);
    final GbmColors colors = tokensFor(GbmThemeVariant.darkTechnical);
    expect(_iconFilter(tester), _paint(colors.textSecondary));

    await _tapToggle(tester);
    expect(_iconFilter(tester), _paint(colors.accent));
  });

  testWidgets('turning it on drops a hidden remote-only row from the '
      'selection, and keeps the visible one (R7)', (tester) async {
    final ProviderContainer c = await _pump(tester);
    c.read(branchSelectionProvider(_identity).notifier).state =
        const ListSelection<String>().selectAll(<String>['askpass', 'wip']);
    await tester.pumpAndSettle();

    await _tapToggle(tester);

    expect(c.read(branchSelectionProvider(_identity)).items, <String>['wip']);
  });

  testWidgets('at the 180px minimum, with a query and its count showing, the '
      'toggle stays inside the panel and the field keeps a width', (
    tester,
  ) async {
    await _pump(tester, width: GbmLayout.sidebarMinWidth);
    await _type(tester, 'wip');

    expect(tester.takeException(), isNull);
    final Rect panel = tester.getRect(find.byType(SidebarPanel));
    final Rect button = tester.getRect(_toggle);
    expect(button.right, lessThanOrEqualTo(panel.right));
    expect(tester.getSize(find.byType(TextField)).width, greaterThan(0));
  });

  testWidgets('hovering the off toggle turns its icon textPrimary '
      '(.gbm-iconbtn:hover), and leaving restores textSecondary', (
    tester,
  ) async {
    await _pump(tester);
    final GbmColors colors = tokensFor(GbmThemeVariant.darkTechnical);
    final TestGesture mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);

    await mouse.moveTo(tester.getCenter(_toggle));
    await tester.pumpAndSettle();
    expect(_iconFilter(tester), _paint(colors.textPrimary));

    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(_iconFilter(tester), _paint(colors.textSecondary));
  });
}
