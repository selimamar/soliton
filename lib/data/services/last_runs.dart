import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/run.dart';
import '../providers.dart';
import 'last_runs_file_io.dart' if (dart.library.js_interop) 'last_runs_file_web.dart' as platform;
import 'saved_servers.dart';

/// Where the last runs list is kept: one small file in the app's cache
/// folder (nowhere on the web). `main()` sets it; without, in memory.
abstract interface class LastRunsFile {
  Future<String?> read();

  /// Replaces what is there; null deletes it.
  Future<void> write(String? text);
}

class MemoryLastRunsFile implements LastRunsFile {
  MemoryLastRunsFile([this.text]);

  String? text;

  @override
  Future<String?> read() async => text;

  @override
  Future<void> write(String? text) async => this.text = text;
}

/// The file in the app's cache folder.
final LastRunsFile lastRunsFile = platform.lastRunsFile;

final lastRunsFileProvider = Provider<LastRunsFile>((ref) => MemoryLastRunsFile());

/// The runs list as it was when the app last had it, shown from its start
/// until the server answers.
typedef LastRuns = ({DateTime savedAt, List<Run> runs});

/// Keeps the runs list of the server shown for the app's next start. The
/// file goes when no server is shown.
class LastRunsStore {
  LastRunsStore(this._file, {this._now = DateTime.now});

  /// A live run changes the list every few seconds; that isn't worth a
  /// write each time.
  static const interval = Duration(minutes: 1);

  final LastRunsFile _file;
  final DateTime Function() _now;

  String? _savedFor;
  DateTime? _savedAt;
  Future<void> _writing = Future.value();

  /// What the list is of: the server shown (all of them, with "All
  /// servers"), or null without any.
  static String? keyOf(ServerList list) {
    final shown = [
      if (list.showsAll)
        for (final (server, _) in list.connections) '${server.id} ${server.address}'
      else if (list.connection != null)
        '${list.currentId} ${list.connection!.address}',
    ];
    return shown.isEmpty ? null : '${list.showsAll ? 'all' : 'one'}: ${shown.join(', ')}';
  }

  /// The list last saved for [key], if any (nor an unreadable one, such as
  /// another version's).
  Future<LastRuns?> read(String key) async {
    try {
      final text = await _file.read();
      if (text == null) return null;
      final json = jsonDecode(text) as Map<String, Object?>;
      if (json['of'] != key) return null;
      return (
        savedAt: DateTime.parse(json['savedAt']! as String),
        runs: [
          for (final run in (json['runs']! as List).cast<Map<String, Object?>>()) Run.fromJson(run),
        ],
      );
    } catch (error) {
      debugPrint("Couldn't read the last runs list ($error).");
      return null;
    }
  }

  void save(String key, List<Run> runs) {
    final now = _now();
    if (_savedFor == key && _savedAt != null && now.difference(_savedAt!) < interval) return;
    _savedFor = key;
    _savedAt = now;
    _write(
      () => jsonEncode({
        'of': key,
        'savedAt': now.toUtc().toIso8601String(),
        'runs': [for (final run in runs) run.toJson()],
      }),
    );
  }

  void clear() {
    _savedFor = _savedAt = null;
    _write(() => null);
  }

  /// One write after another. Failing only means a spinner at the next start.
  void _write(String? Function() text) {
    _writing = _writing.then((_) => _file.write(text())).catchError((Object error) {
      debugPrint("Couldn't keep the runs list ($error).");
    });
  }
}

final lastRunsStoreProvider = Provider<LastRunsStore>(
  (ref) => LastRunsStore(ref.watch(lastRunsFileProvider)),
);

/// What was kept for the server shown now; null if nothing was.
final lastRunsProvider = FutureProvider<LastRuns?>((ref) async {
  final key = LastRunsStore.keyOf(ref.watch(serversProvider));
  return key == null ? null : ref.watch(lastRunsStoreProvider).read(key);
});
