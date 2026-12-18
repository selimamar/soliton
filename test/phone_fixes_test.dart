import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/data/board_providers.dart';
import 'package:soliton/data/services/server_connection.dart';
import 'package:soliton/features/overview/run_calendar.dart';
import 'package:soliton/shared/widgets/spaced_list_view.dart';

import 'test_app.dart';

/// Fixes for things that only went wrong on phones, tablets and the Mac:
/// keyboards over dialogs, the home indicator, wide side panels.
void main() {
  test('only addresses on your own network count as local', () {
    for (final host in [
      'localhost', '127.0.0.1', '10.0.0.5', '172.16.4.2', '172.31.255.1', '192.168.1.20',
      '169.254.3.3', '100.101.102.103', 'mac-mini', 'lab.local', 'box.lan', '[::1]', //
      'fd12:3456::1', 'fe80::1',
    ]) {
      expect(ServerConnection.isLocalHost(host), isTrue, reason: host);
    }
    for (final host in [
      'runs.example.com', '8.8.8.8', '172.32.0.1', '192.169.0.1', '100.128.0.1', //
      '2001:db8::1', '',
    ]) {
      expect(ServerConnection.isLocalHost(host), isFalse, reason: host);
    }
  });

  test('lists keep their last item clear of the home indicator and notches', () {
    final padding = centeredPadding(
      390,
      const EdgeInsets.all(16),
      safeArea: const EdgeInsets.fromLTRB(0, 47, 0, 34),
    ).resolve(TextDirection.ltr);
    expect(padding.bottom, 16 + 34);
    expect(padding.left, 16);
    final landscape = centeredPadding(
      844,
      const EdgeInsets.all(16),
      safeArea: const EdgeInsets.fromLTRB(47, 0, 47, 21),
    ).resolve(TextDirection.ltr);
    expect(landscape.left, 16 + 62, reason: 'centring already clears the notch');
  });

  for (final (size, keyboard) in [(const Size(360, 640), 290.0), (const Size(740, 360), 200.0)]) {
    testWidgets('tag and note dialogs scroll with the keyboard up ($size)', (tester) async {
      tester.view.physicalSize = size * 3;
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await openApp(tester);
      routerOf(tester).go('/runs/resnet50-cifar?tab=overview');
      await tester.pumpAndSettle();
      for (final label in ['Add tag', 'Add a note', 'Edit note']) {
        final button = find.text(label);
        if (button.evaluate().isEmpty) continue; // A run has "Add" or "Edit".
        await tester.ensureVisible(button.first);
        await tester.pumpAndSettle();
        await tester.tap(button.first);
        await tester.pumpAndSettle();
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard * 3);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: label);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Cancel').last);
        await tester.pumpAndSettle();
      }
    });
  }

  testWidgets('a card edited in the side panel is saved when the panel closes', (tester) async {
    tester.view
      ..physicalSize = const Size(1400, 1600)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await openApp(tester, '/board');
    routerOf(tester).go('/board');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sweep Fourier modes and width'));
    await tester.pumpAndSettle();
    final notes = find.widgetWithText(TextField, 'What to try, what you saw, what to do next');
    await tester.enterText(notes.first, 'typed then closed');
    await tester.pump();
    await tester.tap(find.byTooltip('Close').first);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    final saved = containerOf(tester).read(boardProvider).value!.byKey('demo-sweep')!.card;
    expect(saved.notes, 'typed then closed');
  });

  testWidgets('the year heatmap stays where it was scrolled after a tap', (tester) async {
    tester.view
      ..physicalSize = const Size(360, 720)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RunCalendar(runs: const [], now: DateTime(2026, 12, 9, 12), onOpen: (_) {}),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Year'));
    await tester.pumpAndSettle();
    final scroller = find.descendant(
      of: find.byType(YearHeatmap),
      matching: find.byType(Scrollable),
    );
    ScrollPosition position() => tester.state<ScrollableState>(scroller.first).position;
    expect(position().pixels, greaterThan(0), reason: 'opens on today, in December');
    position().jumpTo(0);
    await tester.pumpAndSettle();
    final box = tester.getRect(find.byType(YearHeatmap));
    await tester.tapAt(Offset(box.left + 60, box.top + 40));
    await tester.pumpAndSettle();
    expect(position().pixels, 0, reason: 'January stays in view');
  });
}
