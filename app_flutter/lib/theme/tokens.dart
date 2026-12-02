import 'package:flutter/material.dart';

/// The three theme variants defined in docs/design/tokens-reference.md's
/// `colors.css` (`[data-theme="..."]` selectors), ported verbatim, plus
/// [dimGray] from docs/claude-design-demo/dim-gray-theme-spec.html.
enum GbmThemeVariant {
  darkTechnical(isDark: true),
  lightIde(isDark: false),
  neutralProfessional(isDark: false),
  dimGray(isDark: true);

  const GbmThemeVariant({required this.isDark});

  /// The one place that says which variants are dark: `buildGbmTheme`'s
  /// [Brightness] reads it, and the shadow tokens follow that brightness.
  /// Comparing against one named variant instead silently files any new
  /// dark variant under light.
  final bool isDark;
}

/// One theme variant's full semantic color set, so components never branch
/// on which variant is active -- mirrors the design doc's own stated intent
/// ("Each defines the full semantic token set so components never branch on
/// theme"). Field names match the CSS custom-property names 1:1 (camelCase
/// instead of kebab-case) so this file can be diffed against the source doc
/// by eye.
class GbmColors extends ThemeExtension<GbmColors> {
  const GbmColors({
    required this.surfaceApp,
    required this.surfacePanel,
    required this.surfacePanelRaised,
    required this.surfaceSunken,
    required this.surfaceHover,
    required this.surfaceSelected,
    required this.surfaceOverlay,
    required this.borderSubtle,
    required this.borderDefault,
    required this.borderStrong,
    required this.borderFocus,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.textOnAccent,
    required this.textLink,
    required this.accent,
    required this.accentHover,
    required this.accentActive,
    required this.accentSubtle,
    required this.success,
    required this.danger,
    required this.warning,
    required this.graphLanes,
    required this.diffAddBg,
    required this.diffAddText,
    required this.diffDelBg,
    required this.diffDelText,
    required this.scrollbarThumb,
    required this.refChipFill,
    required this.refChipText,
  });

  final Color surfaceApp;
  final Color surfacePanel;
  final Color surfacePanelRaised;
  final Color surfaceSunken;
  final Color surfaceHover;
  final Color surfaceSelected;
  final Color surfaceOverlay;

  final Color borderSubtle;
  final Color borderDefault;
  final Color borderStrong;
  final Color borderFocus;

  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color textOnAccent;
  final Color textLink;

  final Color accent;
  final Color accentHover;
  final Color accentActive;
  final Color accentSubtle;

  final Color success;
  final Color danger;
  final Color warning;

  /// The commit graph's lane colours, indexed by `GraphRow.color` /
  /// `GraphEdge.color` straight from the core.
  ///
  /// **Twelve entries, and that count is a contract, not a preference.**
  /// `src/core/graph/GraphSnapshot.h`'s `kPaletteSize` is 12 and
  /// `LaneAllocator::colorForSeed` emits `0 .. kPaletteSize - 1`; this list
  /// shipped with six, so `graph_column_painter.dart`'s `% length` folded
  /// colour 6 onto **0 -- the trunk's own colour** -- and 7..11 onto 1..5.
  /// Two unrelated branches collided at 17.4% rather than the 9.1% twelve
  /// distinct colours give. `gbm_lane_palette_test.dart` pins the count
  /// against that constant, because nothing else links the two files.
  ///
  /// **The order is a contract too: index distance *is* hue distance.**
  /// Entry `i` sits at `hue(0) + 30 * i` degrees in OkLCH, so two indices
  /// `d` apart are `30 * d` degrees apart on the colour wheel, and the
  /// circular distance `min(d, 12 - d)` is what
  /// `LaneAllocator::colorForSeed` maximises against a lane's neighbours
  /// without the core knowing a single RGB value. Reordering this list, or
  /// dropping one entry, silently turns that arithmetic into nonsense.
  /// OkLCH rather than HSL because HSL's wheel is not perceptually even --
  /// the same twelve colours are 12.4 deg apart in the teal band and 68 deg
  /// apart in the green one, so an HSL-even palette would look unevenly
  /// spaced and an HSL assertion would misread this one as uneven.
  ///
  /// Spec names six (`--graph-lane-1` .. `--graph-lane-6`), so twelve is a
  /// **user-ratified deviation**; index 0 stays the accent it always was.
  final List<Color> graphLanes;

  final Color diffAddBg;
  final Color diffAddText;
  final Color diffDelBg;
  final Color diffDelText;

