import 'package:flutter/material.dart';

import '../../../data/models/parsed_diff.dart';
import '../../../data/repositories/diff_view_mode_repository.dart';
import '../../../theme/gbm_theme.dart';
import '../../../theme/tokens.dart';
import '../../../widgets/gbm_diff_header_bar.dart';
import '../../../widgets/gbm_icon_button.dart';
import '../../../widgets/gbm_segmented_control.dart';
import '../diff_full_file_choice.dart';
import '../diff_page.dart';
import '../side_by_side_diff_view.dart';

/// One file's diff where nothing can be staged: History's commit detail and
/// Compare. Its title bar carries the Working Copy's controls -- Full file
/// and `2 file` / `unified` (user ruling 「history 跟compare 要補齊 working
/// copy 的 [2 file | unified] + Full file，然後一樣行對齊」) -- in the same
/// [GbmDiffHeaderBar], flush with the pane, no card (「應該不用卡片樣式」).
///
/// Stateless and provider-free: the caller owns the preferences and the
/// reads, so turning Full file on can also ask for the full diff.
class ReadOnlyFileDiffPane extends StatelessWidget {
  const ReadOnlyFileDiffPane({
    super.key,
    required this.title,
    required this.file,
    required this.fullDiffFile,
    required this.fullFile,
    required this.fullFileMaxLines,
    required this.mode,
    required this.onModeChanged,
    required this.onToggleFullFile,
    this.truncated = false,
    this.banner,
  });

  final String title;

  /// The -U3 diff of the file, or null while it has not landed (the body is
  /// then an empty diff, as before the pane existed).
  final DiffFile? file;

  /// The same file with unlimited context, or null until it lands.
  final DiffFile? fullDiffFile;

  /// The shared `fullFileViewEnabled` preference.
  final bool fullFile;
  final int fullFileMaxLines;
  final DiffViewMode mode;
  final ValueChanged<DiffViewMode> onModeChanged;
  final VoidCallback onToggleFullFile;

  /// The -U3 read's own `truncated`, carried to the body.
  final bool truncated;

  /// A failed read's `GbmReadFailureBanner`, under the title bar and above the
  /// body (C2, read-failure-states-spec.html §2b). With no [file] there is
  /// no body: the read that would fill it failed, and an empty diff would
  /// say No changes.
  final Widget? banner;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final DiffFile? normal = file;
    final ({DiffFile file, bool overCap})? choice = normal == null
        ? null
        : chooseDiffForPane(
            normal,
            fullDiffFile,
            fullFile: fullFile,
            maxLines: fullFileMaxLines,
          );
    final bool tooLarge = choice?.overCap ?? false;
    final ParsedDiff body = ParsedDiff(
      files: <DiffFile>[if (choice != null) choice.file],
      truncated: truncated,
      inputBytes: 0,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        GbmDiffHeaderBar(
          text: title,
          trailing: <Widget>[
            // Always: every caller is read-only. P12's 「結果一律唯讀」 for
            // Compare (ruling 「5b補回來」), widened to History and to
            // Compare against Working Copy by user ruling 「實際上是唯讀，就
            // 加上」 -- per-file checkout there is its own button, the diff
            // itself cannot be acted on.
            Padding(
              padding: const EdgeInsets.only(left: GbmSpacing.space2),
              child: Text(
                '唯讀',
                style: TextStyle(
                  fontSize: GbmTypography.textXs,
                  color: colors.textTertiary,
                ),
              ),
            ),
            const SizedBox(width: GbmSpacing.space2),
            // As the Working Copy's (working_copy_diff_pane.dart): disabled
            // with its reason over the cap rather than hidden, and not
            // pressed then.
            GbmIconButton(
              icon: const Icon(Icons.expand, size: 16),
              tooltip: tooLarge ? 'File too large for full view' : 'Full file',
              active: fullFile && !tooLarge,
              onPressed: tooLarge ? null : onToggleFullFile,
            ),
            const SizedBox(width: GbmSpacing.space2),
            GbmSegmentedControl<DiffViewMode>(
              value: mode,
              onChanged: onModeChanged,
              options: const <GbmSegmentedOption<DiffViewMode>>[
                GbmSegmentedOption<DiffViewMode>(
                  value: DiffViewMode.sideBySide,
                  label: '2 file',
                  icon: Icons.vertical_split,
                  showLabel: true,
                ),
                GbmSegmentedOption<DiffViewMode>(
                  value: DiffViewMode.unified,
                  label: 'unified',
                  icon: Icons.view_stream,
                  showLabel: true,
                ),
              ],
            ),
          ],
        ),
        ?banner,
        Expanded(
          child: banner != null && normal == null
              ? const SizedBox.shrink()
              : switch (mode) {
                  DiffViewMode.sideBySide => SideBySideDiffView(diff: body),
                  DiffViewMode.unified => DiffPage(diff: body),
                },
        ),
      ],
    );
  }
}
