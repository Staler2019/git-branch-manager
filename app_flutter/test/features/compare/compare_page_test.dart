// Verifies ComparePage's file list (both the ref-vs-ref and
// ref-vs-Working-Copy sides) actually reads the shared
// fileListViewModeProvider and renders through FileTreeFolderRow in tree
// mode -- spec page 03 item 10: the same List/Tree preference applies to
// Working Copy, History's Changed files, Compare's Files, and the Conflict
// window's file rail. _RefCompareFileList/_WorkingCopyFileList are private
// to compare_page.dart, so this drives them through the real ComparePage
// rather than importing them directly (mirrors
// manage_remotes_dialog_test.dart's FakeRepoSessionController pattern).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/models/parsed_diff.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/data/repositories/compare_tabs_repository.dart';
import 'package:gbm_flutter/data/repositories/file_list_view_mode_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/features/compare/compare_page.dart';
import 'package:gbm_flutter/features/diff/diff_page.dart';
import 'package:gbm_flutter/features/diff/side_by_side_diff_view.dart';
import 'package:gbm_flutter/features/compare/widgets/compare_commits_pane.dart';
import 'package:gbm_flutter/features/compare/widgets/compare_ref_picker.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/file_list_mode_toggle_button.dart';
import 'package:gbm_flutter/widgets/file_tree_folder_row.dart';
import 'package:gbm_flutter/features/panels/panel_widgets.dart';
import 'package:gbm_flutter/widgets/lucide_icon.dart';
import 'package:gbm_flutter/widgets/gbm_button.dart';
import 'package:gbm_flutter/widgets/gbm_open_log_button.dart';
import 'package:gbm_flutter/widgets/gbm_read_failure_banner.dart';
import 'package:gbm_flutter/widgets/gbm_banner.dart';
import 'package:gbm_flutter/widgets/gbm_diff_header_bar.dart';
import 'package:gbm_flutter/widgets/gbm_row.dart';
import 'package:gbm_flutter/widgets/split_pane.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_repo_session.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

DiffFile _file(String path) => DiffFile(
  oldPath: path,
  newPath: path,
  kind: FileChangeKind.modified,
  oldMode: '100644',
  newMode: '100644',
  oldBlob: 'aaa',
  newBlob: 'bbb',
  binary: false,
  similarity: 0,
  addedLines: 1,
  removedLines: 0,
  displayPath: path,
  hunks: const <DiffHunk>[],
);

/// Pumps a ComparePage with [tab] already open and [viewMode] preset via
/// SharedPreferences (read once at container construction -- see
/// fileListViewModeRepositoryProvider), backed by [state]'s compare
/// results.
Future<FakeRepoSessionController> _pump(
  WidgetTester tester, {
  required CompareTabSpec tab,
  required RepoSessionState state,
  required FileListViewMode viewMode,
  // A pending compare shows a spinner, which never settles.
  bool settle = true,
  bool fullFileOn = false,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    'fileListViewMode': viewMode == FileListViewMode.tree ? 'tree' : 'list',
    if (fullFileOn) 'appPrefs.fullFileViewEnabled': true,
  });
  final SharedPreferences prefs = await SharedPreferences.getInstance();

  final FakeRepoSessionController fake = FakeRepoSessionController(
    _identity,
    state,
  );
  final CompareTabsNotifier tabsNotifier = CompareTabsNotifier();
  tabsNotifier.open(left: tab.left, right: tab.right, threeDot: tab.threeDot);

  final ProviderContainer container = ProviderContainer(
    overrides: <Override>[
      sharedPreferencesProvider.overrideWithValue(prefs),
      repoSessionProvider(_identity).overrideWith((ref) => fake),
      compareTabsProvider(_identity).overrideWith((ref) => tabsNotifier),
    ],
  );
  addTearDown(container.dispose);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
        home: Scaffold(
          body: ComparePage(
            identity: _identity,
            tabId: tabsNotifier.state.single.id,
          ),
        ),
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
  return fake;
}

