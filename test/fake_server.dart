import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:soliton/data/mock/mock_run_repository.dart';
import 'package:soliton/data/run_repository.dart';
import 'package:soliton/data/services/api_client.dart';
import 'package:soliton/data/services/live_updates.dart';
import 'package:soliton/data/services/server_connection.dart';
import 'package:soliton/models/logged_image.dart';
import 'package:soliton/models/run.dart';

/// A stand-in for the Soliton server, answering like the real one (see
/// server/README.md) with demo data. Serves [runIds] only, so tests can
/// tell its runs from the app's own demo data.
class FakeServer {
  FakeServer({this.token = 'secret', this.runIds = const {'resnet50-cifar', 'unet-seg'}});

  /// The main token; rotating it (POST /token/rotate) changes it.
  String token;
  final Set<String> runIds;

  /// Simulates a network failure for every request.
  var down = false;

  /// Whether it has a job token (Settings → Advanced security); null: a
  /// server too old to have them.
  bool? jobToken = false;
  var jobTokensMade = 0;
  var tokensRotated = 0;
  var requests = 0;

  /// The query of each request for the runs list.
  final listed = <Map<String, String>>[];

  /// The bodies of the edits (PATCH requests) it received.
  final edits = <Map<String, Object?>>[];

  /// Runs thinned out (`POST runs/<id>/thin`, `POST storage/thin`), and how
  /// often it was compacted (`POST storage/compact`).
  final thinned = <String>{};
  var compacted = 0;

  /// The database engine it reports; a backup (`GET storage/backup`) is
  /// [backup], or refused with [backupRefusal] (409).
  var engine = 'sqlite';

  /// The database's size and the space a compact would give back that it
  /// reports (null: a PostgreSQL server too old to estimate it).
  var databaseBytes = 9000000;
  int? free = 2500000;

  /// Answers a compact with this status instead (e.g. 503: Heroku cutting
  /// off a request after 30 s while the rewrite carries on).
  int? compactStatus;
  final backup = utf8.encode('SQLite format 3\u0000 every run');
  String? backupRefusal;
  var backups = 0;

  /// The paths it was asked to delete (DELETE requests), e.g. `runs/x`.
  final deletes = <String>[];

  /// The run ids of each bulk delete (`POST storage/delete`); false: a
  /// server from before it (404). Runs in [keptOnDelete] are skipped, as
  /// the server skips a run that is live again by then.
  final bulkDeletes = <List<String>>[];
  var hasBulkDelete = true;
  final keptOnDelete = <String>{};
  final _deleted = <String>{};

  /// Its board's cards, by id, as the server sends them; false: a server
  /// from before the board (404).
  final board = <String, Map<String, Object?>>{};
  var hasBoard = true;
  var boardWrites = 0;

  final _data = MockRunRepository(latency: Duration.zero);

  /// For `apiClientFactoryProvider.overrideWithValue(server.clientFor)`.
  /// (No stall limit: [Stream.timeout] never finishes under the widget
  /// tests' fake clock; the limit is tested in real time in storage_test.)
  ApiClient clientFor(ServerConnection connection) =>
      ApiClient(connection, httpClient: MockClient(_handle), stallLimit: null);

