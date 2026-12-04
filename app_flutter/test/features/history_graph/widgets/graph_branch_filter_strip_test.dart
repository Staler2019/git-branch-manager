// History's graph filter strip, on its own: Graph n/total, one chip per listed
// branch with a ×, and Clear.
//
// Design: docs/claude-design-demo/sidebar-graph-branch-filter-spec.html R6,
// R10, G3 (chips under the History search row, each with ×, Clear on the
// right), G8 (`Graph n/總數`), I3 (`_RevisionBanner`'s fill, padding, size and
// colour; wrap, gap 4, bottom rule; chip label rules). Rulings 2026-12-03:
// 「其他裁決可照你建議」.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/features/history_graph/widgets/graph_branch_filter_strip.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/gbm_tag_chip.dart';

final GbmColors _colors = tokensFor(GbmThemeVariant.darkTechnical);

const List<GraphFilterChipEntry> _entries = <GraphFilterChipEntry>[
  GraphFilterChipEntry(
    fullName: 'refs/heads/main',
    label: 'main',
    kind: RefKind.localBranch,
    isCurrent: true,
  ),
  GraphFilterChipEntry(
    fullName: 'refs/remotes/origin/askpass',
    label: 'origin/askpass',
    kind: RefKind.remoteBranch,
  ),
];

class _Calls {
  final List<String> removed = <String>[];
  int clears = 0;
}

