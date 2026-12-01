import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbm_flutter/data/models/changed_file.dart';
import 'package:gbm_flutter/data/models/keyed_read_reply.dart';
import 'package:gbm_flutter/data/repositories/history_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/data/models/commit_meta.dart';
import 'package:gbm_flutter/data/models/commit_meta_lookup.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/models/parsed_diff.dart';
import 'package:gbm_flutter/data/models/signature.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/data/repositories/diff_view_mode_repository.dart';
import 'package:gbm_flutter/features/diff/diff_page.dart';
import 'package:gbm_flutter/features/diff/side_by_side_diff_view.dart';
import 'package:gbm_flutter/features/history_graph/widgets/commit_detail_panel.dart';
import 'package:gbm_flutter/widgets/gbm_segmented_control.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/gbm_banner.dart';
import 'package:gbm_flutter/widgets/gbm_diff_header_bar.dart';
import 'package:gbm_flutter/widgets/gbm_open_log_button.dart';
import 'package:gbm_flutter/widgets/gbm_read_failure_banner.dart';

import '../../../support/fake_repo_session.dart';
import '../../../support/pump_app.dart';
import '../../panels/panel_test_support.dart';

const CommitMeta _meta = CommitMeta(
  oid: 'abc123',
  tree: 'tree1',
  parents: <String>['parent1'],
  author: Signature(
    name: 'Alice',
    email: 'alice@example.com',
    when: 0,
    tzOffsetMinutes: 0,
  ),
  committer: Signature(
    name: 'Alice',
    email: 'alice@example.com',
    when: 0,
    tzOffsetMinutes: 0,
  ),
  subject: 'Fix the thing',
  body: 'Full description body.',
  signedCommit: false,
);

/// A diff with one real hunk. [ParsedDiff.empty] renders 'No changes' in
/// either mode, so a test telling the two renderers apart needs content.
ParsedDiff _diff() => const ParsedDiff(
  files: <DiffFile>[
    DiffFile(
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
      removedLines: 1,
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
              kind: DiffLineKind.removed,
              oldLine: 1,
              newLine: 0,
              text: 'old',
            ),
            DiffLine(
              kind: DiffLineKind.added,
              oldLine: 0,
              newLine: 1,
              text: 'new',
            ),
          ],
        ),
      ],
    ),
  ],
  truncated: false,
  inputBytes: 0,
);

/// Records what the switch reported, so a test can assert the panel delegates
/// rather than holding the mode itself.
DiffViewMode? _lastReported;

const String _selectedOid = 'a1b2c3d4e5f60718293a4b5c6d7e8f9012345678';

const GitError _metaError = GitError(
  code: 3,
  codeName: 'Io',
  message: 'git cat-file 已結束：broken pipe',
  detail: '',
  argv: <String>['git', 'cat-file', '--batch'],
  exitCode: -1,
);

/// Records whether the uncommitted summary's one button fired.
bool _openedWorkingCopy = false;

Widget _panel({
  required String? selectedFilePath,
  required bool hasSelectedCommit,
  required CommitMeta? meta,
  required ParsedDiff? diff,
  CommitMetaLookup? metaLookup,
  DiffViewMode mode = DiffViewMode.unified,
  int? uncommittedChangeCount,
  GitError? diffError,
  GitError? fullDiffError,
  bool fullFile = false,
}) => CommitDetailPanelCore(
  selectedFilePath: selectedFilePath,
  selectedCommitOid: hasSelectedCommit ? _selectedOid : null,
  uncommittedChangeCount: uncommittedChangeCount,
  onOpenWorkingCopy: () => _openedWorkingCopy = true,
  meta:
      metaLookup ??
      (meta == null ? const CommitMetaPending() : CommitMetaAvailable(meta)),
  diff: diff,
  diffViewMode: mode,
  onDiffViewModeChanged: (DiffViewMode m) => _lastReported = m,
  fullDiff: null,
  fullFile: fullFile,
  fullFileMaxLines: 5000,
  onToggleFullFile: () {},
  diffError: diffError,
  fullDiffError: fullDiffError,
);

const GitError _badObject = GitError(
  code: 2,
  codeName: 'CommandFailed',
  message: 'fatal: bad object',
  detail: '',
  argv: <String>['git', 'diff'],
  exitCode: 128,
);

