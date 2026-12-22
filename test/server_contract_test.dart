// Reads a real Soliton server through the app's own code, so the app and
// the server can't drift apart. Skipped unless a server is given:
//
//   SOLITON_TEST_SERVER=http://127.0.0.1:8000 SOLITON_TEST_TOKEN=... \
//     flutter test test/server_contract_test.dart
//
// The server needs at least one run (e.g. from `soliton demo`).
import 'dart:async';
import 'dart:io' show HttpOverrides, Platform;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:soliton/data/api_run_repository.dart';
import 'package:soliton/data/run_repository.dart';
import 'package:soliton/data/services/api_client.dart';
import 'package:soliton/data/services/live_updates.dart';
import 'package:soliton/data/services/server_connection.dart';
import 'package:soliton/data/services/settings_store.dart';
import 'package:soliton/data/services/token_store.dart';

void main() {
  final address = Platform.environment['SOLITON_TEST_SERVER'];
  final token = Platform.environment['SOLITON_TEST_TOKEN'];
  final skip = address == null || token == null
      ? 'set SOLITON_TEST_SERVER and SOLITON_TEST_TOKEN to test against a real server'
      : null;
  ServerConnection connection() => ServerConnection.parse(address!, token!)!;

  test('the app reads every run the server has', () async {
    final client = ApiClient(connection());
    addTearDown(client.close);
    await client.checkSession();
    final repository = ApiRunRepository(client);

    final runs = await repository.fetchRuns();
    expect(runs, isNotEmpty, reason: 'log a run first, e.g. with `soliton demo`');
    for (final summary in runs) {
      final run = await repository.fetchRun(summary.id);
      expect(run.id, summary.id);
      final metrics = await repository.fetchMetrics(run.id);
      final layers = await repository.fetchLayerStats(run.id);
      final gradNorms = await repository.fetchLayerGradNorms(run.id);
      printOnFailure(
        '${run.id}: ${run.status.name}, ${metrics.length} metrics, ${layers.length} layers',
      );
      for (final layer in layers) {
        expect(layer.activationHistogram.counts, isNotEmpty);
      }
      expect(gradNorms.length, lessThanOrEqualTo(layers.length));
    }
    await expectLater(
      repository.fetchRun('no-such-run-${DateTime.now().millisecondsSinceEpoch}'),
      throwsA(isA<RunNotFoundException>()),
    );
  }, skip: skip);

  test('tags and notes are saved, then put back as they were', () async {
    final client = ApiClient(connection());
    addTearDown(client.close);
    final repository = ApiRunRepository(client);
    final run = (await repository.fetchRuns()).first;
    addTearDown(() => repository.updateNotes(run.id, tags: run.tags, notes: run.notes));

    final saved = await repository.updateNotes(
      run.id,
      tags: [' contract-test ', ...run.tags],
      notes: 'Written by server_contract_test',
    );
    expect(saved.tags.first, 'contract-test', reason: 'trimmed by the server');
    expect(saved.notes, 'Written by server_contract_test');
    expect((await repository.fetchRun(run.id)).notes, saved.notes);
    final onlyNotes = await repository.updateNotes(run.id, notes: 'second');
    expect(onlyNotes.tags, saved.tags, reason: 'left out, so kept');
  }, skip: skip);

  test('a wrong token is rejected', () async {
    final client = ApiClient(ServerConnection.parse(address!, 'wrong-token')!);
    addTearDown(client.close);
    await expectLater(client.checkSession(), throwsA(isA<UnauthorizedException>()));
  }, skip: skip);

  test('live updates connect with the token', () async {
    // They listen for the app coming back on screen, which takes a binding;
    // a test binding also fakes every request, so that is undone.
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    final c = connection();
    final container = ProviderContainer(
      overrides: [
        settingsStoreProvider.overrideWithValue(MemorySettingsStore({'serverAddress': c.address})),
        savedTokenProvider.overrideWithValue(c.token),
      ],
    );
    addTearDown(container.dispose);
    final live = Completer<void>();
    container.listen(liveUpdatesProvider, (_, status) {
      if (status == LiveStatus.live && !live.isCompleted) live.complete();
    });
    await live.future.timeout(const Duration(seconds: 10));
  }, skip: skip);
}
