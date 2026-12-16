import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/data/mock/mock_runs.dart';
import 'package:soliton/data/providers.dart';
import 'package:soliton/data/services/api_client.dart';
import 'package:soliton/data/services/backup_saver.dart';
import 'package:soliton/data/services/server_connection.dart';
import 'package:soliton/data/services/settings_store.dart';
import 'package:soliton/data/services/token_store.dart';
import 'package:soliton/features/run_detail/tabs/overview_tab.dart';
import 'package:soliton/features/settings/storage_screen.dart';
import 'package:soliton/models/run.dart';
import 'package:soliton/models/storage_report.dart';

import 'fake_server.dart';
import 'test_app.dart';

/// Keeps what it is given in memory instead of Downloads or a share sheet.
class FakeSaver extends BackupSaver {
  final saved = <String, List<int>>{};
  final types = <String, String>{};

  @override
  String get destination => 'it goes to your Downloads folder';

  @override
  Future<String?> save(
    String fileName,
    Stream<List<int>> bytes, {
    Rect? origin,
    String mimeType = backupMimeType,
    String what = 'Backup',
  }) async {
    types[fileName] = mimeType;
    saved[fileName] = [await for (final chunk in bytes) ...chunk];
    return 'Saved to Downloads as $fileName.';
  }
}

