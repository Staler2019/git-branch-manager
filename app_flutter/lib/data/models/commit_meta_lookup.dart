import '../repositories/repo_session_repository.dart';
import 'commit_meta.dart';
import 'git_error.dart';

/// Which of five cases one commit's metadata is in -- the one place that
/// reads [RepoSessionState.commitMetaCache], [RepoSessionState.commitMetaNotFound]
/// and [RepoSessionState.commitMetaErrors] together, so no reader re-derives it
/// (read-failure-states-spec.html §2c, §2e). Value-equal, so a `select` through
/// [commitMetaLookup] rebuilds a reader only when its own commit's case changes.
sealed class CommitMetaLookup {
  const CommitMetaLookup();
}

final class CommitMetaAvailable extends CommitMetaLookup {
  const CommitMetaAvailable(this.meta);

  final CommitMeta meta;

  @override
  bool operator ==(Object other) =>
      other is CommitMetaAvailable && identical(other.meta, meta);

  @override
  int get hashCode => identityHashCode(meta);
}

/// git has no such object: 「This commit is no longer in the object database」.
final class CommitMetaNotInOdb extends CommitMetaLookup {
  const CommitMetaNotInOdb();

  @override
  bool operator ==(Object other) => other is CommitMetaNotInOdb;

  @override
  int get hashCode => (CommitMetaNotInOdb).hashCode;
}

/// The read failed. [error] is the object the controller stored and logged,
/// which is what lets `Open log` find that failure's own line.
final class CommitMetaReadFailed extends CommitMetaLookup {
  const CommitMetaReadFailed(this.error);

  final GitError error;

  @override
  bool operator ==(Object other) =>
      other is CommitMetaReadFailed && identical(other.error, error);

  @override
  int get hashCode => identityHashCode(error);
}

/// Not answered yet, and a request is on the way
/// ([RepoSessionState.commitMetaInFlight]).
final class CommitMetaPending extends CommitMetaLookup {
  const CommitMetaPending();

  @override
  bool operator ==(Object other) => other is CommitMetaPending;

  @override
  int get hashCode => (CommitMetaPending).hashCode;
}

/// No answer and nothing on the way: never asked for, or answered and then
/// evicted by the cache cap. Not a failure, so 「不自動重讀」 does not cover
/// it (read-failure-states-spec.html §2c, 2026-12-01).
final class CommitMetaNotLoaded extends CommitMetaLookup {
  const CommitMetaNotLoaded();

  @override
  bool operator ==(Object other) => other is CommitMetaNotLoaded;

  @override
  int get hashCode => (CommitMetaNotLoaded).hashCode;
}

CommitMetaLookup commitMetaLookup(RepoSessionState state, String oid) {
  final CommitMeta? meta = state.commitMetaCache[oid];
  if (meta != null) return CommitMetaAvailable(meta);
  final GitError? error = state.commitMetaErrors[oid];
  if (error != null) return CommitMetaReadFailed(error);
  if (state.commitMetaNotFound.contains(oid)) return const CommitMetaNotInOdb();
  if (state.commitMetaInFlight.contains(oid)) return const CommitMetaPending();
  return const CommitMetaNotLoaded();
}

/// Spec §2c's shared rule: 「讀取失敗寫 無法載入 commit 資訊。<原因>」
/// (ruling 「跟 H4 一樣（建議）」).
String commitMetaFailureSentence(GitError error) =>
    '無法載入 commit 資訊。${error.message}';

/// Spec §2c's shared rule for a commit git no longer has (ruling
/// 「如果都是英文就統一英文」).
const String kCommitNotInOdbSentence =
    'This commit is no longer in the object database';
