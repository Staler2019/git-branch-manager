import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/features/history_graph/widgets/commit_row.dart';
import 'package:gbm_flutter/widgets/gbm_badge.dart';
import 'package:gbm_flutter/widgets/gbm_banner.dart';
import 'package:gbm_flutter/widgets/gbm_open_log_button.dart';
import 'package:gbm_flutter/widgets/gbm_read_failure_banner.dart';
import 'package:gbm_flutter/widgets/gbm_row.dart';
import 'package:gbm_flutter/data/models/changed_file.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/models/keyed_read_reply.dart';
import 'package:gbm_flutter/data/repositories/history_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/data/models/list_selection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/data/repositories/file_list_view_mode_repository.dart';
import 'package:gbm_flutter/features/history_graph/widgets/changed_files_panel.dart';
import 'package:gbm_flutter/widgets/file_list_mode_toggle_button.dart';
import 'package:gbm_flutter/widgets/file_tree_folder_row.dart';

import '../../../support/fake_repo_session.dart';
import '../../../support/pump_app.dart';
import '../../panels/panel_test_support.dart';

ChangedFile _file(String path, {int addedLines = 0, int removedLines = 0}) =>
    ChangedFile(
      path: path,
      oldPath: path,
      kind: FileChangeKind.modified,
      oldMode: '100644',
      newMode: '100644',
      oldBlob: 'aaa',
      newBlob: 'bbb',
      similarity: 0,
      // Defaulted so the cases that predate spec P02-10's badge keep
      // asserting what they always did; every badge case passes both
      // explicitly, so none of them can pass on a default.
      addedLines: addedLines,
      removedLines: removedLines,
    );

