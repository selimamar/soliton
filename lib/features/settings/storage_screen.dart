import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/routes.dart';
import '../../data/combined_run_repository.dart';
import '../../data/providers.dart';
import '../../data/services/api_client.dart';
import '../../data/services/backup_saver.dart';
import '../../data/services/saved_servers.dart';
import '../../data/services/server_connection.dart';
import '../../models/run.dart';
import '../../models/storage_report.dart';
import '../../shared/clock.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/async_value_view.dart';
import '../../shared/widgets/section_card.dart';
import '../../shared/widgets/spaced_list_view.dart';

/// The servers the Storage screen covers: the one shown, or each saved one
/// in "All servers".
final storageServersProvider = Provider<List<(SavedServer, ServerConnection)>>((ref) {
  final list = ref.watch(serversProvider);
  if (list.showsAll) return list.connections;
  return switch ((list.current, list.connection)) {
    (final server?, final connection?) => [(server, connection)],
    _ => const [],
  };
});

/// What a server stores, by run (`GET /api/storage`).
final storageProvider = FutureProvider.autoDispose.family<StorageReport, String>((
  ref,
  serverId,
) async {
  final list = ref.watch(serversProvider);
  final server = list.servers.firstWhere((s) => s.id == serverId);
  final connection = list.connectionFor(server);
  if (connection == null) throw StateError('No token for ${server.name}');
  final client = ref.watch(apiClientFactoryProvider)(connection);
  try {
    return await client.storage();
  } finally {
    client.close();
  }
});

/// Settings → Storage: how much space each server's runs take, and thinning
/// out old ones (each curve keeps as many points as the charts show, each
/// field its latest snapshot) or deleting them to keep it in check.
class StorageScreen extends ConsumerWidget {
  const StorageScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final servers = ref.watch(storageServersProvider);
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Storage')),
      body: LayoutBuilder(
        builder: (context, constraints) => ListView(
          padding: centeredPadding(
            constraints.maxWidth,
            const EdgeInsets.all(16),
            safeArea: MediaQuery.paddingOf(context),
          ),
          children: [
            Text(
              'The server keeps everything a run logged. Thinning an ended run keeps as many '
              'points per curve as its charts show, and the latest snapshot of each field and '
              'picture: it '
              'looks the same here, but soliton.runs() no longer gets every point, and older '
              'snapshots are gone. Deleting old runs removes them and everything they logged. '
              'Neither can be undone.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            if (servers.isEmpty) const Text('Connect a server to see what it stores.'),
            for (final (server, _) in servers) ...[
              _ServerStorage(
                server: server,
                named: servers.length > 1,
                combinedIds: ref.watch(serversProvider).showsAll,
              ),
              const SizedBox(height: 16),
            ],
          ],
        ),
      ),
    );
  }
}

class _ServerStorage extends ConsumerStatefulWidget {
  const _ServerStorage({required this.server, required this.named, required this.combinedIds});

  final SavedServer server;

  /// Several servers on screen: say which this is.
  final bool named;

  /// In "All servers", run ids carry their server's.
  final bool combinedIds;

  @override
  ConsumerState<_ServerStorage> createState() => _ServerStorageState();
}

