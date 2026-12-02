// HistoryFilterRequest's value equality, which WorkspaceScreen's dispatcher
// relies on to skip a request equal to the last one it sent.
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/features/history_graph/graph_filter_convergence.dart';

HistoryFilterRequest _req(List<String> refs, {bool noMerges = false}) =>
    HistoryFilterRequest(includeRefs: refs, noMerges: noMerges);

void main() {
  test('equal requests compare equal, so an identical one can be skipped', () {
    // Without value equality every unrelated rebuild would restart a walk.
    expect(_req(<String>['refs/heads/a']), _req(<String>['refs/heads/a']));
    expect(
      _req(<String>['refs/heads/a']).hashCode,
      _req(<String>['refs/heads/a']).hashCode,
    );
  });

  test('a different ref, ref order or flag makes a different request', () {
    expect(
      _req(<String>['refs/heads/a']),
      isNot(_req(<String>['refs/heads/b'])),
    );
    expect(
      _req(<String>['refs/heads/a', 'refs/heads/b']),
      isNot(_req(<String>['refs/heads/b', 'refs/heads/a'])),
    );
    expect(
      _req(<String>['refs/heads/a']),
      isNot(_req(<String>['refs/heads/a'], noMerges: true)),
    );
  });

  test('none is the unfiltered walk: no refs, merges kept', () {
    expect(HistoryFilterRequest.none.includeRefs, isEmpty);
    expect(HistoryFilterRequest.none.noMerges, isFalse);
    expect(HistoryFilterRequest.none.firstParentOnly, isFalse);
  });
}
