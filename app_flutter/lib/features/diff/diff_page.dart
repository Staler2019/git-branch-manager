import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/parsed_diff.dart';
import '../../data/repositories/app_preferences_repository.dart';
import '../../theme/gbm_theme.dart';
import '../../theme/tokens.dart';
import '../../widgets/code_line_metrics.dart';
import '../../widgets/gbm_code_hscroll.dart';
import '../../widgets/gbm_code_text.dart';
import 'diff_truncation.dart';
import 'widgets/diff_line.dart';

/// Renders a [ParsedDiff] **read-only**: one hunk header + line list per
/// file, per hunk. Used by History's commit detail, Compare, the file- and
/// line-history panels -- every surface that shows a diff you cannot act on.
///
/// **Staging does not live here.** It used to: each hunk carried a
/// stage/unstage button and every added/removed line an 18px checkbox, so a
/// partial stage cost one tick per line before a button even appeared. Spec
/// P03's 變體 B replaces all of it with
/// [ScopedDiffView](scoped_diff_view.dart)'s cards, whose button is present
/// from the start and acts on a whole run of changes; that widget is the
/// Working Copy's diff and this one no longer has a mutating caller. The
/// three callbacks and the checkbox selection set were removed rather than
/// left behind, because a parameter no caller passes is this repo's
/// recurring defect shape.
class DiffPage extends ConsumerStatefulWidget {
  const DiffPage({
    super.key,
    required this.diff,
    this.staged = false,
    this.scrollController,
  });

  final ParsedDiff diff;

  /// Whether this diff is the staged side, which only changes the wording of
  /// context menu 05-G's Stage/Unstage item.
  final bool staged;

  /// Optional scroll controller for the diff ListView.
  /// If provided, allows external code to save/restore scroll position.
  final ScrollController? scrollController;

  @override
  ConsumerState<DiffPage> createState() => _DiffPageState();
}

class _DiffPageState extends ConsumerState<DiffPage> {
  /// One entry, keyed by the `ParsedDiff` currently shown. See
  /// [CodeWidthMemo] for what the key distinguishes and what going stale
  /// would look like.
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

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final ParsedDiff diff = widget.diff;
    final bool softWrap = ref.watch(appPreferencesProvider).softWrapEnabled;

    // Refused before empty, and not folded into it: a diff the core declined
    // to parse has an empty `files` for a completely different reason from a
    // file with nothing in it, and telling the user "no changes" about a file
    // that plainly has some is the failure this branch exists to stop.
    if (diff.truncated) {
      return Center(
        child: Text(
          kDiffTooLargeLabel,
          style: TextStyle(color: colors.textTertiary),
        ),
      );
    }

    if (diff.files.isEmpty) {
      return Center(
        child: Text('No changes', style: TextStyle(color: colors.textTertiary)),
      );
    }

    // SelectionArea, not per-line SelectableText: a diff is read by
    // dragging a selection across many lines at once (to copy a whole
    // hunk), which only a single shared selection scope over the list
    // supports -- isolated per-widget SelectableText instances would each
    // be their own selection island.
    // One scroll extent for the whole page, not one per file: the files are
    // in a single list and a per-file extent would make the content jump
    // sideways as the user scrolled past a file boundary.
    final double naturalWidth = softWrap
        ? 0
        : kDiffGutterWidth +
              _widthMemo.widthOf(
                key: diff,
                text: () => <String>[
                  for (final DiffFile file in diff.files)
                    for (final DiffHunk hunk in file.hunks)
                      for (final DiffLine line in hunk.lines) line.text,
                ].join('\n'),
                style: kDiffCodeTextStyle,
              ) +
              kDiffLinePaddingX;
    final CappedCodeWidth? cap = softWrap
        ? null
        : capCodeWidth(
            naturalWidth: naturalWidth,
            maxChars: ref.watch(appPreferencesProvider).maxCodeLineChars,
            charWidth: _cjkMemo.widthOf(kDiffCodeTextStyle),
            gutterWidth: kDiffGutterWidth + kDiffLinePaddingX,
          );

    final List<_DiffItem> items = _flatten(diff);
    return SelectionArea(
      child: GbmCodeHScroll(
        contentWidth: cap?.totalWidth ?? 0,
        codeClipWidth: cap?.clipWidth,
        verticalController: _vertical,
        backdrop: colors.surfacePanel,
        // Built lazily, one item per row: a full-file diff is one hunk of
        // the whole file, and building it whole before the first frame cost
        // 1012 ms at 5,000 lines (diff_page_lazy_test.dart).
        child: ListView.builder(
          controller: _vertical,
          itemCount: items.length,
          itemBuilder: (BuildContext context, int i) => switch (items[i]) {
            _FileNotice(:final String text) => _DiffFileNotice(text: text),
            _HunkHeader(:final DiffHunk hunk) => _DiffHunkHeader(
              hunk: hunk,
              softWrap: softWrap,
            ),
            _Line(:final DiffLine line) => DiffLineView(
              line: line,
              staged: widget.staged,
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
sealed class _DiffItem {
  const _DiffItem();
}

/// A file with no lines to draw: binary, or a pure rename.
final class _FileNotice extends _DiffItem {
  const _FileNotice(this.text);
  final String text;
}

final class _HunkHeader extends _DiffItem {
  const _HunkHeader(this.hunk);
  final DiffHunk hunk;
}

final class _Line extends _DiffItem {
  const _Line(this.line);
  final DiffLine line;
}

/// Files, then each file's hunks, then each hunk's lines -- the order the
/// eager `Column`s painted. Not cached: one pass over references, cheaper
/// than the build it feeds.
List<_DiffItem> _flatten(ParsedDiff diff) => <_DiffItem>[
  for (final DiffFile file in diff.files)
    if (file.binary)
      _FileNotice('${file.displayPath} (binary file)')
    // Drawn like the binary notice. Spec:
    // docs/claude-design-demo/rename-diff-display-spec.html, 畫面 3.
    else if (file.isPureRename)
      const _FileNotice(kPureRenameNote)
    else
      for (final DiffHunk hunk in file.hunks) ...<_DiffItem>[
        _HunkHeader(hunk),
        for (final DiffLine line in hunk.lines) _Line(line),
      ],
];

class _DiffFileNotice extends StatelessWidget {
  const _DiffFileNotice({required this.text});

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

class _DiffHunkHeader extends StatelessWidget {
  const _DiffHunkHeader({required this.hunk, required this.softWrap});

  final DiffHunk hunk;
  final bool softWrap;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Container(
      color: colors.surfaceSunken,
      padding: const EdgeInsets.symmetric(
        horizontal: GbmSpacing.space3,
        vertical: 2,
      ),
      child: GbmCodeText(
        '@@ -${hunk.oldStart},${hunk.oldCount} '
        '+${hunk.newStart},${hunk.newCount} @@ ${hunk.heading}',
        softWrap: softWrap,
        style: TextStyle(
          fontFamily: GbmTypography.fontMono,
          fontSize: GbmTypography.textXs,
          color: colors.textTertiary,
        ),
      ),
    );
  }
}
