// history_repository.dart's requestCommitMeta, the viewport path History's
// CommitGraphView and Compare's commit pane share. History hands it every
// visible oid on every scroll tick and rebuild, so it is this helper -- not the
// widget -- that keeps a failed or missing commit from being re-read on each
// tick (「不自動重讀，F5／回到視窗時清掉再問（建議）」).
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/repositories/history_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';

import '../../support/fake_repo_session.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

const GitError _error = GitError(
  code: 3,
  codeName: 'Io',
  message: 'broken pipe',
  detail: '',
  argv: <String>[],
  exitCode: -1,
);

void main() {
  testWidgets('failed, missing and in-flight oids are not asked for', (
    tester,
  ) async {
    final FakeRepoSessionController c = FakeRepoSessionController(
      _identity,
      RepoSessionState(
        isOpen: true,
        commitMetaNotFound: <String>{'b' * 40},
        commitMetaErrors: <String, GitError>{'c' * 40: _error},
      ),
    );
    c.noteCommitMetaAsked(<String>['d' * 40]);
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          repoSessionProvider(_identity).overrideWith((r) => c),
        ],
        child: Consumer(
          builder: (BuildContext context, WidgetRef r, Widget? child) {
            ref = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    requestCommitMeta(ref, _identity, <String>[
      'b' * 40,
      'c' * 40,
      'd' * 40,
      'e' * 40,
    ]);

    final List<List<String>> asked = <List<String>>[
      for (final FakeCommand cmd in c.commandLog)
        if (cmd.name == 'requestCommitMeta') cmd.args['oids']! as List<String>,
    ];
    expect(asked, <List<String>>[
      <String>['e' * 40],
    ]);
    expect(c.commitMetaInFlight, containsAll(<String>['d' * 40, 'e' * 40]));
  });
}
