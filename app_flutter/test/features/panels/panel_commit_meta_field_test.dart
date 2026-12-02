// The four P19 panels' `Commit details` field when the selected commit's
// meta read failed or git no longer has the commit
// (read-failure-states-spec.html §2c): not the panel's banner slot -- that
// belongs to the panel's own read -- but one field, in the place the spec
// draws for each panel. Failure text in the banner's --diff-del-text.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/bisect_status.dart';
import 'package:gbm_flutter/data/models/blame_result.dart';
import 'package:gbm_flutter/data/models/commit_meta.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/models/keyed_read_reply.dart';
import 'package:gbm_flutter/data/models/read_keys.dart';
import 'package:gbm_flutter/data/models/reflog_entry.dart';
import 'package:gbm_flutter/data/models/signature.dart';
import 'package:gbm_flutter/data/models/worktree_info.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/features/panels/bisect_panel.dart';
import 'package:gbm_flutter/features/panels/blame_panel.dart';
import 'package:gbm_flutter/features/panels/reflog_panel.dart';
import 'package:gbm_flutter/features/panels/worktrees_panel.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/gbm_banner.dart';

import '../../support/fake_repo_session.dart';
import 'panel_test_support.dart';

const String _oid = 'a1b2c3d';

const GitError _error = GitError(
  code: 3,
  codeName: 'Io',
  message: 'git cat-file 已結束：broken pipe',
  detail: '',
  argv: <String>['git', 'cat-file', '--batch'],
  exitCode: -1,
);

const String _failed = '無法載入 commit 資訊。git cat-file 已結束：broken pipe';
const String _gone = 'This commit is no longer in the object database';
const String _notLoaded = 'Not loaded — select the entry again to reload';

const Signature _sig = Signature(
  name: 'Ada',
  email: 'ada@example.com',
  when: 1755000000,
  tzOffsetMinutes: 0,
);

const CommitMeta _meta = CommitMeta(
  oid: _oid,
  tree: 't',
  parents: <String>['9999999'],
  author: _sig,
  committer: _sig,
  subject: 'Fix lane allocator overflow gutter',
  body: '',
  signedCommit: false,
);

enum _Case { failed, gone }

RepoSessionState _withCase(RepoSessionState s, _Case c) => switch (c) {
  _Case.failed => s.copyWith(
    commitMetaErrors: const <String, GitError>{_oid: _error},
  ),
  _Case.gone => s.copyWith(commitMetaNotFound: const <String>{_oid}),
};

/// The `Commit details` field's value text, and the order of every field
/// label in the detail column.
Finder get _field => find.byKey(
  const PageStorageKey<String>('panel-detail-field:Commit details'),
);

Color? _fieldColor(WidgetTester tester) =>
    tester.widget<SelectableText>(_field).style?.color;

List<String> _labels(WidgetTester tester) => <String>[
  for (final Element e
      in find
          .byWidgetPredicate(
            (Widget w) =>
                w.key is PageStorageKey<String> &&
                (w.key! as PageStorageKey<String>).value.startsWith(
                  'panel-detail-field:',
                ),
          )
          .evaluate())
    (e.widget.key! as PageStorageKey<String>).value.substring(
      'panel-detail-field:'.length,
    ),
];

Future<void> _expectField(WidgetTester tester, _Case c) async {
  final GbmColors colors = tester.element(_field).gbmColors;
  final SelectableText text = tester.widget<SelectableText>(_field);
  expect(text.data, c == _Case.failed ? _failed : _gone);
  expect(
    _fieldColor(tester),
    // Not found in the tertiary colour, as H4, E1 and E2 draw the same
    // sentence (ruling 「三級字色（建議）」, 2026-12-01).
    c == _Case.failed ? colors.diffDelText : colors.textTertiary,
  );
  // Not the panel's banner slot.
  expect(find.byType(GbmWarningBanner), findsNothing);
}

const ReflogEntry _entry = ReflogEntry(
  index: 3,
  oid: _oid,
  message: 'commit: Fix lane allocator',
  who: _sig,
);

