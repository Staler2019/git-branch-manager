// The `Open log` button on a panel's failure banner
// (read-failure-states-spec.html) opens the drawer the way the status bar's
// red summary does, and -- unlike View → Log, which toggles -- never closes a
// drawer the user is already reading. It opens at the line its own failure
// wrote, not the newest error (read-failure-states-spec.html §2d; ruling
// 「併入 S3c 修（建議）」), falling back to the newest error when that line is
// not in the log.
//
// Integration tier: the button reads WorkspaceLogScope, which only the real
// WorkspaceScreen provides, from a ShellRoute child like every panel page.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/ffi/gbm_bindings.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/models/operation_record.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/features/log_drawer/log_drawer.dart';
import 'package:gbm_flutter/widgets/gbm_read_failure_banner.dart';
import 'package:go_router/go_router.dart';

import '../support/pump_workspace.dart';
import '../support/read_bindings.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

const String _bannerPath = '/banner-probe';

final List<RouteBase> _bannerRoute = <RouteBase>[
  GoRoute(
    path: _bannerPath,
    builder: (BuildContext context, GoRouterState state) =>
        GbmReadFailureBanner(message: 'blame failed', error: _bannerError),
  ),
];

/// The error the probe banner draws; set before navigating to it.
GitError _bannerError = GitError.fromJson(gitErrorJson('never logged'));

double _drawerHeight(WidgetTester tester) =>
    tester.getSize(find.byType(LogDrawer)).height;

Future<PumpedWorkspace> _pump(WidgetTester tester) =>
    pumpWorkspace(tester, identity: _identity, extraRoutes: _bannerRoute);

Future<void> _go(WidgetTester tester, PumpedWorkspace pumped) async {
  pumped.router.go(_bannerPath);
  await tester.pumpAndSettle();
}

Future<void> _showBanner(WidgetTester tester) async {
  _bannerError = GitError.fromJson(gitErrorJson('never logged'));
  await _go(tester, await _pump(tester));
}

LogDrawer _drawer(WidgetTester tester) =>
    tester.widget<LogDrawer>(find.byType(LogDrawer));

void main() {
  testWidgets('with the drawer closed, Open log opens it', (tester) async {
    await _showBanner(tester);
    expect(_drawerHeight(tester), 0);

    await tester.tap(find.text('Open log'));
    await tester.pumpAndSettle();

    expect(_drawerHeight(tester), greaterThan(0));
  });

  testWidgets('with the drawer already open, Open log keeps it open', (
    tester,
  ) async {
    await _showBanner(tester);
    await tester.tap(find.text('Open log'));
    await tester.pumpAndSettle();
    expect(_drawerHeight(tester), greaterThan(0));

    await tester.tap(find.text('Open log'));
    await tester.pumpAndSettle();

    expect(_drawerHeight(tester), greaterThan(0));
  });

  testWidgets('Open log opens at the line its own failure wrote, not the '
      'newest error', (tester) async {
    final PumpedWorkspace pumped = await _pump(tester);
    pumped.controller.debugHandleEvent(
      readyEvent(GbmEventType.remotesUpdated, <String, dynamic>{
        'error': gitErrorJson('fatal: remotes'),
      }),
    );
    final GbmLogEntry own = pumped.controller.state.operationLog.last;
    pumped.controller.debugHandleEvent(
      readyEvent(GbmEventType.bisectStatusUpdated, <String, dynamic>{
        'error': gitErrorJson('fatal: bisect'),
      }),
    );
    _bannerError = pumped.controller.state.remotesError!;
    await _go(tester, pumped);

    await tester.tap(find.text('Open log'));
    await tester.pumpAndSettle();

    expect(identical(_drawer(tester).focusEntry, own), isTrue);
    expect(
      identical(
        _drawer(tester).focusEntry,
        pumped.controller.state.operationLog.last,
      ),
      isFalse,
    );
  });

  testWidgets('an error with no line of its own opens at the newest error', (
    tester,
  ) async {
    final PumpedWorkspace pumped = await _pump(tester);
    pumped.controller.debugHandleEvent(
      readyEvent(GbmEventType.remotesUpdated, <String, dynamic>{
        'error': gitErrorJson('fatal: remotes'),
      }),
    );
    _bannerError = GitError.fromJson(gitErrorJson('never logged'));
    await _go(tester, pumped);

    await tester.tap(find.text('Open log'));
    await tester.pumpAndSettle();

    expect(
      identical(
        _drawer(tester).focusEntry,
        pumped.controller.state.operationLog.last,
      ),
      isTrue,
    );
  });
}