void main() {
  late FakeServer server;
  late FakeSaver saver;

  setUp(() {
    server = FakeServer();
    saver = FakeSaver();
  });

  Future<void> openStorage(WidgetTester tester) async {
    await tester.pumpWidget(
      buildApp(
        store: MemorySettingsStore({'serverAddress': 'https://runs.example.com'}),
        tokens: MemoryTokenStore('secret'),
        overrides: [
          apiClientFactoryProvider.overrideWithValue(server.clientFor),
          backupSaverProvider.overrideWithValue(saver),
        ],
      ),
    );
    await tester.pumpAndSettle();
    routerOf(tester).go('/settings');
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Storage'), 300, scrollable: visibleList());
    await tester.tap(find.text('Storage'));
    await tester.pumpAndSettle();
  }

  testWidgets('Settings shows how much space each run takes', (tester) async {
    await openStorage(tester);
    expect(find.byType(StorageScreen), findsOneWidget);
    expect(find.text('9 MB'), findsOneWidget, reason: 'the database');
    expect(find.textContaining('2.5 MB can be given back'), findsOneWidget);
    expect(find.text('resnet50-cifar'), findsOneWidget);
    expect(find.text('unet-seg'), findsOneWidget);
    expect(find.text('4.5 MB'), findsNWidgets(2));
  });

  testWidgets('an ended run is thinned after asking; a live one can\'t be', (tester) async {
    await openStorage(tester);
    expect(find.byTooltip('Thin out resnet50-cifar'), findsNothing, reason: 'still live');
    await tester.tap(find.byTooltip('Thin out unet-seg'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining("can't be undone"),
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Thin out'));
    await tester.pumpAndSettle();
    expect(server.thinned, {'unet-seg'});
    expect(find.textContaining('about 4.2 MB freed'), findsOneWidget);
    expect(find.textContaining('thinned'), findsWidgets);
    expect(find.byTooltip('Thin out unet-seg'), findsNothing, reason: 'nothing left to thin');
  });

  testWidgets('cancelling leaves the run as it was', (tester) async {
    await openStorage(tester);
    await tester.tap(find.byTooltip('Thin out unet-seg'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(server.thinned, isEmpty);
  });

  testWidgets('old runs are thinned in one go, showing how many first', (tester) async {
    await openStorage(tester);
    await tester.tap(find.text('Thin old runs…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('7 days'));
    await tester.pumpAndSettle();
    expect(find.text('No run that old has anything to thin.'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(server.thinned, isEmpty);
  });

  group('deleting old runs', () {
    // Ended, oldest first: vit-small, cylinder-wake-re200 (a simulation),
    // deeponet-darcy-jax, unet-seg, burgers-shock-fd (a simulation); and a
    // live and a queued run, which never go.
    setUp(() {
      server = FakeServer(
        runIds: const {
          'resnet50-cifar',
          'unet-seg',
          'vit-small',
          'deeponet-darcy-jax',
          'queued-52340117',
          'cylinder-wake-re200',
          'burgers-shock-fd',
        },
      );
    });

    final dialog = find.byType(AlertDialog);
    Finder inDialog(String text) =>
        find.descendant(of: dialog, matching: find.textContaining(text));

    Future<void> pickOldest(WidgetTester tester, int count) async {
      await openStorage(tester);
      await tester.tap(find.text('Delete old runs…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'How many'), '$count');
      await tester.pumpAndSettle();
    }

    testWidgets('the oldest go after naming them, and the lists refresh', (tester) async {
      await pickOldest(tester, 2);
      expect(inDialog('2 runs, taking 9 MB'), findsOneWidget);
      await tester.tap(find.text('Review 2…'));
      await tester.pumpAndSettle();
      expect(find.text('Delete 2 runs?'), findsOneWidget);
      expect(inDialog('from runs.example.com'), findsOneWidget);
      expect(inDialog("This can't be undone"), findsOneWidget);
      expect(inDialog('vit-small'), findsOneWidget);
      expect(inDialog('deeponet-darcy-jax'), findsOneWidget);
      expect(inDialog('unet-seg'), findsNothing);
      await tester.tap(find.text('Delete 2 runs'));
      await tester.pumpAndSettle();
      expect(server.bulkDeletes, [
        ['vit-small', 'deeponet-darcy-jax'],
      ], reason: 'one request, oldest first');
      expect(find.textContaining('2 runs deleted: about 9 MB freed'), findsOneWidget);
      expect(find.text('vit-small'), findsNothing, reason: 'the storage report refreshed');
      expect(find.text('unet-seg'), findsOneWidget);
      routerOf(tester).go('/');
      await tester.pumpAndSettle();
      expect(find.text('vit-small'), findsNothing, reason: 'so did the runs list');
      expect(find.text('deeponet-darcy-jax'), findsNothing);
    });

    testWidgets('live and queued runs never count; simulations only when asked', (tester) async {
      await pickOldest(tester, 99);
      expect(inDialog('3 runs, taking'), findsOneWidget, reason: 'the ended training runs');
      await tester.tap(find.text('Simulations too'));
      await tester.pumpAndSettle();
      expect(inDialog('5 runs, taking'), findsOneWidget);
      await tester.tap(find.text('Review 5…'));
      await tester.pumpAndSettle();
      expect(inDialog('(2 simulations)'), findsOneWidget);
      expect(inDialog('resnet50-cifar'), findsNothing);
      expect(inDialog('queued-52340117'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(server.bulkDeletes, isEmpty, reason: 'cancelled');
      expect(server.deletes, isEmpty);
    });

    testWidgets('by age, nothing ended long enough ago', (tester) async {
      await openStorage(tester);
      await tester.tap(find.text('Delete old runs…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Ended before'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('30 days'));
      await tester.pumpAndSettle();
      expect(inDialog('No ended run matches.'), findsOneWidget);
      final next = tester.widget<TextButton>(find.widgetWithText(TextButton, 'Next'));
      expect(next.onPressed, isNull);
    });

    testWidgets('a run the server keeps is counted as skipped', (tester) async {
      server.keptOnDelete.add('vit-small');
      await pickOldest(tester, 2);
      await tester.tap(find.text('Review 2…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete 2 runs'));
      await tester.pumpAndSettle();
      expect(find.textContaining('1 of 2 runs deleted (1 running again'), findsOneWidget);
      expect(find.text('vit-small'), findsOneWidget);
    });

    testWidgets('an older server deletes them one at a time', (tester) async {
      server.hasBulkDelete = false;
      await pickOldest(tester, 2);
      await tester.tap(find.text('Review 2…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete 2 runs'));
      await tester.pumpAndSettle();
      expect(server.deletes, ['runs/vit-small', 'runs/deeponet-darcy-jax']);
      expect(find.textContaining('2 runs deleted.'), findsOneWidget);
      expect(find.text('vit-small'), findsNothing);
    });
  });

  testWidgets('freed space is given back after asking', (tester) async {
    await openStorage(tester);
    await tester.tap(find.text('Give back 2.5 MB'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Give back'));
    await tester.pumpAndSettle();
    expect(server.compacted, 1);
    expect(find.text('Database 9 MB → 6.5 MB.'), findsOneWidget);
    expect(find.text('Give back 2.5 MB'), findsNothing);
  });

  testWidgets('a backup is downloaded after saying what it holds', (tester) async {
    await openStorage(tester);
    await tester.tap(find.text('Download a backup'));
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    expect(
      find.descendant(of: dialog, matching: find.textContaining('Keep it somewhere private')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.textContaining('your Downloads folder')),
      findsOneWidget,
    );
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(server.backups, 1);
    final (name, bytes) = (saver.saved.keys.single, saver.saved.values.single);
    expect(name, matches(RegExp(r'^soliton-runs\.example\.com-\d{4}-\d\d-\d\d-\d{6}\.db$')));
    expect(utf8.decode(bytes), startsWith('SQLite format 3'));
    expect(find.textContaining('Saved to Downloads as soliton-'), findsOneWidget);
    expect(find.text('Downloading a backup'), findsNothing, reason: 'the progress closes');
  });

  testWidgets('cancelling the question downloads nothing', (tester) async {
    await openStorage(tester);
    await tester.tap(find.text('Download a backup'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(server.backups, 0);
    expect(saver.saved, isEmpty);
  });

  testWidgets('a backup the server refuses says why and saves nothing', (tester) async {
    server.backupRefusal = 'Not enough free disk space on the server for a copy';
    await openStorage(tester);
    await tester.tap(find.text('Download a backup'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(find.text('Not enough free disk space on the server for a copy'), findsOneWidget);
    expect(saver.saved, isEmpty);
  });

  testWidgets('a PostgreSQL server points to pg_dump instead', (tester) async {
    server.engine = 'postgresql';
    await openStorage(tester);
    expect(find.text('Download a backup'), findsNothing);
    expect(find.textContaining('back it up with pg_dump'), findsOneWidget);
  });

  testWidgets('a PostgreSQL server gives back the space it holds on to', (tester) async {
    server
      ..engine = 'postgresql'
      ..databaseBytes = 1047000000
      ..free = 530000000;
    await openStorage(tester);
    expect(find.textContaining('about 530 MB can be given back'), findsOneWidget);
    await tester.tap(find.text('Give back 530 MB'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byType(AlertDialog), matching: find.textContaining('Heroku')),
      findsOneWidget,
    );
    await tester.tap(find.text('Give back'));
    await tester.pumpAndSettle();
    expect(server.compacted, 1);
    expect(find.text('Give back 530 MB'), findsNothing);
  });

  testWidgets('a rewrite that outlasts the connection says it carries on', (tester) async {
    server.compactStatus = 503;
    await openStorage(tester);
    await tester.tap(find.text('Give back 2.5 MB'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Give back'));
    await tester.pumpAndSettle();
    expect(find.textContaining('still rewriting the database'), findsOneWidget);
  });

  testWidgets('PostgreSQL slack, or an older server, offers no Give back', (tester) async {
    server
      ..engine = 'postgresql'
      ..databaseBytes = 516000000
      ..free = 22000000;
    await openStorage(tester);
    expect(find.textContaining('Give back'), findsNothing, reason: 'under a tenth: just slack');
    server.free = null;
    containerOf(tester).invalidate(storageProvider);
    await tester.pumpAndSettle();
    expect(find.textContaining('Give back'), findsNothing, reason: "can't tell");
    expect(find.textContaining('can be given back'), findsNothing);
  });

  testWidgets('a run opens from the list', (tester) async {
    await openStorage(tester);
    await tester.tap(find.text('unet-seg'));
    await tester.pumpAndSettle();
    expect(locationOf(tester), '/runs/unet-seg');
  });

  test('a backup download that stops sending gives up', () async {
    // Sends a little, then nothing, without ever finishing.
    final source = StreamController<List<int>>()..add([1, 2, 3]);
    addTearDown(source.close);
    final stalled = MockClient.streaming(
      (request, _) async => http.StreamedResponse(source.stream, 200),
    );
    final client = ApiClient(
      ServerConnection.parse('https://runs.example.com', 'secret')!,
      httpClient: stalled,
      stallLimit: const Duration(milliseconds: 50),
    );
    final download = await client.downloadBackup();
    await expectLater(download.bytes.toList(), throwsA(isA<TimeoutException>()));
  });

  test('a thinned run says what it kept', () {
    final sample = buildMockRuns(DateTime.utc(2026, 11, 14)).first.run;
    final run = Run.fromJson({
      ...sample.toJson(),
      'thinnedAt': '2026-11-15T03:00:00Z',
      'thinnedTo': 1000,
    });
    expect(thinnedNote(run), contains('each curve keeps 1,000 points'));
    expect(Run.fromJson(run.toJson()), run, reason: 'JSON round trip');
    expect(thinnedNote(sample), isNull);
  });

  test('the server says which runs have something to thin', () {
    final run = RunStorage.fromJson({
      'runId': 'a',
      'status': 'finished',
      'bytes': 10,
      'thinnable': true,
    });
    expect(run.thinnable, isTrue);
    expect(
      RunStorage.fromJson({'runId': 'b', 'status': 'finished'}).thinnable,
      isFalse,
      reason: 'not said: nothing to thin',
    );
  });
}
