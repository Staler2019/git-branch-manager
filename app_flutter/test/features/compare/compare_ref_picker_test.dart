// CompareRefPicker is presentational (plain option list in, ValueChanged<String?>
// out) so it's driven directly with a MaterialApp host, no Riverpod/FFI.
//
// Spec page 12's toolbar draws each ref as a chip (type icon, name,
// chevron-down); the user's ruling 「(2)」 keeps the app's searchable list
// behind it: a click turns the chip into the search field, Esc or a click
// elsewhere turns it back without changing the value.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/features/compare/widgets/compare_ref_picker.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/lucide_icon.dart';

Future<void> _pump(
  WidgetTester tester, {
  required List<CompareRefOption> options,
  String? value,
  required ValueChanged<String?> onChanged,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
      home: Scaffold(
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            CompareRefPicker(
              options: options,
              value: value,
              onChanged: onChanged,
            ),
            // Somewhere else to click.
            const SizedBox(key: Key('elsewhere'), width: 400, height: 300),
          ],
        ),
      ),
    ),
  );
}

const List<CompareRefOption> _options = <CompareRefOption>[
  CompareRefOption(
    kind: CompareRefOptionKind.branch,
    label: 'main',
    value: 'main',
  ),
  CompareRefOption(
    kind: CompareRefOptionKind.branch,
    label: 'feature/foo',
    value: 'feature/foo',
  ),
  CompareRefOption(
    kind: CompareRefOptionKind.tag,
    label: 'v1.0.0',
    value: 'v1.0.0',
  ),
  CompareRefOption(
    kind: CompareRefOptionKind.stash,
    label: 'stash@{0}: WIP',
    value: 'stash@{0}',
  ),
  CompareRefOption(
    kind: CompareRefOptionKind.workingCopy,
    label: 'Working Copy',
  ),
];

Finder _lucide(String name) =>
    find.byWidgetPredicate((Widget w) => w is LucideIcon && w.name == name);

/// Opens the search field the way a user does: a click on the chip.
Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.byType(CompareRefPicker));
  await tester.pump();
}

