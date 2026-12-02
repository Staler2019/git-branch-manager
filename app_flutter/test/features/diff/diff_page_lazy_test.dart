// DiffPage as a lazily built list: a full-file diff is one hunk of the whole
// file, and building every row of it before the first frame cost 1012 ms at
// 5,000 lines in profile mode (integration_test/perf/
// readonly_full_file_perf_test.dart, plan S3-dv's stop condition). Lazy, it
// must still paint every row exactly where the eager list painted it. The
// rects below were recorded from the eager version at 9ab24efc and are the
// oracle; they are not derived from the code under test.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/parsed_diff.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/features/diff/diff_page.dart';
import 'package:gbm_flutter/features/diff/widgets/diff_line.dart';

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
    child: SizedBox(width: 600, height: 600, child: DiffPage(diff: diff)),
  ),
);

/// Every text, as `text@rect`, relative to the view, sorted.
List<String> _layout(WidgetTester tester) {
  final Offset origin = tester.getTopLeft(find.byType(DiffPage));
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
  'h0 l0@96.0,22.0,62.5x20.0',
  '3@10.0,22.0,36.0x17.0',
  '3@46.0,22.0,36.0x17.0',
  ' @82.0,22.0,14.0x19.0',
  'h0 l1@96.0,44.0,62.5x20.0',
  '4@10.0,44.0,36.0x17.0',
  '4@46.0,44.0,36.0x17.0',
  ' @82.0,44.0,14.0x19.0',
  'h0 l2@96.0,66.0,62.5x20.0',
  '5@10.0,66.0,36.0x17.0',
  '@46.0,66.0,36.0x17.0',
  '-@82.0,66.0,14.0x19.0',
  'h0 l3@96.0,88.0,62.5x20.0',
  '@10.0,88.0,36.0x17.0',
  '5@46.0,88.0,36.0x17.0',
  '+@82.0,88.0,14.0x19.0',
  'h0 l4@96.0,110.0,62.5x20.0',
  '6@10.0,110.0,36.0x17.0',
  '6@46.0,110.0,36.0x17.0',
  ' @82.0,110.0,14.0x19.0',
  'h0 l5@96.0,132.0,62.5x20.0',
  '7@10.0,132.0,36.0x17.0',
  '7@46.0,132.0,36.0x17.0',
  ' @82.0,132.0,14.0x19.0',
  '@@ -20,4 +20,3 @@ fn()@12.0,155.0,576.0x17.0',
  'h1 l0@96.0,175.0,62.5x20.0',
  '20@10.0,175.0,36.0x17.0',
  '20@46.0,175.0,36.0x17.0',
  ' @82.0,175.0,14.0x19.0',
  'h1 l1@96.0,197.0,62.5x20.0',
  '21@10.0,197.0,36.0x17.0',
  '@46.0,197.0,36.0x17.0',
  '-@82.0,197.0,14.0x19.0',
  'h1 l2@96.0,219.0,62.5x20.0',
  '22@10.0,219.0,36.0x17.0',
  '@46.0,219.0,36.0x17.0',
  '-@82.0,219.0,14.0x19.0',
  'h1 l3@96.0,241.0,62.5x20.0',
  '@10.0,241.0,36.0x17.0',
  '21@46.0,241.0,36.0x17.0',
  '+@82.0,241.0,14.0x19.0',
  'h1 l4@96.0,263.0,62.5x20.0',
  '23@10.0,263.0,36.0x17.0',
  '22@46.0,263.0,36.0x17.0',
  ' @82.0,263.0,14.0x19.0',
  'b.png (binary file)@12.0,296.0,576.0x19.0',
  '@@ -1,2 +1,3 @@ fn()@12.0,329.0,576.0x17.0',
  'h2 l0@96.0,349.0,62.5x20.0',
  '1@10.0,349.0,36.0x17.0',
  '1@46.0,349.0,36.0x17.0',
  ' @82.0,349.0,14.0x19.0',
  'h2 l1@96.0,371.0,62.5x20.0',
  '@10.0,371.0,36.0x17.0',
  '2@46.0,371.0,36.0x17.0',
  '+@82.0,371.0,14.0x19.0',
  'h2 l2@96.0,393.0,62.5x20.0',
  '2@10.0,393.0,36.0x17.0',
  '3@46.0,393.0,36.0x17.0',
  ' @82.0,393.0,14.0x19.0',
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
    // 600 / 22 is 27 rows; the cache extent adds a screen's worth either
    // side, so anything near 5,000 means the hunk was built whole.
    expect(find.byType(DiffLineView).evaluate().length, lessThan(100));
    expect(find.text('h0 l0'), findsOneWidget);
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
    expect(find.text('h0 l499'), findsOneWidget);
    expect(find.text('h0 l0'), findsNothing);
  });
}