  final Color scrollbarThumb;

  /// Not part of the design doc's token set -- see "Departure from the
  /// source" in docs/design/tokens-reference.md. `.gbm-tag-branch`'s
  /// `--accent-subtle` fill is byte-identical to `--surface-selected` in
  /// every theme but light-ide, which makes a non-current branch chip
  /// disappear on a selected commit row. These two tokens exist purely to
  /// fix that; do not "correct" them back to accentSubtle.
  final Color refChipFill;
  final Color refChipText;

  /// Not implemented as a real per-field interpolation: the variants
  /// are discrete design choices, not points on a gradient, and every place
  /// this app switches variant rebuilds `ThemeData` wholesale rather than
  /// animating between them (see theme_mode_provider.dart) -- `t < 0.5`
  /// picks whichever endpoint is closer, matching `ThemeExtension`'s
  /// contract without pretending a continuous blend means anything here.
  @override
  GbmColors lerp(ThemeExtension<GbmColors>? other, double t) {
    if (other is! GbmColors) return this;
    return t < 0.5 ? this : other;
  }

  @override
  GbmColors copyWith({
    Color? surfaceApp,
    Color? surfacePanel,
    Color? surfacePanelRaised,
    Color? surfaceSunken,
    Color? surfaceHover,
    Color? surfaceSelected,
    Color? surfaceOverlay,
    Color? borderSubtle,
    Color? borderDefault,
    Color? borderStrong,
    Color? borderFocus,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? textOnAccent,
    Color? textLink,
    Color? accent,
    Color? accentHover,
    Color? accentActive,
    Color? accentSubtle,
    Color? success,
    Color? danger,
    Color? warning,
    List<Color>? graphLanes,
    Color? diffAddBg,
    Color? diffAddText,
    Color? diffDelBg,
    Color? diffDelText,
    Color? scrollbarThumb,
    Color? refChipFill,
    Color? refChipText,
  }) {
    return GbmColors(
      surfaceApp: surfaceApp ?? this.surfaceApp,
      surfacePanel: surfacePanel ?? this.surfacePanel,
      surfacePanelRaised: surfacePanelRaised ?? this.surfacePanelRaised,
      surfaceSunken: surfaceSunken ?? this.surfaceSunken,
      surfaceHover: surfaceHover ?? this.surfaceHover,
      surfaceSelected: surfaceSelected ?? this.surfaceSelected,
      surfaceOverlay: surfaceOverlay ?? this.surfaceOverlay,
      borderSubtle: borderSubtle ?? this.borderSubtle,
      borderDefault: borderDefault ?? this.borderDefault,
      borderStrong: borderStrong ?? this.borderStrong,
      borderFocus: borderFocus ?? this.borderFocus,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textTertiary: textTertiary ?? this.textTertiary,
      textOnAccent: textOnAccent ?? this.textOnAccent,
      textLink: textLink ?? this.textLink,
      accent: accent ?? this.accent,
      accentHover: accentHover ?? this.accentHover,
      accentActive: accentActive ?? this.accentActive,
      accentSubtle: accentSubtle ?? this.accentSubtle,
      success: success ?? this.success,
      danger: danger ?? this.danger,
      warning: warning ?? this.warning,
      graphLanes: graphLanes ?? this.graphLanes,
      diffAddBg: diffAddBg ?? this.diffAddBg,
      diffAddText: diffAddText ?? this.diffAddText,
      diffDelBg: diffDelBg ?? this.diffDelBg,
      diffDelText: diffDelText ?? this.diffDelText,
      scrollbarThumb: scrollbarThumb ?? this.scrollbarThumb,
      refChipFill: refChipFill ?? this.refChipFill,
      refChipText: refChipText ?? this.refChipText,
    );
  }
}

const Color _white = Color(0xFFFFFFFF);

const Color _gray50 = Color(0xFFF7F8F9);
const Color _gray100 = Color(0xFFEEF0F2);
const Color _gray200 = Color(0xFFDFE3E7);
const Color _gray300 = Color(0xFFC3CAD1);
const Color _gray400 = Color(0xFF98A3AD);
const Color _gray500 = Color(0xFF6B7684);
const Color _gray600 = Color(0xFF4F5966);
const Color _gray900 = Color(0xFF171B1F);

const Color _accent50 = Color(0xFFEAF1FE);
const Color _accent500 = Color(0xFF2F81F7);
const Color _accent600 = Color(0xFF1F6CE0);
const Color _accent700 = Color(0xFF1857B8);

