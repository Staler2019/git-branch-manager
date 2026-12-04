// LucideIcon's colour when the caller passes none.
//
// It used to apply no colorFilter at all, so the SVG drew its normalised
// `stroke="#000000"`. Inside a `GbmIconButton` that meant the button's
// hover/active `iconColor` (which IconButton hands down as an IconTheme)
// never reached the glyph -- the sidebar's "Local branches only" toggle
// could not show its active accent. A caller that passes a colour keeps it.
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/widgets/lucide_icon.dart';

const Color _themed = Color(0xFF2F81F7);
const Color _explicit = Color(0xFFD29922);

Future<ColorFilter?> _filterOf(WidgetTester tester, Widget icon) async {
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: IconTheme(
        data: const IconThemeData(color: _themed),
        child: Center(child: icon),
      ),
    ),
  );
  return tester.widget<SvgPicture>(find.byType(SvgPicture)).colorFilter;
}

void main() {
  testWidgets('with no colour of its own it paints the ambient IconTheme '
      'colour', (tester) async {
    expect(
      await _filterOf(tester, const LucideIcon('git-branch')),
      const ColorFilter.mode(_themed, BlendMode.srcIn),
    );
  });

  testWidgets('an explicit colour still wins over the IconTheme', (
    tester,
  ) async {
    expect(
      await _filterOf(tester, const LucideIcon('git-branch', color: _explicit)),
      const ColorFilter.mode(_explicit, BlendMode.srcIn),
    );
  });
}