Future<PumpedPanel> _pumpReflog(WidgetTester tester, RepoSessionState s) async {
  final PumpedPanel pumped = await pumpPanel(
    tester,
    ReflogPanel(identity: panelTestIdentity),
    state: s.copyWith(
      isOpen: true,
      lastReflog: const KeyedReadReply<ReflogKey, List<ReflogEntry>>.succeeded(
        ReflogKey(''),
        <ReflogEntry>[_entry],
      ),
    ),
  );
  await tester.tap(find.text('commit: Fix lane allocator'));
  await tester.pumpAndSettle();
  return pumped;
}

const BisectStatus _bisect = BisectStatus(
  active: true,
  currentOid: _oid,
  badOid: 'bbbbbbb',
  goodOids: <String>['9999999'],
  skippedOids: <String>[],
  logText: '',
);

WorktreeInfo _worktree() => const WorktreeInfo(
  path: '/src/wt/gbm-lfs',
  headOid: _oid,
  branch: 'feature/lfs',
  isMain: false,
  isBare: false,
  isDetached: false,
  isLocked: false,
  lockReason: '',
  isPrunable: false,
  prunableReason: '',
  isPrimary: false,
  pendingChanges: null,
  pendingCountState: WorktreePendingCountState.unmeasured,
  createdAt: null,
);

const BlameLine _line = BlameLine(
  commitOid: _oid,
  authorName: 'Ada',
  authorEmail: 'ada@example.com',
  authorTime: 1754000000,
  summary: 'Fix lane allocator overflow gutter',
  finalLine: 41,
  originalLine: 41,
  content: 'int lanes = 0;',
  boundary: false,
);

