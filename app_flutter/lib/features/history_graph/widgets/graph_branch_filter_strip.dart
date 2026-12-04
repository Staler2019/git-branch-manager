import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../data/models/ref_snapshot.dart';
import '../../../theme/gbm_theme.dart';
import '../../../theme/tokens.dart';
import '../../../widgets/gbm_tag_chip.dart';

/// One listed branch, as History's filter strip draws it.
class GraphFilterChipEntry {
  const GraphFilterChipEntry({
    required this.fullName,
    required this.label,
    required this.kind,
    this.isCurrent = false,
  });

  /// What `×` removes from the list.
  final String fullName;

  /// The ref's own short name: `main`, `origin/askpass` -- remote keeps its
  /// `origin/`, HEAD gets no `HEAD →` (spec I3).
  final String label;
  final RefKind kind;
  final bool isCurrent;
}

/// History's graph filter strip, under the search row while the graph branch
/// list has anything in it: `Graph n/total`, one ref-coloured chip per listed
/// branch with a `×`, and `Clear` on the right
/// (docs/claude-design-demo/sidebar-graph-branch-filter-spec.html R6, R10, G3,
/// G8).
///
/// Fill, padding, text size and colour are `_RevisionBanner`'s
/// (blame_panel.dart), the app's existing status strip; the wrap, its 4px gap
/// and the bottom rule are the spec's own (I3). It is the one place that says
/// the graph is filtered while the sidebar is hidden or the listed rows are
/// filtered out of it (R6).
class GraphBranchFilterStrip extends StatelessWidget {
  const GraphBranchFilterStrip({
    super.key,
    required this.entries,
    required this.total,
    required this.onRemove,
    required this.onClear,
  });

  final List<GraphFilterChipEntry> entries;

  /// Every branch, local and remote-only (G8).
  final int total;

  /// Called with the entry's full ref name.
  final ValueChanged<String> onRemove;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final TextStyle style = TextStyle(
      fontSize: GbmTypography.textXs,
      color: colors.textSecondary,
    );
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: GbmSpacing.space3,
        vertical: GbmSpacing.space1,
      ),
      decoration: BoxDecoration(
        color: colors.surfacePanelRaised,
        border: Border(bottom: BorderSide(color: colors.borderSubtle)),
      ),
      child: _TrailingWrap(
        spacing: GbmSpacing.space1,
        children: <Widget>[
          Text('Graph', style: style),
          Text(
            '${entries.length}/$total',
            style: style.copyWith(
              fontFamily: GbmTypography.fontMono,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          ),
          for (final GraphFilterChipEntry e in entries)
            GbmTagChip(
              label: e.label,
              kind: e.kind,
              isCurrent: e.isCurrent,
              removeTooltip: 'Remove from graph',
              onRemove: () => onRemove(e.fullName),
            ),
          TextButton(
            // `.h-strip .clear { padding:0 }`: the strip's own padding is the
            // right edge.
            style: TextButton.styleFrom(
              padding: EdgeInsets.zero,
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onClear,
            child: Text('Clear', style: style),
          ),
        ],
      ),
    );
  }
}

/// `.h-strip`'s layout: a wrapping row, `gap` between items and lines, every
/// item centred on its line (`align-items:center`), and the last item pushed
/// to the right end of whatever line it lands on (`.clear { margin-left:auto }`).
///
/// `Wrap` has no auto margin, and a `Row` of a `Wrap` and the last item keeps
/// a column for it on every line and cannot centre it on the last one --
/// 3.5px low on a single line, measured with `getRect` in a throwaway test;
/// ruling 2026-12-03 to follow the spec.
class _TrailingWrap extends MultiChildRenderObjectWidget {
  const _TrailingWrap({required this.spacing, required super.children});

  final double spacing;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderTrailingWrap(spacing);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderTrailingWrap renderObject,
  ) {
    renderObject.spacing = spacing;
  }
}

class _TrailingWrapParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderTrailingWrap extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _TrailingWrapParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _TrailingWrapParentData> {
  _RenderTrailingWrap(this._spacing);

  double _spacing;
  set spacing(double value) {
    if (value == _spacing) return;
    _spacing = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _TrailingWrapParentData) {
      child.parentData = _TrailingWrapParentData();
    }
  }

  @override
  void performLayout() {
    final double maxWidth = constraints.maxWidth;
    final List<List<RenderBox>> lines = <List<RenderBox>>[<RenderBox>[]];
    double lineWidth = 0;
    RenderBox? child = firstChild;
    while (child != null) {
      // Unbounded, like CSS's `min-width:auto` on a `white-space:nowrap`
      // chip: an item wider than the line keeps its whole pill and overflows
      // the strip instead of squeezing the chip's own Row.
      child.layout(const BoxConstraints(), parentUsesSize: true);
      final double w = child.size.width;
      final List<RenderBox> line = lines.last;
      final double needed = line.isEmpty ? w : lineWidth + _spacing + w;
      if (line.isNotEmpty && needed > maxWidth) {
        lines.add(<RenderBox>[child]);
        lineWidth = w;
      } else {
        line.add(child);
        lineWidth = needed;
      }
      child = childAfter(child);
    }

    double y = 0;
    for (int l = 0; l < lines.length; l++) {
      final List<RenderBox> line = lines[l];
      final double height = line.fold<double>(
        0,
        (double h, RenderBox c) => h > c.size.height ? h : c.size.height,
      );
      double x = 0;
      for (final RenderBox c in line) {
        final bool trailing = c == lastChild;
        final double left = trailing ? maxWidth - c.size.width : x;
        (c.parentData! as _TrailingWrapParentData).offset = Offset(
          left,
          y + (height - c.size.height) / 2,
        );
        x += c.size.width + _spacing;
      }
      y += height + (l == lines.length - 1 ? 0 : _spacing);
    }
    size = constraints.constrain(Size(maxWidth, y));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
