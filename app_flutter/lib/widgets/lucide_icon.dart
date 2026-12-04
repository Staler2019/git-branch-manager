import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// One of the Lucide SVGs bundled from `resources/icons/` (see pubspec.yaml
/// and the LICENSE file copied alongside them). `name` is the file's
/// basename without extension, e.g. `LucideIcon('git-branch')`.
///
/// With no [color] it paints the ambient [IconTheme] colour, like a material
/// `Icon` does -- which is what lets a `GbmIconButton` recolour it on hover
/// and when active (IconButton hands its resolved `iconColor` down as an
/// IconTheme). The SVGs are normalised to `stroke="#000000"`, so without a
/// colour filter they would draw black.
class LucideIcon extends StatelessWidget {
  const LucideIcon(this.name, {super.key, this.size = 16, this.color});

  final String name;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final Color? paint = color ?? IconTheme.of(context).color;
    return SvgPicture.asset(
      'assets/icons/$name.svg',
      width: size,
      height: size,
      colorFilter: paint == null
          ? null
          : ColorFilter.mode(paint, BlendMode.srcIn),
    );
  }
}