class _ServerStorageState extends ConsumerState<_ServerStorage> {
  static const shown = 8;
  var _busy = false;
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final report = ref.watch(storageProvider(widget.server.id));
    return AsyncValueView<StorageReport>(
      value: report,
      onRetry: () => ref.invalidate(storageProvider(widget.server.id)),
      data: (report) => _card(context, report),
    );
  }

  Widget _card(BuildContext context, StorageReport report) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final thinned = report.runs.where((r) => r.thinnedAt != null).length;
    final runs = _all ? report.runs : report.runs.take(shown).toList();
    return SectionCard(
      title: widget.named ? widget.server.name : 'Database',
      trailing: Text(
        report.bytes == null ? 'size unknown' : formatBytes(report.bytes!),
        style: theme.textTheme.titleSmall,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            [
              '${report.runs.length} ${report.runs.length == 1 ? 'run' : 'runs'}',
              if (thinned > 0) '$thinned thinned',
              if (report.canCompact)
                '${report.engine == 'sqlite' ? '' : 'about '}${formatBytes(report.free!)} can be '
                    'given back to the disk',
              if (report.engine != 'sqlite') 'PostgreSQL: back it up with pg_dump',
            ].join(' · '),
            style: muted,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.compress, size: 18),
                label: const Text('Thin old runs…'),
                onPressed: _busy ? null : () => _thinOlder(report),
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                label: const Text('Delete old runs…'),
                onPressed: _busy ? null : () => _deleteOld(report),
              ),
              if (report.canCompact)
                OutlinedButton.icon(
                  icon: const Icon(Icons.cleaning_services_outlined, size: 18),
                  label: Text('Give back ${formatBytes(report.free!)}'),
                  onPressed: _busy ? null : () => _compact(report),
                ),
              if (report.engine == 'sqlite')
                Builder(
                  builder: (buttonContext) => OutlinedButton.icon(
                    icon: const Icon(Icons.download_outlined, size: 18),
                    label: const Text('Download a backup'),
                    onPressed: _busy ? null : () => _backup(report, buttonContext),
                  ),
                ),
            ],
          ),
          if (report.runs.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text('Largest runs', style: theme.textTheme.titleSmall),
            for (final run in runs)
              _RunRow(
                run: run,
                share: report.runs.first.bytes == 0 ? 0 : run.bytes / report.runs.first.bytes,
                busy: _busy,
                onOpen: () => _open(run),
                onThin: () => _thinRun(run, report.thinPoints),
              ),
            if (report.runs.length > shown)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() => _all = !_all),
                  child: Text(_all ? 'Show fewer' : 'Show all ${report.runs.length} runs'),
                ),
              ),
          ],
        ],
      ),
    );
  }

  void _open(RunStorage run) {
    final id = widget.combinedIds
        ? CombinedRunRepository.combinedId(widget.server.id, run.runId)
        : run.runId;
    context.go(run.simulation ? AppRoutes.simulation(id) : AppRoutes.run(id));
  }

  Future<void> _thinRun(RunStorage run, int thinPoints) async {
    if (!await _confirm(
      title: 'Thin out ${run.name}?',
      message:
          'Each curve keeps ${formatInt(thinPoints)} points (as many as its charts show) and '
          'each field and picture its latest snapshot. It looks the same in the app, but soliton.runs() no '
          "longer gets every point it logged, and older snapshots are gone. This can't be undone.",
      action: 'Thin out',
    )) {
      return;
    }
    final freed = await _call((client) => client.thinRun(run.runId));
    if (freed != null) _say('${run.name} thinned: about ${formatBytes(freed)} freed.');
  }

  Future<void> _thinOlder(StorageReport report) async {
    final days = await showDialog<int>(
      context: context,
      builder: (_) => _ThinOlderDialog(report: report, now: ref.read(clockProvider)),
    );
    if (days == null) return;
    final result = await _call((client) => client.thinOlder(days));
    if (result case (final count, final freed)) {
      _say(
        count == 0
            ? 'Nothing to thin.'
            : '$count ${count == 1 ? 'run' : 'runs'} thinned: about ${formatBytes(freed)} freed.',
      );
    }
  }

  /// Deletes the runs picked in [_DeleteOldDialog] after naming them, in
  /// one request to this server (older servers: one run at a time).
  Future<void> _deleteOld(StorageReport report) async {
    final now = ref.read(clockProvider);
    final picked = await showDialog<List<RunStorage>>(
      context: context,
      builder: (_) => _DeleteOldDialog(report: report, now: now),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    final count = '${picked.length} ${picked.length == 1 ? 'run' : 'runs'}';
    final confirmed =
        await showDialog<bool>(
          context: context,
          builder: (_) =>
              _DeleteOldConfirmation(runs: picked, server: widget.server.name, now: now),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    // Kept to refresh with even if the screen is left meanwhile.
    final container = ProviderScope.containerOf(context, listen: false);
    final result = await _call((client) => client.deleteRuns([for (final r in picked) r.runId]));
    // The run lists, the overview and the datasets (who used them) change.
    container
      ..invalidate(allRunsProvider)
      ..invalidate(latestMetricsProvider)
      ..invalidate(datasetsProvider)
      ..invalidate(datasetProvider);
    if (result case (:final deleted, :final freed)) {
      final skipped = picked.length - deleted;
      _say(
        [
              deleted == picked.length
                  ? '$count deleted'
                  : '$deleted of $count deleted ($skipped running again or already gone)',
              if (freed != null && freed > 0) 'about ${formatBytes(freed)} freed',
            ].join(': ') +
            // Servers that can give it back report how much (PostgreSQL too).
            (report.free != null ? '. "Give back" returns the space to the disk.' : '.'),
      );
    }
  }

  Future<void> _compact(StorageReport report) async {
    if (!await _confirm(
      title: 'Give the space back?',
      message: report.engine == 'sqlite'
          ? 'Space freed by deleting or thinning runs is reused by new data, but the database '
                'file keeps its size until it is rewritten. Rewriting it gives about '
                '${formatBytes(report.free!)} back to the disk. Uploads wait while it runs, '
                'which can take a minute on a large database; nothing is lost.'
          : 'Space freed by deleting or thinning runs is reused by new data, but PostgreSQL '
                'keeps it, and hosts like Heroku count it against your plan. Rewriting the '
                'tables gives about ${formatBytes(report.free!)} back (an estimate). Uploads '
                'wait while each table is rewritten, seconds for most; nothing is lost.',
      action: 'Give back',
    )) {
      return;
    }
    final sizes = await _call(
      (client) => client.compact(),
      // Past a proxy's limit (Heroku's is 30 s) the rewrite carries on.
      describe: (error) => switch (error) {
        ServerUnreachableException() || ServerErrorException(statusCode: 502 || 503 || 504) =>
          'The server is still rewriting the database. Reopen Storage in a minute to see '
              'the new size.',
        _ => null,
      },
    );
    if (sizes case (final before?, final after?)) {
      _say('Database ${formatBytes(before)} → ${formatBytes(after)}.');
    }
  }

  /// Downloads a copy of the whole database (GET /api/storage/backup) and
  /// hands it to [BackupSaver]: Downloads on a Mac, the share sheet on a
  /// phone, the browser's download on the web.
  Future<void> _backup(StorageReport report, BuildContext buttonContext) async {
    final saver = ref.read(backupSaverProvider);
    // Where the share sheet points (iPad).
    final box = buttonContext.findRenderObject() as RenderBox?;
    final origin = box == null ? null : box.localToGlobal(Offset.zero) & box.size;
    final size = report.bytes == null ? '' : ' (about ${formatBytes(report.bytes!)})';
    if (!await _confirm(
      title: 'Download a backup?',
      message:
          'A copy of everything ${widget.named ? widget.server.name : 'this server'} stores$size, '
          "as one file: every run's data, settings and notes. Keep it somewhere private. The "
          'server makes the copy without stopping, so runs keep uploading; '
          '${saver.destination}. To restore it, see "Backups" in the server README.',
      action: 'Download',
    )) {
      return;
    }
    if (!mounted) return;
    final connection = ref.read(serversProvider).connectionFor(widget.server);
    if (connection == null) return;
    final now = ref.read(clockProvider).toLocal();
    final fileName = 'soliton-${_safeName(widget.server.name)}-${_stamp(now)}.db';
    final client = ref.read(apiClientFactoryProvider)(connection);
    final progress = ValueNotifier<(int, int?)?>(null);
    var cancelled = false;
    var open = true;
    setState(() => _busy = true);
    final navigator = Navigator.of(context, rootNavigator: true);
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        useRootNavigator: true,
        builder: (_) => _BackupProgress(
          progress: progress,
          onCancel: () {
            cancelled = true;
            client.close();
          },
        ),
      ).whenComplete(() => open = false),
    );
    void closeDialog() {
      if (open) navigator.pop();
      open = false;
    }

    try {
      final download = await client.downloadBackup();
      var received = 0;
      progress.value = (0, download.length);
      final counted = download.bytes.map((chunk) {
        received += chunk.length;
        progress.value = (received, download.length);
        return chunk;
      });
      final said = await saver.save(fileName, counted, origin: origin);
      closeDialog();
      if (said != null) _say(said);
    } catch (error) {
      closeDialog();
      if (!cancelled) {
        _say(switch (error) {
          ApiException() => describeError(error).message,
          TimeoutException() => 'The download stalled; nothing was saved. Try again.',
          _ => "Couldn't save the backup; nothing was kept.",
        });
      }
    } finally {
      client.close();
      progress.dispose();
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _safeName(String name) {
    final cleaned = name
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-')
        .replaceAll(RegExp(r'^[.-]+|-+$'), '');
    return cleaned.isEmpty ? 'server' : cleaned;
  }

  static String _stamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)}-${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }

  /// Runs [action] with a client for this server, saying what went wrong
  /// ([describe]'s words if it has any), then refreshes the report.
  Future<T?> _call<T>(
    Future<T> Function(ApiClient client) action, {
    String? Function(Object error)? describe,
  }) async {
    final list = ref.read(serversProvider);
    final connection = list.connectionFor(widget.server);
    if (connection == null) return null;
    setState(() => _busy = true);
    final client = ref.read(apiClientFactoryProvider)(connection);
    try {
      return await action(client);
    } catch (error) {
      if (mounted) _say(describe?.call(error) ?? describeError(error).message);
      return null;
    } finally {
      client.close();
      if (mounted) {
        setState(() => _busy = false);
        ref.invalidate(storageProvider(widget.server.id));
      }
    }
  }

  void _say(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String action,
  }) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true, // Long questions on a short window.
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
          ],
        ),
      ) ??
      false;
}