void main() {
  setUp(() {
    _lastReported = null;
    _openedWorkingCopy = false;
  });

  testWidgets('prompts to select a commit when nothing is selected', (
    tester,
  ) async {
    await pumpGbmWidget(
      tester,
      child: _panel(
        selectedFilePath: null,
        hasSelectedCommit: false,
        meta: null,
        diff: null,
      ),
    );

    expect(find.text('Select a commit to view details'), findsOneWidget);
  });

  testWidgets('shows a spinner while a selected commit\'s meta is loading', (
    tester,
  ) async {
    await pumpGbmWidget(
      tester,
      child: _panel(
        selectedFilePath: null,
        hasSelectedCommit: true,
        meta: null,
        diff: null,
      ),
    );

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });

  testWidgets('shows commit subject and body once meta has loaded', (
    tester,
  ) async {
    await pumpGbmWidget(
      tester,
      child: _panel(
        selectedFilePath: null,
        hasSelectedCommit: true,
        meta: _meta,
        diff: null,
      ),
    );

    expect(find.text('Fix the thing'), findsOneWidget);
    expect(find.text('Full description body.'), findsOneWidget);
  });

  testWidgets(
    'shows a spinner instead of metadata once a file is selected but its '
    'diff has not arrived yet',
    (tester) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: null,
        ),
      );

      expect(find.text('Fix the thing'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    },
  );

  testWidgets(
    'shows the file diff instead of metadata once a file is selected and '
    'its diff has arrived -- mutually exclusive with the metadata view',
    (tester) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: ParsedDiff.empty,
        ),
      );

      expect(find.text('Fix the thing'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    },
  );

  // --- The 2 file / unified switch ---------------------------------------
  //
  // The panel stays presentational: the mode arrives as a param and the
  // switch reports back through a callback, so these pump no ProviderScope
  // of their own. The round trip through the real provider (and its
  // persistence) is `history_diff_view_mode_test.dart`'s job -- neither test
  // proves the other's half.

  group('diff view mode switch', () {
    testWidgets('the metadata face does not offer it', (tester) async {
      // Nothing to switch when no diff is on screen, and a control that
      // changes nothing visible is worse than absent.
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: null,
          hasSelectedCommit: true,
          meta: _meta,
          diff: null,
        ),
      );

      expect(find.byType(GbmSegmentedControl<DiffViewMode>), findsNothing);
    });

    testWidgets('a selected file whose diff has not arrived does not offer '
        'it either', (tester) async {
      // It would be inert -- there is nothing to lay out either way -- and a
      // control that does nothing when pressed reads as broken, not pending.
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: null,
        ),
      );

      expect(find.byType(GbmSegmentedControl<DiffViewMode>), findsNothing);
    });

    testWidgets('the diff face names the file and offers the switch', (
      tester,
    ) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
        ),
      );

      expect(find.text('a.dart'), findsOneWidget);
      expect(find.byType(GbmSegmentedControl<DiffViewMode>), findsOneWidget);
    });

    // A commit's diff cannot be acted on, so its title bar says so like
    // Compare's (user ruling 「實際上是唯讀，就加上」, History 和 Compare 全加).
    testWidgets('the diff face says 唯讀 in its title bar', (tester) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
        ),
      );

      expect(
        find.descendant(
          of: find.byType(GbmDiffHeaderBar),
          matching: find.text('唯讀'),
        ),
        findsOneWidget,
      );
    });

    // Spec: docs/claude-design-demo/rename-diff-display-spec.html, 畫面 2.
    testWidgets('a renamed file\'s title bar names both of its paths', (
      tester,
    ) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'moved.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: const ParsedDiff(
            files: <DiffFile>[
              DiffFile(
                oldPath: 'origin.dart',
                newPath: 'moved.dart',
                kind: FileChangeKind.renamed,
                oldMode: '100644',
                newMode: '100644',
                oldBlob: 'aaa',
                newBlob: 'aaa',
                binary: false,
                similarity: 100,
                addedLines: 0,
                removedLines: 0,
                displayPath: 'moved.dart',
                hunks: <DiffHunk>[],
              ),
            ],
            truncated: false,
            inputBytes: 0,
          ),
        ),
      );

      expect(
        tester.widget<GbmDiffHeaderBar>(find.byType(GbmDiffHeaderBar)).text,
        'origin.dart → moved.dart',
      );
    });

    testWidgets('the title bar is the shared diff header, its switch at the '
        'right end', (tester) async {
      // Its own Flexible + Spacer once split the free space in two, so a
      // short path left the switch stranded mid-bar.
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
        ),
      );

      final Finder bar = find.byType(GbmDiffHeaderBar);
      expect(bar, findsOneWidget);
      expect(
        tester.getRect(find.byType(GbmSegmentedControl<DiffViewMode>)).right,
        tester.getRect(bar).right - GbmSpacing.space3,
      );
    });

    testWidgets('unified renders DiffPage and not the side-by-side view', (
      tester,
    ) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
          mode: DiffViewMode.unified,
        ),
      );

      expect(find.byType(DiffPage), findsOneWidget);
      expect(find.byType(SideBySideDiffView), findsNothing);
    });

    testWidgets('side-by-side renders SideBySideDiffView and not DiffPage', (
      tester,
    ) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
          mode: DiffViewMode.sideBySide,
        ),
      );

      expect(find.byType(SideBySideDiffView), findsOneWidget);
      expect(find.byType(DiffPage), findsNothing);
    });

    testWidgets('tapping the other key reports the mode it switches to', (
      tester,
    ) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
          mode: DiffViewMode.unified,
        ),
      );

      await tester.tap(find.text('2 file'));
      await tester.pump();

      expect(_lastReported, DiffViewMode.sideBySide);
    });

    testWidgets('the titlebar sits above the diff rather than over it', (
      tester,
    ) async {
      // A finder proves the switch exists; it cannot prove the diff is not
      // underneath it. Assert against the neighbour's rect, not a constant.
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
        ),
      );

      final Rect switchRect = tester.getRect(
        find.byType(GbmSegmentedControl<DiffViewMode>),
      );
      final Rect diffRect = tester.getRect(find.byType(DiffPage));

      expect(switchRect.bottom, lessThanOrEqualTo(diffRect.top));
    });
  });

  group('the uncommitted-changes row', () {
    testWidgets('shows a count and a way into the Working Copy, not files', (
      tester,
    ) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          // The row is not a commit, so both of these are what History
          // reports for it -- the summary must not depend on either.
          selectedFilePath: null,
          hasSelectedCommit: false,
          meta: null,
          diff: null,
          uncommittedChangeCount: 3,
        ),
      );

      expect(find.text('3 changed files'), findsOneWidget);
      expect(
        find.text('Select a commit to view details'),
        findsNothing,
        reason:
            'nothing-selected and uncommitted-row-selected are two different '
            'empty states and must not share a face',
      );

      await tester.tap(find.text('Open in Working Copy'));
      await tester.pump();
      expect(_openedWorkingCopy, isTrue);
    });

    testWidgets('wins over a stale file diff', (tester) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          // A file path left over from the commit selected a moment ago.
          // CommitGraphView clears it, so this is belt and braces -- but a
          // diff face for a row that has no commit is the worse failure.
          selectedFilePath: 'lib/main.dart',
          hasSelectedCommit: false,
          meta: null,
          diff: null,
          uncommittedChangeCount: 1,
        ),
      );

      expect(find.text('1 changed file'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  });

  // read-failure-states-spec.html, H2 (21) and History's C2 for 42.
  // read-failure-states-spec.html §2c H3/H4: 「失敗與查不到都停轉」.
  group('the selected commit\'s meta', () {
    testWidgets('H3: a failed read is a banner at the top, no spinner', (
      tester,
    ) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: null,
          hasSelectedCommit: true,
          meta: null,
          metaLookup: const CommitMetaReadFailed(_metaError),
          diff: null,
        ),
      );

      expect(
        find.text('無法載入 a1b2c3d 的 commit 資訊。${_metaError.message}'),
        findsOneWidget,
      );
      expect(
        identical(
          tester
              .widget<GbmReadFailureBanner>(find.byType(GbmReadFailureBanner))
              .error,
          _metaError,
        ),
        isTrue,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      // At the top of the pane, not centred in it.
      final Rect banner = tester.getRect(find.byType(GbmReadFailureBanner));
      final Rect pane = tester.getRect(find.byType(CommitDetailPanelCore));
      expect(banner.top, pane.top);
    });

    testWidgets('H4: a commit git does not have is one centred line, no '
        'spinner', (tester) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: null,
          hasSelectedCommit: true,
          meta: null,
          metaLookup: const CommitMetaNotInOdb(),
          diff: null,
        ),
      );

      const String sentence = 'This commit is no longer in the object database';
      expect(find.text(sentence), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(GbmWarningBanner), findsNothing);
      // PanelEmptyList's face (spec §5 Inferred: 「H4 的置中空狀態文字樣式比照 PanelEmptyList」).
      final TextStyle? style = tester.widget<Text>(find.text(sentence)).style;
      expect(style?.fontSize, GbmTypography.textSm);
      expect(
        style?.color,
        tokensFor(GbmThemeVariant.darkTechnical).textTertiary,
      );
      final Rect text = tester.getRect(find.text(sentence));
      final Rect pane = tester.getRect(find.byType(CommitDetailPanelCore));
      expect(text.center.dx, closeTo(pane.center.dx, 1));
      expect(text.center.dy, closeTo(pane.center.dy, 1));
    });

    // Over the provider: the panel reads its commit through commitMetaLookup.
    testWidgets('the panel draws the session\'s failure for its commit', (
      tester,
    ) async {
      final FakeRepoSessionController fake = FakeRepoSessionController(
        panelTestIdentity,
        const RepoSessionState(
          isOpen: true,
          commitMetaErrors: <String, GitError>{_selectedOid: _metaError},
        ),
      );
      await pumpGbmWidget(
        tester,
        child: CommitDetailPanel(identity: panelTestIdentity),
        overrides: <Override>[
          repoSessionProvider(panelTestIdentity)
              .overrideWith((Ref ref) => fake),
          selectedCommitProvider(panelTestIdentity)
              .overrideWith((Ref ref) => _selectedOid),
        ],
      );
      await tester.pump();
      expect(find.byType(GbmReadFailureBanner), findsOneWidget);

      fake.emit(
        fake.state.copyWith(
          commitMetaErrors: const <String, GitError>{},
          commitMetaNotFound: const <String>{_selectedOid},
        ),
      );
      await tester.pump();
      expect(find.byType(GbmReadFailureBanner), findsNothing);
      expect(
        find.text('This commit is no longer in the object database'),
        findsOneWidget,
      );
    });
  });

  // 「History 明細再問一次，Compare 照舊（建議）」(§2c, 2026-12-01): a
  // selected commit with no answer and nothing on the way -- an answer
  // evicted while the row was off screen -- is asked for once; the spinner
  // that follows is then true.
  group('the selected commit not loaded', () {
    Future<FakeRepoSessionController> pump(WidgetTester tester) async {
      final FakeRepoSessionController fake = FakeRepoSessionController(
        panelTestIdentity,
        const RepoSessionState(isOpen: true),
      );
      await pumpGbmWidget(
        tester,
        child: CommitDetailPanel(identity: panelTestIdentity),
        overrides: <Override>[
          repoSessionProvider(panelTestIdentity)
              .overrideWith((Ref ref) => fake),
          selectedCommitProvider(panelTestIdentity)
              .overrideWith((Ref ref) => _selectedOid),
        ],
      );
      await tester.pump();
      return fake;
    }

    int asked(FakeRepoSessionController c) => c.commandLog
        .where(
          (FakeCommand x) =>
              x.name == 'requestCommitMeta' &&
              (x.args['oids']! as List<String>).contains(_selectedOid),
        )
        .length;

    testWidgets('is asked for once, then spins', (tester) async {
      final FakeRepoSessionController c = await pump(tester);

      expect(asked(c), 1);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      // Rebuilds while it is on the way ask nothing more.
      c.emit(c.state.copyWith(isOpen: true));
      await tester.pump();
      await tester.pump();
      expect(asked(c), 1);
    });

    testWidgets('an answer evicted later is asked for again, once', (
      tester,
    ) async {
      final FakeRepoSessionController c = await pump(tester);
      c.emit(c.state.copyWith(commitMetaInFlight: const <String>{}));
      await tester.pump();
      await tester.pump();

      expect(asked(c), 2);
    });
  });

  group('a failed read', () {
    testWidgets('21: the banner sits under the title bar, with no body and '
        'no spinner', (tester) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: null,
          diffError: _badObject,
        ),
      );

      final Finder banner = find.text('無法載入 a.dart 的 diff。fatal: bad object');
      expect(banner, findsOneWidget);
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
        same(_badObject),
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('No changes'), findsNothing);
      expect(
        tester.getRect(banner).top,
        greaterThanOrEqualTo(
          tester.getRect(find.byType(GbmDiffHeaderBar)).bottom,
        ),
      );
    });

    testWidgets('42 with Full file on: the banner stands over the -U3 '
        'excerpt, which stays', (tester) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
          fullDiffError: _badObject,
          fullFile: true,
        ),
      );

      expect(find.text('無法載入 a.dart 的完整檔案。fatal: bad object'), findsOneWidget);
      expect(find.text('new'), findsOneWidget);
    });

    testWidgets('42 with Full file off says nothing', (tester) async {
      await pumpGbmWidget(
        tester,
        child: _panel(
          selectedFilePath: 'a.dart',
          hasSelectedCommit: true,
          meta: _meta,
          diff: _diff(),
          fullDiffError: _badObject,
        ),
      );

      expect(find.byType(GbmWarningBanner), findsNothing);
    });
  });

  testWidgets('a diff that does not hold the selected file draws none of '
      'another file', (tester) async {
    await pumpGbmWidget(
      tester,
      child: _panel(
        selectedFilePath: 'b.dart',
        hasSelectedCommit: true,
        meta: _meta,
        diff: _diff(),
      ),
    );

    expect(find.text('new'), findsNothing);
    expect(find.text('b.dart'), findsOneWidget);
  });

  // Ruling 「oid + path 快取，但因為有上限，所以沒有值需要重讀」: a selected
  // file whose diff is not in the bounded cache is read again.
  group('the selected file with nothing cached', () {
    const ChangedFile moved = ChangedFile(
      path: 'b.dart',
      oldPath: 'a.dart',
      kind: FileChangeKind.renamed,
      oldMode: '100644',
      newMode: '100644',
      oldBlob: 'aaa',
      newBlob: 'aaa',
      similarity: 100,
      addedLines: 0,
      removedLines: 0,
    );

    // pumpGbmWidget, not pumpPanel: the pane spins until the diff lands and
    // the fake never answers, so pumpAndSettle could only time out
    // ([TEST-no-pumpandsettle-with-spinner]).
    Future<FakeRepoSessionController> pump(
      WidgetTester tester,
      KeyedReadReply<String, List<ChangedFile>> files,
    ) async {
      final FakeRepoSessionController fake = FakeRepoSessionController(
        panelTestIdentity,
        RepoSessionState(
          isOpen: true,
          lastCommitFiles: files,
          commitMetaCache: const <String, CommitMeta>{'abc123': _meta},
        ),
      );
      await pumpGbmWidget(
        tester,
        child: CommitDetailPanel(identity: panelTestIdentity),
        overrides: <Override>[
          repoSessionProvider(panelTestIdentity)
              .overrideWith((Ref ref) => fake),
          selectedCommitProvider(panelTestIdentity)
              .overrideWith((Ref ref) => 'abc123'),
          selectedCommitFilePathProvider(panelTestIdentity)
              .overrideWith((Ref ref) => 'b.dart'),
        ],
      );
      await tester.pump();
      return fake;
    }

    List<FakeCommand> ensures(FakeRepoSessionController c) => c.commandLog
        .where((FakeCommand x) => x.name == 'ensureCommitFileDiff')
        .toList(growable: false);

    testWidgets('asks for it once, under its name before the rename', (
      tester,
    ) async {
      final FakeRepoSessionController c = await pump(
        tester,
        const KeyedReadReply<String, List<ChangedFile>>.succeeded(
          'abc123',
          <ChangedFile>[moved],
        ),
      );

      expect(ensures(c), hasLength(1));
      expect(ensures(c).single.args, <String, Object?>{
        'oid': 'abc123',
        'path': 'b.dart',
        'oldPath': 'a.dart',
      });
    });

    testWidgets('waits for the commit\'s files, which hold the old name', (
      tester,
    ) async {
      final FakeRepoSessionController c = await pump(
        tester,
        const KeyedReadReply<String, List<ChangedFile>>.pending('abc123'),
      );

      expect(ensures(c), isEmpty);
    });
  });
}
