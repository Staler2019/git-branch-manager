// View → Local branches only flips the same per-repository preference as
// the sidebar's toggle button, from both menu paths -- the in-window
// MenuBarRow and the macOS system menu, which both read
// `_buildActionHandlers()`'s map ([ACT-one-handler-map]). No shortcut is
// bound (design D3), so there is no keyboard path to cover.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/actions/gbm_action_id.dart';
import 'package:gbm_flutter/actions/gbm_menu_model.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/sidebar_local_only_repository.dart';
import 'package:gbm_flutter/features/workspace/widgets/platform_menu_bar_host.dart';

import '../support/pump_workspace.dart';

final RepoIdentity _identity = RepoIdentity(
  workDir: '/test/repo',
  gitDir: '/test/repo/.git',
);

const String _label = 'Local branches only';

PlatformMenuItem? _findMenuItem(List<PlatformMenuItem> menus, String label) {
  for (final PlatformMenuItem item in menus) {
    if (item is PlatformMenu) {
      final PlatformMenuItem? found = _findMenuItem(item.menus, label);
      if (found != null) return found;
    } else if (item.label == label) {
      return item;
    }
  }
  return null;
}

bool _localOnly(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(Scaffold).first))
        .read(sidebarLocalOnlyProvider(_identity));

/// The View menu's row. The sidebar button carries the same words, but as a
/// Tooltip message, which builds no Text until hovered.
Finder get _menuItem => find.text(_label);

void main() {
  test('the View menu lists it right after Toggle sidebar (design I6)', () {
    final GbmMenuModel view = gbmMenus.firstWhere((m) => m.title == 'View');
    final List<GbmActionId> ids = view.items.map((i) => i.id).toList();

    expect(
      ids.indexOf(GbmActionId.viewLocalBranchesOnly),
      ids.indexOf(GbmActionId.viewToggleSidebar) + 1,
    );
    expect(
      view.items
          .firstWhere((i) => i.id == GbmActionId.viewLocalBranchesOnly)
          .label,
      _label,
    );
  });

  testWidgets('the in-window View > Local branches only toggles the '
      'preference, both ways', (WidgetTester tester) async {
    await pumpWorkspace(tester, identity: _identity);
    expect(_localOnly(tester), isFalse);

    await tester.tap(find.text('View'));
    await tester.pumpAndSettle();
    await tester.tap(_menuItem);
    await tester.pumpAndSettle();
    expect(_localOnly(tester), isTrue);

    await tester.tap(find.text('View'));
    await tester.pumpAndSettle();
    await tester.tap(_menuItem);
    await tester.pumpAndSettle();
    expect(_localOnly(tester), isFalse);
  });

  testWidgets('the macOS system menu item toggles it through the same map', (
    WidgetTester tester,
  ) async {
    await pumpWorkspace(tester, identity: _identity, isMacOS: true);
    final PlatformMenuItem? item = _findMenuItem(
      tester
          .widget<PlatformMenuBarHost>(find.byType(PlatformMenuBarHost))
          .platformMenus(),
      _label,
    );
    expect(item, isNotNull);
    expect(item!.onSelected, isNotNull, reason: 'null greys it out natively');

    item.onSelected!();
    await tester.pumpAndSettle();
    expect(_localOnly(tester), isTrue);
  });
}
