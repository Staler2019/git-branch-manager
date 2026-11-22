import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/parsed_diff.dart';
import '../../data/repositories/app_preferences_repository.dart';
import '../../theme/gbm_theme.dart';
import '../../theme/tokens.dart';
import '../../widgets/code_line_metrics.dart';
import '../../widgets/gbm_code_hscroll.dart';
import 'diff_truncation.dart';
import 'side_by_side_diff.dart';
import 'widgets/side_by_side_cell.dart';

/// Read-only side-by-side alternative to [DiffPage] over the same
/// [ParsedDiff]: 變更前 on the left, 變更後 on the right, paired by
/// [pairHunkForSideBySide].
///
/// **Deleted once as orphan wiring, restored on the user's ruling
/// (2026-08-26)** — see `side_by_side_diff.dart`'s header for the full
/// account and for why 「the spec does not ask for this」 is no longer a
/// reason to delete it. `docs/reports/spec-conformance-matrix.md` has been
/// corrected in place to match.
///
/// Three things differ from the version that was deleted, each because it was
/// wrong (see `side_by_side_diff_view_test.dart`, which pins all three):
/// the line number is chosen by *column* rather than by line kind; a blank
/// padding cell stretches to its partner instead of being a fixed 20px; and
/// the list sits inside a [SelectionArea].
///
/// **One known cost of two columns in one selection scope**: dragging across
/// the divider copies old and new text interleaved. The Working Copy's
/// `2 file` mode has the same shape and the same behaviour, and 05-G's
/// `Copy` on a single cell is the per-side way out. Two separate selection
/// scopes would fix the copy and break the far commoner case of selecting a
/// whole changed region, so this is a chosen trade, not an oversight.
///
/// **Wrapping follows `AppPreferences.softWrapEnabled` like every other file
/// view.** The sentence that used to stand here — 「lines wrap, exactly as
/// [DiffPage]'s do, so no `softWrap: false` and no synchronised horizontal
/// scrolling are needed」 — was true when it was written and stopped being
/// true the moment `DiffPage` gained the preference: the two branches were
/// developed in parallel and met at a merge.
///
/// Both columns scroll on **one** shared vertical
/// controller, so a pair stays aligned while the content moves. With
/// wrapping off, alignment is in fact easier than with it on — every cell is
/// exactly one line tall, so the [IntrinsicHeight] below has nothing to
/// equalise.
///
/// **Neither gutter is pinned, and that is a decision.** Two columns mean two
/// line-number gutters and only the left one sits at the viewport's edge;
/// pinning that one alone would freeze the left column's numbers while the
/// right column's slid past, which reads as a broken layout rather than a
/// helpful one. `GbmPinnedGutter` is therefore deliberately absent here,
/// unlike in [DiffLineView]'s single-column rows.
class SideBySideDiffView extends ConsumerStatefulWidget {
  const SideBySideDiffView({
    super.key,
    required this.diff,
    this.scrollController,
  });

  final ParsedDiff diff;

  /// Optional controller so a caller can save/restore scroll position, as
  /// [DiffPage] allows. One controller drives the single list, because both
  /// columns scroll together by construction.
  final ScrollController? scrollController;

  @override
  ConsumerState<SideBySideDiffView> createState() => _SideBySideDiffViewState();
}

class _SideBySideDiffViewState extends ConsumerState<SideBySideDiffView> {
  /// Keyed on the `ParsedDiff` on screen. See [CodeWidthMemo] for what the
  /// key distinguishes and what a stale entry would look like.
  final CodeWidthMemo _widthMemo = CodeWidthMemo();
  final CjkCharWidthMemo _cjkMemo = CjkCharWidthMemo();

  /// Owned here so [GbmCodeHScroll] can paint the vertical scrollbar on the
  /// pane's box instead of on the content's; the same instance drives the
  /// list below. Falls back to the caller's when one was supplied, so a
  /// caller that saves and restores scroll position keeps doing so.
  final ScrollController _ownedScroll = ScrollController();
  ScrollController get _vertical => widget.scrollController ?? _ownedScroll;

  @override
  void dispose() {
    _ownedScroll.dispose();
    super.dispose();
  }

  /// Both columns plus the one-pixel divider.
  ///
  /// One width for the pair, not one per column: they scroll together, and a
  /// column measured on its own content would let the wider side stop short.
  /// The same widest-line figure serves both because a hunk's before and
  /// after text are drawn in the same style.
  double _contentWidth(bool softWrap) {
    if (softWrap) return 0;
    final double widest = _widthMemo.widthOf(
      key: widget.diff,
      text: () => <String>[
        for (final DiffFile file in widget.diff.files)
          for (final DiffHunk hunk in file.hunks)
            for (final DiffLine line in hunk.lines) line.text,
      ].join('\n'),
      style: kSideBySideCodeTextStyle,
    );
    return sideBySideColumnWidth(widest) * 2 + 1;
  }

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final bool softWrap = ref.watch(appPreferencesProvider).softWrapEnabled;
    // 「每一欄各 N 字」: each half is capped on its own, the 1px divider
    // between them kept.
    final CappedCodeWidth? cap = softWrap
        ? null
        : capCodeWidth(
            naturalWidth: _contentWidth(softWrap),
            maxChars: ref.watch(appPreferencesProvider).maxCodeLineChars,
            charWidth: _cjkMemo.widthOf(kSideBySideCodeTextStyle),
            gutterWidth: sideBySideColumnWidth(0),
            columns: 2,
            columnGap: 1,
          );

