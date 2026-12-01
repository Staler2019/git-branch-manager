import 'package:flutter/material.dart';

import '../../data/models/commit_meta_lookup.dart';

import '../../theme/gbm_theme.dart';
import '../../theme/tokens.dart';
import '../../widgets/gbm_row.dart';

/// The two pieces every spec page 19 panel repeats: a two-line list row and
/// a labelled detail field.
///
/// P19's rule is that the twelve panels "只換欄位不換造型" — swap the fields,
/// keep the form. [GbmPanelTabShell] owns the outer form; these own the
/// inner one, so a new panel supplies strings rather than re-deriving a row
/// height or a label style. Both were extracted from `WorktreesPanel`, P19's
/// reference instance, after the second and third panels copied them
/// verbatim.

/// Spec page 19 樣板規則 3's list row height: 「行高沿用 comfortable 34px
/// （此處 36px 因為兩行式）」.
///
/// The spec's own parenthesis explains the two extra pixels, and they are
/// exactly the ones this row needs: 34 alone clips the second line by ~2px.
/// It read `rowHeightComfortable + space3` (= 46) until
/// feat/p19-panel-template-conformance — a number that cleared two lines
/// with room to spare rather than the one the spec states.
const double kPanelListRowHeight = 36;

/// Spec page 19 樣板規則 4's fixed label column: 「78px 標籤 + 值」.
///
/// A literal from the spec, not a derived measurement, which is why it is a
/// named constant here rather than a number inside one widget's build.
const double kPanelDetailLabelWidth = 78;

/// P19 list column: a title over a dimmer subtitle.
///
/// The height is [kPanelListRowHeight] — the spec's own 36, which is
/// [GbmSpacing.rowHeightComfortable] plus exactly the ~2px the second line
/// needs. See that constant for what it replaced.
class PanelListRow extends StatelessWidget {
  const PanelListRow({
    super.key,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
    this.icon,
    this.badge,
    this.titleColor,
    this.subtitleColor,
  });

  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  /// Leading status glyph, normally a [LucideIcon]. P19's mockup names three
  /// for `manage-worktrees` (`folder-git-2`, `git-commit-horizontal` for a
  /// detached HEAD, a warning-coloured `alert-triangle` for a path that is
  /// gone) and names none for the other eleven panels, which is why this is
  /// optional rather than required: a panel whose rows carry no status has
  /// no glyph the spec would have it draw.
  final Widget? icon;

  /// Trailing status word — `current` / `路徑不存在` in the mockup. Pinned to
  /// the row's right edge, and **not a chip**: the mockup's slot is a bare
  /// styled span,
  ///
  /// ```html
  /// <span style="font-size:9px;color:var(--text-tertiary);flex-shrink:0">
  ///   {{ w.badge }}</span>
  /// ```
  ///
  /// where a [GbmBadge] is a pill with a background, a radius and padding.
  /// This is a `String` rather than a `Widget` on purpose: the mockup drives
  /// both words through one expression
  /// (`w.cur ? 'current' : w.gone ? '路徑不存在' : ''`) into one span, so
  /// there is exactly one style, and a `Widget` slot is an invitation for a
  /// caller to give the second word a colour of its own.
  ///
  /// Empty and null both draw nothing at all, not an empty span — a
  /// zero-width span still takes the gap before it.
  ///
  /// **Sized at [GbmTypography.textXs] (11), not the mockup's literal 9.**
  /// The spec's own scale stops at `--text-xs:11px`; 9 and the 9.5 on the
  /// line above it are inline literals below that scale, and the 9.5 was
  /// already normalised to `textXs` when this row's subtitle was written.
  /// Minting a 9px token for one span would put a number in the design
  /// system the spec's own `:root` does not have.
  final String? badge;

  /// Overrides the title's colour. The mockup writes the worktree name as
  /// `color: {{ w.color }}`, where `w.color` is
  /// `w.gone ? 'var(--warning)' : 'var(--text-primary)'` — so a row whose
  /// path is gone says so in its *name*, which is what lets the badge stay
  /// one neutral style. Null keeps `textPrimary`.
  final Color? titleColor;