void main() {
  testWidgets('shows the current value as field text', (tester) async {
    await _pump(tester, options: _options, value: 'main', onChanged: (_) {});
    expect(find.text('main'), findsOneWidget);
  });

  testWidgets('at rest it is a chip: type icon, name, chevron -- no text '
      'field', (tester) async {
    await _pump(tester, options: _options, value: 'main', onChanged: (_) {});

    expect(find.byType(TextField), findsNothing);
    expect(_lucide('git-branch'), findsOneWidget);
    expect(_lucide('chevron-down'), findsOneWidget);
  });

  testWidgets('the chip icon follows the kind of the value', (tester) async {
    await _pump(tester, options: _options, value: 'v1.0.0', onChanged: (_) {});
    expect(_lucide('tag'), findsOneWidget);

    await _pump(tester, options: _options, value: null, onChanged: (_) {});
    await tester.pump();
    expect(_lucide('pencil'), findsOneWidget);

    // A free revision the list does not name.
    await _pump(tester, options: _options, value: 'HEAD~3', onChanged: (_) {});
    await tester.pump();
    expect(_lucide('git-commit-horizontal'), findsOneWidget);
    expect(find.text('HEAD~3'), findsOneWidget);
  });

  testWidgets('a click opens the search field, focused, with the text '
      'selected', (tester) async {
    await _pump(tester, options: _options, value: 'main', onChanged: (_) {});
    await _open(tester);

    final TextField field = tester.widget<TextField>(find.byType(TextField));
    expect(field.focusNode!.hasFocus, isTrue);
    expect(
      field.controller!.selection,
      const TextSelection(baseOffset: 0, extentOffset: 4),
    );
  });

  testWidgets('one Esc returns to the chip with the value unchanged, even '
      'with the list open', (tester) async {
    int calls = 0;
    await _pump(
      tester,
      options: _options,
      value: 'main',
      onChanged: (_) => calls++,
    );
    await _open(tester);
    await tester.enterText(find.byType(TextField), 'feat');
    await tester.pump();
    expect(find.text('feature/foo'), findsOneWidget, reason: 'list is open');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();

    expect(find.byType(TextField), findsNothing);
    expect(find.text('main'), findsOneWidget);
    expect(find.text('feature/foo'), findsNothing);
    expect(calls, 0);
  });

  testWidgets('reopening after an Esc starts from the value, not the '
      'abandoned query', (tester) async {
    await _pump(tester, options: _options, value: 'main', onChanged: (_) {});
    await _open(tester);
    await tester.enterText(find.byType(TextField), 'feat');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();

    await _open(tester);

    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'main',
    );
  });

  testWidgets('a click elsewhere returns to the chip with the value '
      'unchanged', (tester) async {
    int calls = 0;
    await _pump(
      tester,
      options: _options,
      value: 'main',
      onChanged: (_) => calls++,
    );
    await _open(tester);
    await tester.enterText(find.byType(TextField), 'feat');
    await tester.pump();

    await tester.tapAt(tester.getCenter(find.byKey(const Key('elsewhere'))));
    await tester.pump();

    expect(find.byType(TextField), findsNothing);
    expect(find.text('main'), findsOneWidget);
    expect(calls, 0);
  });

  testWidgets('Enter on free text accepts it as a revision', (tester) async {
    String? selected = 'unset';
    await _pump(
      tester,
      options: _options,
      value: 'main',
      onChanged: (v) => selected = v,
    );
    await _open(tester);
    await tester.enterText(find.byType(TextField), 'HEAD~3');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    expect(selected, 'HEAD~3');
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('a list row hovers with the menu accent', (tester) async {
    await _pump(tester, options: _options, value: 'main', onChanged: (_) {});
    await _open(tester);
    await tester.enterText(find.byType(TextField), 'v1');
    await tester.pump();

    final TestGesture mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.text('v1.0.0').last));
    await tester.pump();

    final BuildContext context = tester.element(find.text('v1.0.0').last);
    final Iterable<Color?> fills = tester
        .widgetList<Container>(
          find.ancestor(
            of: find.text('v1.0.0').last,
            matching: find.byType(Container),
          ),
        )
        .map((Container c) => (c.decoration as BoxDecoration?)?.color);
    expect(fills, contains(context.gbmColors.accent));
  });

  // The reported defect: pressing Swap on the Compare toolbar exchanged the
  // two refs and re-fetched, but both fields went on showing what they
  // showed before. `Autocomplete.initialValue` is read once, when its State
  // is built, so a later `value` never reaches the controller.
  //
  // The test above cannot see this and never could -- it seeds the value and
  // then pumps, so the only build it exercises is the first one, which is
  // the build a mount-time read gets right. Only changing `value` while the
  // widget is already on screen tells the two apart.
  testWidgets('a new value replaces the field text', (tester) async {
    await _pump(tester, options: _options, value: 'main', onChanged: (_) {});
    await _pump(
      tester,
      options: _options,
      value: 'feature/foo',
      onChanged: (_) {},
    );
    await tester.pump();

    expect(find.text('feature/foo'), findsOneWidget);
    expect(find.text('main'), findsNothing);
  });

  // Swap's other direction. `value: null` is Working Copy, and the label it
  // falls back to is not the value -- so a picker that only copied
  // `value` verbatim would blank the field instead of naming the side.
  testWidgets('a new value of null shows the Working Copy label', (
    tester,
  ) async {
    await _pump(tester, options: _options, value: 'main', onChanged: (_) {});
    await _pump(tester, options: _options, value: null, onChanged: (_) {});
    await tester.pump();

    expect(find.text('Working Copy'), findsOneWidget);
    expect(find.text('main'), findsNothing);
  });

  testWidgets('shows "Working Copy" as field text when value is null', (
    tester,
  ) async {
    await _pump(tester, options: _options, value: null, onChanged: (_) {});
    expect(find.text('Working Copy'), findsOneWidget);
  });

  testWidgets('typing filters the option list by substring', (tester) async {
    await _pump(tester, options: _options, value: 'main', onChanged: (_) {});
    await _open(tester);
    await tester.enterText(find.byType(TextField), 'feat');
    await tester.pumpAndSettle();

    expect(find.text('feature/foo'), findsOneWidget);
    expect(find.text('v1.0.0'), findsNothing);
  });

  testWidgets('selecting an option calls onChanged with its value', (
    tester,
  ) async {
    String? selected = 'unset';
    await _pump(
      tester,
      options: _options,
      value: 'main',
      onChanged: (v) => selected = v,
    );
    await _open(tester);
    await tester.enterText(find.byType(TextField), 'v1.0.0');
    await tester.pumpAndSettle();
    await tester.tap(find.text('v1.0.0').last);
    await tester.pumpAndSettle();

    expect(selected, 'v1.0.0');
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('selecting Working Copy calls onChanged with null', (
    tester,
  ) async {
    String? selected = 'unset';
    await _pump(
      tester,
      options: _options,
      value: 'main',
      onChanged: (v) => selected = v,
    );
    await _open(tester);
    await tester.enterText(find.byType(TextField), 'Working');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Working Copy').last);
    await tester.pumpAndSettle();

    expect(selected, isNull);
  });

  // RawAutocomplete highlights the first match from the start, and its
  // onFieldSubmitted picks whatever is highlighted -- so `fe` became
  // `feature/foo`. User ruling 「移過高亮才選項（建議）」: Enter picks an
  // option only once the highlight has been moved, or the text is an
  // option's label exactly.
  group('Enter', () {
    Future<List<String?>> submit(
      WidgetTester tester,
      Future<void> Function() act,
    ) async {
      final List<String?> chosen = <String?>[];
      await _pump(
        tester,
        options: _options,
        value: 'main',
        onChanged: chosen.add,
      );
      await _open(tester);
      await act();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      return chosen;
    }

    Future<void> type(WidgetTester tester, String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump();
    }

    testWidgets('text that only partly matches an option is a revision', (
      tester,
    ) async {
      final List<String?> chosen = await submit(
        tester,
        () => type(tester, 'fe'),
      );

      expect(chosen, <String?>['fe']);
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('a moved highlight picks the highlighted option', (
      tester,
    ) async {
      // `o` matches feature/foo and Working Copy; one ↓ highlights the second.
      final List<String?> chosen = await submit(tester, () async {
        await type(tester, 'o');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      });

      expect(chosen, <String?>[null]);
    });

    testWidgets('typing after moving the highlight makes it a revision '
        'again', (tester) async {
      final List<String?> chosen = await submit(tester, () async {
        await type(tester, 'f');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await type(tester, 'fe');
      });

      expect(chosen, <String?>['fe']);
    });

    testWidgets('an option label typed exactly picks that option', (
      tester,
    ) async {
      final List<String?> chosen = await submit(
        tester,
        () => type(tester, 'stash@{0}: WIP'),
      );

      expect(chosen, <String?>['stash@{0}']);
    });

    testWidgets('a label differing only in case is a revision', (tester) async {
      final List<String?> chosen = await submit(
        tester,
        () => type(tester, 'Main'),
      );

      expect(chosen, <String?>['Main']);
    });

    testWidgets('a hovered row is not a moved highlight', (tester) async {
      final List<String?> chosen = await submit(tester, () async {
        await type(tester, 'fe');
        final TestGesture mouse = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(tester.getCenter(find.text('feature/foo').last));
        await tester.pump();
      });

      expect(chosen, <String?>['fe']);
    });

    testWidgets('empty text changes nothing and returns to the chip '
        '(ruling 「不變，回到 chip（建議）」)', (tester) async {
      final List<String?> chosen = await submit(tester, () => type(tester, ''));

      expect(chosen, isEmpty);
      expect(find.byType(TextField), findsNothing);
      expect(find.text('main'), findsOneWidget);
    });
  });
}