void main() {
  testWidgets('shows "No files changed" when no commit is selected', (
    tester,
  ) async {
    await pumpGbmWidget(
      tester,
      child: const ChangedFilesPanelCore(
        hasSelectedCommit: false,
        files: <ChangedFile>[],
        selectedPath: null,
        onFileTap: null,
      ),
    );

    expect(find.text('No files changed'), findsOneWidget);
  });

  testWidgets('shows "No files changed" when commit has an empty file list', (
    tester,
  ) async {
    await pumpGbmWidget(
      tester,
      child: const ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[],
        selectedPath: null,
        onFileTap: null,
      ),
    );

    expect(find.text('No files changed'), findsOneWidget);
  });

  testWidgets('lists every changed file path', (tester) async {
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart'), _file('b/c.dart')],
        selectedPath: null,
        onFileTap: (_) {},
      ),
    );

    expect(find.text('a.dart'), findsOneWidget);
    expect(find.text('b/c.dart'), findsOneWidget);
  });

  testWidgets('a file row is as tall as a commit row, not a dense ListTile', (
    tester,
  ) async {
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('lib/a.dart')],
        selectedPath: null,
        onFileTap: null,
      ),
    );

    // This list used to be `ListTile(dense: true)`, which keeps Material's
    // own list metrics (~40px dense, 48 otherwise) and so read visibly
    // looser than the 26px commit rows immediately above it. Pinned here
    // because the swap to `GbmRow` broke no existing assertion at all --
    // only the parity test noticed, and only because it happened to name
    // `ListTile` as its finder.
    expect(tester.getSize(find.byType(GbmRow).first).height, kCommitRowHeight);
    expect(kCommitRowHeight, GbmSpacing.rowHeightCompact);
  });

  // --- spec page 02 item 10: the "+12" badge -----------------------------
  //
  // The mockup row is `檔名 + 綠色 +12 badge`. Compare's file rows already
  // draw the same pair from the same numstat data, so these pin that History
  // now agrees with it rather than pinning a new invention.

  testWidgets('a changed file shows its added and removed line counts', (
    tester,
  ) async {
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[
          _file('lib/a.dart', addedLines: 12, removedLines: 3),
        ],
        selectedPath: null,
        onFileTap: (_) {},
      ),
    );

    // Both signs asserted, and with different numbers: a widget that wired
    // the same field to both badges, or swapped them, still renders two
    // badges and would pass an either-or check.
    expect(find.text('+12'), findsOneWidget);
    expect(find.text('-3'), findsOneWidget);
  });

  testWidgets('a pure addition shows no removed badge', (tester) async {
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[
          _file('lib/new.dart', addedLines: 40, removedLines: 0),
        ],
        selectedPath: null,
        onFileTap: (_) {},
      ),
    );

    expect(find.text('+40'), findsOneWidget);
    // Not "-0". A zero is not a change, and drawing it would put a red badge
    // on every added file in the list.
    expect(find.text('-0'), findsNothing);
  });

  testWidgets('a file with no line counts shows no badge at all', (
    tester,
  ) async {
    // Binary blobs and mode-only changes both land here: numstat reports "-"
    // for a binary file and the core leaves both counts at 0, so the row has
    // nothing truthful to put in a badge.
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('assets/logo.png')],
        selectedPath: null,
        onFileTap: (_) {},
      ),
    );

    expect(find.text('assets/logo.png'), findsOneWidget);
    expect(find.byType(GbmBadge), findsNothing);
  });

  testWidgets('a long path and both badges fit the real 186px column', (
    tester,
  ) async {
    // Non-null by construction: splitterMainFiles is a
    // GbmSplitterSpec.extent, whose defaultExtent is always set.
    final double columnWidth = GbmLayout.splitterMainFiles.defaultExtent!;
    // GbmLayout.splitterMainFiles' own default width, not a canvas this test
    // picked. The badges are non-flex children, so RenderFlex lays them out
    // first and divides what is left among the Expanded path -- a placement
    // that overflows here would be invisible at the 800px default canvas,
    // which is the shape CLAUDE.md records the column-picker popover
    // shipping off-screen for.
    await pumpGbmWidget(
      tester,
      child: SizedBox(
        width: columnWidth,
        child: ChangedFilesPanelCore(
          hasSelectedCommit: true,
          files: <ChangedFile>[
            _file(
              'lib/features/history_graph/widgets/changed_files_panel.dart',
              addedLines: 1234,
              removedLines: 5678,
            ),
          ],
          selectedPath: null,
          onFileTap: (_) {},
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    // Not just "no exception": Expanded satisfies that while collapsing its
    // child to zero width, so the badges have to be shown to be on screen.
    expect(find.text('+1234'), findsOneWidget);
    expect(find.text('-5678'), findsOneWidget);
    for (final String label in <String>['+1234', '-5678']) {
      final Rect rect = tester.getRect(find.text(label));
      expect(rect.width, greaterThan(0));
      expect(rect.right, lessThanOrEqualTo(columnWidth));
    }
  });

  testWidgets('tapping a file invokes onFileTap with its path', (tester) async {
    String? tapped;
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart')],
        selectedPath: null,
        onFileTap: (path) => tapped = path,
      ),
    );

    await tester.tap(find.text('a.dart'));
    await tester.pump();

    expect(tapped, 'a.dart');
  });

  testWidgets('right-click opens context menu with file actions', (
    tester,
  ) async {
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart')],
        selectedPath: null,
        onFileTap: (_) {},
        onFileHistory: (_) {},
        onBlame: (_) {},
      ),
    );

    await tester.tap(find.text('a.dart'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();

    expect(find.text('View diff in this commit'), findsOneWidget);
    expect(find.text('File history'), findsOneWidget);
    expect(find.text('Blame at this commit'), findsOneWidget);
    expect(find.text('Copy path'), findsOneWidget);
  });

  testWidgets('Compare with working copy and Open terminal here render in '
      'spec 05-K order', (tester) async {
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart')],
        selectedPath: null,
        onFileTap: (_) {},
        onCompareWithWorkingCopy: (_) {},
        onFileHistory: (_) {},
        onBlame: (_) {},
        onOpenTerminal: (_) {},
      ),
    );

    await tester.tap(find.text('a.dart'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();

    // Spec 05-K's top-level order, minus the two (ii) items that need a
    // blob-read capi entry point (Open file at this revision / Save this
    // revision as…) and the "More actions" trigger, which only appears when
    // onRestoreToThisState is wired.
    final List<String> rendered = tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(Overlay),
            matching: find.byType(Text),
          ),
        )
        .map((Text t) => t.data)
        .whereType<String>()
        // The Overlay also carries the panel itself (its header and rows);
        // the menu starts at its first item.
        .skipWhile((String s) => s != 'View diff in this commit')
        .toList();
    expect(rendered, <String>[
      'View diff in this commit',
      'Compare with working copy',
      'File history',
      'Blame at this commit',
      'Open terminal here',
      'Copy path',
    ]);
  });

  testWidgets('compare-with-working-copy callback invoked with the path', (
    tester,
  ) async {
    String? comparedPath;
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart')],
        selectedPath: null,
        onFileTap: (_) {},
        onCompareWithWorkingCopy: (path) => comparedPath = path,
      ),
    );

    await tester.tap(find.text('a.dart'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Compare with working copy'));
    await tester.pumpAndSettle();

    expect(comparedPath, 'a.dart');
  });

  testWidgets('open-terminal callback invoked on context menu tap', (
    tester,
  ) async {
    String? terminalPath;
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart')],
        selectedPath: null,
        onFileTap: (_) {},
        onOpenTerminal: (path) => terminalPath = path,
      ),
    );

    await tester.tap(find.text('a.dart'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open terminal here'));
    await tester.pumpAndSettle();

    expect(terminalPath, 'a.dart');
  });

  testWidgets('file history callback invoked on context menu tap', (
    tester,
  ) async {
    String? historyPath;
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart')],
        selectedPath: null,
        onFileTap: (_) {},
        onFileHistory: (path) => historyPath = path,
      ),
    );

    await tester.tap(find.text('a.dart'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();

    await tester.tap(find.text('File history'));
    await tester.pumpAndSettle();

    expect(historyPath, 'a.dart');
  });

  testWidgets('blame callback invoked on context menu tap', (tester) async {
    String? blamePath;
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('src/main.dart')],
        selectedPath: null,
        onFileTap: (_) {},
        onBlame: (path) => blamePath = path,
      ),
    );

    await tester.tap(
      find.text('src/main.dart'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Blame at this commit'));
    await tester.pumpAndSettle();

    expect(blamePath, 'src/main.dart');
  });

  testWidgets('context menu omits unavailable actions', (tester) async {
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart')],
        selectedPath: null,
        onFileTap: (_) {},
        // No onFileHistory or onBlame
      ),
    );

    await tester.tap(find.text('a.dart'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();

    expect(find.text('File history'), findsNothing);
    expect(find.text('Blame at this commit'), findsNothing);
    expect(find.text('Compare with working copy'), findsNothing);
    expect(find.text('Open terminal here'), findsNothing);
  });

  testWidgets('context menu offers "Open file at this revision"', (
    tester,
  ) async {
    String? opened;
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('src/main.dart')],
        selectedPath: null,
        onFileTap: (_) {},
        onOpenAtRevision: (path) => opened = path,
      ),
    );

    await tester.tap(
      find.text('src/main.dart'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open file at this revision'));
    await tester.pumpAndSettle();

    expect(opened, 'src/main.dart');
  });

  testWidgets(
    'the "More actions" submenu lists all four of spec 05-K\'s second-level '
    'items',
    (tester) async {
      await pumpGbmWidget(
        tester,
        child: ChangedFilesPanelCore(
          hasSelectedCommit: true,
          files: <ChangedFile>[_file('a.dart')],
          selectedPath: null,
          onFileTap: (_) {},
          onRestoreToThisState: (_) {},
          onRestoreAndStage: (_) {},
          onSaveRevisionAs: (_) {},
          onExportAsPatch: (_) {},
        ),
      );

      await tester.tap(find.text('a.dart'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('More actions'));
      await tester.pumpAndSettle();

      expect(find.text('Restore file to this state'), findsOneWidget);
      expect(find.text('Restore and stage'), findsOneWidget);
      expect(find.text('Save this revision as…'), findsOneWidget);
      expect(find.text('Export as patch…'), findsOneWidget);
    },
  );

  for (final (String label, String field) in <(String, String)>[
    ('Restore file to this state', 'onRestoreToThisState'),
    ('Restore and stage', 'onRestoreAndStage'),
    ('Save this revision as…', 'onSaveRevisionAs'),
    ('Export as patch…', 'onExportAsPatch'),
  ]) {
    testWidgets('submenu item "$label" fires $field with the path', (
      tester,
    ) async {
      final Map<String, String> fired = <String, String>{};
      await pumpGbmWidget(
        tester,
        child: ChangedFilesPanelCore(
          hasSelectedCommit: true,
          files: <ChangedFile>[_file('src/main.dart')],
          selectedPath: null,
          onFileTap: (_) {},
          onRestoreToThisState: (p) => fired['onRestoreToThisState'] = p,
          onRestoreAndStage: (p) => fired['onRestoreAndStage'] = p,
          onSaveRevisionAs: (p) => fired['onSaveRevisionAs'] = p,
          onExportAsPatch: (p) => fired['onExportAsPatch'] = p,
        ),
      );

      await tester.tap(
        find.text('src/main.dart'),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('More actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();

      expect(fired, <String, String>{field: 'src/main.dart'});
    });
  }

  testWidgets(
    'the submenu disappears entirely when no second-level action is available',
    (tester) async {
      await pumpGbmWidget(
        tester,
        child: ChangedFilesPanelCore(
          hasSelectedCommit: true,
          files: <ChangedFile>[_file('a.dart')],
          selectedPath: null,
          onFileTap: (_) {},
        ),
      );

      await tester.tap(find.text('a.dart'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();

      expect(find.text('More actions'), findsNothing);
      expect(find.text('Open file at this revision'), findsNothing);
    },
  );

  testWidgets('shows the shared list/tree mode toggle button', (tester) async {
    await pumpGbmWidget(
      tester,
      child: ChangedFilesPanelCore(
        hasSelectedCommit: true,
        files: <ChangedFile>[_file('a.dart')],
        selectedPath: null,
        onFileTap: (_) {},
      ),
    );

    expect(find.byType(FileListModeToggleButton), findsOneWidget);
  });

  testWidgets(
    'renders folders via FileTreeFolderRow when viewMode is tree -- spec '
    'page 03 item 10: the same List/Tree preference applies to History\'s '
    'Changed files panel',
    (tester) async {
      await pumpGbmWidget(
        tester,
        child: ChangedFilesPanelCore(
          hasSelectedCommit: true,
          files: <ChangedFile>[
            _file('a.dart'),
            _file('b/c.dart'),
            _file('b/d.dart'),
          ],
          selectedPath: null,
          onFileTap: (_) {},
          viewMode: FileListViewMode.tree,
        ),
      );

      // 'b' has two children (c.dart, d.dart) so it does not single-child
      // collapse -- unlike a lone-file folder, which FileTree.fromPaths
      // flattens away entirely (see file_tree.dart's _collapseIfSingleChild).
      expect(find.byType(FileTreeFolderRow), findsOneWidget);
      expect(find.text('b'), findsOneWidget);
      expect(find.text('a.dart'), findsOneWidget);
    },
  );

  testWidgets('the uncommitted row points at Working Copy instead of listing '
      'the last commit\'s files', (tester) async {
    await pumpGbmWidget(
      tester,
      // Files from the commit selected a moment ago are still in the
      // provider: History does not ask the core for a diff-tree against a
      // row that has no oid, so the flag -- not an empty list -- is what has
      // to suppress them.
      child: ChangedFilesPanelCore(
        hasSelectedCommit: false,
        workingCopySelected: true,
        files: <ChangedFile>[_file('lib/stale.dart')],
        selectedPath: null,
        onFileTap: null,
      ),
    );

    expect(
      find.text('Uncommitted files are listed in the Working Copy tab'),
      findsOneWidget,
    );
    expect(find.text('lib/stale.dart'), findsNothing);
    expect(
      find.text('No files changed'),
      findsNothing,
      reason:
          'nothing-selected and uncommitted-row-selected are two different '
          'empty states and must not share a face',
    );
  });

  // read-failure-states-spec.html, H1: read 20 for the selected commit.
  group('the selected commit\'s read (20)', () {
    final String oid = 'a' * 40;

    Future<FakeRepoSessionController> pump(
      WidgetTester tester, {
      KeyedReadReply<String, List<ChangedFile>>? reply,
      String? anchor,
    }) async {
      final PumpedPanel pumped = await pumpPanel(
        tester,
        ChangedFilesPanel(identity: panelTestIdentity),
        state: RepoSessionState(isOpen: true, lastCommitFiles: reply),
        overrides: <Override>[
          commitSelectionProvider(panelTestIdentity).overrideWith(
            (Ref ref) => ListSelection<String>(
              items: <String>[anchor ?? oid],
              anchor: anchor ?? oid,
            ),
          ),
        ],
      );
      return pumped.controller as FakeRepoSessionController;
    }

    int ensures(FakeRepoSessionController c, String o) => c.commandLog
        .where((FakeCommand x) => x.name == 'ensureCommitFiles')
        .where((FakeCommand x) => x.args['oid'] == o)
        .length;

    testWidgets('a commit selected with no read behind it asks for its files '
        'once', (tester) async {
      // What Blame's and Line history's "Go to commit" leave behind: the
      // selection, and nothing read for it.
      final FakeRepoSessionController c = await pump(tester);
      await tester.pump();

      expect(ensures(c, oid), 1);
    });

    testWidgets('another commit\'s files are never drawn for this one', (
      tester,
    ) async {
      final FakeRepoSessionController c = await pump(
        tester,
        reply: KeyedReadReply<String, List<ChangedFile>>.succeeded(
          'b' * 40,
          <ChangedFile>[_file('stale.dart')],
        ),
      );

      expect(find.text('stale.dart'), findsNothing);
      expect(ensures(c, oid), 1);
    });

    testWidgets('while pending the heading stands over nothing: no "No files '
        'changed", no spinner', (tester) async {
      await pump(
        tester,
        reply: KeyedReadReply<String, List<ChangedFile>>.pending(oid),
      );

      expect(find.text('CHANGED FILES'), findsOneWidget);
      expect(find.text('No files changed'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('a failure shows one banner under the heading and no list', (
      tester,
    ) async {
      await pump(
        tester,
        reply: KeyedReadReply<String, List<ChangedFile>>.failed(
          oid,
          const GitError(
            code: 2,
            codeName: 'CommandFailed',
            message: 'fatal: bad object',
            detail: '',
            argv: <String>['git', 'diff-tree'],
            exitCode: 128,
          ),
        ),
      );

      final Finder banner = find.text('無法載入 aaaaaaa 的檔案清單。fatal: bad object');
      expect(banner, findsOneWidget);
      // Outside the workspace there is no log to open, so the button draws
      // nothing; its presence in the banner is what this pane owns.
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
            .error
            .message,
        'fatal: bad object',
      );
      expect(find.text('No files changed'), findsNothing);
      expect(
        tester.getRect(banner).top,
        greaterThan(tester.getRect(find.text('CHANGED FILES')).bottom),
      );
    });

    testWidgets('the uncommitted row asks for nothing', (tester) async {
      final FakeRepoSessionController c = await pump(
        tester,
        anchor: kWorkingCopySelectionId,
      );
      await tester.pump();

      expect(
        c.commandLog.where((FakeCommand x) => x.name == 'ensureCommitFiles'),
        isEmpty,
      );
    });
  });
}
