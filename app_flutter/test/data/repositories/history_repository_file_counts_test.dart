// history_repository.dart's requestCommitFileCounts over the real controller
// (read-failure-states-spec.html §2c, read 19: 「只寫 log，不加 banner」).
// One `git log --no-walk` answers a whole viewport, so one bad oid fails the
// batch; History re-asks on every scroll tick and rebuild, so without a memory
// of what failed, one failing viewport would write a log line per tick.
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/ffi/event_dispatcher.dart';
import 'package:gbm_flutter/data/ffi/gbm_bindings.dart';
import 'package:gbm_flutter/data/models/operation_record.dart';
import 'package:gbm_flutter/data/repositories/history_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';

import '../../support/fake_repo_session.dart';
import '../../support/read_bindings.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

class _NoopRecents extends FakeRecentsRepository {
  @override
  Future<void> recordOpen(String workDir) async {}
}

GbmEvent _countsFailed(List<String> oids) => GbmEvent(
  GbmEventType.commitFileCountsReady,
  utf8.encode(
    jsonEncode(<String, dynamic>{
      'error': gitErrorJson("fatal: bad object ${oids.last}"),
      'oids': oids,
    }),
  ),
);

int _errorLines(RepoSessionController c) => c.state.operationLog
    .where((GbmLogEntry e) => e.level == OperationLogLevel.error)
    .length;

/// [controller] behind the provider, which disposes it, and the [WidgetRef]
/// History uses.
Future<WidgetRef> _pump(
  WidgetTester tester,
  RepoSessionController controller,
) async {
  late WidgetRef captured;
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        repoSessionProvider(_identity).overrideWith((ref) => controller),
      ],
      child: Consumer(
        builder: (BuildContext context, WidgetRef ref, Widget? child) {
          captured = ref;
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  return captured;
}

List<List<String>> _countRequests(FakeRepoSessionController c) =>
    <List<String>>[
      for (final FakeCommand cmd in c.commandLog)
        if (cmd.name == 'requestCommitFileCounts')
          cmd.args['oids']! as List<String>,
    ];

void main() {
  final List<String> viewport = <String>['a' * 40, 'b' * 40];

  testWidgets('a failed batch logs once and is not re-asked until the sweep', (
    tester,
  ) async {
    // The fake's sweep members are no-ops; refreshRepoStatus() and the
    // event handler are the controller's own.
    final FakeRepoSessionController c = FakeRepoSessionController(
      _identity,
      const RepoSessionState(isOpen: true),
    );
    final WidgetRef ref = await _pump(tester, c);
    requestCommitFileCounts(ref, _identity, viewport);
    final int before = _errorLines(c);

    c.debugHandleEvent(_countsFailed(viewport));
    expect(_errorLines(c), before + 1);
    expect(c.state.commitFileCountCache, isEmpty);
    expect(c.state.lastError, isNull);

    for (int i = 0; i < 5; i++) {
      requestCommitFileCounts(ref, _identity, viewport);
    }
    expect(_countRequests(c), hasLength(1));

    // A row the failed batch did not hold is still asked for, alone.
    requestCommitFileCounts(ref, _identity, <String>[...viewport, 'c' * 40]);
    expect(_countRequests(c).last, <String>['c' * 40]);

    c.refreshRepoStatus();
    requestCommitFileCounts(ref, _identity, viewport);
    expect(_countRequests(c).last, viewport);
  });

  testWidgets('a batch that could not be queued is not re-asked either', (
    tester,
  ) async {
    final ReadBindings bindings = ReadBindings()..answer = 0;
    final RepoSessionController c = RepoSessionController(
      bindings,
      _identity,
      _NoopRecents(),
    );
    final WidgetRef ref = await _pump(tester, c);
    final int before = _errorLines(c);

    for (int i = 0; i < 5; i++) {
      requestCommitFileCounts(ref, _identity, viewport);
    }

    // The native channel logged the throw; Dart adds no line of its own.
    expect(bindings.commitFileCountsRequests, hasLength(1));
    expect(_errorLines(c), before);
  });
}
