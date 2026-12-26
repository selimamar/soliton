import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'last_runs.dart';

const LastRunsFile lastRunsFile = _CacheFile();

class _CacheFile implements LastRunsFile {
  const _CacheFile();

  static Future<File> get _file async =>
      File('${(await getApplicationCacheDirectory()).path}/last_runs.json');

  @override
  Future<String?> read() async {
    final file = await _file;
    return await file.exists() ? file.readAsString() : null;
  }

  /// Written beside it, then renamed: never half a list.
  @override
  Future<void> write(String? text) async {
    final file = await _file;
    if (text == null) {
      if (await file.exists()) await file.delete();
      return;
    }
    await file.parent.create(recursive: true);
    final copy = File('${file.path}.new');
    await copy.writeAsString(text, flush: true);
    await copy.rename(file.path);
  }
}
