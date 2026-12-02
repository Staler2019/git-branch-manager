// Restore File against read-failure-states-spec.html §2e E3: the 「還原成」
// subject is the commit's meta, read when the dialog opens; a failed read is
// a warn field and leaves the buttons alone, a commit git no longer has is a
// warn field and disables both restore buttons (ruling 「停用（建議）」).

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/commit_meta.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/models/signature.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/features/dialogs/restore_file/restore_file_dialog.dart';
import 'package:gbm_flutter/widgets/gbm_button.dart';
import 'package:gbm_flutter/widgets/gbm_dialog_field_kinds.dart';

import '../../support/fake_repo_session.dart';
import '../../support/pump_app.dart';
import '../panels/panel_test_support.dart';

const String _oid = 'a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2';

const Signature _who = Signature(
  name: 'Test',
  email: 'test@example.invalid',
  when: 0,
  tzOffsetMinutes: 0,
);

const CommitMeta _meta = CommitMeta(
  oid: _oid,
  tree: '',
  parents: <String>[],
  author: _who,
  committer: _who,
  subject: 'Fix lane allocator overflow',
  body: '',
  signedCommit: false,
);

const GitError _error = GitError(
  code: 3,
  codeName: 'Io',
  message: 'git cat-file 已結束：broken pipe',
  detail: '',
  argv: <String>['git', 'cat-file', '--batch'],
  exitCode: -1,
);

Future<FakeRepoSessionController> _pump(
  WidgetTester tester,
  RepoSessionState state,
) async {
  final FakeRepoSessionController fake = FakeRepoSessionController(
    panelTestIdentity,
    state,
  );
  await pumpGbmWidget(
    tester,
    child: RestoreFileDialogContent(
      identity: panelTestIdentity,
      path: 'lib/graph/lane_allocator.dart',
      oid: _oid,
    ),
    overrides: <Override>[
      repoSessionProvider(panelTestIdentity).overrideWith((Ref ref) => fake),
    ],
  );
  await tester.pump();
  return fake;
}

int _asked(FakeRepoSessionController c) => c.commandLog
    .where(
      (FakeCommand x) =>
          x.name == 'requestCommitMeta' &&
          (x.args['oids']! as List<String>).contains(_oid),
    )
    .length;

VoidCallback? _onPressed(WidgetTester tester, String label) =>
    tester.widget<GbmButton>(find.widgetWithText(GbmButton, label)).onPressed;

void main() {
  group('E3: the commit\'s meta', () {
    testWidgets('an uncached commit is asked for once on open', (tester) async {
      final FakeRepoSessionController c = await _pump(
        tester,
        const RepoSessionState(isOpen: true),
      );
      expect(_asked(c), 1);
      expect(find.byType(GbmDialogWarnField), findsNothing);

      // Rebuilds while it is on the way ask nothing more.
      c.emit(c.state.copyWith(isOpen: true));
      await tester.pump();
      await tester.pump();
      expect(_asked(c), 1);
    });

    testWidgets('a cached commit is not asked for, and shows its subject', (
      tester,
    ) async {
      final FakeRepoSessionController c = await _pump(
        tester,
        const RepoSessionState(
          isOpen: true,
          commitMetaCache: <String, CommitMeta>{_oid: _meta},
        ),
      );
      expect(_asked(c), 0);
      expect(find.text('Fix lane allocator overflow'), findsOneWidget);
    });

    // 「照 History 明細：沒在讀就問一次（建議）」 applied to the dialog: one
    // subject, nothing to select again, so no answer and nothing on the way
    // asks again rather than saying so.
    testWidgets('an answer evicted while open is asked for again', (
      tester,
    ) async {
      final FakeRepoSessionController c = await _pump(
        tester,
        const RepoSessionState(isOpen: true),
      );
      c.emit(c.state.copyWith(commitMetaInFlight: const <String>{}));
      await tester.pump();
      await tester.pump();
      expect(_asked(c), 2);
    });

    testWidgets('a failed read is a warn field; both buttons stay enabled', (
      tester,
    ) async {
      final FakeRepoSessionController c = await _pump(
        tester,
        const RepoSessionState(
          isOpen: true,
          commitMetaErrors: <String, GitError>{_oid: _error},
        ),
      );
      expect(_asked(c), 0);
      expect(
        tester
            .widget<GbmDialogWarnField>(find.byType(GbmDialogWarnField))
            .message,
        '無法載入 commit 資訊。git cat-file 已結束：broken pipe',
      );
      expect(_onPressed(tester, 'Restore'), isNotNull);
      expect(_onPressed(tester, 'Restore and stage'), isNotNull);
    });

    testWidgets('a commit git does not have disables both restore buttons', (
      tester,
    ) async {
      await _pump(
        tester,
        const RepoSessionState(
          isOpen: true,
          commitMetaNotFound: <String>{_oid},
        ),
      );
      expect(
        tester
            .widget<GbmDialogWarnField>(find.byType(GbmDialogWarnField))
            .message,
        'This commit is no longer in the object database',
      );
      expect(_onPressed(tester, 'Restore'), isNull);
      expect(_onPressed(tester, 'Restore and stage'), isNull);
      expect(_onPressed(tester, 'Cancel'), isNotNull);
    });

    // Spec E3a/E3b: the warn field sits under 「還原成」, above the
    // overwrite sentence.
    testWidgets('the warn field sits between 還原成 and the sentence', (
      tester,
    ) async {
      await _pump(
        tester,
        const RepoSessionState(
          isOpen: true,
          commitMetaNotFound: <String>{_oid},
        ),
      );
      final double warnTop = tester
          .getTopLeft(find.byType(GbmDialogWarnField))
          .dy;
      expect(warnTop, greaterThan(tester.getBottomLeft(find.text('還原成')).dy));
      expect(
        warnTop,
        lessThan(tester.getTopLeft(find.text('工作區內這個檔案的版本將被取代。')).dy),
      );
    });
  });
}
