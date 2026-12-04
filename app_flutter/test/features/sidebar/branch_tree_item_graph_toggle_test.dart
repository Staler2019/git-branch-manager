// The branch row's graph button: puts the branch in, or takes it out of, the
// History graph's branch list.
//
// Design: docs/claude-design-demo/sidebar-graph-branch-filter-spec.html R2,
// G1 (git-commit-horizontal), G2 (shown on row hover; always shown while
// listed), I1 (22x22, radius 4, icon 13, textTertiary), I2 (left of the ⋯
// slot), I3 (tooltips). Rulings 2026-12-03: 「其他裁決可照你建議」.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/features/sidebar/widgets/branch_tree_item.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/tokens.dart';

const String _show = 'Show in graph';
const String _remove = 'Remove from graph';

final RefInfo _wip = RefInfo(
  fullName: 'refs/heads/wip',
  shortName: 'wip',
  kind: RefKind.localBranch,
  target: 'a' * 40,
  isHead: false,
  isGone: false,
  upstream: '',
  ahead: 0,
  behind: 0,
  hasTrackingInfo: false,
  isSymbolic: false,
  worktreePath: '',
);

final GbmColors _colors = tokensFor(GbmThemeVariant.darkTechnical);

class _Counts {
  int toggles = 0;
  int selects = 0;
}

Future<_Counts> _pump(
  WidgetTester tester, {
  bool inGraph = false,
  bool withToggle = true,
  double width = 260,
}) async {
  final _Counts counts = _Counts();
  await tester.pumpWidget(
    MaterialApp(
      theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: BranchTreeItem(
              ref: _wip,
              onCheckout: () {},
              onSelect: (_) => counts.selects++,
              inGraph: inGraph,
              onToggleGraph: withToggle ? () => counts.toggles++ : null,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return counts;
}

Future<TestGesture> _mouse(WidgetTester tester) async {
  final TestGesture mouse = await tester.createGesture(
    kind: PointerDeviceKind.mouse,
  );
  addTearDown(mouse.removePointer);
  await mouse.addPointer(location: const Offset(2000, 2000));
  return mouse;
}

/// Whether the button is painted and hit-testable, read off the Visibility
/// that keeps its slot when it is not.
bool _shown(WidgetTester tester, String tooltip) => tester
    .widget<Visibility>(
      find.ancestor(
        of: find.byTooltip(tooltip),
        matching: find.byType(Visibility),
      ),
    )
    .visible;

ColorFilter? _iconPaint(WidgetTester tester, String tooltip) => tester
    .widget<SvgPicture>(
      find.descendant(
        of: find.byTooltip(tooltip),
        matching: find.byType(SvgPicture),
      ),
    )
    .colorFilter;

ColorFilter _paint(Color c) => ColorFilter.mode(c, BlendMode.srcIn);

void main() {
  testWidgets('no callback, no button: tag rows get none (I5)', (tester) async {
    await _pump(tester, withToggle: false);

    expect(find.byTooltip(_show), findsNothing);
    expect(find.byTooltip(_remove), findsNothing);
  });

  testWidgets('hidden until the row is hovered, and a click on its spot does '
      'nothing then (G2)', (tester) async {
    final _Counts counts = await _pump(tester);
    expect(_shown(tester, _show), isFalse);

    await tester.tapAt(tester.getCenter(find.byTooltip(_show)));
    await tester.pumpAndSettle();
    expect(counts.toggles, 0);
  });

  testWidgets('hovering the row shows it; clicking it toggles once and does '
      'not select the row', (tester) async {
    final _Counts counts = await _pump(tester);
    final TestGesture mouse = await _mouse(tester);
    await mouse.moveTo(
      tester.getTopLeft(find.byType(BranchTreeItem)) + const Offset(20, 13),
    );
    await tester.pumpAndSettle();
    expect(_shown(tester, _show), isTrue);

    await mouse.moveTo(tester.getCenter(find.byTooltip(_show)));
    await mouse.down(tester.getCenter(find.byTooltip(_show)));
    await mouse.up();
    await tester.pumpAndSettle();

    expect(counts.toggles, 1);
    expect(counts.selects, 0);
  });

  testWidgets('listed: always shown, says Remove, paints accent (G2, '
      '.gbm-iconbtn.active)', (tester) async {
    await _pump(tester, inGraph: true);

    expect(find.byTooltip(_show), findsNothing);
    expect(_shown(tester, _remove), isTrue);
    expect(_iconPaint(tester, _remove), _paint(_colors.accent));
  });

  testWidgets('idle icon is textTertiary, hovered textPrimary (I1, '
      '.gbm-iconbtn:hover)', (tester) async {
    await _pump(tester);
    final TestGesture mouse = await _mouse(tester);
    await mouse.moveTo(
      tester.getTopLeft(find.byType(BranchTreeItem)) + const Offset(20, 13),
    );
    await tester.pumpAndSettle();
    expect(_iconPaint(tester, _show), _paint(_colors.textTertiary));

    await mouse.moveTo(tester.getCenter(find.byTooltip(_show)));
    await tester.pumpAndSettle();
    expect(_iconPaint(tester, _show), _paint(_colors.textPrimary));
  });

  testWidgets('22x22, directly left of the ⋯ button (I1, I2)', (tester) async {
    await _pump(tester, inGraph: true);
    final Rect button = tester.getRect(find.byTooltip(_remove));
    final Rect more = tester.getRect(find.byTooltip('Branch actions'));

    expect(button.size, const Size(22, 22));
    expect(button.right, moreOrLessEquals(more.left));
    expect(button.center.dy, moreOrLessEquals(more.center.dy));
  });

  testWidgets('at the 180px minimum the button and ⋯ stay inside the row '
      '(S6)', (tester) async {
    await _pump(tester, inGraph: true, width: GbmLayout.sidebarMinWidth);

    expect(tester.takeException(), isNull);
    final Rect row = tester.getRect(find.byType(BranchTreeItem));
    expect(
      tester.getRect(find.byTooltip(_remove)).left,
      greaterThanOrEqualTo(row.left),
    );
    expect(
      tester.getRect(find.byTooltip('Branch actions')).right,
      lessThanOrEqualTo(row.right),
    );
    expect(tester.getSize(find.text('wip')).width, greaterThan(0));
  });
}