/// While a backup downloads: the server making its copy, then how much has
/// arrived; Cancel stops it and keeps nothing.
class _BackupProgress extends StatelessWidget {
  const _BackupProgress({required this.progress, required this.onCancel});

  final ValueNotifier<(int, int?)?> progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Downloading a backup'),
    content: ValueListenableBuilder<(int, int?)?>(
      valueListenable: progress,
      builder: (context, value, _) {
        final (received, total) = value ?? (0, null);
        final fraction = total == null || total == 0 ? null : (received / total).clamp(0.0, 1.0);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              value == null
                  ? 'The server is making the copy…'
                  : total == null
                  ? '${formatBytes(received)} so far'
                  : '${formatBytes(received)} of ${formatBytes(total)}',
            ),
            const SizedBox(height: 12),
            LinearProgressIndicator(value: value == null ? null : fraction),
          ],
        );
      },
    ),
    actions: [TextButton(onPressed: onCancel, child: const Text('Cancel'))],
  );
}

/// One run: its name, what it keeps, a bar of its size against the largest,
/// and a button to thin it out (an ended run with something to thin).
class _RunRow extends StatelessWidget {
  const _RunRow({
    required this.run,
    required this.share,
    required this.busy,
    required this.onOpen,
    required this.onThin,
  });

