// A Compare tab on screen re-reads itself on a focus/F5 sweep (user ruling
// 「加進 S3a-0」): commits and files through the same request its first load
// made, and -- once the new reply lands -- the selected file's diff, read
// against the *new* file list so a rename still carries its old path
// ([GIT-rename-pathspec-needs-both-paths]). Commit meta is not re-read here;
// it is History's shared cache.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/parsed_diff.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/data/repositories/compare_tabs_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/features/compare/compare_page.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/gbm_diff_header_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_repo_session.dart';
import '../panels/panel_test_support.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

/// The open tabs of the page [_pump] built last.
late CompareTabsNotifier _tabs;

DiffFile _file(String path, {String oldPath = '', FileChangeKind? kind}) =>
    DiffFile(
      oldPath: oldPath.isEmpty ? path : oldPath,
      newPath: path,
      kind: kind ?? FileChangeKind.modified,
      oldMode: '100644',
      newMode: '100644',
      oldBlob: 'aaa',
      newBlob: 'bbb',
      binary: false,
      similarity: kind == FileChangeKind.renamed ? 100 : 0,
      addedLines: 1,
      removedLines: 0,
      displayPath: path,
      hunks: const <DiffHunk>[],
    );

CompareResult _refResult(List<DiffFile> files) => CompareResult(
  left: 'main',
  right: 'feature',
  threeDot: true,
  mergeBase: 'abc123',
  commits: const <String>[],
  files: files,
);

Map<String, CompareResult> _refResults(List<DiffFile> files) =>
    <String, CompareResult>{
      CompareResult.key('main', 'feature', true): _refResult(files),
    };

Future<FakeRepoSessionController> _pump(
  WidgetTester tester, {
  required CompareTabSpec tab,
  required RepoSessionState state,
  bool fullFileOn = false,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    'fileListViewMode': 'list',
    if (fullFileOn) 'appPrefs.fullFileViewEnabled': true,
  });
  final SharedPreferences prefs = await SharedPreferences.getInstance();
  final FakeRepoSessionController fake = FakeRepoSessionController(
    _identity,
    state,
  );
  final CompareTabsNotifier tabsNotifier = CompareTabsNotifier();
  tabsNotifier.open(left: tab.left, right: tab.right, threeDot: tab.threeDot);
  _tabs = tabsNotifier;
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
  await tester.pumpAndSettle();
  return fake;
}

const CompareTabSpec _refTab = CompareTabSpec(
  id: 'unused',
  left: 'main',
  right: 'feature',
);

List<FakeCommand> _diffRequests(FakeRepoSessionController fake) => fake
    .commandLog
    .where((FakeCommand c) => c.name == 'requestCompareFileDiff')
    .toList();

