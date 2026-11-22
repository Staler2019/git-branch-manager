// ReadOnlyFileDiffPane: History's and Compare's one-file diff, with the
// Working Copy's title-bar controls (user ruling 「history 跟compare 要補齊
// working copy 的 [2 file | unified] + Full file」, 「應該不用卡片樣式」).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/parsed_diff.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/data/repositories/diff_view_mode_repository.dart';
import 'package:gbm_flutter/features/diff/diff_page.dart';
import 'package:gbm_flutter/features/diff/side_by_side_diff_view.dart';
import 'package:gbm_flutter/features/diff/widgets/readonly_file_diff_pane.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/gbm_diff_header_bar.dart';
import 'package:gbm_flutter/widgets/gbm_icon_button.dart';
import 'package:shared_preferences/shared_preferences.dart';

DiffFile _file(int lines, {String text = 'x'}) => DiffFile(
  oldPath: 'a.txt',
  newPath: 'a.txt',
  kind: FileChangeKind.modified,
  oldMode: '100644',
  newMode: '100644',
  oldBlob: 'aaa',
  newBlob: 'bbb',
  binary: false,
  similarity: 0,
  addedLines: 1,
  removedLines: 0,
  displayPath: 'a.txt',
  hunks: <DiffHunk>[
    DiffHunk(
      oldStart: 1,
      oldCount: lines,
      newStart: 1,
      newCount: lines,
      heading: '',
      lines: <DiffLine>[
        DiffLine(kind: DiffLineKind.added, oldLine: 0, newLine: 1, text: text),
      ],
    ),
  ],
);

int _toggles = 0;
List<DiffViewMode> _modes = <DiffViewMode>[];