  final RunStorage run;
  final double share;
  final bool busy;
  final VoidCallback onOpen;
  final VoidCallback onThin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final facts = [
      '${formatCount(run.points)} points',
      if (run.snapshots > 0) '${run.snapshots} ${run.snapshots == 1 ? 'snapshot' : 'snapshots'}',
      if (run.images > 0) '${run.images} ${run.images == 1 ? 'picture' : 'pictures'}',
      if (run.thinnedAt != null) 'thinned',
      if (!run.ended) run.status == RunStatus.queued ? 'queued' : 'running',
    ].join(' · ');
    return InkWell(
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          run.name,
                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(formatBytes(run.bytes), style: theme.textTheme.bodyMedium),
                    ],
                  ),
                  const SizedBox(height: 4),
                  // The size is written next to the name: the bar only shows it.
                  ExcludeSemantics(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: LinearProgressIndicator(
                        value: share.clamp(0.0, 1.0),
                        minHeight: 4,
                        backgroundColor: scheme.surfaceContainerHighest,
                        color: run.thinnedAt != null ? scheme.outline : scheme.primary,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(facts, style: muted, overflow: TextOverflow.ellipsis),
                ],
              ),
            ),
            const SizedBox(width: 4),
            if (run.thinnable)
              IconButton(
                icon: const Icon(Icons.compress),
                tooltip: 'Thin out ${run.name}',
                onPressed: busy ? null : onThin,
              )
            else
              const SizedBox(width: 48),
          ],
        ),
      ),
    );
  }
}

