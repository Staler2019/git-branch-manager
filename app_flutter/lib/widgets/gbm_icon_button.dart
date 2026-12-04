import 'package:flutter/material.dart';

import '../theme/gbm_theme.dart';
import '../theme/tokens.dart';

/// `.gbm-iconbtn`/`.gbm-iconbtn.active` (docs/design/tokens-reference.md's
/// components.css): a 28x28 square icon button, transparent by default,
/// `surfaceHover` with a `textPrimary` icon on hover, and a persistent
/// `accentSubtle`/`accent` fill when [active] -- used for things like the
/// current theme swatch or an open menu's trigger.
class GbmIconButton extends StatelessWidget {
  const GbmIconButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.active = false,
    this.tooltip,
    this.dimension = 28,
    this.radius = GbmSpacing.radiusMd,
    this.idleIconColor,
  });

  final Widget icon;
  final VoidCallback? onPressed;
  final bool active;
  final String? tooltip;

  /// Side of the square. 28 is `.gbm-iconbtn`; the sidebar row's graph
  /// button is 22 so it fits a 26px row (sidebar-graph-branch-filter-spec.html
  /// I1).
  final double dimension;

  /// Corner radius. `--radius-md` for `.gbm-iconbtn`; `--radius-sm` inside a
  /// row (I1).
  final double radius;

  /// Icon colour at rest; `textSecondary` (`.gbm-iconbtn`) when null. Hover
  /// and [active] are unchanged.
  final Color? idleIconColor;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final Widget button = SizedBox(
      width: dimension,
      height: dimension,
      child: IconButton(
        onPressed: onPressed,
        icon: icon,
        padding: EdgeInsets.zero,
        style: ButtonStyle(
          shape: WidgetStatePropertyAll<OutlinedBorder>(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius)),
          ),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (active) return colors.accentSubtle;
            if (states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.pressed)) {
              return colors.surfaceHover;
            }
            return Colors.transparent;
          }),
          // `.gbm-iconbtn:hover` also sets `color: var(--text-primary)`;
          // `.active` comes after it at the same specificity, so it wins.
          iconColor: WidgetStateProperty.resolveWith((states) {
            if (active) return colors.accent;
            if (states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.pressed)) {
              return colors.textPrimary;
            }
            return idleIconColor ?? colors.textSecondary;
          }),
          overlayColor: const WidgetStatePropertyAll<Color>(Colors.transparent),
        ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip, child: button);
  }
}
