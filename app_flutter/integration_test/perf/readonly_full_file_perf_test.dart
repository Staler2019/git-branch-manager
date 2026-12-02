// Measures History's and Compare's read-only pane (`ReadOnlyFileDiffPane`)
// drawing a full-file diff -- one hunk of the whole file -- in both modes,
// for 1k / 5k lines (5k is `fullFileViewMaxLines`' default, the largest file
// the view draws whole unless the user raises it). Plan S3-dv's stop
// condition: a frame over 16 ms at 5k lines is reported before shipping.
// A measurement, not a gate, as full_file_view_perf_test.dart.
//
//   flutter drive --profile -d macos --driver=integration_test/perf/driver.dart \
//     --target=integration_test/perf/readonly_full_file_perf_test.dart
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/parsed_diff.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/data/repositories/diff_view_mode_repository.dart';
import 'package:gbm_flutter/features/diff/widgets/readonly_file_diff_pane.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/theme_mode_provider.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One hunk of [total] lines with a one-line replacement at each of
/// [edited]: the shape gbm_request_*_full_diff answers with.
DiffFile _full(int total, List<int> edited) {
  final List<DiffLine> lines = <DiffLine>[];
  for (int l = 1; l <= total; l++) {
    final String text = '    final value$l = compute(input, $l); // body';
    if (edited.contains(l)) {
      lines
        ..add(
          DiffLine(
            kind: DiffLineKind.removed,
            oldLine: l,
            newLine: 0,
            text: text,
          ),
        )
        ..add(
          DiffLine(
            kind: DiffLineKind.added,
            oldLine: 0,
            newLine: l,
            text: '$text edited',
          ),
        );
    } else {
      lines.add(
        DiffLine(
          kind: DiffLineKind.context,
          oldLine: l,
          newLine: l,
          text: text,
        ),
      );
    }
  }
  return DiffFile(
    oldPath: 'a.dart',
    newPath: 'a.dart',
    kind: FileChangeKind.modified,
    oldMode: '',
    newMode: '',
    oldBlob: '',
    newBlob: '',
    binary: false,
    similarity: 0,
    addedLines: edited.length,
    removedLines: edited.length,
    displayPath: 'a.dart',
    hunks: <DiffHunk>[
      DiffHunk(
        oldStart: 1,
        oldCount: total,
        newStart: 1,
        newCount: total,
        heading: '',
        lines: lines,
      ),
    ],
  );
}

double _ms(Duration d) => d.inMicroseconds / 1000;

double _percentile(List<double> sorted, double p) =>
    sorted.isEmpty ? 0 : sorted[((sorted.length - 1) * p).round()];

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  for (final DiffViewMode mode in DiffViewMode.values) {
    for (final int total in <int>[1000, 5000]) {
      testWidgets('read-only pane, full file, $total lines, ${mode.name}', (
        WidgetTester tester,
      ) async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        final DiffFile full = _full(total, <int>[total ~/ 4, (3 * total) ~/ 4]);

        final List<FrameTiming> timings = <FrameTiming>[];
        void collect(List<FrameTiming> t) => timings.addAll(t);
        SchedulerBinding.instance.addTimingsCallback(collect);
        addTearDown(
          () => SchedulerBinding.instance.removeTimingsCallback(collect),
        );

        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();

        final Stopwatch open = Stopwatch()..start();
        await tester.pumpWidget(
          ProviderScope(
            overrides: <Override>[
              sharedPreferencesProvider.overrideWithValue(prefs),
            ],
            child: MaterialApp(
              theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
              home: Scaffold(
                body: ReadOnlyFileDiffPane(
                  title: 'a.dart',
                  file: full,
                  fullDiffFile: full,
                  fullFile: true,
                  fullFileMaxLines: 20000,
                  mode: mode,
                  onModeChanged: (_) {},
                  onToggleFullFile: () {},
                ),
              ),
            ),
          ),
        );
        open.stop();

        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 600)),
        );
        final List<FrameTiming> openFrames = List<FrameTiming>.of(timings);
        timings.clear();

        // The vertical list, not GbmCodeHScroll's horizontal scroller,
        // which comes first in the tree.
        final ScrollableState scrollable = tester
            .stateList<ScrollableState>(find.byType(Scrollable))
            .firstWhere(
              (ScrollableState s) => s.position.axis == Axis.vertical,
            );
        final ScrollPosition position = scrollable.position;
        final double extent = position.maxScrollExtent;
        const int frames = 120;
        for (int i = 1; i <= frames; i++) {
          position.jumpTo(extent * i / frames);
          await tester.pump();
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 600)),
        );

        final List<double> build =
            timings.map((FrameTiming t) => _ms(t.buildDuration)).toList()
              ..sort();
        final List<double> raster =
            timings.map((FrameTiming t) => _ms(t.rasterDuration)).toList()
              ..sort();
        double maxOf(double Function(FrameTiming) f) => openFrames.isEmpty
            ? double.nan
            : openFrames.map(f).reduce((double a, double b) => a > b ? a : b);

        // ignore: avoid_print
        print(
          'PERF readonly mode=${mode.name} lines=$total '
          'openWallMs=${_ms(open.elapsed).toStringAsFixed(1)} '
          'openBuildMs=${maxOf((FrameTiming t) => _ms(t.buildDuration)).toStringAsFixed(1)} '
          'openRasterMs=${maxOf((FrameTiming t) => _ms(t.rasterDuration)).toStringAsFixed(1)} '
          'scrollFrames=${timings.length} '
          'scrollBuildP90=${_percentile(build, .9).toStringAsFixed(1)} '
          'scrollBuildMax=${_percentile(build, 1).toStringAsFixed(1)} '
          'scrollRasterP90=${_percentile(raster, .9).toStringAsFixed(1)} '
          'scrollRasterMax=${_percentile(raster, 1).toStringAsFixed(1)} '
          'extent=${extent.toStringAsFixed(0)}',
        );
      });
    }
  }
}