void main() {
  group('ComparePage file list -- ref vs ref', () {
    const String left = 'main';
    const String right = 'feature';
    final List<DiffFile> files = <DiffFile>[
      _file('a.dart'),
      _file('b/c.dart'),
      _file('b/d.dart'),
    ];
    final RepoSessionState stateWithResult = RepoSessionState(
      compareResults: <String, CompareResult>{
        CompareResult.key(left, right, true): CompareResult(
          left: left,
          right: right,
          threeDot: true,
          mergeBase: 'abc123',
          commits: const <String>[],
          files: files,
        ),
      },
    );

    testWidgets('shows the shared list/tree toggle button', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: left, right: right),
        state: stateWithResult,
        viewMode: FileListViewMode.list,
      );

      expect(find.byType(FileListModeToggleButton), findsOneWidget);
    });

    testWidgets('tree mode renders a FileTreeFolderRow for a multi-file '
        'folder', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: left, right: right),
        state: stateWithResult,
        viewMode: FileListViewMode.tree,
      );

      expect(find.byType(FileTreeFolderRow), findsOneWidget);
      expect(find.text('b'), findsOneWidget);
      expect(find.text('a.dart'), findsOneWidget);
    });
  });

  group('ComparePage file list -- ref vs Working Copy', () {
    const String left = 'main';
    final List<DiffFile> files = <DiffFile>[
      _file('a.dart'),
      _file('b/c.dart'),
      _file('b/d.dart'),
    ];
    final RepoSessionState stateWithResult = RepoSessionState(
      compareWithWorkingCopyResults: <String, CompareWithWorkingCopyResult>{
        CompareWithWorkingCopyResult.key(left): CompareWithWorkingCopyResult(
          ref: left,
          commits: const <String>[],
          diff: ParsedDiff(files: files, truncated: false, inputBytes: 0),
        ),
      },
    );

    testWidgets('shows the shared list/tree toggle button', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: left),
        state: stateWithResult,
        viewMode: FileListViewMode.list,
      );

      expect(find.byType(FileListModeToggleButton), findsOneWidget);
    });

    testWidgets('tree mode renders a FileTreeFolderRow for a multi-file '
        'folder', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: left),
        state: stateWithResult,
        viewMode: FileListViewMode.tree,
      );

      expect(find.byType(FileTreeFolderRow), findsOneWidget);
      expect(find.text('b'), findsOneWidget);
      expect(find.text('a.dart'), findsOneWidget);
    });
  });
  // Spec page 12's three panes: commits | files | diff, with two draggable
  // dividers. Defaults 236 / 210 (P12 mock), one width for every Compare tab
  // (constant storage ids), and the Working Copy side gets the same panes
  // (ruling 「要有 commits 欄，這裡不需要特製」). Sized to a real window: the
  // default 800x600 canvas would clamp the panes ([TEST-canvas-is-800x600]).
  group('ComparePage panes', () {
    final List<String> oids = <String>['1111111aaaa', '2222222bbbb'];
    final Map<String, RepoSessionState> states = <String, RepoSessionState>{
      'ref vs ref': RepoSessionState(
        compareResults: <String, CompareResult>{
          CompareResult.key('main', 'feature', true): CompareResult(
            left: 'main',
            right: 'feature',
            threeDot: true,
            mergeBase: 'abc123',
            commits: oids,
            files: <DiffFile>[_file('a.dart')],
          ),
        },
      ),
      'ref vs Working Copy': RepoSessionState(
        compareWithWorkingCopyResults: <String, CompareWithWorkingCopyResult>{
          CompareWithWorkingCopyResult.key(
            'main',
          ): CompareWithWorkingCopyResult(
            ref: 'main',
            commits: oids,
            diff: ParsedDiff(
              files: <DiffFile>[_file('a.dart')],
              truncated: false,
              inputBytes: 0,
            ),
          ),
        },
      ),
    };
    for (final MapEntry<String, RepoSessionState> entry in states.entries) {
      testWidgets('${entry.key}: commits 236 | files 210 | diff, two '
          'shared draggable splitters', (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await _pump(
          tester,
          tab: entry.key == 'ref vs ref'
              ? const CompareTabSpec(
                  id: 'unused',
                  left: 'main',
                  right: 'feature',
                )
              : const CompareTabSpec(id: 'unused', left: 'main'),
          state: entry.value,
          viewMode: FileListViewMode.list,
        );

        final List<String> ids = <String>[
          for (final GbmSplitPane p in tester.widgetList<GbmSplitPane>(
            find.byType(GbmSplitPane),
          ))
            p.storageId,
        ];
        expect(ids, <String>['compare.commits', 'compare.files']);
        expect(
          tester.getSize(find.byType(CompareCommitsPane)).width,
          GbmLayout.splitterCompareCommits.defaultExtent,
        );
        expect(GbmLayout.splitterCompareCommits.defaultExtent, 236);
        expect(GbmLayout.splitterCompareFiles.defaultExtent, 210);
        expect(find.text('COMMITS · 2'), findsOneWidget);
        // Files sit right of commits, and the files column is 210 wide.
        final Rect commits = tester.getRect(find.byType(CompareCommitsPane));
        final Rect toggle = tester.getRect(
          find.byType(FileListModeToggleButton),
        );
        expect(toggle.left, greaterThan(commits.right));
        // The files header's toggle ends one space1 short of the files
        // column's right edge, so this is the files column's width.
        final Rect inner = tester.getRect(find.byType(GbmSplitPane).last);
        expect(
          toggle.right + GbmSpacing.space1 - inner.left,
          GbmLayout.splitterCompareFiles.defaultExtent,
        );
        // The two lists' first rows start on one line, so a commit row and a
        // file row read across: the commits header is as tall as the files
        // header, whose List/Tree toggle sets its height.
        double firstRowTop(Finder pane) => tester
            .getRect(
              find.descendant(of: pane, matching: find.byType(GbmRow)).first,
            )
            .top;
        expect(
          firstRowTop(find.byType(CompareCommitsPane)),
          firstRowTop(find.byType(GbmSplitPane).last),
        );
      });
    }
  });

  // Spec page 12's toolbar and status bar: the git-compare icon and
  // `Compare`, the refs with a one-way `→` between them, a text Swap, the
  // `two-dot · three-dot` text toggle; the merge base moves to the status
  // bar as 7 hex chars (P12 mock: `merge base 7c3d9e2 · 18 commits · 12 files
  // · +420 −86`).
  group('ComparePage toolbar and status bar', () {
    final String base = 'abcdef0${'1' * 33}';
    DiffFile counted(String path, int added, int removed) => DiffFile(
      oldPath: path,
      newPath: path,
      kind: FileChangeKind.modified,
      oldMode: '100644',
      newMode: '100644',
      oldBlob: 'aaa',
      newBlob: 'bbb',
      binary: false,
      similarity: 0,
      addedLines: added,
      removedLines: removed,
      displayPath: path,
      hunks: const <DiffHunk>[],
    );
    final List<DiffFile> files = <DiffFile>[
      counted('a.dart', 10, 2),
      counted('b.dart', 5, 0),
    ];
    RepoSessionState refState(String mergeBase) => RepoSessionState(
      compareResults: <String, CompareResult>{
        CompareResult.key('main', 'feature', true): CompareResult(
          left: 'main',
          right: 'feature',
          threeDot: true,
          mergeBase: mergeBase,
          commits: const <String>['1111111aaaa', '2222222bbbb', '3333333cccc'],
          files: files,
        ),
      },
    );
    const CompareTabSpec refTab = CompareTabSpec(
      id: 'unused',
      left: 'main',
      right: 'feature',
    );

    testWidgets('the toolbar draws P12: icon + Compare, →, text Swap, '
        'two-dot · three-dot', (tester) async {
      await _pump(
        tester,
        tab: refTab,
        state: refState(base),
        viewMode: FileListViewMode.list,
      );

      expect(find.text('Compare'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (Widget w) => w is LucideIcon && w.name == 'git-compare',
        ),
        findsOneWidget,
      );
      expect(find.text('→'), findsOneWidget);
      expect(find.widgetWithText(GbmButton, 'Swap'), findsOneWidget);
      expect(find.text('two-dot'), findsOneWidget);
      expect(find.text('three-dot'), findsOneWidget);
      expect(find.byType(SegmentedButton<bool>), findsNothing);

      // The active range word is accent, the other tertiary.
      final BuildContext context = tester.element(find.text('three-dot'));
      expect(
        tester.widget<Text>(find.text('three-dot')).style?.color,
        context.gbmColors.accent,
      );
      expect(
        tester.widget<Text>(find.text('two-dot')).style?.color,
        context.gbmColors.textTertiary,
      );
    });

    testWidgets('the ref chips hug their names; Swap follows the right chip '
        'and the range toggle sits at the far end', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await _pump(
        tester,
        tab: refTab,
        state: refState(base),
        viewMode: FileListViewMode.list,
      );

      final List<Rect> chips = <Rect>[
        for (final Element e in find.byType(CompareRefPicker).evaluate())
          tester.getRect(find.byWidget(e.widget)),
      ];
      expect(chips, hasLength(2));
      for (final Rect chip in chips) {
        expect(
          chip.width,
          lessThan(200),
          reason: 'a chip, not a stretched field',
        );
      }
      final Rect swap = tester.getRect(find.widgetWithText(GbmButton, 'Swap'));
      expect(swap.left, chips[1].right + 7);
      final Rect threeDot = tester.getRect(find.text('three-dot'));
      expect(threeDot.right, 1280 - 10, reason: 'P12 mkbar padding 0 10');
    });

    testWidgets('tapping two-dot switches the tab to a two-dot range', (
      tester,
    ) async {
      await _pump(
        tester,
        tab: refTab,
        state: refState(base),
        viewMode: FileListViewMode.list,
      );
      final ProviderContainer container = ProviderScope.containerOf(
        tester.element(find.byType(ComparePage)),
      );

      await tester.tap(find.text('two-dot'));
      await tester.pump();

      expect(
        container.read(compareTabsProvider(_identity)).single.threeDot,
        isFalse,
      );
    });

    testWidgets('the status bar carries the merge base (7 chars) and the '
        'counts; the old merge-base line is gone', (tester) async {
      await _pump(
        tester,
        tab: refTab,
        state: refState(base),
        viewMode: FileListViewMode.list,
      );

      expect(
        find.text('merge base abcdef0 · 3 commits · 2 files · +15 −2'),
        findsOneWidget,
      );
      expect(find.byType(PanelStatusBarText), findsOneWidget);
      expect(find.textContaining('Merge base:'), findsNothing);
    });

    testWidgets('unrelated histories say so in the status bar', (tester) async {
      await _pump(
        tester,
        tab: refTab,
        state: refState(''),
        viewMode: FileListViewMode.list,
      );

      expect(
        find.text('no merge base · 3 commits · 2 files · +15 −2'),
        findsOneWidget,
      );
    });

    testWidgets('before the reply the status bar says Comparing…', (
      tester,
    ) async {
      await _pump(
        tester,
        tab: refTab,
        state: const RepoSessionState(),
        viewMode: FileListViewMode.list,
        settle: false,
      );

      expect(
        find.descendant(
          of: find.byType(PanelStatusBarText),
          matching: find.text('Comparing…'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('against Working Copy: counts only, no range toggle', (
      tester,
    ) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: 'main'),
        state: RepoSessionState(
          compareWithWorkingCopyResults: <String, CompareWithWorkingCopyResult>{
            CompareWithWorkingCopyResult.key(
              'main',
            ): CompareWithWorkingCopyResult(
              ref: 'main',
              commits: const <String>['1111111aaaa'],
              diff: ParsedDiff(files: files, truncated: false, inputBytes: 0),
            ),
          },
        ),
        viewMode: FileListViewMode.list,
      );

      expect(find.text('1 commit · 2 files · +15 −2'), findsOneWidget);
      expect(find.text('two-dot'), findsNothing);
      expect(find.text('three-dot'), findsNothing);
    });
  });

  // P12: 「結果一律唯讀，唯一例外是與 working copy 比較時可逐檔 checkout 覆蓋」;
  // the mock's diff pane reads `Diff — 唯讀`. Ruling 「5b補回來」: grey 唯讀
  // in the title bar. ~~none against Working Copy~~ -- the diff itself is
  // read-only there too (per-file checkout is its own button), so it says
  // 唯讀 as well: user ruling 「實際上是唯讀，就加上」, History 和 Compare 全加.
  group('ComparePage diff title bar', () {
    final List<DiffFile> files = <DiffFile>[_file('a.dart')];
    final ParsedDiff diff = ParsedDiff(
      files: files,
      truncated: false,
      inputBytes: 0,
    );

    Finder readOnlyInBar() => find.descendant(
      of: find.byType(GbmDiffHeaderBar),
      matching: find.text('唯讀'),
    );

    testWidgets('ref ↔ ref says 唯讀, after the path, in text-tertiary', (
      tester,
    ) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: 'main', right: 'feature'),
        state: RepoSessionState(
          compareResults: <String, CompareResult>{
            CompareResult.key('main', 'feature', true): CompareResult(
              left: 'main',
              right: 'feature',
              threeDot: true,
              mergeBase: 'abc123',
              commits: const <String>[],
              files: files,
            ),
          },
          compareFileDiffResults: <String, CompareFileDiffResult>{
            CompareFileDiffResult.key(
              'main',
              'feature',
              true,
              'a.dart',
            ): CompareFileDiffResult(
              left: 'main',
              right: 'feature',
              threeDot: true,
              path: 'a.dart',
              diff: diff,
            ),
          },
        ),
        viewMode: FileListViewMode.list,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(readOnlyInBar(), findsOneWidget);
      final Text label = tester.widget<Text>(readOnlyInBar());
      final BuildContext context = tester.element(readOnlyInBar());
      expect(label.style!.color, context.gbmColors.textTertiary);
      expect(label.style!.fontSize, GbmTypography.textXs);
      final Rect path = tester.getRect(
        find.descendant(
          of: find.byType(GbmDiffHeaderBar),
          matching: find.text('a.dart'),
        ),
      );
      expect(tester.getRect(readOnlyInBar()).left, greaterThan(path.left));
    });

    testWidgets('against Working Copy it says 唯讀 too', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: 'main'),
        state: RepoSessionState(
          compareWithWorkingCopyResults: <String, CompareWithWorkingCopyResult>{
            CompareWithWorkingCopyResult.key(
              'main',
            ): CompareWithWorkingCopyResult(
              ref: 'main',
              commits: const <String>[],
              diff: diff,
            ),
          },
        ),
        viewMode: FileListViewMode.list,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(find.byType(GbmDiffHeaderBar), findsOneWidget);
      expect(readOnlyInBar(), findsOneWidget);
    });
  });

  // User ruling 「history 跟compare 要補齊 working copy 的 [2 file | unified]
  // + Full file」 (plan S3-dv commit 6), on both of Compare's branches.
  group('ComparePage diff modes', () {
    DiffFile hunkFile(String text) => DiffFile(
      oldPath: 'a.dart',
      newPath: 'a.dart',
      kind: FileChangeKind.modified,
      oldMode: '100644',
      newMode: '100644',
      oldBlob: 'aaa',
      newBlob: 'bbb',
      binary: false,
      similarity: 0,
      addedLines: 1,
      removedLines: 0,
      displayPath: 'a.dart',
      hunks: <DiffHunk>[
        DiffHunk(
          oldStart: 1,
          oldCount: 1,
          newStart: 1,
          newCount: 1,
          heading: '',
          lines: <DiffLine>[
            DiffLine(
              kind: DiffLineKind.context,
              oldLine: 1,
              newLine: 1,
              text: text,
            ),
          ],
        ),
      ],
    );
    ParsedDiff diffOf(String text) => ParsedDiff(
      files: <DiffFile>[hunkFile(text)],
      truncated: false,
      inputBytes: 0,
    );
    const CompareTabSpec refTab = CompareTabSpec(
      id: 'unused',
      left: 'main',
      right: 'feature',
    );
    const CompareTabSpec wcTab = CompareTabSpec(id: 'unused', left: 'main');
    final String refKey = CompareFileDiffResult.key(
      'main',
      'feature',
      true,
      'a.dart',
    );

    RepoSessionState refState({Map<String, ParsedDiff>? full}) =>
        RepoSessionState(
          compareResults: <String, CompareResult>{
            CompareResult.key('main', 'feature', true): CompareResult(
              left: 'main',
              right: 'feature',
              threeDot: true,
              mergeBase: 'abc123',
              commits: const <String>[],
              files: <DiffFile>[_file('a.dart')],
            ),
          },
          compareFileDiffResults: <String, CompareFileDiffResult>{
            refKey: CompareFileDiffResult(
              left: 'main',
              right: 'feature',
              threeDot: true,
              path: 'a.dart',
              diff: diffOf('normal'),
            ),
          },
          compareFileFullDiffs: full ?? const <String, ParsedDiff>{},
        );

    RepoSessionState wcState({Map<String, ParsedDiff>? full}) =>
        RepoSessionState(
          compareWithWorkingCopyResults: <String, CompareWithWorkingCopyResult>{
            CompareWithWorkingCopyResult.key(
              'main',
            ): CompareWithWorkingCopyResult(
              ref: 'main',
              commits: const <String>[],
              diff: diffOf('normal'),
            ),
          },
          compareWorkingCopyFileFullDiffs: full ?? const <String, ParsedDiff>{},
        );

    int count(FakeRepoSessionController fake, String name) =>
        fake.commandLog.where((FakeCommand c) => c.name == name).length;

    String drawnText(WidgetTester tester) {
      final DiffPage page = tester.widget(find.byType(DiffPage));
      return page.diff.files.single.hunks.single.lines.single.text;
    }

    for (final (String, CompareTabSpec, RepoSessionState Function()) branch
        in <(String, CompareTabSpec, RepoSessionState Function())>[
          ('ref ↔ ref', refTab, refState),
          ('Working Copy', wcTab, wcState),
        ]) {
      testWidgets('${branch.$1}: the title bar offers Full file and the '
          '2 file / unified switch, and 2 file draws two columns', (
        tester,
      ) async {
        await _pump(
          tester,
          tab: branch.$2,
          state: branch.$3(),
          viewMode: FileListViewMode.list,
        );
        await tester.tap(find.text('a.dart'));
        await tester.pumpAndSettle();

        expect(find.byTooltip('Full file'), findsOneWidget);
        expect(find.byType(DiffPage), findsOneWidget);
        await tester.tap(find.text('2 file'));
        await tester.pumpAndSettle();
        expect(find.byType(SideBySideDiffView), findsOneWidget);
        // History's preference: one store for both read-only views.
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('diffViewMode'), 'sideBySide');
      });
    }

    testWidgets('ref ↔ ref: a file selected with Full file on asks both '
        'reads once each', (tester) async {
      final FakeRepoSessionController fake = await _pump(
        tester,
        tab: refTab,
        state: refState(),
        viewMode: FileListViewMode.list,
        fullFileOn: true,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(count(fake, 'requestCompareFileDiff'), 1);
      expect(count(fake, 'requestCompareFileFullDiff'), 1);
    });

    testWidgets('ref ↔ ref: with Full file off, no full read', (tester) async {
      final FakeRepoSessionController fake = await _pump(
        tester,
        tab: refTab,
        state: refState(),
        viewMode: FileListViewMode.list,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(count(fake, 'requestCompareFileFullDiff'), 0);
    });

    testWidgets('Working Copy: a file selected with Full file on asks its '
        'full read once', (tester) async {
      final FakeRepoSessionController fake = await _pump(
        tester,
        tab: wcTab,
        state: wcState(),
        viewMode: FileListViewMode.list,
        fullFileOn: true,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(count(fake, 'requestCompareWithWorkingCopyFileFullDiff'), 1);
      final FakeCommand read = fake.commandLog.singleWhere(
        (FakeCommand c) =>
            c.name == 'requestCompareWithWorkingCopyFileFullDiff',
      );
      expect(read.args, <String, Object?>{
        'ref': 'main',
        'path': 'a.dart',
        'oldPath': '',
      });
    });

    testWidgets('Working Copy: with Full file off, no full read', (
      tester,
    ) async {
      final FakeRepoSessionController fake = await _pump(
        tester,
        tab: wcTab,
        state: wcState(),
        viewMode: FileListViewMode.list,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(count(fake, 'requestCompareWithWorkingCopyFileFullDiff'), 0);
    });

    testWidgets('the Full file button turns it on and asks the selected '
        "file's full read", (tester) async {
      final FakeRepoSessionController fake = await _pump(
        tester,
        tab: refTab,
        state: refState(),
        viewMode: FileListViewMode.list,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Full file'));
      await tester.pumpAndSettle();

      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('appPrefs.fullFileViewEnabled'), isTrue);
      expect(count(fake, 'requestCompareFileFullDiff'), 1);
    });

    testWidgets('ref ↔ ref: on, with the full diff read, it is drawn', (
      tester,
    ) async {
      await _pump(
        tester,
        tab: refTab,
        state: refState(full: <String, ParsedDiff>{refKey: diffOf('whole')}),
        viewMode: FileListViewMode.list,
        fullFileOn: true,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(drawnText(tester), 'whole');
    });

    testWidgets('Working Copy: on, with the full diff read, it is drawn', (
      tester,
    ) async {
      await _pump(
        tester,
        tab: wcTab,
        state: wcState(
          full: <String, ParsedDiff>{
            compareWorkingCopyFileFullDiffKey('main', 'a.dart'): diffOf(
              'whole',
            ),
          },
        ),
        viewMode: FileListViewMode.list,
        fullFileOn: true,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(drawnText(tester), 'whole');
    });

    // C2 (read-failure-states-spec.html §2b): only the diff failed, so the
    // banner sits in the diff pane under its title bar and the commits and
    // files stay usable. Nothing is drawn under it -- the mock has no body
    // there, and an empty diff would say No changes, which is not true.
    const GitError fileError = GitError(
      code: 2,
      codeName: 'CommandFailed',
      message: 'fatal: bad object',
      detail: '',
      argv: <String>['git', 'diff'],
      exitCode: 128,
    );
    RepoSessionState fileFailedState() => RepoSessionState(
      compareResults: <String, CompareResult>{
        CompareResult.key('main', 'feature', true): CompareResult(
          left: 'main',
          right: 'feature',
          threeDot: true,
          mergeBase: 'abc123',
          commits: const <String>['1111111aaaa'],
          files: <DiffFile>[_file('a.dart'), _file('b.dart')],
        ),
      },
      compareFileDiffErrors: <String, GitError>{refKey: fileError},
    );

    for (final (String, String) mode in <(String, String)>[
      ('unified', 'unified'),
      ('2 file', 'sideBySide'),
    ]) {
      testWidgets('ref ↔ ref, ${mode.$1}: a failed file diff shows the '
          'banner under the title bar and nothing under it', (tester) async {
        await _pump(
          tester,
          tab: refTab,
          state: fileFailedState(),
          viewMode: FileListViewMode.list,
        );
        await tester.tap(find.text('a.dart'));
        await tester.pumpAndSettle();
        if (mode.$2 == 'sideBySide') {
          await tester.tap(find.text('2 file'));
          await tester.pumpAndSettle();
        }

        expect(
          find.text('無法載入 a.dart 的 diff。fatal: bad object'),
          findsOneWidget,
        );
        final Rect header = tester.getRect(find.byType(GbmDiffHeaderBar));
        final Rect banner = tester.getRect(find.byType(GbmWarningBanner));
        expect(banner.top, greaterThanOrEqualTo(header.bottom));
        expect(banner.left, header.left);
        expect(banner.width, header.width);
        expect(
          find.descendant(
            of: find.byType(GbmWarningBanner),
            matching: find.byType(GbmOpenLogButton),
          ),
          findsOneWidget,
        );
        // Open log finds its line by this object (§2d).
        expect(
          tester
              .widget<GbmReadFailureBanner>(find.byType(GbmReadFailureBanner))
              .error,
          same(fileError),
        );
        expect(find.text('No changes'), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
      });
    }

    testWidgets('ref ↔ ref: after a failed file diff the commits and files '
        'stay, and picking another file asks for its diff', (tester) async {
      final FakeRepoSessionController fake = await _pump(
        tester,
        tab: refTab,
        state: fileFailedState(),
        viewMode: FileListViewMode.list,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();
      expect(find.text('COMMITS · 1'), findsOneWidget);

      // b.dart's diff is now pending, and its spinner never settles.
      await tester.tap(find.text('b.dart'));
      await tester.pump();

      expect(
        fake.commandLog
            .where(
              (FakeCommand c) =>
                  c.name == 'requestCompareFileDiff' &&
                  c.args['path'] == 'b.dart',
            )
            .length,
        1,
      );
    });

    // 43 failed: the ruled C2 banner over the -U3 excerpt (「C2 banner，片段
    // 照留」). The controller drops a stale full diff on that failure, so
    // the state here has none.
    testWidgets('ref ↔ ref: a failed full read keeps the excerpt under the '
        'banner', (tester) async {
      await _pump(
        tester,
        tab: refTab,
        state: RepoSessionState(
          compareResults: refState().compareResults,
          compareFileDiffResults: refState().compareFileDiffResults,
          compareFileFullDiffErrors: <String, GitError>{refKey: fileError},
        ),
        viewMode: FileListViewMode.list,
        fullFileOn: true,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(find.text('無法載入 a.dart 的完整檔案。fatal: bad object'), findsOneWidget);
      expect(drawnText(tester), 'normal');
      final Rect header = tester.getRect(find.byType(GbmDiffHeaderBar));
      final Rect banner = tester.getRect(find.byType(GbmWarningBanner));
      expect(banner.top, greaterThanOrEqualTo(header.bottom));
      expect(
        tester.getRect(find.byType(DiffPage)).top,
        greaterThanOrEqualTo(banner.bottom),
      );
    });

    testWidgets('Working Copy: a failed full read keeps the excerpt under '
        'the banner', (tester) async {
      await _pump(
        tester,
        tab: wcTab,
        state: RepoSessionState(
          compareWithWorkingCopyResults:
              wcState().compareWithWorkingCopyResults,
          compareWorkingCopyFileFullDiffErrors: <String, GitError>{
            compareWorkingCopyFileFullDiffKey('main', 'a.dart'): fileError,
          },
        ),
        viewMode: FileListViewMode.list,
        fullFileOn: true,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(find.text('無法載入 a.dart 的完整檔案。fatal: bad object'), findsOneWidget);
      expect(drawnText(tester), 'normal');
      final Rect header = tester.getRect(find.byType(GbmDiffHeaderBar));
      final Rect banner = tester.getRect(find.byType(GbmWarningBanner));
      expect(banner.top, greaterThanOrEqualTo(header.bottom));
      expect(
        tester.getRect(find.byType(DiffPage)).top,
        greaterThanOrEqualTo(banner.bottom),
      );
    });

    testWidgets('Working Copy: with Full file off, a failed full read shows '
        'no banner', (tester) async {
      await _pump(
        tester,
        tab: wcTab,
        state: RepoSessionState(
          compareWithWorkingCopyResults:
              wcState().compareWithWorkingCopyResults,
          compareWorkingCopyFileFullDiffErrors: <String, GitError>{
            compareWorkingCopyFileFullDiffKey('main', 'a.dart'): fileError,
          },
        ),
        viewMode: FileListViewMode.list,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(find.byType(GbmWarningBanner), findsNothing);
      expect(drawnText(tester), 'normal');
    });

    testWidgets('ref ↔ ref: with Full file off, a failed full read shows '
        'no banner', (tester) async {
      await _pump(
        tester,
        tab: refTab,
        state: RepoSessionState(
          compareResults: refState().compareResults,
          compareFileDiffResults: refState().compareFileDiffResults,
          compareFileFullDiffErrors: <String, GitError>{refKey: fileError},
        ),
        viewMode: FileListViewMode.list,
      );
      await tester.tap(find.text('a.dart'));
      await tester.pumpAndSettle();

      expect(find.byType(GbmWarningBanner), findsNothing);
      expect(drawnText(tester), 'normal');
    });
  });

  // C1 (read-failure-states-spec.html §2b): the three panes all come from the
  // one compare read, so its failure belongs to the whole result area -- one
  // banner under the toolbar, across the three panes, which stand empty; the
  // status bar has no merge base to write and is left blank.
  // P12's mock heads the list `Files · 12` (compare-page-p12-spec.html),
  // as COMMITS carries its own count.
  group('ComparePage FILES heading', () {
    testWidgets('ref ↔ ref: counts the files', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: 'main', right: 'feature'),
        state: RepoSessionState(
          compareResults: <String, CompareResult>{
            CompareResult.key('main', 'feature', true): CompareResult(
              left: 'main',
              right: 'feature',
              threeDot: true,
              mergeBase: 'abc123',
              commits: const <String>[],
              files: <DiffFile>[_file('a.dart'), _file('b.dart')],
            ),
          },
        ),
        viewMode: FileListViewMode.list,
      );

      expect(find.text('FILES · 2'), findsOneWidget);
    });

    testWidgets('ref ↔ ref: an empty result reads FILES · 0', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: 'main', right: 'feature'),
        state: RepoSessionState(
          compareResults: <String, CompareResult>{
            CompareResult.key('main', 'feature', true): const CompareResult(
              left: 'main',
              right: 'feature',
              threeDot: true,
              mergeBase: 'abc123',
              commits: <String>[],
              files: <DiffFile>[],
            ),
          },
        ),
        viewMode: FileListViewMode.list,
      );

      expect(find.text('FILES · 0'), findsOneWidget);
    });

    testWidgets('Working Copy: counts the files', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: 'main'),
        state: RepoSessionState(
          compareWithWorkingCopyResults: <String, CompareWithWorkingCopyResult>{
            CompareWithWorkingCopyResult.key(
              'main',
            ): CompareWithWorkingCopyResult(
              ref: 'main',
              commits: const <String>[],
              diff: ParsedDiff(
                files: <DiffFile>[_file('a.dart')],
                truncated: false,
                inputBytes: 0,
              ),
            ),
          },
        ),
        viewMode: FileListViewMode.list,
      );

      expect(find.text('FILES · 1'), findsOneWidget);
    });
  });

  group('ComparePage compare failure (C1)', () {
    const GitError error = GitError(
      code: 2,
      codeName: 'CommandFailed',
      message: 'fatal: bad revision',
      detail: '',
      argv: <String>['git', 'rev-list'],
      exitCode: 128,
    );
    final RepoSessionState failed = RepoSessionState(
      compareErrors: <String, GitError>{
        CompareResult.key('main', 'feature', true): error,
      },
    );
    const CompareTabSpec refTab = CompareTabSpec(
      id: 'unused',
      left: 'main',
      right: 'feature',
    );

    testWidgets('ref ↔ ref: one banner naming both refs, with Open log, and '
        'no spinner', (tester) async {
      await _pump(
        tester,
        tab: refTab,
        state: failed,
        viewMode: FileListViewMode.list,
      );

      expect(find.byType(GbmWarningBanner), findsOneWidget);
      expect(
        find.text('無法比較 main 與 feature。fatal: bad revision'),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(GbmWarningBanner),
          matching: find.byType(GbmOpenLogButton),
        ),
        findsOneWidget,
      );
      // Open log finds its line by this object (§2d).
      expect(
        tester
            .widget<GbmReadFailureBanner>(find.byType(GbmReadFailureBanner))
            .error,
        same(error),
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('ref ↔ ref: the banner sits above the three panes and spans '
        'them; the panes stand empty, headings without counts', (tester) async {
      await _pump(
        tester,
        tab: refTab,
        state: failed,
        viewMode: FileListViewMode.list,
      );

      final Rect banner = tester.getRect(find.byType(GbmWarningBanner));
      final Rect panes = tester.getRect(find.byType(GbmSplitPane).first);
      expect(banner.bottom, lessThanOrEqualTo(panes.top));
      expect(banner.left, panes.left);
      expect(banner.width, panes.width);

      expect(find.text('COMMITS'), findsOneWidget);
      expect(find.text('FILES'), findsOneWidget);
      expect(find.byType(GbmRow), findsNothing);
      expect(find.text('Select a file to view its diff'), findsNothing);
      // The read failed: an empty list would say No changes, which is not
      // what happened (the mock's Files pane is empty under its heading).
      expect(find.text('No changes'), findsNothing);
    });

    testWidgets('ref ↔ ref: the status bar is blank', (tester) async {
      await _pump(
        tester,
        tab: refTab,
        state: failed,
        viewMode: FileListViewMode.list,
      );

      expect(
        tester.widget<PanelStatusBarText>(find.byType(PanelStatusBarText)).text,
        '',
      );
    });

    // Against Working Copy the message is inferred from 22's (design §5).
    testWidgets('Working Copy: the same banner, naming the ref and Working '
        'Copy, above empty panes, status bar blank', (tester) async {
      await _pump(
        tester,
        tab: const CompareTabSpec(id: 'unused', left: 'main'),
        state: RepoSessionState(
          compareWithWorkingCopyErrors: <String, GitError>{
            CompareWithWorkingCopyResult.key('main'): error,
          },
        ),
        viewMode: FileListViewMode.list,
      );

      expect(
        find.text('無法比較 main 與 Working Copy。fatal: bad revision'),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(GbmWarningBanner),
          matching: find.byType(GbmOpenLogButton),
        ),
        findsOneWidget,
      );
      // Open log finds its line by this object (§2d).
      expect(
        tester
            .widget<GbmReadFailureBanner>(find.byType(GbmReadFailureBanner))
            .error,
        same(error),
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      final Rect banner = tester.getRect(find.byType(GbmWarningBanner));
      final Rect panes = tester.getRect(find.byType(GbmSplitPane).first);
      expect(banner.bottom, lessThanOrEqualTo(panes.top));
      expect(banner.width, panes.width);
      expect(find.text('COMMITS'), findsOneWidget);
      expect(find.text('FILES'), findsOneWidget);
      expect(find.byType(GbmRow), findsNothing);
      expect(find.text('No changes'), findsNothing);
      expect(
        tester.widget<PanelStatusBarText>(find.byType(PanelStatusBarText)).text,
        '',
      );
    });

    testWidgets('another tab\'s failure leaves this tab spinning', (
      tester,
    ) async {
      await _pump(
        tester,
        tab: refTab,
        state: RepoSessionState(
          compareErrors: <String, GitError>{
            CompareResult.key('main', 'other', true): error,
          },
        ),
        viewMode: FileListViewMode.list,
        settle: false,
      );

      expect(find.byType(GbmWarningBanner), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });
  });
}