    // As DiffPage: a diff the core refused to parse is empty for a different
    // reason from an unchanged file, and is checked first.
    if (widget.diff.truncated) {
      return Center(
        child: Text(
          kDiffTooLargeLabel,
          style: TextStyle(color: colors.textTertiary),
        ),
      );
    }

    if (widget.diff.files.isEmpty) {
      return Center(
        child: Text('No changes', style: TextStyle(color: colors.textTertiary)),
      );
    }

    final List<_SideBySideItem> items = _flatten(widget.diff);
    // Matches DiffPage: one shared selection scope over the whole list, not
    // per-line SelectableText, so a drag can cross rows.
    return SelectionArea(
      child: GbmCodeHScroll(
        contentWidth: cap?.totalWidth ?? 0,
        codeClipWidth: cap?.clipWidth,
        verticalController: _vertical,
        backdrop: colors.surfacePanel,
        // Built lazily, one item per row, as DiffPage: a 5,000-line full
        // file built whole cost 1600 ms before the first frame
        // (side_by_side_diff_view_lazy_test.dart).
        child: ListView.builder(
          controller: _vertical,
          itemCount: items.length,
          itemBuilder: (BuildContext context, int i) => switch (items[i]) {
            _FileNotice(:final String text) => _SideBySideFileNotice(
              text: text,
            ),
            _HunkHeader(:final DiffHunk hunk) => _SideBySideHunkHeader(
              hunk: hunk,
            ),
            _Row(:final SideBySideRow row) => _SideBySideRowView(
              row: row,
              softWrap: softWrap,
            ),
          },
        ),
      ),
    );
  }
}

/// One row of the lazily built list: what [_flatten] turns a [ParsedDiff]
/// into, in paint order.
sealed class _SideBySideItem {
  const _SideBySideItem();
}

/// A file with no lines to draw: binary, or a pure rename.
final class _FileNotice extends _SideBySideItem {
  const _FileNotice(this.text);
  final String text;
}

final class _HunkHeader extends _SideBySideItem {
  const _HunkHeader(this.hunk);
  final DiffHunk hunk;
}

final class _Row extends _SideBySideItem {
  const _Row(this.row);
  final SideBySideRow row;
}

/// Files, then each file's hunks, then each hunk's paired rows -- the order
/// the eager `Column`s painted. Not cached: one pass, as the eager build
/// paired every hunk on every build too.
List<_SideBySideItem> _flatten(ParsedDiff diff) => <_SideBySideItem>[
  for (final DiffFile file in diff.files)
    if (file.binary)
      _FileNotice('${file.displayPath} (binary file)')
    // Drawn like the binary notice. Spec:
    // docs/claude-design-demo/rename-diff-display-spec.html, 畫面 3.
    else if (file.isPureRename)
      const _FileNotice(kPureRenameNote)
    else
      for (final DiffHunk hunk in file.hunks) ...<_SideBySideItem>[
        _HunkHeader(hunk),
        for (final SideBySideRow row in pairHunkForSideBySide(hunk)) _Row(row),
      ],
];

class _SideBySideFileNotice extends StatelessWidget {
  const _SideBySideFileNotice({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Padding(
      padding: const EdgeInsets.all(GbmSpacing.space3),
      child: Text(
        text,
        style: TextStyle(
          color: colors.textTertiary,
          fontSize: GbmTypography.textSm,
        ),
      ),
    );
  }
}

class _SideBySideHunkHeader extends StatelessWidget {
  const _SideBySideHunkHeader({required this.hunk});

  final DiffHunk hunk;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Container(
      color: colors.surfaceSunken,
      padding: const EdgeInsets.symmetric(
        horizontal: GbmSpacing.space3,
        vertical: 2,
      ),
      child: Text(
        '@@ -${hunk.oldStart},${hunk.oldCount} '
        '+${hunk.newStart},${hunk.newCount} @@ ${hunk.heading}',
        style: TextStyle(
          fontFamily: GbmTypography.fontMono,
          fontSize: GbmTypography.textXs,
          color: colors.textTertiary,
        ),
      ),
    );
  }
}

class _SideBySideRowView extends StatelessWidget {
  const _SideBySideRowView({required this.row, required this.softWrap});

  final SideBySideRow row;
  final bool softWrap;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return IntrinsicHeight(
      // `stretch`, so the shorter cell (usually a blank one) takes the full
      // height of the pair instead of leaving the column unpainted beside a
      // wrapped line. IntrinsicHeight is what gives the Row a height to
      // stretch *to* inside an unbounded-height ListView.
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Expanded(
            child: SideBySideCell(
              line: row.left,
              side: SideBySideSide.left,
              softWrap: softWrap,
            ),
          ),
          VerticalDivider(width: 1, color: colors.borderSubtle),
          Expanded(
            child: SideBySideCell(
              line: row.right,
              side: SideBySideSide.right,
              softWrap: softWrap,
            ),
          ),
        ],
      ),
    );
  }
}