void main() {
  for (final _Case c in _Case.values) {
    group(c.name, () {
      testWidgets('reflog: the Commit details field says so', (tester) async {
        await _pumpReflog(tester, _withCase(const RepoSessionState(), c));

        await _expectField(tester, c);
        expect(
          find.text('Loading, or no longer in the object database'),
          findsNothing,
        );
      });

      testWidgets('bisect: in Subject\'s place', (tester) async {
        await pumpPanel(
          tester,
          BisectPanel(identity: panelTestIdentity),
          state: _withCase(
            const RepoSessionState(isOpen: true, bisectStatus: _bisect),
            c,
          ),
        );

        await _expectField(tester, c);
        final List<String> labels = _labels(tester);
        expect(labels, isNot(contains('Subject')));
        expect(
          labels.indexOf('Commit details'),
          labels.indexOf('Marked so far') - 1,
        );
      });

      testWidgets('worktrees: a row under HEAD', (tester) async {
        await pumpPanel(
          tester,
          WorktreesPanel(identity: panelTestIdentity),
          state: _withCase(
            RepoSessionState(
              isOpen: true,
              worktrees: <WorktreeInfo>[_worktree()],
            ),
            c,
          ),
        );
        await tester.tap(find.text('gbm-lfs'));
        await tester.pumpAndSettle();

        await _expectField(tester, c);
        final List<String> labels = _labels(tester);
        expect(labels.indexOf('Commit details'), labels.indexOf('HEAD') + 1);
      });

      testWidgets('blame: in Body\'s place, Previous revision stays off', (
        tester,
      ) async {
        await pumpPanel(
          tester,
          BlamePanel(identity: panelTestIdentity, path: 'lib/main.dart'),
          state: _withCase(
            const RepoSessionState(
              isOpen: true,
              lastBlame: KeyedReadReply<BlameKey, BlameResult>.succeeded(
                BlameKey(path: 'lib/main.dart'),
                BlameResult(lines: <BlameLine>[_line], truncated: false),
              ),
            ),
            c,
          ),
        );
        await tester.tap(find.text('int lanes = 0;'));
        await tester.pumpAndSettle();

        await _expectField(tester, c);
        final List<String> labels = _labels(tester);
        expect(labels.indexOf('Commit details'), labels.indexOf('Author') + 1);
        expect(panelButton(tester, 'Previous revision').onPressed, isNull);
      });
    });
  }

  testWidgets('an available or pending commit draws no Commit details field '
      'in bisect, worktrees or blame', (tester) async {
    await pumpPanel(
      tester,
      BisectPanel(identity: panelTestIdentity),
      state: const RepoSessionState(isOpen: true, bisectStatus: _bisect),
    );
    expect(_field, findsNothing);
  });

  // The failure lands while the worktree is on screen: nothing else
  // republishes the worktree list, so the panel must watch the failure
  // itself ([FLU-listen-misses-the-current-value]).
  testWidgets('worktrees: a failure that arrives after selection is drawn', (
    tester,
  ) async {
    final PumpedPanel pumped = await pumpPanel(
      tester,
      WorktreesPanel(identity: panelTestIdentity),
      state: RepoSessionState(
        isOpen: true,
        worktrees: <WorktreeInfo>[_worktree()],
      ),
    );
    await tester.tap(find.text('gbm-lfs'));
    await tester.pumpAndSettle();
    expect(_field, findsNothing);

    pumped.fake.emit(_withCase(pumped.fake.state, _Case.failed));
    await tester.pumpAndSettle();

    await _expectField(tester, _Case.failed);
  });

  // 「照事實說，所以加錯誤顯示」(§2c, 2026-12-01): in flight draws no field;
  // no answer and nothing on the way -- an answer evicted by the cache cap --
  // says so in the failure colour.
  group('not loaded', () {
    /// Drops every in-flight oid, as an eviction after the reply would leave.
    Future<void> evict(WidgetTester tester, PumpedPanel pumped) async {
      pumped.fake.emit(
        pumped.fake.state.copyWith(commitMetaInFlight: const <String>{}),
      );
      await tester.pumpAndSettle();
    }

    void expectNotLoaded(WidgetTester tester) {
      final GbmColors colors = tester.element(_field).gbmColors;
      expect(tester.widget<SelectableText>(_field).data, _notLoaded);
      expect(_fieldColor(tester), colors.diffDelText);
    }

    testWidgets('reflog: in flight draws no field, not loaded says so', (
      tester,
    ) async {
      final PumpedPanel pumped = await _pumpReflog(
        tester,
        const RepoSessionState(),
      );
      expect(_field, findsNothing);
      expect(
        find.text('Loading, or no longer in the object database'),
        findsNothing,
      );

      await evict(tester, pumped);
      expectNotLoaded(tester);
    });

    testWidgets('bisect: a selected step', (tester) async {
      final PumpedPanel pumped = await pumpPanel(
        tester,
        BisectPanel(identity: panelTestIdentity),
        state: const RepoSessionState(isOpen: true, bisectStatus: _bisect),
      );
      await tester.tap(find.text('9999999'));
      await tester.pumpAndSettle();
      expect(_field, findsNothing);

      await evict(tester, pumped);
      expectNotLoaded(tester);
    });

    // 「照 History 明細：沒在讀就問一次（建議）」: with no step selected the
    // detail is HEAD, which nothing else asks for.
    testWidgets('bisect: HEAD with no answer is asked for once, no field', (
      tester,
    ) async {
      final PumpedPanel pumped = await pumpPanel(
        tester,
        BisectPanel(identity: panelTestIdentity),
        state: const RepoSessionState(isOpen: true, bisectStatus: _bisect),
      );
      int asked() => pumped.fake.commandLog
          .where(
            (FakeCommand x) =>
                x.name == 'requestCommitMeta' &&
                (x.args['oids']! as List<String>).contains(_oid),
          )
          .length;
      expect(asked(), 1);
      expect(_field, findsNothing);

      // Rebuilds while it is in flight ask nothing more.
      pumped.fake.emit(pumped.fake.state.copyWith(isOpen: true));
      await tester.pumpAndSettle();
      expect(asked(), 1);
    });

    // A selected step is the detail's subject; HEAD is not asked for then.
    testWidgets('bisect: HEAD is not asked for while a step is selected', (
      tester,
    ) async {
      final PumpedPanel pumped = await pumpPanel(
        tester,
        BisectPanel(identity: panelTestIdentity),
        state: const RepoSessionState(
          isOpen: true,
          bisectStatus: _bisect,
          commitMetaCache: <String, CommitMeta>{_oid: _meta},
        ),
      );
      await tester.tap(find.text('9999999'));
      await tester.pumpAndSettle();

      // HEAD's answer is evicted while the step is selected.
      pumped.fake.emit(
        pumped.fake.state.copyWith(
          commitMetaCache: const <String, CommitMeta>{},
          commitMetaInFlight: const <String>{},
        ),
      );
      await tester.pumpAndSettle();

      expect(
        pumped.fake.commandLog.where(
          (FakeCommand x) =>
              x.name == 'requestCommitMeta' &&
              (x.args['oids']! as List<String>).contains(_oid),
        ),
        isEmpty,
      );
    });

    // Started, with no commit to test yet: there is no commit, so there is
    // nothing to load and nothing to say about it.
    testWidgets('bisect: no commit to test yet draws no field, asks nothing', (
      tester,
    ) async {
      final PumpedPanel pumped = await pumpPanel(
        tester,
        BisectPanel(identity: panelTestIdentity),
        state: const RepoSessionState(
          isOpen: true,
          bisectStatus: BisectStatus(
            active: true,
            currentOid: '',
            badOid: '',
            goodOids: <String>[],
            skippedOids: <String>[],
            logText: '',
          ),
        ),
      );
      expect(find.text('Waiting for a good and a bad commit'), findsOneWidget);
      expect(_field, findsNothing);
      expect(
        pumped.fake.commandLog.where(
          (FakeCommand x) => x.name == 'requestCommitMeta',
        ),
        isEmpty,
      );
    });

    testWidgets('worktrees: the HEAD row', (tester) async {
      final PumpedPanel pumped = await pumpPanel(
        tester,
        WorktreesPanel(identity: panelTestIdentity),
        state: RepoSessionState(
          isOpen: true,
          worktrees: <WorktreeInfo>[_worktree()],
        ),
      );
      await tester.tap(find.text('gbm-lfs'));
      await tester.pumpAndSettle();
      expect(_field, findsNothing);

      await evict(tester, pumped);
      expectNotLoaded(tester);
      final List<String> labels = _labels(tester);
      expect(labels.indexOf('Commit details'), labels.indexOf('HEAD') + 1);
    });

    testWidgets('blame: in Body\'s place', (tester) async {
      final PumpedPanel pumped = await pumpPanel(
        tester,
        BlamePanel(identity: panelTestIdentity, path: 'lib/main.dart'),
        state: const RepoSessionState(
          isOpen: true,
          lastBlame: KeyedReadReply<BlameKey, BlameResult>.succeeded(
            BlameKey(path: 'lib/main.dart'),
            BlameResult(lines: <BlameLine>[_line], truncated: false),
          ),
        ),
      );
      await tester.tap(find.text('int lanes = 0;'));
      await tester.pumpAndSettle();
      expect(_field, findsNothing);

      await evict(tester, pumped);
      expectNotLoaded(tester);
    });
  });

  // A6, the select-driven reader: after the sweep clears the failure the
  // field leaves for pending, and the answer draws the subject with no user
  // action.
  testWidgets('reflog: the sweep re-asks once and the answer is drawn', (
    tester,
  ) async {
    final PumpedPanel pumped = await _pumpReflog(
      tester,
      _withCase(const RepoSessionState(), _Case.failed),
    );
    final FakeRepoSessionController fake = pumped.fake;
    int asked() => fake.commandLog
        .where(
          (FakeCommand x) =>
              x.name == 'requestCommitMeta' &&
              (x.args['oids']! as List<String>).contains(_oid),
        )
        .length;
    final int before = asked();

    fake.refreshRepoStatus();
    await tester.pumpAndSettle();
    expect(asked(), before + 1);
    expect(find.text(_failed), findsNothing);

    fake.emit(
      fake.state.copyWith(
        commitMetaCache: const <String, CommitMeta>{_oid: _meta},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Fix lane allocator overflow gutter'), findsOneWidget);
    // The sweep's deferred tier-2 fallback timer; let it fire.
    await tester.pump(kDeferredRefreshFallback);
  });
}
