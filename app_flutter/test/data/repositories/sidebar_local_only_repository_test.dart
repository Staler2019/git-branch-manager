// The sidebar's "Local branches only" toggle is remembered per repository
// and survives a restart (ruling 2026-12-02: 「每個 repo、跨重開 app 保存」).
//
// A restart is modelled as a second ProviderContainer over the same
// SharedPreferences: the first container's in-memory state is gone, so the
// only way the second one can read `true` is through the disk write.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/sidebar_local_only_repository.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

final RepoIdentity _a = RepoIdentity.forWorkDir('/repos/a');
final RepoIdentity _b = RepoIdentity.forWorkDir('/repos/b');

ProviderContainer _container(SharedPreferences prefs) {
  final ProviderContainer c = ProviderContainer(
    overrides: <Override>[sharedPreferencesProvider.overrideWithValue(prefs)],
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    prefs = await SharedPreferences.getInstance();
  });

  test('is off for a repository that has never been toggled', () {
    expect(_container(prefs).read(sidebarLocalOnlyProvider(_a)), isFalse);
  });

  test('a toggle survives a restart', () async {
    await _container(prefs)
        .read(sidebarLocalOnlyProvider(_a).notifier)
        .toggle();

    expect(_container(prefs).read(sidebarLocalOnlyProvider(_a)), isTrue);
  });

  test(
    'toggling back off is persisted too, not just the first write',
    () async {
      final ProviderContainer first = _container(prefs);
      await first.read(sidebarLocalOnlyProvider(_a).notifier).toggle();
      await first.read(sidebarLocalOnlyProvider(_a).notifier).toggle();

      expect(first.read(sidebarLocalOnlyProvider(_a)), isFalse);
      expect(_container(prefs).read(sidebarLocalOnlyProvider(_a)), isFalse);
    },
  );

  test(
    'two repositories keep their own value, in memory and on disk',
    () async {
      final ProviderContainer first = _container(prefs);
      await first.read(sidebarLocalOnlyProvider(_a).notifier).toggle();

      expect(first.read(sidebarLocalOnlyProvider(_a)), isTrue);
      expect(first.read(sidebarLocalOnlyProvider(_b)), isFalse);

      final ProviderContainer restarted = _container(prefs);
      expect(restarted.read(sidebarLocalOnlyProvider(_a)), isTrue);
      expect(restarted.read(sidebarLocalOnlyProvider(_b)), isFalse);
    },
  );
}
