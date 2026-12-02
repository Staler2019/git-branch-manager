// HistoryFilterRequest's value equality, which WorkspaceScreen's dispatcher
// relies on to skip a request equal to the last one it sent; and
// historyFilterRequestFor, which turns the graph branch list into a walk
// (spec sidebar-graph-branch-filter-spec.html R3, R4).
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/ref_snapshot.dart';
import 'package:gbm_flutter/features/history_graph/graph_filter_convergence.dart';

RefInfo _ref(String fullName, {String upstream = ''}) => RefInfo(
  fullName: fullName,
  shortName: fullName.split('/').last,
  kind: fullName.startsWith('refs/remotes/')
      ? RefKind.remoteBranch
      : RefKind.localBranch,
  target: 'a' * 40,
  upstream: upstream,
  ahead: 0,
  behind: 0,
  hasTrackingInfo: upstream.isNotEmpty,
  isGone: false,
  isHead: false,
  isSymbolic: false,
  worktreePath: '',
);

const String _main = 'refs/heads/main';
const String _originMain = 'refs/remotes/origin/main';
const String _wip = 'refs/heads/wip';
const String _askpass = 'refs/remotes/origin/askpass';

final List<RefInfo> _refs = <RefInfo>[
  _ref(_main, upstream: _originMain),
  _ref(_wip),
  _ref(_originMain),
  _ref(_askpass),
];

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

  group('historyFilterRequestFor', () {
    test('an empty list is the unfiltered walk (R3)', () {
      expect(
        historyFilterRequestFor(const <String>[], _refs),
        HistoryFilterRequest.none,
      );
    });

    test('a branch brings its upstream along, and merges are kept (R4)', () {
      final HistoryFilterRequest r = historyFilterRequestFor(const <String>[
        _main,
      ], _refs);

      expect(r.includeRefs, <String>[_main, _originMain]);
      expect(r.noMerges, isFalse);
      expect(r.firstParentOnly, isFalse);
    });

    test('a branch with no upstream, and a remote-only one, go alone', () {
      expect(
        historyFilterRequestFor(const <String>[
          _wip,
          _askpass,
        ], _refs).includeRefs,
        <String>[_wip, _askpass],
      );
    });

    test('an upstream that is also listed appears once, in list order', () {
      expect(
        historyFilterRequestFor(const <String>[
          _originMain,
          _main,
        ], _refs).includeRefs,
        <String>[_originMain, _main],
      );
    });

    test('one branch with no upstream still keeps its merges', () {
      // isLinearWalk() is includeRefs.size() == 1 && noMerges; R4 never sets
      // noMerges, so even one branch with no upstream keeps its merges.
      expect(
        historyFilterRequestFor(const <String>[_wip], _refs).noMerges,
        isFalse,
      );
    });
  });
}
