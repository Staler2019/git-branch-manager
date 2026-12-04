// The sidebar's graph bar, on its own: count, Add N to graph, Clear.
//
// Design: docs/claude-design-demo/sidebar-graph-branch-filter-spec.html R9,
// R10, G8 (`Graph n/總數`), G11 (narrow: `Add N` plus a tooltip), I6 (shape of
// the shipped multi-select bar, branch_selection_action_bar.dart, taken
// whole). Rulings 2026-12-03.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/features/sidebar/widgets/graph_branch_list_bar.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/tokens.dart';

final GbmColors _colors = tokensFor(GbmThemeVariant.darkTechnical);

class _Calls {
  int adds = 0;
  int clears = 0;
}

Future<_Calls> _pump(
  WidgetTester tester, {
  int count = 1,
  int total = 4,
  int addCount = 2,
  // Wide enough for the full label in test-font terms: the test font draws
  // every glyph fontSize wide (TEST-canvas-is-800x600), ~333px here.
  double width = 420,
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
            height: 24,
            child: GraphBranchListBar(
              count: count,
              total: total,
              addCount: addCount,
              onAdd: () => calls.adds++,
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

Color? _textColor(WidgetTester tester, String text) =>
    tester.widget<Text>(find.text(text)).style?.color;

void main() {
  testWidgets('says Graph and n/total (G8)', (tester) async {
    await _pump(tester, count: 1, total: 4);

    expect(find.text('Graph'), findsOneWidget);
    expect(find.text('1/4'), findsOneWidget);
  });

  testWidgets('Add N to graph calls onAdd once (R9)', (tester) async {
    final _Calls calls = await _pump(tester, addCount: 2);

    await tester.tap(find.text('Add 2 to graph'));
    await tester.pumpAndSettle();

    expect(calls.adds, 1);
  });

  testWidgets('nothing to add, no Add button', (tester) async {
    await _pump(tester, addCount: 0);

    expect(find.textContaining('Add'), findsNothing);
  });

  testWidgets('Clear calls onClear once, and is absent for an empty list '
      '(R10)', (tester) async {
    final _Calls calls = await _pump(tester, count: 2);
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(calls.clears, 1);

    await _pump(tester, count: 0);
    expect(find.text('Clear'), findsNothing);
  });

  testWidgets('colours and frame are the multi-select bar\'s (I6)', (
    tester,
  ) async {
    await _pump(tester, count: 1, addCount: 1);

    expect(_textColor(tester, 'Graph'), _colors.textSecondary);
    expect(_textColor(tester, '1/4'), _colors.textSecondary);
    expect(_textColor(tester, 'Add 1 to graph'), _colors.textSecondary);
    expect(_textColor(tester, 'Clear'), _colors.textSecondary);
    expect(
      tester.widget<Text>(find.text('Graph')).style?.fontSize,
      GbmTypography.textXs,
    );

    final BoxDecoration box =
        tester
                .widget<DecoratedBox>(
                  find
                      .descendant(
                        of: find.byType(GraphBranchListBar),
                        matching: find.byType(DecoratedBox),
                      )
                      .first,
                )
                .decoration
            as BoxDecoration;
    expect(box.color, _colors.surfacePanelRaised);
    expect(box.border, Border(top: BorderSide(color: _colors.borderSubtle)));
  });

  testWidgets('wide enough: Graph is drawn whole, not ellipsized', (
    tester,
  ) async {
    // Found by running the app (G3, sidebar ~250 wide): `Graph`, the count
    // and the Spacer were three flex children splitting what the buttons
    // left, so `Graph` got a third and drew as `Gr…` beside room to spare.
    // `find.text` matches the string, not what is painted; read the
    // paragraph.
    await _pump(tester, count: 1, total: 4, addCount: 1);

    final RenderParagraph graph = tester.renderObject<RenderParagraph>(
      find.text('Graph'),
    );
    expect(graph.didExceedMaxLines, isFalse);
  });

  testWidgets('wide enough: the full label, no tooltip', (tester) async {
    await _pump(tester, addCount: 1);

    expect(find.text('Add 1 to graph'), findsOneWidget);
    expect(find.byTooltip('Add 1 to graph'), findsNothing);
  });

  testWidgets('at the 180px sidebar minimum the label shortens to Add N, '
      'the full text moves to a tooltip, and Clear stays inside (G11)', (
    tester,
  ) async {
    await _pump(
      tester,
      count: 1,
      addCount: 1,
      width: GbmLayout.sidebarMinWidth,
    );

    expect(tester.takeException(), isNull);
    expect(find.text('Add 1'), findsOneWidget);
    expect(find.byTooltip('Add 1 to graph'), findsOneWidget);
    expect(
      tester.getRect(find.text('Clear')).right,
      lessThanOrEqualTo(tester.getRect(find.byType(GraphBranchListBar)).right),
    );
  });
}