const Color _green500 = Color(0xFF1A8A4A);
const Color _red500 = Color(0xFFD33D3D);
const Color _amber500 = Color(0xFFC97A17);

/// `[data-theme="neutral-professional"]` in colors.css.
const GbmColors _neutralProfessional = GbmColors(
  surfaceApp: _gray50,
  surfacePanel: _white,
  surfacePanelRaised: _white,
  surfaceSunken: _gray100,
  surfaceHover: _gray100,
  surfaceSelected: _accent50,
  surfaceOverlay: _white,
  borderSubtle: _gray200,
  borderDefault: _gray300,
  borderStrong: _gray400,
  borderFocus: _accent500,
  textPrimary: _gray900,
  textSecondary: _gray600,
  textTertiary: _gray500,
  textOnAccent: _white,
  textLink: _accent600,
  accent: _accent500,
  accentHover: _accent600,
  accentActive: _accent700,
  accentSubtle: _accent50,
  success: _green500,
  danger: _red500,
  warning: _amber500,
  // OkLCH L=0.618 C=0.193 -- _accent500's own lightness and chroma, stepped
  // 30 deg at a time round the wheel, chroma reduced only where sRGB runs out.
  // Contrast against the white panel is 3.44:1 at worst (was 3.34:1 with six).
  graphLanes: <Color>[
    _accent500,
    Color(0xFF846AF1),
    Color(0xFFB457CF),
    Color(0xFFD44799),
    Color(0xFFE24457),
    Color(0xFFD25F00),
    Color(0xFFAF7A05),
    Color(0xFF8E8B00),
    Color(0xFF3E9E02),
    Color(0xFF079D78),
    Color(0xFF0B989C),
    Color(0xFF0992BE),
  ],
  diffAddBg: Color(0xFFE6F6EC),
  diffAddText: Color(0xFF136C37),
  diffDelBg: Color(0xFFFBEAEA),
  diffDelText: Color(0xFFA32E2E),
  scrollbarThumb: _gray300,
  refChipFill: Color(0xFFC7DBFA),
  refChipText: _accent700,
);

/// `[data-theme="dark-technical"]` in colors.css.
const GbmColors _darkTechnical = GbmColors(
  surfaceApp: Color(0xFF0D1117),
  surfacePanel: Color(0xFF0D1117),
  surfacePanelRaised: Color(0xFF161B22),
  surfaceSunken: Color(0xFF010409),
  surfaceHover: Color(0xFF161B22),
  surfaceSelected: Color(0xFF0D2A4D),
  surfaceOverlay: Color(0xFF1C2128),
  borderSubtle: Color(0xFF21262D),
  borderDefault: Color(0xFF30363D),
  borderStrong: Color(0xFF3D444D),
  borderFocus: Color(0xFF2F81F7),
  textPrimary: Color(0xFFE6EDF3),
  textSecondary: Color(0xFF9198A1),
  textTertiary: Color(0xFF6E7681),
  textOnAccent: _white,
  textLink: Color(0xFF4C9BFF),
  accent: Color(0xFF2F81F7),
  accentHover: Color(0xFF4C9BFF),
  accentActive: Color(0xFF1F6CE0),
  accentSubtle: Color(0xFF0D2A4D),
  success: Color(0xFF3FB950),
  danger: Color(0xFFF85149),
  warning: Color(0xFFD29922),
  // OkLCH L=0.687 C=0.167, anchored on this theme's own lane 0 (#4C9BFF,
  // accentHover rather than accent -- the brighter blue reads better on
  // #0D1117). Contrast against that panel is 6.19:1 at worst (was 5.64:1).
  graphLanes: <Color>[
    Color(0xFF4C9BFF),
    Color(0xFF9387FC),
    Color(0xFFC176E0),
    Color(0xFFE06AB1),
    Color(0xFFEF6877),
    Color(0xFFEC7333),
    Color(0xFFCD8C08),
    Color(0xFFA89F06),
    Color(0xFF68B13C),
    Color(0xFF02B685),
    Color(0xFF01B0B2),
    Color(0xFF0DAAD7),
  ],
  diffAddBg: Color(0xFF0F2E1A),
  diffAddText: Color(0xFF7EE2A8),
  diffDelBg: Color(0xFF3A1414),
  diffDelText: Color(0xFFFF9B93),
  scrollbarThumb: Color(0xFF30363D),
  refChipFill: Color(0xFF1C3F66),
  refChipText: Color(0xFFEAF1FE),
);