/// Picks how old a run must be to be thinned, showing how many that is.
class _ThinOlderDialog extends StatefulWidget {
  const _ThinOlderDialog({required this.report, required this.now});

  final StorageReport report;
  final DateTime now;

  @override
  State<_ThinOlderDialog> createState() => _ThinOlderDialogState();
}

class _ThinOlderDialogState extends State<_ThinOlderDialog> {
  static const choices = [7, 30, 90, 365];
  var _days = 30;

  List<RunStorage> get _matching => [
    for (final run in widget.report.runs)
      if (run.thinnedAt == null &&
          run.thinnable &&
          run.endedAt != null &&
          widget.now.difference(run.endedAt!) > Duration(days: _days))
        run,
  ];

  @override
  Widget build(BuildContext context) {
    final matching = _matching;
    final bytes = matching.fold(0, (sum, run) => sum + run.bytes);
    return AlertDialog(
      // A small phone, landscape or large text: it scrolls.
      scrollable: true,
      title: const Text('Thin old runs'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Thin every run that ended more than:'),
          const SizedBox(height: 12),
          SegmentedButton<int>(
            segments: [
              for (final days in choices)
                ButtonSegment(value: days, label: Text(days == 365 ? '1 year' : '$days days')),
            ],
            selected: {_days},
            showSelectedIcon: false,
            onSelectionChanged: (picked) => setState(() => _days = picked.single),
          ),
          const SizedBox(height: 12),
          Text(
            matching.isEmpty
                ? 'No run that old has anything to thin.'
                : '${matching.length} ${matching.length == 1 ? 'run' : 'runs'}, taking '
                      '${formatBytes(bytes)} now. Each keeps '
                      '${formatInt(widget.report.thinPoints)} points per curve and its latest '
                      "field snapshots and pictures. This can't be undone.",
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(
          onPressed: matching.isEmpty ? null : () => Navigator.pop(context, _days),
          child: Text(matching.isEmpty ? 'Thin' : 'Thin ${matching.length}'),
        ),
      ],
    );
  }
}

/// What old runs go by: the N that started first, or every one that ended
/// more than so many days ago.
enum _DeleteBy { count, age }

/// When a run started (when it ended, for a server that doesn't say), for
/// putting the oldest first.
DateTime _started(RunStorage run) =>
    run.startedAt ?? run.endedAt ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

/// A day, with its year when it isn't this one: "Nov 15", "Mar 2, 2025".
String _day(DateTime time, DateTime now) => time.toLocal().year == now.toLocal().year
    ? formatShortDate(time)
    : '${formatShortDate(time)}, ${time.toLocal().year}';

/// Picks which old runs to delete: the oldest N, or those that ended more
/// than some days ago; simulations only if asked. Running and queued runs
/// never count. Pops the runs picked, oldest first.
class _DeleteOldDialog extends StatefulWidget {
  const _DeleteOldDialog({required this.report, required this.now});

  final StorageReport report;
  final DateTime now;

  @override
  State<_DeleteOldDialog> createState() => _DeleteOldDialogState();
}

class _DeleteOldDialogState extends State<_DeleteOldDialog> {
  static const ages = [30, 90, 180, 365];
  final _count = TextEditingController(text: '30');
  var _by = _DeleteBy.count;
  var _days = 90;
  var _simulations = false;

  @override
  void dispose() {
    _count.dispose();
    super.dispose();
  }

  bool get _hasSimulations => widget.report.runs.any((r) => r.ended && r.simulation);

  List<RunStorage> get _matching {
    final ended = [
      for (final run in widget.report.runs)
        if (run.ended && (_simulations || !run.simulation)) run,
    ]..sort((a, b) => _started(a).compareTo(_started(b)));
    return switch (_by) {
      _DeleteBy.count => ended.take(int.tryParse(_count.text) ?? 0).toList(),
      _DeleteBy.age => [
        for (final run in ended)
          if (run.endedAt != null && widget.now.difference(run.endedAt!) > Duration(days: _days))
            run,
      ],
    };
  }

