// SideBySideDiffView as a lazily built list, as diff_page_lazy_test.dart is
// for DiffPage: built whole, a 5,000-line full-file hunk cost 1600 ms before
// the first frame in profile mode (integration_test/perf/
// readonly_full_file_perf_test.dart, plan S3-dv's stop condition). Lazy, it
// must still paint every row exactly where the eager list painted it. The
// rects below were recorded from the eager version at 9ab24efc and are the
// oracle; they are not derived from the code under test.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/parsed_diff.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/features/diff/side_by_side_diff_view.dart';
import 'package:gbm_flutter/features/diff/widgets/side_by_side_cell.dart';

import '../../support/pump_app.dart';

DiffHunk _numbered(String sketch, {required int start, required int hunk}) {
  int oldLine = start;
  int newLine = start;
  final List<DiffLine> lines = <DiffLine>[];
  for (int i = 0; i < sketch.length; i++) {
    final String c = sketch[i];
    lines.add(
      DiffLine(
        kind: switch (c) {
          '+' => DiffLineKind.added,
          '-' => DiffLineKind.removed,
          _ => DiffLineKind.context,
        },
        oldLine: c == '+' ? 0 : oldLine++,
        newLine: c == '-' ? 0 : newLine++,
        text: 'h$hunk l$i',
      ),
    );
  }
  return DiffHunk(
    oldStart: start,
    oldCount: oldLine - start,
    newStart: start,
    newCount: newLine - start,
    heading: 'fn()',
    lines: lines,
  );
}

DiffFile _file(String path, List<DiffHunk> hunks, {bool binary = false}) =>
    DiffFile(
      oldPath: path,
      newPath: path,
      kind: FileChangeKind.modified,
      oldMode: '',
      newMode: '',
      oldBlob: '',
      newBlob: '',
      binary: binary,
      similarity: 0,
      addedLines: 0,
      removedLines: 0,
      displayPath: path,
      hunks: hunks,
    );

/// Two hunks, a binary notice between files, and a second file: every kind
/// of item the flattened list holds.
final ParsedDiff _mixed = ParsedDiff(
  files: <DiffFile>[
    _file('a.dart', <DiffHunk>[
      _numbered('..-+..', start: 3, hunk: 0),
      _numbered('.--+.', start: 20, hunk: 1),
    ]),
    _file('b.png', const <DiffHunk>[], binary: true),
    _file('c.dart', <DiffHunk>[_numbered('.+.', start: 1, hunk: 2)]),
  ],
  truncated: false,
  inputBytes: 0,
);

Future<void> _pump(WidgetTester tester, ParsedDiff diff) => pumpGbmWidget(
  tester,
  child: Align(
    alignment: Alignment.topLeft,
    child: SizedBox(
      width: 600,
      height: 600,
      child: SideBySideDiffView(diff: diff),
    ),
  ),
);

/// Every text, as `text@rect`, relative to the view, sorted.
List<String> _layout(WidgetTester tester) {
  final Offset origin = tester.getTopLeft(find.byType(SideBySideDiffView));
  String r(Rect rect) {
    final Rect s = rect.shift(-origin);
    return '${s.left.toStringAsFixed(1)},${s.top.toStringAsFixed(1)},'
        '${s.width.toStringAsFixed(1)}x${s.height.toStringAsFixed(1)}';
  }

  return <String>[
    for (final Element e in find.byType(RichText).evaluate())
      '${(e.widget as RichText).text.toPlainText()}@'
          '${r(tester.getRect(find.byWidget(e.widget)))}',
  ]..sort();
}