/// `[data-theme="light-ide"]` in colors.css.
const GbmColors _lightIde = GbmColors(
  surfaceApp: _white,
  surfacePanel: _white,
  surfacePanelRaised: _white,
  surfaceSunken: Color(0xFFF5F6F8),
  surfaceHover: Color(0xFFF0F2F5),
  surfaceSelected: Color(0xFFE4EDFD),
  surfaceOverlay: _white,
  borderSubtle: Color(0xFFEAECEF),
  borderDefault: Color(0xFFDCDFE4),
  borderStrong: Color(0xFFC6CAD1),
  borderFocus: Color(0xFF2F81F7),
  textPrimary: Color(0xFF1C2128),
  textSecondary: Color(0xFF57606A),
  textTertiary: Color(0xFF8B949E),
  textOnAccent: _white,
  textLink: _accent600,
  accent: _accent500,
  accentHover: _accent600,
  accentActive: Color(0xFF1857B8),
  accentSubtle: _accent50,
  success: Color(0xFF1A7F37),
  danger: Color(0xFFCF222E),
  warning: Color(0xFF9A6700),
  // OkLCH L=0.546 C=0.151 -- the mean of the five GitHub-light lanes this
  // replaces, so the palette stays darker and less saturated than
  // _neutralProfessional's rather than becoming a copy of it. Index 0 is
  // still _accent500 exactly. Contrast on white is 3.75:1 at worst,
  // unchanged, with the other eleven between 4.65 and 5.34.
  graphLanes: <Color>[
    _accent500,
    Color(0xFF6F5DC2),
    Color(0xFF944FA8),
    Color(0xFFAD457F),
    Color(0xFFB8434D),
    Color(0xFFB24F03),
    Color(0xFF946703),
    Color(0xFF777504),
    Color(0xFF3D8420),
    Color(0xFF078465),
    Color(0xFF018084),
    Color(0xFF017BA1),
  ],
  diffAddBg: Color(0xFFE9FBEE),
  diffAddText: Color(0xFF116329),
  diffDelBg: Color(0xFFFFEBE9),
  diffDelText: Color(0xFF82241F),
  scrollbarThumb: Color(0xFFDCDFE4),
  refChipFill: Color(0xFFC7DBFA),
  refChipText: _accent700,
);

/// dim-gray-theme-spec.html's token table: a grey dark theme for displays
/// where darkTechnical's near-black panel makes text hard to read. Every
/// text tier clears 4.5:1 on the panel and on a selected row.
const GbmColors _dimGray = GbmColors(
  surfaceApp: Color(0xFF262C33),
  surfacePanel: Color(0xFF262C33),
  surfacePanelRaised: Color(0xFF2F363E),
  surfaceSunken: Color(0xFF171B1F),
  surfaceHover: Color(0xFF2F363E),
  surfaceSelected: Color(0xFF1D3657),
  surfaceOverlay: Color(0xFF2F363E),
  borderSubtle: Color(0xFF3A424C),
  borderDefault: Color(0xFF4F5966),
  borderStrong: Color(0xFF6B7684),
  borderFocus: Color(0xFF2F81F7),
  textPrimary: Color(0xFFF7F8F9),
  textSecondary: Color(0xFFC3CAD1),
  textTertiary: Color(0xFF98A3AD),
  textOnAccent: _white,
  textLink: Color(0xFF7AAEF9),
  accent: Color(0xFF2F81F7),
  accentHover: Color(0xFF4C9BFF),
  accentActive: Color(0xFF1F6CE0),
  accentSubtle: Color(0xFF1D3657),
  success: Color(0xFF3FB950),
  danger: Color(0xFFFF6A63),
  warning: Color(0xFFD29922),
  // _darkTechnical's twelve, unchanged: lane 0 is accentHover there too.
  graphLanes: <Color>[
    Color(0xFF4C9BFF),
    Color(0xFF9387FC),
    Color(0xFFC176E0),
    Color(0xFFE06AB1),
    Color(0xFFEF6877),
    Color(0xFFEC7333),
    Color(0xFFCD8C08),
    Color(0xFFA89F06),
    Color(0xFF68B13C),
    Color(0xFF02B685),
    Color(0xFF01B0B2),
    Color(0xFF0DAAD7),
  ],
  diffAddBg: Color(0xFF1F3D2B),
  diffAddText: Color(0xFF7EE2A8),
  diffDelBg: Color(0xFF4A2626),
  diffDelText: Color(0xFFFF9B93),
  scrollbarThumb: Color(0xFF4F5966),
  refChipFill: Color(0xFF335F94),
  refChipText: Color(0xFFEAF1FE),
);