  Future<http.Response> _handle(http.Request request) async {
    requests++;
    if (down) throw http.ClientException('connection refused', request.url);
    if (request.headers['Authorization'] != 'Bearer $token') {
      return _json({'detail': 'Missing or wrong token'}, status: 401);
    }
    final path = request.url.pathSegments;
    if (path.length < 2 || path[0] != 'api') return _json({'detail': 'Not Found'}, status: 404);
    try {
      if (path.length >= 2 && path[1] == 'board') {
        if (!hasBoard) return _json({'detail': 'Not Found'}, status: 404);
        switch ((request.method, path.sublist(2))) {
          case ('GET', []):
            return _json([for (final card in board.values) card]);
          case ('PUT', [final id]):
            final body = jsonDecode(request.body) as Map<String, Object?>;
            // A second later on every write, so each one is a new version.
            final now = DateTime.utc(2026, 11, 14, 12).add(Duration(seconds: ++boardWrites));
            board[id] = {
              ...body,
              'id': id,
              'createdAt': board[id]?['createdAt'] ?? now.toIso8601String(),
              'updatedAt': now.toIso8601String(),
            };
            return _json(board[id]!);
          case ('DELETE', [final id]):
            board.remove(id);
            return http.Response('', 204);
        }
      }
      if (request.method == 'PATCH' && path.length == 3 && path[1] == 'runs') {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        edits.add(body);
        final run = await _run(path[2]);
        return _json(
          (await _data.updateNotes(
            run.id,
            tags: (body['tags'] as List?)?.cast<String>(),
            notes: body['notes'] as String?,
          )).toJson(),
        );
      }
      if (request.method == 'POST') {
        switch (path.sublist(1)) {
          case ['runs', final id, 'thin']:
            final run = await _run(id);
            final freed = thinned.add(run.id) ? 4200000 : 0;
            return _json({'run': run.toJson(), 'freed': freed});
          case ['storage', 'thin']:
            final days = double.parse(request.url.queryParameters['olderThanDays']!);
            final now = DateTime.now();
            var count = 0;
            for (final run in await _data.fetchRuns()) {
              if (runIds.contains(run.id) &&
                  run.endedAt != null &&
                  now.difference(run.endedAt!).inHours > days * 24 &&
                  thinned.add(run.id)) {
                count++;
              }
            }
            return _json({'thinned': count, 'freed': count * 4200000});
          case ['storage', 'delete'] when hasBulkDelete:
            final ids = [
              for (final id in (jsonDecode(request.body) as Map)['runIds'] as List) id as String,
            ];
            bulkDeletes.add(ids);
            var (deleted, freed) = (0, 0);
            for (final run in await _data.fetchRuns()) {
              if (ids.contains(run.id) &&
                  runIds.contains(run.id) &&
                  run.endedAt != null &&
                  !keptOnDelete.contains(run.id) &&
                  _deleted.add(run.id)) {
                deleted++;
                freed += thinned.contains(run.id) ? 300000 : 4500000;
              }
            }
            return _json({'deleted': deleted, 'freed': freed, 'skipped': ids.length - deleted});
          case ['storage', 'compact']:
            compacted++;
            if (compactStatus case final status?) {
              return _json({'detail': 'cut off'}, status: status);
            }
            return _json({
              'before': {'engine': 'sqlite', 'bytes': 9000000, 'free': 2500000},
              'after': {'engine': 'sqlite', 'bytes': 6500000, 'free': 0},
            });
        }
      }
      if (path.sublist(1) case ['token', 'rotate'] when request.method == 'POST') {
        token = 'rotated-${++tokensRotated}';
        final body = request.body.isEmpty ? null : jsonDecode(request.body);
        final revoke = body is Map && body['revokeOthers'] == true;
        final hadJobToken = jobToken ?? false;
        if (revoke && jobToken != null) jobToken = false;
        return _json({
          'token': token,
          'revoked': {'agentTokens': 0, 'jobToken': revoke && hadJobToken},
        });
      }
      if (path.sublist(1) case ['job-token'] when jobToken != null) {
        if (request.method == 'POST') {
          jobToken = true;
          return _json({'token': 'job-token-${++jobTokensMade}'});
        }
        if (request.method == 'DELETE') {
          jobToken = false;
          return http.Response('', 204);
        }
      }
      if (request.method == 'DELETE' && path.length == 3) {
        deletes.add('${path[1]}/${path[2]}');
        if (path[1] == 'runs') await _run(path[2]);
        if (!_deleted.add(path[2])) throw RunNotFoundException(path[2]);
        return http.Response('', 204);
      }
      return switch (path.sublist(1)) {
        ['session'] => _json({'ok': true, 'version': '0.1.0', 'jobToken': ?jobToken}),
        ['storage', 'backup'] when backupRefusal != null => _json({
          'detail': backupRefusal,
        }, status: 409),
        ['storage', 'backup'] => () {
          backups++;
          return http.Response.bytes(
            backup,
            200,
            headers: {'content-type': 'application/vnd.sqlite3'},
          );
        }(),
        ['storage'] => _json({
          'database': {
            'engine': engine,
            'bytes': databaseBytes,
            'free': compacted > 0 && free != null ? 0 : free,
          },
          'thinPoints': 1000,
          'runs': [
            for (final run in await _data.fetchRuns())
              if (runIds.contains(run.id) && !_deleted.contains(run.id))
                {
                  'runId': run.id,
                  'name': run.name,
                  'project': run.project,
                  'status': run.status.name,
                  'startedAt': run.startedAt.toIso8601String(),
                  'endedAt': run.endedAt?.toIso8601String(),
                  'bytes': thinned.contains(run.id) ? 300000 : 4500000,
                  'points': thinned.contains(run.id) ? 1000 : 45000,
                  'layerPoints': 0,
                  'snapshots': thinned.contains(run.id) ? 1 : 12,
                  'thinnedAt': thinned.contains(run.id) ? '2026-11-15T03:00:00Z' : null,
                  'simulation': run.simulation != null,
                  'thinnable': run.endedAt != null && !thinned.contains(run.id),
                },
          ],
        }),
        ['runs'] => await () async {
          listed.add(request.url.queryParameters);
          return _json([
            for (final run in await _data.fetchRuns())
              if (runIds.contains(run.id) && !_deleted.contains(run.id)) run.toJson(),
          ]);
        }(),
        ['runs', final id] => _json((await _run(id)).toJson()),
        ['runs', final id, 'metrics'] => _json([
          for (final series in (await _data.fetchMetrics((await _run(id)).id)).values)
            series.toJson(),
        ]),
        ['runs', final id, 'layers'] => _json([
          for (final layer in await _data.fetchLayerStats((await _run(id)).id)) layer.toJson(),
        ]),
        ['runs', final id, 'grad-norms'] => _json([
          for (final layer in await _data.fetchLayerGradNorms((await _run(id)).id)) layer.toJson(),
        ]),
        ['runs', final id, 'fields'] => _json([
          for (final field in await _data.fetchFields((await _run(id)).id)) field.toJson(),
        ]),
        ['runs', final id, 'fields', 'snapshot'] => _json(
          (await _data.fetchFieldSnapshot(
            (await _run(id)).id,
            request.url.queryParameters['name']!,
            int.parse(request.url.queryParameters['step']!),
          )).toJson(),
        ),
        ['runs', final id, 'evals'] => _json([
          for (final series in await _data.fetchEvals((await _run(id)).id))
            {
              'name': series.name,
              'steps': [for (final s in series.steps) s.toJson()],
            },
        ]),
        ['runs', final id, 'curves'] => _json([
          for (final series in await _data.fetchCurves((await _run(id)).id))
            {
              'name': series.name,
              'steps': [for (final s in series.steps) s.toJson()],
            },
        ]),
        ['runs', final id, 'images'] => _json([
          for (final series in await _data.fetchImages((await _run(id)).id)) series.toJson(),
        ]),
        ['runs', final id, 'images', 'snapshot'] => _image(
          await _data.fetchImage(
            (await _run(id)).id,
            request.url.queryParameters['name']!,
            int.parse(request.url.queryParameters['step']!),
          ),
        ),
        ['runs', final id, 'output'] => _json(
          (await _data.fetchOutput((await _run(id)).id)).toJson(),
        ),
        ['metrics', 'latest'] => _json({
          for (final run in (await _data.fetchLatestMetrics(
            request.url.queryParameters['names']!.split(','),
          )).entries)
            if (runIds.contains(run.key))
              run.key: {for (final m in run.value.entries) m.key: m.value.toJson()},
        }),
        _ => _json({'detail': 'Not Found'}, status: 404),
      };
    } on ImageNotFoundException catch (error) {
      return _json({'detail': "No image '${error.name} at step ${error.step}'"}, status: 404);
    } on FieldNotFoundException catch (error) {
      return _json({'detail': "No field '${error.name} at step ${error.step}'"}, status: 404);
    } on RunNotFoundException catch (error) {
      return _json({'detail': "No run with id '${error.runId}'"}, status: 404);
    }
  }

