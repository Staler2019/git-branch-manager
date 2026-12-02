// commitMetaLookup: the one place that says which of four cases a commit's
// metadata is in (read-failure-states-spec.html §2c, §2e), so no reader
// re-derives it from three maps.
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/commit_meta.dart';
import 'package:gbm_flutter/data/models/commit_meta_lookup.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/models/signature.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';

const Signature _sig = Signature(
  name: '',
  email: '',
  when: 0,
  tzOffsetMinutes: 0,
);

const CommitMeta _meta = CommitMeta(
  oid: 'a',
  tree: '',
  parents: <String>[],
  author: _sig,
  committer: _sig,
  subject: 'first',
  body: '',
  signedCommit: false,
);

const GitError _error = GitError(
  code: 3,
  codeName: 'Io',
  message: 'broken pipe',
  detail: '',
  argv: <String>[],
  exitCode: -1,
);

void main() {
  const RepoSessionState state = RepoSessionState(
    commitMetaCache: <String, CommitMeta>{'a': _meta},
    commitMetaNotFound: <String>{'b'},
    commitMetaErrors: <String, GitError>{'c': _error},
    commitMetaInFlight: <String>{'e'},
  );

  test('each of the five cases', () {
    expect(commitMetaLookup(state, 'a'), const CommitMetaAvailable(_meta));
    expect(commitMetaLookup(state, 'b'), const CommitMetaNotInOdb());
    expect(commitMetaLookup(state, 'c'), const CommitMetaReadFailed(_error));
    expect(commitMetaLookup(state, 'e'), const CommitMetaPending());
    // No answer and nothing on the way: an answer evicted by the cache cap.
    expect(commitMetaLookup(state, 'd'), const CommitMetaNotLoaded());
  });

  test('a failure carries the stored error object itself', () {
    final CommitMetaLookup lookup = commitMetaLookup(state, 'c');
    expect(identical((lookup as CommitMetaReadFailed).error, _error), isTrue);
  });

  test('the shared sentences', () {
    expect(commitMetaFailureSentence(_error), '無法載入 commit 資訊。broken pipe');
    expect(
      kCommitNotInOdbSentence,
      'This commit is no longer in the object database',
    );
  });
}