GbmColors tokensFor(GbmThemeVariant variant) {
  return switch (variant) {
    GbmThemeVariant.darkTechnical => _darkTechnical,
    GbmThemeVariant.lightIde => _lightIde,
    GbmThemeVariant.neutralProfessional => _neutralProfessional,
    GbmThemeVariant.dimGray => _dimGray,
  };
}

/// `typography.css`.
abstract final class GbmTypography {
  static const String fontUi = 'Inter';
  static const String fontMono = 'JetBrains Mono';

  static const double textXs = 11;
  static const double textSm = 12.5;
  static const double textBase = 13.5;
  static const double textMd = 15;
  static const double textLg = 18;
  static const double textXl = 22;
  static const double text2xl = 28;

  /// worktree-dialogs-spec.html G6's `.mkbar` title-bar row: literal 13px
  /// (使用者裁定 -- 照 spec 字面用，不就近取整成 [textBase]'s 13.5). Deliberately
  /// not [textMd]: that constant already means a different, pre-existing
  /// 15px slot ([gbm_theme.dart]'s `bodyLarge` and `undo_last_dialog.dart`'s
  /// title), so reusing its name here would have silently shrunk both.
  static const double dialogTitleText = 13;

  /// Spec page 10's status bar mock: `font-size:10.5px` on the whole bar,
  /// taken literally like [dialogTitleText] (rulings Q2/Q7,
  /// open-with-apps-spec.html screen 3) rather than rounded to [textXs].
  static const double statusBarText = 10.5;

  static const double leadingTight = 1.25;
  static const double leadingNormal = 1.5;
  static const double leadingRelaxed = 1.65;

  static const FontWeight weightRegular = FontWeight.w400;
  static const FontWeight weightMedium = FontWeight.w500;
  static const FontWeight weightSemibold = FontWeight.w600;
  static const FontWeight weightBold = FontWeight.w700;
}

/// `spacing.css`.
abstract final class GbmSpacing {
  static const double space1 = 4;
  static const double space2 = 8;
  static const double space3 = 12;
  static const double space4 = 16;
  static const double space5 = 20;
  static const double space6 = 24;
  static const double space8 = 32;
  static const double space10 = 40;
  static const double space12 = 48;
  static const double space16 = 64;

  static const double rowHeightCompact = 26;
  static const double rowHeightComfortable = 34;

  /// `.gbm-input`'s fixed height (docs/design/tokens-reference.md:111).
  /// Pair with [gbmInputDecoration] via `SizedBox(height: inputHeight,
  /// child: TextField(...))` -- see that function's doc comment for why the
  /// height comes from the `SizedBox`, not from `contentPadding`.
  static const double inputHeight = 30;

  static const double radiusSm = 4;
  static const double radiusMd = 6;
  static const double radiusLg = 10;
  static const double radiusFull = 999;
}

/// `effects.css`. Shadow alpha differs on a dark theme (deeper shadows on a
/// dark surface read correctly; the same alpha on light would be nearly
/// invisible), so this is a function of brightness rather than a flat
/// constant.
abstract final class GbmEffects {
  static const Duration durationFast = Duration(milliseconds: 100);
  static const Duration durationBase = Duration(milliseconds: 160);
  static const Curve easeStandard = Cubic(0.2, 0.8, 0.2, 1);

  static List<BoxShadow> shadowSm(Brightness brightness) => <BoxShadow>[
    BoxShadow(
      color: const Color(0xFF000000)
          .withValues(alpha: brightness == Brightness.dark ? 0.4 : 0.08),
      blurRadius: 2,
      offset: const Offset(0, 1),
    ),
  ];

  static List<BoxShadow> shadowMd(Brightness brightness) => <BoxShadow>[
    BoxShadow(
      color: const Color(0xFF000000)
          .withValues(alpha: brightness == Brightness.dark ? 0.5 : 0.12),
      blurRadius: 12,
      offset: const Offset(0, 4),
    ),
  ];

  static List<BoxShadow> shadowLg(Brightness brightness) => <BoxShadow>[
    BoxShadow(
      color: const Color(0xFF000000)
          .withValues(alpha: brightness == Brightness.dark ? 0.6 : 0.18),
      blurRadius: 32,
      offset: const Offset(0, 12),
    ),
  ];
}

