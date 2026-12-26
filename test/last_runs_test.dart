import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/data/mock/mock_run_repository.dart';
import 'package:soliton/data/providers.dart';
import 'package:soliton/data/services/last_runs.dart';
import 'package:soliton/data/services/saved_servers.dart';
import 'package:soliton/data/services/server_connection.dart';
import 'package:soliton/features/runs_list/widgets/run_card.dart';
import 'package:soliton/models/run.dart';

import 'test_app.dart';

// The runs list the app last had, shown from its start until the server
// answers.

/// A server that answers when told to.
class _SlowServer extends MockRunRepository {
  _SlowServer() : super(latency: Duration.zero);

  final answer = Completer<void>();

  @override
  Future<List<Run>> fetchRuns() async {
    await answer.future;
    return super.fetchRuns();
  }
}

const _server = SavedServer(id: 's1', name: 'Lab', address: 'http://lab:8000');
const _list = ServerList(servers: [_server], currentId: 's1', tokens: {'s1': 't'});

class _FixedServers extends Servers {
  _FixedServers(this.list);

  final ServerList list;

  @override
  ServerList build() => list;
}

Future<String> _kept({String? of, String name = 'yesterday'}) async {
  final file = MemoryLastRunsFile();
  final runs = await MockRunRepository(latency: Duration.zero).fetchRuns();
  LastRunsStore(file, now: () => DateTime.now().subtract(const Duration(hours: 3))).save(
    of ?? LastRunsStore.keyOf(_list)!,
    [
      for (final (i, run) in runs.indexed)
        Run.fromJson({...run.toJson(), 'id': 'old-$i', 'name': '$name $i'}),
    ],
  );
  await Future<void>.delayed(Duration.zero);
  return file.text!;
}

Widget _app(_SlowServer server, LastRunsFile file, {ServerList? list}) => buildApp(
  overrides: [
    runRepositoryProvider.overrideWithValue(server),
    serversProvider.overrideWith(() => _FixedServers(list ?? _list)),
    lastRunsFileProvider.overrideWithValue(file),
  ],
);

void main() {
  testWidgets('the last list shows until the server answers, then the new one', (tester) async {
    final server = _SlowServer();
    final file = MemoryLastRunsFile(await tester.runAsync(_kept));
    await tester.pumpWidget(_app(server, file));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('yesterday 0'), findsOneWidget);
    expect(find.text('Updating the list, last seen 3h ago…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.drag(find.byType(RunCard).first, const Offset(0, -200));
    await tester.pump(const Duration(seconds: 1));
    final scrolled = tester.state<ScrollableState>(visibleList()).position.pixels;
    expect(scrolled, greaterThan(0));

    server.answer.complete();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('yesterday'), findsNothing);
    expect(find.textContaining('Updating the list'), findsNothing);
    expect(find.byType(RunCard), findsWidgets);
    expect(tester.state<ScrollableState>(visibleList()).position.pixels, scrolled);

    final saved = jsonDecode(file.text!) as Map<String, Object?>;
    expect(((saved['runs']! as List).first as Map)['id'], isNot(startsWith('old')));
  });

  testWidgets('another server\'s list, or an unreadable one, is not shown', (tester) async {
    for (final text in [
      await tester.runAsync(() => _kept(of: 'one: s2 http://other')),
      '{"of": ',
    ]) {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(_app(_SlowServer(), MemoryLastRunsFile(text)));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(RunCard), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    }
  });

  testWidgets('without a server the list is deleted', (tester) async {
    final file = MemoryLastRunsFile(await tester.runAsync(_kept));
    await tester.pumpWidget(_app(_SlowServer(), file, list: const ServerList(servers: [_server])));
    await tester.pump(const Duration(milliseconds: 100));
    expect(file.text, isNull);
    expect(find.textContaining('yesterday'), findsNothing);
  });

  test('live updates don\'t write the file each time; another server does', () async {
    var now = DateTime(2026);
    final file = MemoryLastRunsFile();
    final store = LastRunsStore(file, now: () => now);
    final runs = await MockRunRepository(latency: Duration.zero).fetchRuns();
    store.save('a', runs);
    await Future<void>.delayed(Duration.zero);
    now = now.add(const Duration(seconds: 5));
    store.save('a', const []);
    await Future<void>.delayed(Duration.zero);
    expect((await store.read('a'))!.runs, runs);
    store.save('b', const []);
    await Future<void>.delayed(Duration.zero);
    expect(await store.read('a'), isNull);
    expect((await store.read('b'))!.runs, isEmpty);
  });

  test('the file is replaced whole, and deleted', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final folder = Directory.systemTemp.createTempSync('last_runs');
    addTearDown(() => folder.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => '${folder.path}/cache',
    );
    expect(await lastRunsFile.read(), isNull);
    await lastRunsFile.write(null);
    await lastRunsFile.write('one, long');
    await lastRunsFile.write('two');
    expect(await lastRunsFile.read(), 'two');
    expect(Directory('${folder.path}/cache').listSync(), hasLength(1));
    await lastRunsFile.write(null);
    expect(await lastRunsFile.read(), isNull);
  });

  test('the token is never in what the file is of', () {
    expect(LastRunsStore.keyOf(_list), 'one: s1 http://lab:8000');
    expect(ServerConnection.parse(_server.address, 'secret'), isNotNull);
    expect(LastRunsStore.keyOf(const ServerList(servers: [_server])), isNull);
  });
}