  /// Overrides the subtitle's colour, for the one case where the subtitle
  /// *is* a status word rather than a description of the title.
  ///
  /// Only `bisect` uses it: its second line is 「good」/「bad」/「skipped」, and
  /// red-for-bad is the row's actual signal. The alternative was a
  /// [GbmBadge] carrying the same three words, which would have printed the
  /// mark twice on every row. Null keeps `textTertiary`, which is right for
  /// every other panel, where the subtitle describes rather than judges.
  final Color? subtitleColor;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return GbmRow(
      selected: selected,
      onTap: onTap,
      height: kPanelListRowHeight,
      padding: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: GbmSpacing.space2),
        child: Row(
          children: <Widget>[
            if (icon != null) ...<Widget>[
              icon!,
              const SizedBox(width: GbmSpacing.space2),
            ],
            // Expanded, not a bare child: the icon and badge are non-flex,
            // and RenderFlex gives them their intrinsic width first, so the
            // text block is the one that has to yield
            // ([FLU-renderflex-non-flex-first]).
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: GbmTypography.textSm,
                      color: titleColor ?? colors.textPrimary,
                      fontWeight: GbmTypography.weightMedium,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: GbmTypography.textXs,
                      color: subtitleColor ?? colors.textTertiary,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            if (badge case final String label
                when label.isNotEmpty) ...<Widget>[
              const SizedBox(width: GbmSpacing.space2),
              Text(
                label,
                style: TextStyle(
                  fontSize: GbmTypography.textXs,
                  color: colors.textTertiary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// P19 detail column: one labelled value.
///
/// Spec page 19 樣板規則 4: 「右明細一律是 **78px 標籤 + 值** 的定義列表，
/// 值可選取複製」. The label occupies a fixed [kPanelDetailLabelWidth]
/// column and the value begins exactly at its right edge, so every field in
/// every one of the twelve panels lines its values up on one axis. It was a
/// stacked `Column` (label above value) until
/// feat/p19-panel-template-conformance, which is a different shape wearing
/// the same fields.
///
/// [SelectableText], not [Text]: a detail pane exists to be read *and*
/// copied — a remote URL or an oid is usually wanted somewhere else.
class PanelDetailField extends StatelessWidget {
  const PanelDetailField({
    super.key,
    required this.label,
    required this.value,
    this.mono = false,
    this.valueColor,
  });

  final String label;
  final String value;

  /// [GbmColors.textPrimary] when null.
  final Color? valueColor;

  /// Monospace for values whose characters line up or are compared by eye:
  /// paths, oids, URLs.
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: GbmSpacing.space3),
      child: Row(
        // The label aligns to the value's *first* line, not to the centre of
        // a value that wrapped to several.
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: kPanelDetailLabelWidth,
            child: Text(
              label,
              style: TextStyle(
                fontSize: GbmTypography.textXs,
                color: colors.textTertiary,
              ),
            ),
          ),
          // Expanded, not a bare child: RenderFlex lays out non-flex children
          // first, so the fixed label column plus an unbounded value overflows
          // before any flex could rescue it.
          Expanded(
            child: SelectableText(
              // Its own scroll-memory slot, named by its label: a
              // SelectableText scrolls, and an unkeyed one stores under the
              // panel tab's slot with every other unkeyed Scrollable there
              // (expectDistinctScrollStorage).
              key: PageStorageKey<String>('panel-detail-field:$label'),
              value,
              style: TextStyle(
                fontSize: GbmTypography.textSm,
                color: valueColor ?? colors.textPrimary,
                fontFamily: mono ? 'monospace' : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The ruled sentence (§2c, 2026-12-01).
const String kCommitMetaNotLoadedSentence =
    'Not loaded — select the entry again to reload';

/// The `Commit details` field the four P19 panels that show a commit (reflog,
/// bisect, worktrees, blame) draw when its meta read failed or git no longer
/// has it -- a field, not the panel's banner slot, which belongs to the
/// panel's own read (read-failure-states-spec.html §2c). Also when there is
/// no answer and nothing on the way, which an answer evicted by the cache cap
/// leaves (§2c, 2026-12-01: 「照事實說，所以加錯誤顯示」); selecting the row
/// asks again. Null while the meta is available or on the way: each panel
/// says what it draws then. Failure and not-loaded text in the banner's
/// --diff-del-text, not found in --text-tertiary.
Widget? commitMetaProblemField(BuildContext context, CommitMetaLookup meta) =>
    switch (meta) {
      CommitMetaReadFailed(:final error) => PanelDetailField(
        label: 'Commit details',
        value: commitMetaFailureSentence(error),
        valueColor: context.gbmColors.diffDelText,
      ),
      // Tertiary, as H4, E1 and E2 draw the same sentence: not a failure
      // (ruling 「三級字色（建議）」, 2026-12-01).
      CommitMetaNotInOdb() => PanelDetailField(
        label: 'Commit details',
        value: kCommitNotInOdbSentence,
        valueColor: context.gbmColors.textTertiary,
      ),
      CommitMetaNotLoaded() => PanelDetailField(
        label: 'Commit details',
        value: kCommitMetaNotLoadedSentence,
        valueColor: context.gbmColors.diffDelText,
      ),
      CommitMetaAvailable() || CommitMetaPending() => null,
    };

/// The scrolling container a P19 detail column's [PanelDetailField]s sit in.
class PanelDetailColumn extends StatelessWidget {
  const PanelDetailColumn({super.key, required this.children, this.title});

  final List<Widget> children;

  /// The selected item's name, drawn above the fields as P19's mockup draws
  /// it. Optional: rule 4 describes the definition list and says nothing
  /// about a title, so a panel whose detail is a diff rather than fields has
  /// nothing to put here.
  final String? title;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return SingleChildScrollView(
      // Its own scroll-memory slot: unkeyed, it shared the panel tab's slot
      // with the list and restored, clamped and overwrote the list's offset
      // (expectDistinctScrollStorage).
      key: const PageStorageKey<String>('panel-detail'),
      padding: const EdgeInsets.all(GbmSpacing.space4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (title != null) ...<Widget>[
            Text(
              title!,
              style: TextStyle(
                fontSize: GbmTypography.textSm,
                fontWeight: FontWeight.w600,
                color: colors.textPrimary,
              ),
            ),
            const SizedBox(height: GbmSpacing.space3),
          ],
          ...children,
        ],
      ),
    );
  }
}

/// P19's list-column header — the mockup's 「Worktrees · 4」.
///
/// The count belongs in the text the panel passes, not here: only the panel
/// knows whether it is counting all its items or the ones a filter left.
class PanelListHeaderText extends StatelessWidget {
  const PanelListHeaderText({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: GbmSpacing.space3,
        vertical: GbmSpacing.space2,
      ),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.borderSubtle)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: GbmTypography.textXs,
          fontWeight: FontWeight.w600,
          color: colors.textSecondary,
        ),
      ),
    );
  }
}

/// P19 樣板規則 6 — 「狀態列一律寫實際數量與耗時」.
///
/// Same division as [PanelListHeaderText]: this places and styles, the panel
/// supplies the sentence, because only the panel knows which refresh it is
/// timing and which of its clauses have a non-zero number to report.
class PanelStatusBarText extends StatelessWidget {
  const PanelStatusBarText({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: GbmSpacing.space3,
        vertical: GbmSpacing.space2,
      ),
      decoration: BoxDecoration(
        color: colors.surfacePanel,
        border: Border(top: BorderSide(color: colors.borderSubtle)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: GbmTypography.textXs,
          color: colors.textTertiary,
        ),
      ),
    );
  }
}

/// P19 樣板規則 4, second half: 「動作列在明細底部，danger 靠右」.
///
/// The split into [actions] and [dangerActions] is what enforces the rule:
/// this widget owns the spacer between them, so "danger is on the right" is
/// structural rather than a convention each of the twelve panels has to
/// remember to follow by ordering a flat list correctly.
///
/// It is a plain widget with no scroll behaviour of its own, so it can sit
/// at the bottom of *either* detail shape — a [PanelDetailColumn] of fields,
/// or the diff-shaped detail that five of the twelve panels use instead.
/// [GbmPanelTabShell] is what places it, for the same reason.
class PanelDetailActions extends StatelessWidget {
  const PanelDetailActions({
    super.key,
    this.actions = const <Widget>[],
    this.dangerActions = const <Widget>[],
  });

  /// Ordinary actions, laid out from the left.
  final List<Widget> actions;

  /// Destructive actions, pinned to the right end. Spec page 19 rule 2 keeps
  /// these out of the toolbar entirely; this is where they go instead.
  final List<Widget> dangerActions;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: GbmSpacing.space3,
        vertical: GbmSpacing.space2,
      ),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: colors.borderSubtle)),
      ),
      child: Row(
        children: <Widget>[
          for (final (int index, Widget action) in actions.indexed) ...<Widget>[
            if (index > 0) const SizedBox(width: GbmSpacing.space2),
            action,
          ],
          const Spacer(),
          for (final (int index, Widget action) in dangerActions.indexed) ...[
            if (index > 0) const SizedBox(width: GbmSpacing.space2),
            action,
          ],
        ],
      ),
    );
  }
}

/// The "this panel has nothing in it" state for a P19 list column. Spelling
/// it out beats an empty pane, which reads as a rendering bug.
class PanelEmptyList extends StatelessWidget {
  const PanelEmptyList({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Text(
        message,
        style: TextStyle(
          fontSize: GbmTypography.textSm,
          color: context.gbmColors.textTertiary,
        ),
      ),
    );
  }
}