/// A single splitter's persisted-layout spec, from spec page 09's SPLITTERS
/// table. Splitters are proportion-based (`flexRatio`) or single-pane
/// absolute-width (`defaultExtent`) depending on how many panes they
/// divide -- never both, so exactly one is non-null per instance.
class GbmSplitterSpec {
  const GbmSplitterSpec.extent({
    required this.defaultExtent,
    required this.minExtent,
    this.collapsedByDefault = false,
  }) : flexRatio = null;

  const GbmSplitterSpec.flex({
    required this.flexRatio,
    required this.minExtent,
    this.collapsedByDefault = false,
  }) : defaultExtent = null;

  /// Single-pane default width/height in logical pixels (e.g. sidebar).
  /// Null for multi-pane splitters, which use [flexRatio] instead.
  final double? defaultExtent;

  /// Relative flex weights for a multi-pane splitter (e.g. `[62, 38]` for a
  /// 62/38 split), stored as proportions rather than absolute pixels so the
  /// panes resize together when the window resizes. Null for single-pane
  /// splitters, which use [defaultExtent] instead.
  final List<double>? flexRatio;

  /// Minimum extent any one pane may be dragged to before it snaps and
  /// refuses to shrink further.
  final double minExtent;

  /// `main.log` starts collapsed (height 0) until the user opens it.
  final bool collapsedByDefault;
}

/// Structural chrome sizes and splitter defaults from the design spec
/// (`Flutter Desktop Spec.dc.html`, pages 02/03/06/09). Colors and type
/// live in [GbmColors]/[GbmTypography]; this holds the pixel dimensions
/// that were previously scattered as inline literals across widgets, so a
/// future spec revision has one edit site instead of many.
abstract final class GbmLayout {
  static const double menuBarHeight = 32;
  static const double topBarHeight = 44;
  static const double tabRowHeight = 36;

  static const double sidebarDefaultWidth = 250;
  static const double sidebarMinWidth = 180;

  static const double dialogDefaultWidth = 480;
  static const double dialogMaxHeight = 560;

  static const double menuMinWidth = 220;

  /// One commit-graph lane's horizontal slot. Read through
  /// `kGraphLaneWidth` (commit_row.dart), which aliases this -- that name is
  /// what the painter and the graph tests import.
  ///
  /// **11, which is a deliberate deviation from the spec, ruled for by the
  /// user.** The mockup's geometry is `const L0 = 15, L1 = 32, RH = 26`
  /// (`spec_logic.js:428`) -- two lane centres 17px apart -- and 17 is what
  /// this held after an earlier round corrected a pre-existing 18. The ask
  /// here was that the lanes sit closer together, at about two thirds of
  /// that pitch, and 11 is `17 x 2/3` taken to an integer. **Do not "fix" it
  /// back to 17 on the strength of the citation above**: the citation is
  /// still true and is no longer what decides this number. Same standing as
  /// the Working Copy's removed checkboxes. Ruling:
  /// docs/records/2026-10-04-graph-lane-geometry-rulings.md
  ///
  /// The dot, halo, HEAD ring and connector widths in
  /// `graph_column_painter.dart` are **unchanged** by the same ruling --
  /// the user asked for spacing, not for a smaller graph. What pays for the
  /// HEAD ring at this pitch is `kGraphLaneInset`, not a smaller ring.
  ///
  /// One knock-on worth knowing: the graph column's natural width is
  /// `graphLaneWidth * (laneCount + 1)`, so a twelve-lane history asks for
  /// 143px where it asked 234 at a pitch of 18 and 221 at 17. The column's
  /// own cap moves with the pitch to keep meaning the same eight lanes --
  /// see `GbmGraphColumnId.graph`.
  static const double graphLaneWidth = 11;

  static const double diffGutterWidth = 36;
  static const double diffMarkerWidth = 14;

  /// Sidebar <-> central area.
  static const GbmSplitterSpec splitterMainSidebar = GbmSplitterSpec.extent(
    defaultExtent: sidebarDefaultWidth,
    minExtent: sidebarMinWidth,
  );

  /// Commit list <-> commit detail.
  static const GbmSplitterSpec splitterMainDetail = GbmSplitterSpec.flex(
    flexRatio: <double>[62, 38],
    minExtent: 160,
  );

  /// Central area <-> Changed files (History tab only).
  static const GbmSplitterSpec splitterMainFiles = GbmSplitterSpec.extent(
    defaultExtent: 186,
    minExtent: 140,
  );