Future<void> _pump(
  WidgetTester tester, {
  DiffViewMode mode = DiffViewMode.unified,
  bool fullFile = false,
  DiffFile? full,
  Widget? banner,
  bool noFile = false,
}) async {
  _toggles = 0;
  _modes = <DiffViewMode>[];
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences prefs = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[sharedPreferencesProvider.overrideWithValue(prefs)],
      child: MaterialApp(
        theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
        home: Scaffold(
          body: ReadOnlyFileDiffPane(
            title: 'a.txt',
            file: noFile ? null : _file(3, text: 'normal'),
            fullDiffFile: full,
            banner: banner,
            fullFile: fullFile,
            fullFileMaxLines: 5000,
            mode: mode,
            onModeChanged: _modes.add,
            onToggleFullFile: () => _toggles++,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

GbmIconButton _fullFileButton(WidgetTester tester) => tester.widget(
  find.descendant(
    of: find.byType(GbmDiffHeaderBar),
    matching: find.byType(GbmIconButton),
  ),
);

void main() {
  testWidgets('`2 file` draws the two-column view, `unified` the one-column '
      'one', (tester) async {
    await _pump(tester, mode: DiffViewMode.sideBySide);
    expect(find.byType(SideBySideDiffView), findsOneWidget);
    expect(find.byType(DiffPage), findsNothing);

    await _pump(tester);
    expect(find.byType(DiffPage), findsOneWidget);
    expect(find.byType(SideBySideDiffView), findsNothing);
  });

  testWidgets('the switch reads `2 file` / `unified` and reports the pick', (
    tester,
  ) async {
    await _pump(tester);
    await tester.tap(find.text('2 file'));
    expect(_modes, <DiffViewMode>[DiffViewMode.sideBySide]);
    expect(find.text('unified'), findsOneWidget);
  });

  testWidgets('Full file on with the full diff landed draws the full diff', (
    tester,
  ) async {
    await _pump(
      tester,
      mode: DiffViewMode.sideBySide,
      fullFile: true,
      full: _file(40, text: 'whole'),
    );
    final SideBySideDiffView view = tester.widget(
      find.byType(SideBySideDiffView),
    );
    expect(view.diff.files.single.hunks.single.lines.single.text, 'whole');
    expect(_fullFileButton(tester).active, isTrue);
  });

  testWidgets('Full file button: pressed state and toggle', (tester) async {
    await _pump(tester);
    final GbmIconButton off = _fullFileButton(tester);
    expect(off.tooltip, 'Full file');
    expect(off.active, isFalse);
    off.onPressed!();
    expect(_toggles, 1);
  });

  testWidgets('over the cap the button is disabled with its reason and the '
      'normal diff is drawn', (tester) async {
    await _pump(tester, fullFile: true, full: _file(5001, text: 'whole'));
    final GbmIconButton b = _fullFileButton(tester);
    expect(b.tooltip, 'File too large for full view');
    expect(b.onPressed, isNull);
    expect(b.active, isFalse);
    final DiffPage page = tester.widget(find.byType(DiffPage));
    expect(page.diff.files.single.hunks.single.lines.single.text, 'normal');
  });

  // Every caller is read-only -- History and Compare both ways (user
  // ruling 「實際上是唯讀，就加上」) -- so the pane says so unconditionally.
  testWidgets('says 唯讀 after the path, in text-tertiary', (tester) async {
    await _pump(tester);
    final Finder label = find.descendant(
      of: find.byType(GbmDiffHeaderBar),
      matching: find.text('唯讀'),
    );
    expect(label, findsOneWidget);
    final Text text = tester.widget<Text>(label);
    expect(text.style!.color, tester.element(label).gbmColors.textTertiary);
    expect(text.style!.fontSize, GbmTypography.textXs);
  });

  testWidgets('no card style: the title bar sits flush, no Card or rounded '
      'frame around the pane', (tester) async {
    await _pump(tester);
    expect(find.byType(Card), findsNothing);
    final Iterable<DecoratedBox> rounded = tester
        .widgetList<DecoratedBox>(
          find.ancestor(
            of: find.byType(GbmDiffHeaderBar),
            matching: find.byType(DecoratedBox),
          ),
        )
        .where(
          (DecoratedBox b) =>
              b.decoration is BoxDecoration &&
              (b.decoration as BoxDecoration).borderRadius != null,
        );
    expect(rounded, isEmpty);
    // The bar is the pane's first row, full width.
    final Rect bar = tester.getRect(find.byType(GbmDiffHeaderBar));
    final Rect pane = tester.getRect(find.byType(ReadOnlyFileDiffPane));
    expect(bar.left, pane.left);
    expect(bar.top, pane.top);
    expect(bar.width, pane.width);
  });

  // C2 (read-failure-states-spec.html §2b): a failure banner sits under the
  // title bar, across the pane, above the body.
  group('banner', () {
    const Widget banner = SizedBox(key: Key('banner'), height: 30);

    for (final DiffViewMode mode in DiffViewMode.values) {
      testWidgets('${mode.name}: between the title bar and the body', (
        tester,
      ) async {
        await _pump(tester, mode: mode, banner: banner);

        final Rect header = tester.getRect(find.byType(GbmDiffHeaderBar));
        final Rect drawn = tester.getRect(find.byKey(const Key('banner')));
        expect(drawn.top, header.bottom);
        expect(drawn.width, header.width);
        expect(find.text('normal'), findsWidgets);
        final Finder body = mode == DiffViewMode.unified
            ? find.byType(DiffPage)
            : find.byType(SideBySideDiffView);
        expect(tester.getRect(body).top, drawn.bottom);
      });

      // The read that would fill the body failed: an empty diff would say
      // No changes, which is not what happened.
      testWidgets('${mode.name}: with a banner and no file, no body', (
        tester,
      ) async {
        await _pump(tester, mode: mode, banner: banner, noFile: true);

        expect(find.byKey(const Key('banner')), findsOneWidget);
        expect(find.text('No changes'), findsNothing);
        expect(find.byType(DiffPage), findsNothing);
        expect(find.byType(SideBySideDiffView), findsNothing);
      });
    }

    testWidgets('no banner, nothing between the title bar and the body', (
      tester,
    ) async {
      await _pump(tester);

      expect(
        tester.getRect(find.byType(DiffPage)).top,
        tester.getRect(find.byType(GbmDiffHeaderBar)).bottom,
      );
    });
  });
}
