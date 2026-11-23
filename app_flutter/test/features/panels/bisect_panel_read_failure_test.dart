// BisectPanel's failure states (read-failure-states-spec.html). The bisect
// status is a refreshed read (R class): a failed refresh keeps the status it
// had and says so in the panel banner, with Open log.
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/bisect_status.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/features/panels/bisect_panel.dart';
import 'package:gbm_flutter/features/panels/panel_filter_field.dart';
import 'package:gbm_flutter/features/panels/panel_widgets.dart';
import 'package:gbm_flutter/widgets/gbm_banner.dart';
import 'package:gbm_flutter/widgets/gbm_open_log_button.dart';
import 'package:gbm_flutter/widgets/gbm_read_failure_banner.dart';

import 'panel_test_support.dart';

const BisectStatus _running = BisectStatus(
  active: true,
  currentOid: 'cccccccdddd',
  badOid: 'bbbbbbbaaaa',
  goodOids: <String>['9999999eeee'],
  skippedOids: <String>[],
  logText: '# bad: [bbbbbbbaaaa] broke it',
);

const GitError _statusError = GitError(
  code: 2,
  codeName: 'CommandFailed',
  message: 'fatal: could not read BISECT_LOG',
  detail: '',
  argv: <String>['git', 'bisect', 'log'],
  exitCode: 1,
);

void main() {
  // (w1)
  testWidgets('a failed status refresh keeps the steps and shows the banner', (
    tester,
  ) async {
    final PumpedPanel pumped = await pumpPanel(
      tester,
      BisectPanel(identity: panelTestIdentity),
      state: const RepoSessionState(isOpen: true, bisectStatus: _running),
    );
    expect(find.byType(GbmWarningBanner), findsNothing);
    final int stepsBefore = find.textContaining('bbbbbbb').evaluate().length;
    expect(stepsBefore, greaterThan(0));

    pumped.fake.emit(pumped.fake.state.copyWith(bisectError: _statusError));
    await tester.pumpAndSettle();

    expect(find.textContaining('bbbbbbb').evaluate().length, stepsBefore);
    expect(find.text('無法讀取 bisect 狀態。${_statusError.message}'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(GbmWarningBanner),
        matching: find.byType(GbmOpenLogButton),
      ),
      findsOneWidget,
    );
    // The banner carries the stored error object itself, which is how Open
    // log finds that failure's own log line.
    expect(
      identical(
        tester
            .widget<GbmReadFailureBanner>(find.byType(GbmReadFailureBanner))
            .error,
        _statusError,
      ),
      isTrue,
    );
  });

  // Failed with no running bisect in hand: core reads the bisect log only
  // when the file exists, so a failure means one is most likely running --
  // no Start form, no 「No bisect in progress」 (read-failure-states-spec.html
  // §2d; ruling 「處理，描述目前讀取不到」).
  testWidgets('a failure with no running status in hand says the state could '
      'not be read, and draws no Start form', (tester) async {
    final PumpedPanel pumped = await pumpPanel(
      tester,
      BisectPanel(identity: panelTestIdentity),
      state: const RepoSessionState(isOpen: true),
    );
    expect(find.text('Start bisect'), findsOneWidget);

    pumped.fake.emit(pumped.fake.state.copyWith(bisectError: _statusError));
    await tester.pumpAndSettle();

    expect(find.text('Start bisect'), findsNothing);
    expect(find.text('No bisect in progress'), findsNothing);
    expect(find.text('Bisect state could not be read'), findsOneWidget);
    expect(find.byType(PanelEmptyList), findsNothing);
    expect(
      tester
          .widget<PanelFilterField>(find.byType(PanelFilterField))
          .disabledReason,
      '讀不到 bisect 狀態，沒有已標記的步驟可以篩選',
    );

    pumped.fake.emit(pumped.fake.state.copyWith(clearBisectError: true));
    await tester.pumpAndSettle();

    expect(find.text('Start bisect'), findsOneWidget);
    expect(find.text('Bisect state could not be read'), findsNothing);
    expect(
      tester
          .widget<PanelFilterField>(find.byType(PanelFilterField))
          .disabledReason,
      '還沒開始 bisect，沒有已標記的步驟可以篩選',
    );
  });

  testWidgets('a failure with a running status in hand keeps its detail', (
    tester,
  ) async {
    final PumpedPanel pumped = await pumpPanel(
      tester,
      BisectPanel(identity: panelTestIdentity),
      state: const RepoSessionState(isOpen: true, bisectStatus: _running),
    );

    pumped.fake.emit(pumped.fake.state.copyWith(bisectError: _statusError));
    await tester.pumpAndSettle();

    expect(find.text('Bisect state could not be read'), findsNothing);
    expect(find.text('Marked so far'), findsOneWidget);
  });

  testWidgets('a failure over a running bisect with no marks leaves the '
      'steps blank', (tester) async {
    const BisectStatus started = BisectStatus(
      active: true,
      currentOid: 'cccccccdddd',
      badOid: '',
      goodOids: <String>[],
      skippedOids: <String>[],
      logText: '',
    );
    final PumpedPanel pumped = await pumpPanel(
      tester,
      BisectPanel(identity: panelTestIdentity),
      state: const RepoSessionState(isOpen: true, bisectStatus: started),
    );
    expect(find.byType(PanelEmptyList), findsOneWidget);

    pumped.fake.emit(pumped.fake.state.copyWith(bisectError: _statusError));
    await tester.pumpAndSettle();

    expect(find.byType(PanelEmptyList), findsNothing);
  });
}