  /// Working Copy: the stacked file lists <-> the diff pane, **horizontal**.
  ///
  /// This replaces the deleted `splitterWcDiff`, and the change is a
  /// **user-ratified
  /// deviation from spec page 09's `SPLITTERS` table**, not a refactor. That
  /// table's `wc.diff` row reads `{ where: '檔案區 ↔ Diff', dir: '水平',
  /// def: '46 / 54', min: '150px' }`, where `dir` names the orientation of
  /// the *divider*: a horizontal line, with the files above and the diff
  /// below. The user asked for the opposite —— 「file line view 在右側」 ——
  /// so the divider is now vertical and the panes sit side by side.
  ///
  /// The old 46/54 could not come along. It was a share of the window's
  /// *height*, and reused as a share of its *width* it would hand nearly
  /// half the window to a file list, which is the complaint that started the
  /// round (「左右不好看檔案內容」). Extent mode is the user's own ruling
  /// (option A of the design page's section 03): a wider window gives every
  /// new pixel to the diff, and the file column stays the size it needs.
  ///
  /// **Neither number has a source.** `defaultExtent: 260` and
  /// `minExtent: 180` are this round's proposal, carried forward because the
  /// ruling picked the *mode* and no spec row anywhere gives a pixel default
  /// for this divider. The nearest precedent is [splitterMainSidebar]'s
  /// 250 / 180, and 180 happening to equal [sidebarMinWidth] is a
  /// coincidence of two different dividers, not evidence for this one.
  /// Design page section 04 lists both as unsourced on purpose.
  ///
  /// Its storage id is `wc.files`, deliberately **not** the old `wc.diff`.
  /// [FLU-splitpane-axis-change] makes re-keying an obligation rather than a
  /// choice: an extent-mode pane persists a raw pixel number, and a height
  /// somebody dragged to would be adopted verbatim as a width. The orphaned
  /// `panelLayout.wc.diff` key now read-misses and falls back to this
  /// default -- never a wrong number, the same trade-off
  /// `panelStorageId()`'s doc records.
  static const GbmSplitterSpec splitterWcFiles = GbmSplitterSpec.extent(
    defaultExtent: 260,
    minExtent: 180,
  );

  /// Working Copy: Unstaged <-> Staged, **vertical**, Unstaged on top.
  ///
  /// This replaces the deleted `splitterWcColumns`, and is the other half
  /// of the same
  /// ruled deviation. Page 09's `wc.columns` row reads `{ where: 'Unstaged
  /// ↔ Staged', dir: '垂直', def: '1 : 1', min: '200px' }` -- a vertical
  /// divider with the two lists side by side. 「改成左側垂直」 rotates it.
  ///
  /// `1 : 1` is the one value that survives the rotation, and it survives
  /// because a ratio has no axis -- so that half of the row still decides
  /// this constant. `min: '200px'` does not: it was a floor on a column's
  /// *width*, and as a floor on its *height* it would demand 400px before
  /// the pair could be drawn at all, on a divider whose whole purpose is to
  /// let one list give way to the other.
  ///
  /// **96 is a measured floor, not a token sum.** 78 of it is exact
  /// constants -- a [rowHeightCompact] header (26), the drop hint's
  /// [GbmSpacing.space2] top margin (8), the hint box's own padding and
  /// borders (8+1 and 1+8), and one 26px file row -- and the remainder is
  /// the hint's single 11px text line, whose height is a `TextPainter` fact
  /// with no `height:` on the style, so it cannot be written as a constant.
  ///
  /// **The remainder was then measured rather than left as ~. Bisected
  /// against `working_copy_board_test.dart`'s own overflow guard: 85 red,
  /// 86 green, and 78 overflows by exactly 8.0px.** So the true floor is
  /// 86 and this constant carries 10px of headroom. The measurement is in
  /// test-font terms; that font is *wider* per glyph than the real one, so
  /// the hint is likelier to wrap in the test than on screen, which is the
  /// safe direction for a height floor.
  ///
  /// One asymmetry is deliberate and worth knowing before anyone "fixes" it:
  /// the drop hint exists **only in the Unstaged column** (`if (!fromStaged)`
  /// in `working_copy_board.dart`), while `GbmSplitPane`'s `minExtent` is a
  /// single floor shared by both panes. Staged alone needs about 52px and is
  /// held to 96 anyway. A per-pane floor is not something `GbmSplitPane`
  /// offers, and inventing one for this is a larger change than the problem.
  ///
  /// Its storage id is `wc.stack`, not the old `wc.columns` -- see
  /// [splitterWcFiles] for why re-keying is an obligation. Flex mode would
  /// in principle survive an axis change ([FLU-splitpane-axis-change] says
  /// only ratio mode does), but the *floor* stored beside it would not, so
  /// this one is re-keyed too rather than relying on that distinction.
  static const GbmSplitterSpec splitterWcStack = GbmSplitterSpec.flex(
    flexRatio: <double>[1, 1],
    minExtent: 96,
  );

