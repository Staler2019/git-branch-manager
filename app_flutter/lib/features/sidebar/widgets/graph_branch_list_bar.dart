import 'package:flutter/material.dart';

import '../../../theme/gbm_theme.dart';
import '../../../theme/tokens.dart';

/// The sidebar's graph bar: how many branches are in the History graph's
/// branch list, `Add N to graph` for the rows the sidebar currently narrows
/// to, and `Clear` (docs/claude-design-demo/sidebar-graph-branch-filter-spec.html
/// R9, R10, G8).
///
/// Shares the 24px slot under the filter box with the multi-select bar
/// (G10-A, ruling 2026-12-03 「A，共用那一格」), so it takes that bar's shape
/// whole -- `BranchSelectionActionBar`'s fill, top rule, padding, text size,
/// colour and compact button style (I6) -- and the two never look like two
/// different components.
class GraphBranchListBar extends StatelessWidget {
  const GraphBranchListBar({
    super.key,
    required this.count,
    required this.total,
    required this.addCount,
    required this.onAdd,
    required this.onClear,
  });

  /// Branches in the graph list.
  final int count;

  /// Every branch, local and remote-only, whatever the sidebar shows: the
  /// denominator counts branches only, unlike the filter box's (G8).
  final int total;

  /// Rows the sidebar narrows to that are not in the list yet. 0 hides Add.
  final int addCount;

  final VoidCallback onAdd;
  final VoidCallback onClear;

  /// `BranchSelectionActionBar._compactActionStyle`, repeated rather than
  /// shared so that bar's file does not change in this round.
  static final ButtonStyle _compactActionStyle = TextButton.styleFrom(
    padding: const EdgeInsets.symmetric(horizontal: GbmSpacing.space2),
    minimumSize: Size.zero,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final TextStyle style = TextStyle(
      fontSize: GbmTypography.textXs,
      color: colors.textSecondary,
    );
    final String full = 'Add $addCount to graph';
    final String short = 'Add $addCount';
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfacePanelRaised,
        border: Border(top: BorderSide(color: colors.borderSubtle)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: GbmSpacing.space3),
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            // G11: at the sidebar's 180px minimum `Add N to graph` and
            // `Clear` do not fit beside the count, so the label shortens and
            // the full text moves to a tooltip.
            final bool shorten =
                addCount > 0 &&
                _needed(context, style, full) > constraints.maxWidth;
            return Row(
              children: <Widget>[
                // One Expanded takes everything the buttons leave, and only
                // `Graph` inside it may ellipsize. Two Flexibles beside a
                // Spacer were three flex children splitting that space in
                // thirds, which drew `Gr…` with room to spare (found by
                // running the app, G3).
                Expanded(
                  child: Row(
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          'Graph',
                          style: style,
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                        ),
                      ),
                      const SizedBox(width: GbmSpacing.space1),
                      // Flexible too, so the 180px minimum ellipsizes
                      // instead of overflowing. With no Spacer beside them
                      // the two split the room evenly only once it is under
                      // twice the wider label; above that both draw whole.
                      Flexible(
                        child: Text(
                          '$count/$total',
                          style: style.copyWith(
                            fontFeatures: const <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                        ),
                      ),
                    ],
                  ),
                ),
                if (addCount > 0)
                  _maybeTooltip(
                    shorten ? full : null,
                    TextButton(
                      style: _compactActionStyle,
                      onPressed: onAdd,
                      child: Text(shorten ? short : full, style: style),
                    ),
                  ),
                if (count > 0)
                  TextButton(
                    style: _compactActionStyle,
                    onPressed: onClear,
                    child: Text('Clear', style: style),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// Width the row needs with the full Add label: both labels, the count,
  /// the gap, and each button's horizontal padding.
  double _needed(BuildContext context, TextStyle style, String fullAdd) {
    double w(String text) {
      final TextPainter p = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final double width = p.width;
      p.dispose();
      return width;
    }

    const double buttonPad = GbmSpacing.space2 * 2;
    return w('Graph') +
        GbmSpacing.space1 +
        w('$count/$total') +
        w(fullAdd) +
        buttonPad +
        (count > 0 ? w('Clear') + buttonPad : 0);
  }

  static Widget _maybeTooltip(String? message, Widget child) =>
      message == null ? child : Tooltip(message: message, child: child);
}