void main() {
  testWidgets('a sweep re-reads the tab once, and the selected diff once '
      'the new reply lands', (tester) async {
    final List<DiffFile> files = <DiffFile>[_file('a.dart'), _file('b.dart')];
    final FakeRepoSessionController fake = await _pump(
      tester,
      tab: _refTab,
      state: RepoSessionState(compareResults: _refResults(files)),
    );
    await tester.tap(find.text('a.dart'));
    await tester.pump();

    await startRefreshSweep(tester, fake);

    expect(countCommand(fake, 'requestCompareRefs'), 1);
    final FakeCommand refs = fake.commandLog.singleWhere(
      (FakeCommand c) => c.name == 'requestCompareRefs',
    );
    expect(refs.args, <String, Object?>{
      'leftRef': 'main',
      'rightRef': 'feature',
      'threeDot': true,
    });
    expect(
      _diffRequests(fake),
      isEmpty,
      reason: 'the diff is read against the new reply, not the old one',
    );

    fake.emit(fake.state.copyWith(compareResults: _refResults(files)));
    await tester.pump();

    expect(_diffRequests(fake), hasLength(1));
    expect(_diffRequests(fake).single.args['path'], 'a.dart');
    expect(_diffRequests(fake).single.args['oldPath'], '');

    // Only the sweep's own reply: a later one re-reads nothing.
    fake.emit(fake.state.copyWith(compareResults: _refResults(files)));
    await tester.pump();
    expect(_diffRequests(fake), hasLength(1));
  });

  testWidgets('a renamed selected file is re-read with its old path', (
    tester,
  ) async {
    final List<DiffFile> files = <DiffFile>[
      _file('moved.dart', oldPath: 'origin.dart', kind: FileChangeKind.renamed),
    ];
    final FakeRepoSessionController fake = await _pump(
      tester,
      tab: _refTab,
      state: RepoSessionState(compareResults: _refResults(files)),
    );
    await tester.tap(find.text('moved.dart'));
    await tester.pump();

    await startRefreshSweep(tester, fake);
    fake.emit(fake.state.copyWith(compareResults: _refResults(files)));
    await tester.pump();

    expect(_diffRequests(fake), hasLength(1));
    expect(_diffRequests(fake).single.args['path'], 'moved.dart');
    expect(_diffRequests(fake).single.args['oldPath'], 'origin.dart');
  });

  testWidgets('a selected file gone from the new reply clears the selection '
      'and reads no diff', (tester) async {
    final FakeRepoSessionController fake = await _pump(
      tester,
      tab: _refTab,
      state: RepoSessionState(
        compareResults: _refResults(<DiffFile>[
          _file('a.dart'),
          _file('b.dart'),
        ]),
      ),
    );
    await tester.tap(find.text('a.dart'));
    await tester.pump();

    await startRefreshSweep(tester, fake);
    fake.emit(
      fake.state.copyWith(
        compareResults: _refResults(<DiffFile>[_file('b.dart')]),
      ),
    );
    await tester.pump();

    expect(_diffRequests(fake), isEmpty);
    expect(find.text('Select a file to view its diff'), findsOneWidget);
  });

  testWidgets('a Working Copy tab re-reads through its own request', (
    tester,
  ) async {
    final FakeRepoSessionController fake = await _pump(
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
    );

    await startRefreshSweep(tester, fake);

    expect(countCommand(fake, 'requestCompareWithWorkingCopy'), 1);
    expect(countCommand(fake, 'requestCompareRefs'), 0);
  });

  testWidgets('against Working Copy, a selected file gone from the new '
      'reply is deselected too', (tester) async {
    Map<String, CompareWithWorkingCopyResult> wc(
      List<DiffFile> files,
    ) => <String, CompareWithWorkingCopyResult>{
      CompareWithWorkingCopyResult.key('main'): CompareWithWorkingCopyResult(
        ref: 'main',
        commits: const <String>[],
        diff: ParsedDiff(files: files, truncated: false, inputBytes: 0),
      ),
    };
    final FakeRepoSessionController fake = await _pump(
      tester,
      tab: const CompareTabSpec(id: 'unused', left: 'main'),
      state: RepoSessionState(
        compareWithWorkingCopyResults: wc(<DiffFile>[
          _file('a.dart'),
          _file('b.dart'),
        ]),
      ),
    );
    await tester.tap(find.text('a.dart'));
    await tester.pump();
    // Selected: the diff pane narrows to the file under its title bar.
    // Nothing selected: the whole diff, with no title bar.
    expect(find.byType(GbmDiffHeaderBar), findsOneWidget);

    await startRefreshSweep(tester, fake);
    fake.emit(
      fake.state.copyWith(
        compareWithWorkingCopyResults: wc(<DiffFile>[_file('b.dart')]),
      ),
    );
    await tester.pump();

    expect(find.byType(GbmDiffHeaderBar), findsNothing);
    expect(_diffRequests(fake), isEmpty);
  });

  // Plan S3-dv r1: with Full file on, a sweep re-reads the selected file's
  // full diff on both branches -- against Working Copy above all, the one
  // side whose content moves; its -U3 diff is inside the sweep's reply, its
  // full diff is not.
  group('Full file', () {
    int fullReads(FakeRepoSessionController fake, String name) =>
        fake.commandLog.where((FakeCommand c) => c.name == name).length;

    for (final bool on in <bool>[true, false]) {
      testWidgets('ref ↔ ref: the sweep reply re-reads the full diff '
          '${on ? 'once when on' : 'never when off'}', (tester) async {
        final List<DiffFile> files = <DiffFile>[_file('a.dart')];
        final FakeRepoSessionController fake = await _pump(
          tester,
          tab: _refTab,
          state: RepoSessionState(compareResults: _refResults(files)),
          fullFileOn: on,
        );
        await tester.tap(find.text('a.dart'));
        await tester.pump();
        fake.commandLog.clear();

        await startRefreshSweep(tester, fake);
        fake.emit(fake.state.copyWith(compareResults: _refResults(files)));
        await tester.pump();

        expect(fullReads(fake, 'requestCompareFileFullDiff'), on ? 1 : 0);
      });

      testWidgets('Working Copy: the sweep reply re-reads the full diff '
          '${on ? 'once when on' : 'never when off'}', (tester) async {
        Map<String, CompareWithWorkingCopyResult> wc() =>
            <String, CompareWithWorkingCopyResult>{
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
            };
        final FakeRepoSessionController fake = await _pump(
          tester,
          tab: const CompareTabSpec(id: 'unused', left: 'main'),
          state: RepoSessionState(compareWithWorkingCopyResults: wc()),
          fullFileOn: on,
        );
        await tester.tap(find.text('a.dart'));
        await tester.pump();
        fake.commandLog.clear();

        await startRefreshSweep(tester, fake);
        fake.emit(fake.state.copyWith(compareWithWorkingCopyResults: wc()));
        await tester.pump();

        expect(
          fullReads(fake, 'requestCompareWithWorkingCopyFileFullDiff'),
          on ? 1 : 0,
        );
        expect(_diffRequests(fake), isEmpty, reason: 'no -U3 re-read for WC');
      });
    }
  });

  testWidgets('without a sweep, a state or tab change that keeps the refs '
      'asks for nothing', (tester) async {
    final FakeRepoSessionController fake = await _pump(
      tester,
      tab: _refTab,
      state: RepoSessionState(compareResults: _refResults(<DiffFile>[])),
    );
    await tester.pump();
    fake.commandLog.clear();

    fake.emit(fake.state.copyWith(compareResults: _refResults(<DiffFile>[])));
    await tester.pump();
    // A tab change with the same refs: the scroll offset a scroll-end saves.
    _tabs.updateScrollOffset(_tabs.state.single.id, 40);
    await tester.pump();

    expect(fake.commandLog, isEmpty);
  });
}