  @override
  Widget build(BuildContext context) {
    final matching = _matching;
    final bytes = matching.fold(0, (sum, run) => sum + run.bytes);
    final kind = _simulations ? 'runs and simulations' : 'runs';
    return AlertDialog(
      scrollable: true,
      title: const Text('Delete old runs'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SegmentedButton<_DeleteBy>(
            segments: const [
              ButtonSegment(value: _DeleteBy.count, label: Text('The oldest')),
              ButtonSegment(value: _DeleteBy.age, label: Text('Ended before')),
            ],
            selected: {_by},
            showSelectedIcon: false,
            onSelectionChanged: (picked) => setState(() => _by = picked.single),
          ),
          const SizedBox(height: 16),
          if (_by == _DeleteBy.count)
            TextField(
              controller: _count,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(5),
              ],
              decoration: InputDecoration(
                labelText: 'How many',
                suffixText: kind,
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            )
          else ...[
            const Text('Every run that ended more than:'),
            const SizedBox(height: 8),
            SegmentedButton<int>(
              segments: [
                for (final days in ages)
                  ButtonSegment(
                    value: days,
                    label: Text(switch (days) {
                      365 => '1 year',
                      180 => '6 months',
                      _ => '$days days',
                    }),
                  ),
              ],
              selected: {_days},
              showSelectedIcon: false,
              onSelectionChanged: (picked) => setState(() => _days = picked.single),
            ),
          ],
          if (_hasSimulations)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('Simulations too'),
              value: _simulations,
              onChanged: (value) => setState(() => _simulations = value ?? false),
            )
          else
            const SizedBox(height: 12),
          Text(
            matching.isEmpty
                ? 'No ended run matches.'
                : '${matching.length} ${matching.length == 1 ? 'run' : 'runs'}, taking '
                      '${formatBytes(bytes)}, started ${_day(_started(matching.first), widget.now)}'
                      '${matching.length == 1 ? '' : ' to ${_day(_started(matching.last), widget.now)}'}. '
                      'Running and queued runs are never deleted.',
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(
          onPressed: matching.isEmpty ? null : () => Navigator.pop(context, matching),
          child: Text(matching.isEmpty ? 'Next' : 'Review ${matching.length}…'),
        ),
      ],
    );
  }
}

/// The last word before deleting: how many runs, which ones (oldest first),
/// from which server, and that it can't be undone.
class _DeleteOldConfirmation extends StatelessWidget {
  const _DeleteOldConfirmation({required this.runs, required this.server, required this.now});

  /// Oldest first.
  final List<RunStorage> runs;
  final String server;
  final DateTime now;

  /// Runs named one by one; past that, the oldest and newest few.
  static const listed = 12;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final count = '${runs.length} ${runs.length == 1 ? 'run' : 'runs'}';
    final bytes = runs.fold(0, (sum, run) => sum + run.bytes);
    final simulations = runs.where((r) => r.simulation).length;
    Widget line(RunStorage run) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(run.name, overflow: TextOverflow.ellipsis),
          Text(
            [
              if (run.simulation) 'simulation',
              'started ${_day(_started(run), now)}',
              formatBytes(run.bytes),
            ].join(' · '),
            style: muted,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
    final half = listed ~/ 2;
    return AlertDialog(
      scrollable: true,
      title: Text('Delete $count?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '$count from $server'
            '${simulations > 0 ? ' ($simulations ${simulations == 1 ? 'simulation' : 'simulations'})' : ''}, '
            'taking ${formatBytes(bytes)}, go with everything they logged: curves, snapshots, '
            "pictures, output, tags and notes. This can't be undone.",
          ),
          const SizedBox(height: 12),
          if (runs.length <= listed)
            for (final run in runs) line(run)
          else ...[
            for (final run in runs.take(half)) line(run),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text('… and ${runs.length - 2 * half} more …', style: muted),
            ),
            for (final run in runs.skip(runs.length - half)) line(run),
          ],
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: theme.colorScheme.error),
          onPressed: () => Navigator.pop(context, true),
          child: Text('Delete $count'),
        ),
      ],
    );
  }
}
