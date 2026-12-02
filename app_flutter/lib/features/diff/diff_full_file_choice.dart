import '../../data/models/parsed_diff.dart';
import 'diff_full_file_fill.dart';

/// Which of a file's two diffs a read-only pane draws: [full] (unlimited
/// context, one hunk of the whole file) when the full-file view is on, it has
/// landed and it is no longer than [maxLines]; otherwise [normal], the -U3
/// diff. [overCap] says the view is on but this file is too long for it, so
/// the pane can disable its button with the reason.
///
/// The length is [full]'s: [normal] reaches only as far as its own hunks.
/// Unlike the Working Copy's fill (`fullFileFillRows`), nothing is merged --
/// History's and Compare's two reads name immutable content, or (against the
/// Working Copy) are re-read together on every refresh sweep.
({DiffFile file, bool overCap}) chooseDiffForPane(
  DiffFile normal,
  DiffFile? full, {
  required bool fullFile,
  required int maxLines,
}) {
  if (!fullFile || full == null) return (file: normal, overCap: false);
  if (diffFileLineCount(full) > maxLines) return (file: normal, overCap: true);
  return (file: full, overCap: false);
}