  Future<Run> _run(String id) async {
    if (!runIds.contains(id) || _deleted.contains(id)) throw RunNotFoundException(id);
    return _data.fetchRun(id);
  }

  static http.Response _image(LoggedImage image) => _json({
    'name': image.name,
    'step': image.step,
    'format': image.format,
    'width': image.width,
    'height': image.height,
    'caption': image.caption,
    'data': base64Encode(image.bytes),
  });

  static http.Response _json(Object body, {int status = 200}) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}

/// A live-updates socket the test drives by hand.
class FakeLiveSocket implements LiveSocket {
  FakeLiveSocket(this.uri);

  final Uri uri;
  final sent = <String>[];
  var closed = false;
  final _incoming = StreamController<String>();

  @override
  Stream<String> get messages => _incoming.stream;

  @override
  void send(String message) => sent.add(message);

  @override
  void close() => closed = true;

  /// A message from the server.
  void push(Map<String, Object?> message) => _incoming.add(jsonEncode(message));

  /// The connection drops.
  Future<void> drop() => _incoming.close();
}

/// Records every socket the app opens, for `liveSocketConnectorProvider`.
class FakeLiveSockets {
  final opened = <FakeLiveSocket>[];

  Future<LiveSocket> connect(Uri uri) async {
    final socket = FakeLiveSocket(uri);
    opened.add(socket);
    return socket;
  }
}
