// The History graph's branch list: the branches the user picked from the
// sidebar rows, remembered per repository across restarts (ruling
// 2026-12-03: 「清單要跨repo、session記住」; spec
// sidebar-graph-branch-filter-spec.html R2, R9, R10, I8).
//
// A restart is modelled as a second ProviderContainer over the same
// SharedPreferences: the only way it can see the list is through the disk.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/repositories/graph_branch_filter_repository.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

final RepoIdentity _a = RepoIdentity.forWorkDir('/repos/a');
final RepoIdentity _b = RepoIdentity.forWorkDir('/repos/b');

const String _main = 'refs/heads/main';
const String _wip = 'refs/heads/wip';
const String _askpass = 'refs/remotes/origin/askpass';

ProviderContainer _container(SharedPreferences prefs) {
  final ProviderContainer c = ProviderContainer(
    overrides: <Override>[sharedPreferencesProvider.overrideWithValue(prefs)],
  );
  addTearDown(c.dispose);
  return c;
}

GraphBranchFilterNotifier _notifier(ProviderContainer c, RepoIdentity id) =>
    c.read(graphBranchFilterProvider(id).notifier);

void main() {
  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    prefs = await SharedPreferences.getInstance();
  });

  test('empty for a repository that has never picked a branch', () {
    expect(_container(prefs).read(graphBranchFilterProvider(_a)), isEmpty);
  });

  test('toggle adds a branch, and survives a restart', () async {
    await _notifier(_container(prefs), _a).toggle(_main);

    expect(_container(prefs).read(graphBranchFilterProvider(_a)), <String>[
      _main,
    ]);
  });

  test('toggling a listed branch removes it, on disk too', () async {
    final ProviderContainer c = _container(prefs);
    await _notifier(c, _a).toggle(_main);
    await _notifier(c, _a).toggle(_wip);
    await _notifier(c, _a).toggle(_main);

    expect(c.read(graphBranchFilterProvider(_a)), <String>[_wip]);
    expect(_container(prefs).read(graphBranchFilterProvider(_a)), <String>[
      _wip,
    ]);
  });

  test('addAll joins the list in order and skips what is already there '
      '(R9: 加入, not 取代)', () async {
    final ProviderContainer c = _container(prefs);
    await _notifier(c, _a).toggle(_main);
    await _notifier(c, _a).addAll(<String>[_wip, _main, _askpass]);

    expect(c.read(graphBranchFilterProvider(_a)), <String>[
      _main,
      _wip,
      _askpass,
    ]);
    expect(_container(prefs).read(graphBranchFilterProvider(_a)), <String>[
      _main,
      _wip,
      _askpass,
    ]);
  });

  test('clear empties the list, on disk too (R10)', () async {
    final ProviderContainer c = _container(prefs);
    await _notifier(c, _a).addAll(<String>[_main, _wip]);
    await _notifier(c, _a).clear();

    expect(c.read(graphBranchFilterProvider(_a)), isEmpty);
    expect(_container(prefs).read(graphBranchFilterProvider(_a)), isEmpty);
  });

  test('two repositories keep their own list', () async {
    final ProviderContainer c = _container(prefs);
    await _notifier(c, _a).toggle(_main);
    await _notifier(c, _b).toggle(_wip);

    final ProviderContainer restarted = _container(prefs);
    expect(restarted.read(graphBranchFilterProvider(_a)), <String>[_main]);
    expect(restarted.read(graphBranchFilterProvider(_b)), <String>[_wip]);
  });

  test('pruneTo drops names that no longer exist and keeps the order '
      '(I8)', () async {
    final ProviderContainer c = _container(prefs);
    await _notifier(c, _a).addAll(<String>[_main, _askpass, _wip]);
    await _notifier(c, _a).pruneTo(<String>{_wip, _main});

    expect(c.read(graphBranchFilterProvider(_a)), <String>[_main, _wip]);
    expect(_container(prefs).read(graphBranchFilterProvider(_a)), <String>[
      _main,
      _wip,
    ]);
  });
}
