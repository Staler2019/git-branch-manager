// The three counters the commit box waits on (prepared-commit-message
// Slice D): a commit's own outcome, a refs publish, and a commit-meta reply.
// Each is a count rather than a value so a waiter can tell "something new
// arrived since I asked" from "the same thing is still there".
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/ffi/event_dispatcher.dart';
import 'package:gbm_flutter/data/ffi/gbm_bindings.dart';
import 'package:gbm_flutter/data/models/commit_meta.dart';
import 'package:gbm_flutter/data/models/commit_meta_lookup.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/models/signature.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';

import '../../support/fake_repo_session.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

GbmEvent _workingCopyFinished({required bool succeeded, String? kind}) =>
    GbmEvent(
      GbmEventType.workingCopyOperationFinished,
      utf8.encode(
        jsonEncode(<String, dynamic>{
          'succeeded': succeeded,
          'error': succeeded
              ? null
              : <String, dynamic>{
                  'code': 1,
                  'codeName': 'ProcessFailed',
                  'message': 'hook rejected',
                  'detail': '',
                  'argv': <String>['git', 'commit'],
                  'exitCode': 1,
                },
          'choices': <dynamic>[],
          'summary': 'Commit',
          'kind': ?kind,
        }),
      ),
    );

Map<String, dynamic> _signature() => <String, dynamic>{
  'name': 'A',
  'email': 'a@example.com',
  'when': 0,
  'tzOffsetMinutes': 0,
};

GbmEvent _commitMetaReady(List<String> oids) => GbmEvent(
  GbmEventType.commitMetaReady,
  utf8.encode(
    jsonEncode(<String, dynamic>{
      'commits': <Map<String, dynamic>>[
        for (final String oid in oids)
          <String, dynamic>{
            'oid': oid,
            'tree': 't' * 40,
            'parents': <String>['p' * 40],
            'author': _signature(),
            'committer': _signature(),
            'subject': 's',
            'body': '',
            'signed': false,
          },
      ],
      'notFound': <String>[],
      'failed': <dynamic>[],
    }),
  ),
);