  /// Working Copy diff pane: unstaged side <-> staged side, in `2 file`
  /// mode. Not in spec page 09's SPLITTERS table -- that table predates the
  /// ratified 變體 B, whose diff pane shows both sides of one file at once
  /// where the original P03 showed a single column -- so these numbers
  /// follow the 1:1 feel of the board's own two-column split rather than
  /// inventing a different one.
  ///
  /// **The `minExtent` no longer has the rationale it was given.** It used
  /// to read "this pane is nested inside `splitterWcDiff`'s 54% share, so
  /// it starts from roughly half the width the board columns get" -- true
  /// while the board sat *above* the diff and the two shared the window's
  /// full width. Now the board is a fixed 260px column on the left
  /// ([splitterWcFiles]) and this pane gets everything to its right, which
  /// is *more* width than the old 54%, not less. 140 is kept because
  /// nothing has shown it to be wrong, but it is now an unexplained
  /// number rather than a derived one; deriving it again would need a
  /// measurement nobody has taken.
  static const GbmSplitterSpec splitterWcDiffSides = GbmSplitterSpec.flex(
    flexRatio: <double>[1, 1],
    minExtent: 140,
  );

  /// Main content <-> log drawer. Collapsed by default so it takes no
  /// space until the user opens it.
  static const GbmSplitterSpec splitterMainLog = GbmSplitterSpec.extent(
    defaultExtent: 0,
    minExtent: 90,
    collapsedByDefault: true,
  );

  /// Conflict window: file list <-> three-pane area.
  static const GbmSplitterSpec splitterCwFiles = GbmSplitterSpec.extent(
    defaultExtent: 158,
    minExtent: 120,
  );

  /// Conflict window: left (ours) <-> result <-> right (theirs). The
  /// middle (result) column is always widest.
  static const GbmSplitterSpec splitterCwPanes = GbmSplitterSpec.flex(
    flexRatio: <double>[1, 1.12, 1],
    minExtent: 220,
  );

  /// Management panel tab: left list <-> right detail (spec page 19's shared
  /// 〈工具列 + 左清單 + 右明細〉 template). Not in spec page 09's SPLITTERS
  /// table -- that page predates P14/P19 and lists no panel splitter -- so
  /// the default follows [splitterCwFiles], the closest existing
  /// list-beside-detail case, rather than inventing a different feel.
  ///
  /// The minimum is **not** borrowed: P19's own 樣板規則 3 states it
  /// outright -- 「左清單為單選，欄寬可拖曳、下限 220px」. It read 180 until
  /// feat/p19-panel-template-conformance, which was the borrowed number
  /// standing in for a specified one.
  static const GbmSplitterSpec splitterPanelList = GbmSplitterSpec.extent(
    defaultExtent: 280,
    minExtent: 220,
  );

  /// Management panel detail column: file list <-> diff, for the P19
  /// `PANELSPEC` rows whose detail is "檔案清單 + diff". Follows
  /// [splitterMainFiles], History's own files-above-content splitter, for
  /// the same reason [splitterPanelList] follows [splitterCwFiles].
  static const GbmSplitterSpec splitterPanelDetailFiles =
      GbmSplitterSpec.extent(defaultExtent: 160, minExtent: 96);

  /// Compare tab (spec page 12): commits pane <-> files + diff. The default
  /// is P12 mock's `Commits · 18` column width; the minimum borrows
  /// [splitterMainFiles]'s, since P12 states none. One storage id for every
  /// Compare tab, so all of them share one width.
  static const GbmSplitterSpec splitterCompareCommits = GbmSplitterSpec.extent(
    defaultExtent: 236,
    minExtent: 140,
  );

  /// Compare tab: files pane <-> diff. P12 mock's `Files · 12` width, same
  /// borrowed minimum as [splitterCompareCommits].
  static const GbmSplitterSpec splitterCompareFiles = GbmSplitterSpec.extent(
    defaultExtent: 210,
    minExtent: 140,
  );
}
