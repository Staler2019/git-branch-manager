// chooseDiffForPane: which of a file's two diffs the read-only pane draws
// (plan S3-dv commit 4). The cap is measured on the *full* diff -- the -U3
// one only reaches as far as its hunks, so measuring it would let any long
// file through.
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/parsed_diff.dart';
import 'package:gbm_flutter/data/models/working_copy_status.dart';
import 'package:gbm_flutter/features/diff/diff_full_file_choice.dart';

/// A file whose one hunk spans lines 1..[lines] on both sides.
DiffFile _file(int lines) => DiffFile(
  oldPath: 'a.txt',
  newPath: 'a.txt',
  kind: FileChangeKind.modified,
  oldMode: '100644',
  newMode: '100644',
  oldBlob: 'aaa',
  newBlob: 'bbb',
  binary: false,
  similarity: 0,
  addedLines: 0,
  removedLines: 0,
  displayPath: 'a.txt',
  hunks: <DiffHunk>[
    DiffHunk(
      oldStart: 1,
      oldCount: lines,
      newStart: 1,
      newCount: lines,
      heading: '',
      lines: const <DiffLine>[],
    ),
  ],
);

void main() {
  final DiffFile normal = _file(7);

  test('off: the normal diff, never over the cap', () {
    final ({DiffFile file, bool overCap}) c = chooseDiffForPane(
      normal,
      _file(9000),
      fullFile: false,
      maxLines: 5000,
    );
    expect(c.file, same(normal));
    expect(c.overCap, isFalse);
  });

  test('on, full diff not landed yet: the normal diff, not over the cap', () {
    final ({DiffFile file, bool overCap}) c = chooseDiffForPane(
      normal,
      null,
      fullFile: true,
      maxLines: 5000,
    );
    expect(c.file, same(normal));
    expect(c.overCap, isFalse);
  });

  test('on, full diff within the cap: the full diff', () {
    final DiffFile full = _file(5000);
    final ({DiffFile file, bool overCap}) c = chooseDiffForPane(
      normal,
      full,
      fullFile: true,
      maxLines: 5000,
    );
    expect(c.file, same(full), reason: 'exactly at the cap is within it');
    expect(c.overCap, isFalse);
  });

  test('on, full diff over the cap: the normal diff, over the cap', () {
    final ({DiffFile file, bool overCap}) c = chooseDiffForPane(
      normal,
      _file(5001),
      fullFile: true,
      maxLines: 5000,
    );
    expect(c.file, same(normal));
    expect(c.overCap, isTrue);
  });
}