FakeRepoSessionController _controller() {
  final FakeRepoSessionController c = FakeRepoSessionController(
    _identity,
    const RepoSessionState(),
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  group('commit outcome', () {
    test('a successful commit bumps the count and records success', () {
      final FakeRepoSessionController c = _controller();
      c.debugHandleEvent(_workingCopyFinished(succeeded: true, kind: 'commit'));
      expect(c.state.commitOutcomeSeq, 1);
      expect(c.state.lastCommitSucceeded, isTrue);
    });

    test('a failed commit bumps the count, records failure, and carries '
        'the error in the same publish', () {
      final FakeRepoSessionController c = _controller();
      final List<RepoSessionState> seen = <RepoSessionState>[];
      c.addListener(seen.add, fireImmediately: false);

      c.debugHandleEvent(
        _workingCopyFinished(succeeded: false, kind: 'commit'),
      );

      expect(c.state.commitOutcomeSeq, 1);
      expect(c.state.lastCommitSucceeded, isFalse);
      // A waiter reading the count must never see it move ahead of the
      // error, or "failed" would first look like "no error yet".
      final RepoSessionState first = seen.firstWhere(
        (RepoSessionState s) => s.commitOutcomeSeq == 1,
      );
      expect(first.lastError?.message, 'hook rejected');
    });

    test('an outcome with another kind, or none, is not a commit', () {
      final FakeRepoSessionController c = _controller();
      c.debugHandleEvent(_workingCopyFinished(succeeded: true));
      c.debugHandleEvent(_workingCopyFinished(succeeded: true, kind: 'fetch'));
      c.debugHandleEvent(_workingCopyFinished(succeeded: false));
      expect(c.state.commitOutcomeSeq, 0);
    });

    test('each commit counts once', () {
      final FakeRepoSessionController c = _controller();
      c.debugHandleEvent(
        _workingCopyFinished(succeeded: false, kind: 'commit'),
      );
      c.debugHandleEvent(_workingCopyFinished(succeeded: true, kind: 'commit'));
      expect(c.state.commitOutcomeSeq, 2);
      expect(c.state.lastCommitSucceeded, isTrue);
    });
  });

  test('every refs publish bumps refsEpoch, even an identical one', () {
    final FakeRepoSessionController c = _controller();
    expect(c.state.refsEpoch, 0);
    c.publishRefs(RefSnapshot.empty);
    c.publishRefs(RefSnapshot.empty);
    expect(c.state.refsEpoch, 2);
  });

  group('commit-meta replies', () {
    // Slice E D1: a waiter compares replies with requests, so a reply that
    // cannot be decoded must still be counted or the wait never ends.
    test('an undecodable reply still counts', () {
      final FakeRepoSessionController c = _controller();
      c.debugHandleEvent(
        GbmEvent(
          GbmEventType.commitMetaReady,
          Uint8List.fromList(<int>[0xff, 0xfe]),
        ),
      );
      expect(c.state.commitMetaReplySeq, 1);
    });

    test('an empty reply still counts', () {
      final FakeRepoSessionController c = _controller();
      c.debugHandleEvent(_commitMetaReady(const <String>[]));
      expect(c.state.commitMetaReplySeq, 1);
      expect(c.state.commitMetaCache, isEmpty);
    });

    test('a reply counts once and lands in the cache in the same publish', () {
      final FakeRepoSessionController c = _controller();
      final List<RepoSessionState> seen = <RepoSessionState>[];
      c.addListener(seen.add, fireImmediately: false);
      final String oid = 'c' * 40;

      c.debugHandleEvent(_commitMetaReady(<String>[oid]));

      expect(c.state.commitMetaReplySeq, 1);
      expect(
        seen
            .firstWhere((RepoSessionState s) => s.commitMetaReplySeq == 1)
            .commitMetaCache
            .containsKey(oid),
        isTrue,
      );
    });
  });

  // 「不自動重讀，F5／回到視窗時清掉再問（建議）」: the sweep itself asks
  // again for what it clears, so a reader that asks only on a user action
  // (the P19 panels, Restore File, Amend) is not left pending for good.
  group('the sweep and failed meta', () {
    GbmEvent outcome({
      List<String> notFound = const <String>[],
      List<String> failed = const <String>[],
    }) => GbmEvent(
      GbmEventType.commitMetaReady,
      utf8.encode(
        jsonEncode(<String, dynamic>{
          'commits': <dynamic>[],
          'notFound': notFound,
          'failed': <dynamic>[
            for (final String oid in failed)
              <String, dynamic>{
                'oid': oid,
                'error': <String, dynamic>{
                  'code': 3,
                  'codeName': 'Io',
                  'message': 'broken pipe',
                  'detail': '',
                  'argv': <String>[],
                  'exitCode': -1,
                },
              },
          ],
        }),
      ),
    );

    List<List<String>> metaRequests(
      FakeRepoSessionController c,
    ) => <List<String>>[
      for (final FakeCommand cmd in c.commandLog)
        if (cmd.name == 'requestCommitMeta') cmd.args['oids']! as List<String>,
    ];

    test('clears failed and missing oids and asks for exactly those once', () {
      final FakeRepoSessionController c = _controller();
      c.debugHandleEvent(
        outcome(notFound: <String>['b' * 40], failed: <String>['c' * 40]),
      );

      c.refreshRepoStatus();

      expect(c.state.commitMetaNotFound, isEmpty);
      expect(c.state.commitMetaErrors, isEmpty);
      expect(metaRequests(c), hasLength(1));
      expect(metaRequests(c).single.toSet(), <String>{'b' * 40, 'c' * 40});
      expect(c.commitMetaInFlight, containsAll(<String>['b' * 40, 'c' * 40]));
    });

    // The fake records its own requests too, so a panel test over it sees
    // what the real controller would.
    test('the fake\'s request puts its oids in flight', () {
      final FakeRepoSessionController c = _controller();
      c.requestCommitMeta(<String>['b' * 40]);
      expect(c.state.commitMetaInFlight, <String>{'b' * 40});
    });

    // Ruling 「F5 也重問在讀的（建議）」: a reply that cannot be decoded
    // names no oid, so what it was for stays in flight -- pending, a spinner
    // -- until the sweep asks for it again.
    test('asks again for what an undecodable reply left in flight', () {
      final FakeRepoSessionController c = _controller();
      c.requestCommitMeta(<String>['d' * 40]);
      c.debugHandleEvent(
        GbmEvent(
          GbmEventType.commitMetaReady,
          Uint8List.fromList(<int>[0xff, 0xfe]),
        ),
      );
      expect(c.state.commitMetaInFlight, <String>{'d' * 40});
      c.commandLog.clear();

      c.refreshRepoStatus();

      expect(metaRequests(c), hasLength(1));
      expect(metaRequests(c).single, <String>['d' * 40]);
      expect(c.state.commitMetaInFlight, <String>{'d' * 40});
    });

    test('one request for in-flight, failed and missing oids together', () {
      final FakeRepoSessionController c = _controller();
      c.debugHandleEvent(
        outcome(notFound: <String>['b' * 40], failed: <String>['c' * 40]),
      );
      c.requestCommitMeta(<String>['d' * 40]);
      c.commandLog.clear();

      c.refreshRepoStatus();

      expect(metaRequests(c), hasLength(1));
      expect(metaRequests(c).single, hasLength(3));
      expect(metaRequests(c).single.toSet(), <String>{
        'b' * 40,
        'c' * 40,
        'd' * 40,
      });
    });

    test('asks for nothing when nothing failed', () {
      final FakeRepoSessionController c = _controller();
      c.refreshRepoStatus();
      expect(metaRequests(c), isEmpty);
    });
  });

  // One oid, one answer: a meta in the cache is what git said, so no error
  // or not-found entry sits beside it -- otherwise the next F5 asks again
  // for a commit already on screen. Reachable across replies (reflog and
  // blame ask on every selection, cached or not), and within one reply
  // when a request names an oid twice and the second read breaks.
  group('a cached meta is the only answer', () {
    const Signature who = Signature(
      name: 'a',
      email: 'a@example.invalid',
      when: 0,
      tzOffsetMinutes: 0,
    );
    final String oid = 'e' * 40;
    final CommitMeta meta = CommitMeta(
      oid: oid,
      tree: '',
      parents: const <String>[],
      author: who,
      committer: who,
      subject: 's',
      body: '',
      signedCommit: false,
    );
    const GitError error = GitError(
      code: 3,
      codeName: 'Io',
      message: 'broken pipe',
      detail: '',
      argv: <String>[],
      exitCode: -1,
    );

    void expectOnlyCached(RepoSessionState s) {
      expect(s.commitMetaCache[oid], same(meta));
      expect(s.commitMetaErrors.containsKey(oid), isFalse);
      expect(s.commitMetaNotFound.contains(oid), isFalse);
      expect(commitMetaLookup(s, oid), isA<CommitMetaAvailable>());
    }

    test('found and failed in one reply', () {
      expectOnlyCached(
        const RepoSessionState().withCommitMetaOutcome(
          found: <CommitMeta>[meta],
          failed: <String, GitError>{oid: error},
        ),
      );
    });

    test('found and not found in one reply', () {
      expectOnlyCached(
        const RepoSessionState().withCommitMetaOutcome(
          found: <CommitMeta>[meta],
          notFound: <String>[oid],
        ),
      );
    });

    test('a later failure for a cached oid', () {
      expectOnlyCached(
        const RepoSessionState()
            .withCommitMetaOutcome(found: <CommitMeta>[meta])
            .withCommitMetaOutcome(failed: <String, GitError>{oid: error}),
      );
    });

    test('a later not-found for a cached oid', () {
      expectOnlyCached(
        const RepoSessionState()
            .withCommitMetaOutcome(found: <CommitMeta>[meta])
            .withCommitMetaOutcome(notFound: <String>[oid]),
      );
    });

    test('F5 does not ask again for it', () {
      final FakeRepoSessionController c = _controller();
      c.emit(
        c.state
            .withCommitMetaOutcome(found: <CommitMeta>[meta])
            .withCommitMetaOutcome(failed: <String, GitError>{oid: error}),
      );
      c.refreshRepoStatus();
      expect(
        c.commandLog.where((FakeCommand x) => x.name == 'requestCommitMeta'),
        isEmpty,
      );
    });
  });
}