Future<_Calls> _pump(
  WidgetTester tester, {
  List<GraphFilterChipEntry> entries = _entries,
  int total = 4,
  double width = 600,
}) async {
  final _Calls calls = _Calls();
  await tester.pumpWidget(
    MaterialApp(
      theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: GraphBranchFilterStrip(
              entries: entries,
              total: total,
              onRemove: calls.removed.add,
              onClear: () => calls.clears++,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return calls;
}

Finder _chip(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(GbmTagChip));

void main() {
  testWidgets('says Graph and n/total, the count in mono (G8, I3)', (
    tester,
  ) async {
    await _pump(tester);

    expect(find.text('Graph'), findsOneWidget);
    final Text count = tester.widget<Text>(find.text('2/4'));
    expect(count.style?.fontFamily, GbmTypography.fontMono);
  });

  testWidgets('one ref-coloured chip per entry; HEAD is the current chip', (
    tester,
  ) async {
    await _pump(tester);

    final GbmTagChip main = tester.widget<GbmTagChip>(_chip('main'));
    final GbmTagChip remote = tester.widget<GbmTagChip>(
      _chip('origin/askpass'),
    );
    expect(main.kind, RefKind.localBranch);
    expect(main.isCurrent, isTrue);
    expect(remote.kind, RefKind.remoteBranch);
    expect(remote.isCurrent, isFalse);
  });

  testWidgets('a chip\'s × removes that branch, once', (tester) async {
    final _Calls calls = await _pump(tester);

    await tester.tap(
      find.descendant(of: _chip('origin/askpass'), matching: find.text('×')),
    );
    await tester.pumpAndSettle();

    expect(calls.removed, <String>['refs/remotes/origin/askpass']);
  });

  testWidgets('Clear empties the list, once (R10)', (tester) async {
    final _Calls calls = await _pump(tester);

    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();

    expect(calls.clears, 1);
  });

  testWidgets('frame is _RevisionBanner\'s plus a bottom rule (I3)', (
    tester,
  ) async {
    await _pump(tester);

    final Container frame = tester.widget<Container>(
      find
          .descendant(
            of: find.byType(GraphBranchFilterStrip),
            matching: find.byType(Container),
          )
          .first,
    );
    final BoxDecoration box = frame.decoration! as BoxDecoration;
    expect(box.color, _colors.surfacePanelRaised);
    expect(box.border, Border(bottom: BorderSide(color: _colors.borderSubtle)));
    expect(
      frame.padding,
      const EdgeInsets.symmetric(
        horizontal: GbmSpacing.space3,
        vertical: GbmSpacing.space1,
      ),
    );
    for (final String t in <String>['Graph', '2/4', 'Clear']) {
      final TextStyle? s = tester.widget<Text>(find.text(t)).style;
      expect(s?.fontSize, GbmTypography.textXs, reason: t);
      expect(s?.color, _colors.textSecondary, reason: t);
    }
  });

  testWidgets('Clear sits at the right edge, centred on its line like the '
      'chips (G3; `.h-strip` align-items:center, `.clear` margin-left:auto)', (
    tester,
  ) async {
    await _pump(tester);

    final double stripRight = tester
        .getRect(find.byType(GraphBranchFilterStrip))
        .right;
    final Rect clear = tester.getRect(find.text('Clear'));
    expect(clear.right, moreOrLessEquals(stripRight - GbmSpacing.space3));
    expect(
      clear.center.dy,
      moreOrLessEquals(tester.getRect(_chip('main')).center.dy),
    );
  });

  testWidgets('wrapped: Clear rides the last line, and the lines above use '
      'the full width -- no column is kept for it (G3)', (tester) async {
    await _pump(
      tester,
      width: 300,
      entries: <GraphFilterChipEntry>[
        for (int i = 0; i < 8; i++)
          GraphFilterChipEntry(
            fullName: 'refs/heads/f$i',
            label: 'f$i',
            kind: RefKind.localBranch,
          ),
      ],
      total: 9,
    );

    final Rect clear = tester.getRect(find.text('Clear'));
    final Rect last = tester.getRect(_chip('f7'));
    expect(clear.center.dy, moreOrLessEquals(last.center.dy));
    // Lines are `gap:4px` apart, like the items on a line (I3).
    final Rect first = tester.getRect(_chip('f0'));
    final Rect nextLine = <Rect>[
      for (int i = 0; i < 8; i++) tester.getRect(_chip('f$i')),
    ].firstWhere((Rect r) => r.top > first.top);
    expect(nextLine.top - first.bottom, moreOrLessEquals(GbmSpacing.space1));
    final double firstLineRight = <double>[
      for (int i = 0; i < 8; i++)
        if (tester.getRect(_chip('f$i')).top == tester.getRect(_chip('f0')).top)
          tester.getRect(_chip('f$i')).right,
    ].reduce((double a, double b) => a > b ? a : b);
    expect(firstLineRight, greaterThan(clear.left));
  });

  testWidgets('too many chips for one line wrap instead of overflowing (I3)', (
    tester,
  ) async {
    await _pump(
      tester,
      width: 260,
      entries: <GraphFilterChipEntry>[
        for (int i = 0; i < 6; i++)
          GraphFilterChipEntry(
            fullName: 'refs/heads/feature-$i',
            label: 'feature-$i',
            kind: RefKind.localBranch,
          ),
      ],
      total: 9,
    );

    expect(tester.takeException(), isNull);
    expect(
      tester.getTopLeft(_chip('feature-5')).dy,
      greaterThan(tester.getTopLeft(_chip('feature-0')).dy),
    );
    expect(
      tester.getRect(_chip('feature-5')).right,
      lessThanOrEqualTo(
        tester.getRect(find.byType(GraphBranchFilterStrip)).right,
      ),
    );
  });

  testWidgets('a branch name wider than the strip keeps its whole pill, like '
      'the spec\'s `.chip { white-space:nowrap }`, and throws nothing', (
    tester,
  ) async {
    const String long = 'feature/a-very-long-branch-name-that-cannot-fit';
    await _pump(
      tester,
      width: 200,
      entries: const <GraphFilterChipEntry>[
        GraphFilterChipEntry(
          fullName: 'refs/heads/$long',
          label: long,
          kind: RefKind.localBranch,
        ),
      ],
    );

    expect(tester.takeException(), isNull);
    expect(
      tester.getRect(_chip(long)).width,
      moreOrLessEquals(
        tester.getRect(find.text(long)).width +
            tester.getRect(find.text('×')).width +
            GbmSpacing.space1 +
            2 * GbmSpacing.space2 +
            2,
      ),
    );
  });
}
