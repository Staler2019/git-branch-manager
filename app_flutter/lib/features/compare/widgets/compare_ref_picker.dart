import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../theme/gbm_theme.dart';
import '../../../theme/tokens.dart';
import '../../../widgets/lucide_icon.dart';

/// What kind of thing a [CompareRefOption] names -- purely for icon choice,
/// see spec page 12's "branch/tag/commit/stash/working copy 混一份，以圖示
/// 區分" (one mixed searchable list, distinguished by icon).
enum CompareRefOptionKind { branch, tag, stash, workingCopy, revision }

/// One entry in a [CompareRefPicker]'s option list.
///
/// [value] is null only for [CompareRefOptionKind.workingCopy] -- selecting
/// it calls [CompareRefPicker.onChanged] with null, which
/// `CompareTabSpec.right == null` treats as "compare with the live working
/// tree" (see compare_tabs_repository.dart).
@immutable
class CompareRefOption {
  const CompareRefOption({required this.kind, required this.label, this.value});

  final CompareRefOptionKind kind;
  final String label;
  final String? value;

  /// The lucide icon P12 draws for the kind (branch, tag, stash, pencil for
  /// Working Copy, commit for a free revision).
  String get iconName => iconNameFor(kind);

  static String iconNameFor(CompareRefOptionKind kind) => switch (kind) {
    CompareRefOptionKind.branch => 'git-branch',
    CompareRefOptionKind.tag => 'tag',
    CompareRefOptionKind.stash => 'inbox',
    CompareRefOptionKind.workingCopy => 'pencil',
    CompareRefOptionKind.revision => 'git-commit-horizontal',
  };
}

/// Searchable dropdown mixing branch/tag/stash/working-copy options (spec
/// page 12), plus freeform entry for any revision expression git accepts
/// (a raw commit oid, `HEAD~3`, ...) that isn't in [options].
///
/// At rest it is P12's ref chip (type icon, name, chevron-down); a click
/// turns it into the search field with the text selected, and Esc or a click
/// elsewhere turns it back without changing the value (user ruling 「(2)」).
///
/// A thin [RawAutocomplete] wrapper rather than a hand-rolled overlay --
/// it already gives keyboard navigation, filtering, and overlay positioning
/// for free; only the field/options rendering is customized to carry
/// [CompareRefOption.iconName] and to accept freeform text on submit.
///
/// [RawAutocomplete] and not the [Autocomplete] convenience wrapper, and
/// stateful and not stateless, for one reason: `Autocomplete.initialValue`
/// is read once, when its own State is built, so nothing a later [value]
/// says ever reaches the field. Swap exchanges the two refs and re-fetches,
/// and both fields go on showing what they showed before -- the reported
/// defect. Owning the controller here is what lets [didUpdateWidget] put
/// the new value in it.
class CompareRefPicker extends StatefulWidget {
  const CompareRefPicker({
    super.key,
    required this.options,
    required this.value,
    required this.onChanged,
  });

  final List<CompareRefOption> options;

  /// The currently selected ref, or null for Working Copy.
  final String? value;
  final ValueChanged<String?> onChanged;

  @override
  State<CompareRefPicker> createState() => _CompareRefPickerState();
}

class _CompareRefPickerState extends State<CompareRefPicker> {
  late final TextEditingController _controller = TextEditingController(
    text: _displayValue,
  );
  late final FocusNode _focusNode = FocusNode()..addListener(_onFocusChange);

  /// Chip (false) or search field (true).
  bool _editing = false;

  /// Null is Working Copy, and the text for it is the option's *label*, not
  /// the value -- copying [CompareRefPicker.value] verbatim would blank the
  /// field rather than name the side.
  String get _displayValue =>
      widget.value ??
      widget.options
          .firstWhere(
            (CompareRefOption o) => o.kind == CompareRefOptionKind.workingCopy,
            orElse: () => const CompareRefOption(
              kind: CompareRefOptionKind.workingCopy,
              label: 'Working Copy',
            ),
          )
          .label;

  @override
  void didUpdateWidget(CompareRefPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Gated on `value`, never on the rendered text: typing does not change
    // `value`, so an in-progress query is never clobbered from here.
    if (widget.value == oldWidget.value) return;
    final String next = _displayValue;
    if (_controller.text != next) _controller.text = next;
  }