const List<String> _eager = <String>[
  '@@ -3,5 +3,5 @@ fn()@12.0,2.0,576.0x17.0',
  '3@8.0,22.0,36.0x17.0',
  'h0 l0@52.0,22.0,239.5x20.0',
  '3@308.5,22.0,36.0x17.0',
  'h0 l0@352.5,22.0,239.5x20.0',
  '4@8.0,44.0,36.0x17.0',
  'h0 l1@52.0,44.0,239.5x20.0',
  '4@308.5,44.0,36.0x17.0',
  'h0 l1@352.5,44.0,239.5x20.0',
  '5@8.0,66.0,36.0x17.0',
  'h0 l2@52.0,66.0,239.5x20.0',
  '5@308.5,66.0,36.0x17.0',
  'h0 l3@352.5,66.0,239.5x20.0',
  '6@8.0,88.0,36.0x17.0',
  'h0 l4@52.0,88.0,239.5x20.0',
  '6@308.5,88.0,36.0x17.0',
  'h0 l4@352.5,88.0,239.5x20.0',
  '7@8.0,110.0,36.0x17.0',
  'h0 l5@52.0,110.0,239.5x20.0',
  '7@308.5,110.0,36.0x17.0',
  'h0 l5@352.5,110.0,239.5x20.0',
  '@@ -20,4 +20,3 @@ fn()@12.0,133.0,576.0x17.0',
  '20@8.0,153.0,36.0x17.0',
  'h1 l0@52.0,153.0,239.5x20.0',
  '20@308.5,153.0,36.0x17.0',
  'h1 l0@352.5,153.0,239.5x20.0',
  '21@8.0,175.0,36.0x17.0',
  'h1 l1@52.0,175.0,239.5x20.0',
  '21@308.5,175.0,36.0x17.0',
  'h1 l3@352.5,175.0,239.5x20.0',
  '22@8.0,197.0,36.0x17.0',
  'h1 l2@52.0,197.0,239.5x20.0',
  '23@8.0,219.0,36.0x17.0',
  'h1 l4@52.0,219.0,239.5x20.0',
  '22@308.5,219.0,36.0x17.0',
  'h1 l4@352.5,219.0,239.5x20.0',
  'b.png (binary file)@12.0,252.0,576.0x19.0',
  '@@ -1,2 +1,3 @@ fn()@12.0,285.0,576.0x17.0',
  '1@8.0,305.0,36.0x17.0',
  'h2 l0@52.0,305.0,239.5x20.0',
  '1@308.5,305.0,36.0x17.0',
  'h2 l0@352.5,305.0,239.5x20.0',
  '2@308.5,327.0,36.0x17.0',
  'h2 l1@352.5,327.0,239.5x20.0',
  '2@8.0,349.0,36.0x17.0',
  'h2 l2@52.0,349.0,239.5x20.0',
  '3@308.5,349.0,36.0x17.0',
  'h2 l2@352.5,349.0,239.5x20.0',
];

void main() {
  testWidgets('every row is painted where the eager list painted it', (
    WidgetTester tester,
  ) async {
    await _pump(tester, _mixed);
    expect(_layout(tester), List<String>.of(_eager)..sort());
  });

  testWidgets('a 5,000-line hunk builds only the rows on screen', (
    WidgetTester tester,
  ) async {
    final String sketch = '.' * 5000;
    await _pump(
      tester,
      ParsedDiff(
        files: <DiffFile>[
          _file('a.dart', <DiffHunk>[_numbered(sketch, start: 1, hunk: 0)]),
        ],
        truncated: false,
        inputBytes: 0,
      ),
    );
    // 600 / 22 is 27 rows of two cells; the cache extent adds a screen's
    // worth either side, so anything near 10,000 means the hunk was built
    // whole.
    expect(find.byType(SideBySideCell).evaluate().length, lessThan(200));
    expect(find.text('h0 l0'), findsNWidgets(2));
  });

  testWidgets('the last row of a long hunk is reachable by scrolling', (
    WidgetTester tester,
  ) async {
    final String sketch = '.' * 500;
    await _pump(
      tester,
      ParsedDiff(
        files: <DiffFile>[
          _file('a.dart', <DiffHunk>[_numbered(sketch, start: 1, hunk: 0)]),
        ],
        truncated: false,
        inputBytes: 0,
      ),
    );
    final ScrollableState list = tester.state<ScrollableState>(
      find.byType(Scrollable).first,
    );
    list.position.jumpTo(list.position.maxScrollExtent);
    await tester.pump();
    expect(find.text('h0 l499'), findsNWidgets(2));
    expect(find.text('h0 l0'), findsNothing);
  });
}