  void _open() {
    setState(() => _editing = true);
    _controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _controller.text.length,
    );
    _focusNode.requestFocus();
  }

  /// Back to the chip. The field shows the current value again, so a query
  /// abandoned with Esc or a click elsewhere leaves nothing behind.
  void _close() {
    if (!_editing) return;
    setState(() => _editing = false);
    _controller.text = _displayValue;
  }

  void _onFocusChange() {
    if (!_focusNode.hasFocus) _close();
  }

  void _choose(String? value) {
    widget.onChanged(value);
    _close();
  }

  CompareRefOptionKind get _valueKind {
    if (widget.value == null) return CompareRefOptionKind.workingCopy;
    for (final CompareRefOption o in widget.options) {
      if (o.value == widget.value) return o.kind;
    }
    return CompareRefOptionKind.revision;
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    if (!_editing) {
      // P12 mock's ref chip: padding 3/8, 1px border-default, radius-md,
      // 10.5px text-secondary, 12px icons in text-tertiary, gap 5.
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _open,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              border: Border.all(color: colors.borderDefault),
              borderRadius: BorderRadius.circular(GbmSpacing.radiusMd),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                LucideIcon(
                  CompareRefOption.iconNameFor(_valueKind),
                  size: 12,
                  color: colors.textTertiary,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    _displayValue,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      color: colors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                LucideIcon(
                  'chevron-down',
                  size: 12,
                  color: colors.textTertiary,
                ),
              ],
            ),
          ),
        ),
      );
    }

    final List<CompareRefOption> options = widget.options;
    return SizedBox(
      width: 180,
      child: RawAutocomplete<CompareRefOption>(
        textEditingController: _controller,
        focusNode: _focusNode,
        displayStringForOption: (CompareRefOption option) => option.label,
        optionsBuilder: (TextEditingValue query) {
          if (query.text.isEmpty) return options;
          final String needle = query.text.toLowerCase();
          return options.where(
            (CompareRefOption o) => o.label.toLowerCase().contains(needle),
          );
        },
        onSelected: (CompareRefOption option) => _choose(option.value),
        fieldViewBuilder: (context, controller, focusNode, onFieldSubmitted) =>
            // Below RawAutocomplete's own Esc (which only closes the list),
            // so one Esc both closes the list and returns to the chip.
            CallbackShortcuts(
              bindings: <ShortcutActivator, VoidCallback>{
                const SingleActivator(LogicalKeyboardKey.escape): _close,
              },
              child: TextField(
                controller: controller,
                focusNode: focusNode,
                // A click elsewhere returns to the chip on every platform; a
                // TextField's own default unfocuses only on desktop. The
                // options list is in the field's tap region, so picking one
                // is not "elsewhere".
                onTapOutside: (_) => _close(),
                style: TextStyle(
                  fontSize: GbmTypography.textSm,
                  color: colors.textPrimary,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: LucideIcon(
                      'search',
                      size: 12,
                      color: colors.textTertiary,
                    ),
                  ),
                  prefixIconConstraints: const BoxConstraints(),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: GbmSpacing.space2,
                    vertical: GbmSpacing.space2,
                  ),
                  filled: true,
                  fillColor: colors.surfacePanelRaised,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(GbmSpacing.radiusMd),
                    borderSide: BorderSide(color: colors.borderDefault),
                  ),
                ),
                onSubmitted: (String text) {
                  // Enter without picking a suggestion: accept it as a
                  // freeform revision expression (a raw oid, HEAD~3, ...)
                  // rather than discarding it, since git accepts far more
                  // than what's in `options`.
                  onFieldSubmitted();
                  if (_editing) _choose(text.isEmpty ? null : text);
                },
              ),
            ),
        // `.gbm-menu`, as gbm_menu.dart draws it: overlay surface, 1px
        // border-default, radius-md, shadow-lg, 4px padding; a row hovers
        // (or is keyboard-highlighted) in accent with text-on-accent.
        optionsViewBuilder: (context, onSelected, matches) => Align(
          alignment: Alignment.topLeft,
          child: Material(
            color: Colors.transparent,
            child: Container(
              constraints: const BoxConstraints(maxHeight: 280, maxWidth: 320),
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: colors.surfaceOverlay,
                border: Border.all(color: colors.borderDefault),
                borderRadius: BorderRadius.circular(GbmSpacing.radiusMd),
                boxShadow: GbmEffects.shadowLg(context.gbmThemeVariant),
              ),
              child: ListView(
                padding: EdgeInsets.zero,
                shrinkWrap: true,
                children: <Widget>[
                  for (final (int i, CompareRefOption option)
                      in matches.indexed)
                    _OptionRow(
                      option: option,
                      highlighted:
                          AutocompleteHighlightedOption.of(context) == i,
                      onTap: () => onSelected(option),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _OptionRow extends StatefulWidget {
  const _OptionRow({
    required this.option,
    required this.highlighted,
    required this.onTap,
  });

  final CompareRefOption option;
  final bool highlighted;
  final VoidCallback onTap;

  @override
  State<_OptionRow> createState() => _OptionRowState();
}

class _OptionRowState extends State<_OptionRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final bool active = _hovered || widget.highlighted;
    final Color foreground = active ? colors.textOnAccent : colors.textPrimary;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: active ? colors.accent : Colors.transparent,
            borderRadius: BorderRadius.circular(GbmSpacing.radiusSm),
          ),
          child: Row(
            children: <Widget>[
              LucideIcon(widget.option.iconName, size: 12, color: foreground),
              const SizedBox(width: GbmSpacing.space2),
              Expanded(
                child: Text(
                  widget.option.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: GbmTypography.textSm,
                    color: foreground,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
