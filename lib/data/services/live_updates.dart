import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../agent_providers.dart';
import '../board_providers.dart';
import '../providers.dart';
import 'server_connection.dart';

/// A WebSocket, reduced to what live updates need (so tests can fake it).
abstract interface class LiveSocket {
  Stream<String> get messages;
  void send(String message);
  void close();
}

typedef LiveSocketConnector = Future<LiveSocket> Function(Uri uri);

final liveSocketConnectorProvider = Provider<LiveSocketConnector>((ref) => _connectWebSocket);

/// The time of day, for how long the app was away (tests set it). Timers
/// can't tell: a phone suspends a backgrounded app, and a sleeping laptop
/// stops the clock they run on.
final wallClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

Future<LiveSocket> _connectWebSocket(Uri uri) async {
  final channel = WebSocketChannel.connect(uri);
  await channel.ready;
  return _ChannelSocket(channel);
}

class _ChannelSocket implements LiveSocket {
  _ChannelSocket(this._channel);

  final WebSocketChannel _channel;

  @override
  Stream<String> get messages => _channel.stream.where((m) => m is String).cast<String>();

  @override
  void send(String message) => _channel.sink.add(message);

  @override
  void close() => _channel.sink.close().ignore();
}

enum LiveStatus {
  /// Demo data: nothing to listen to.
  off,
  connecting,
  live,

  /// The server rejected the token; not retried until the login changes.
  rejected,
}

/// What an in-app alert is about.
enum AlertKind {
  finished('finished'),
  crashed('crashed'),

  /// A live run that, at its pace, won't finish before its Slurm time limit.
  timeLimit('time-limit'),

  /// A training problem the logger saw: a NaN loss, a diverging loss,
  /// exploding gradients.
  health('health'),

  /// Its Slurm job left the queue (one queued with `soliton sbatch`, or
  /// one that waited a while).
  jobStarted('job-started');

  const AlertKind(this.event);

  /// The server's name for it in live updates.
  final String event;

  static final _byEvent = {for (final kind in values) kind.event: kind};

  static AlertKind? ofEvent(Object? event) => _byEvent[event];
}

/// Something about a run worth an in-app alert.
class RunAlert {
  const RunAlert({required this.runId, required this.name, required this.kind, this.message});

  final String runId;
  final String name;
  final AlertKind kind;

  /// Why it crashed, what went wrong in training, how long it was queued.
  final String? message;
}

/// The latest [RunAlert]. The app shows each one (see `RunAlertListener`).
final runAlertsProvider = NotifierProvider<RunAlerts, RunAlert?>(RunAlerts.new);

class RunAlerts extends Notifier<RunAlert?> {
  @override
  RunAlert? build() => null;

  void show(RunAlert alert) => state = alert;
}

/// Keeps a WebSocket open to the server (to every server, with "All
/// servers") and refreshes whatever changed.
///
/// The server pushes a message for every change to a run; the affected
/// providers are invalidated (at most every [refreshDelay], so a busy run
/// doesn't refetch on every batch) and screens update by themselves.
/// Reconnects with backoff when a connection drops. A connection can also
/// die without closing (the computer slept, the network changed): the
/// server pings every 25 s when it has nothing to say, so one silent for
/// [silenceLimit], or for a while when the app comes back to the screen, is
/// replaced. After a reconnect everything is refreshed, as changes may have
/// been missed. The status is live once every connection is, and rejected
/// if any server rejects its token.
final liveUpdatesProvider = NotifierProvider<LiveUpdates, LiveStatus>(LiveUpdates.new);

/// One server's connection: its socket, its retries, and the prefix its runs'
/// ids get in the app (see `CombinedRunRepository`).
class _Link {
  _Link(this.prefix, this.connection);

  final String? prefix;
  final ServerConnection connection;
  LiveSocket? socket;
  StreamSubscription<String>? subscription;
  Timer? retryTimer;

  /// Runs out when the server has been silent too long.
  Timer? silenceTimer;

  /// Gives up on a connection that takes too long to open (see
  /// [LiveUpdates.connectLimit]).
  Timer? connectTimer;

  /// When the server was last heard from (the wall clock).
  DateTime? lastHeard;

  /// Bumped at each new attempt, so a replaced socket is ignored.
  var epoch = 0;
  var attempt = 0;

  /// Whether changes may have been missed: it was live before, or the
  /// server couldn't be reached when the lists were first asked for.
  var missed = false;
  var status = LiveStatus.connecting;

  String id(String raw) => prefix == null ? raw : '$prefix~$raw';

  void close() {
    silenceTimer?.cancel();
    silenceTimer = null;
    connectTimer?.cancel();
    connectTimer = null;
    subscription?.cancel().ignore();
    subscription = null;
    socket?.close();
    socket = null;
  }
}

class LiveUpdates extends Notifier<LiveStatus> {
  static const refreshDelay = Duration(milliseconds: 750);

  /// The runs list (every run, so the largest answer) reloads at most this
  /// often while runs keep changing, and never while it is still loading:
  /// a reload started over an unfinished one would cancel it, and on a
  /// busy server the first load would then never finish.
  static const listInterval = Duration(seconds: 5);

  /// No message for this long (the server pings every 25 s): the
  /// connection is gone, even if it never said so.
  static const silenceLimit = Duration(seconds: 60);

  /// Opening a connection that takes longer is given up and retried.
  static const connectLimit = Duration(seconds: 10);

  /// Back on screen after this long without a message, the connection is
  /// replaced at once rather than waiting out [silenceLimit].
  static const awayLimit = Duration(seconds: 30);

  var _links = <_Link>[];
  Timer? _refreshTimer;
  final _changedRuns = <String>{};
  var _refreshList = false;
  Timer? _listCooldown; // Running: the list reloaded less than [listInterval] ago.
  var _generation = 0; // Ignores sockets from a previous set of connections.

  @override
  LiveStatus build() {
    final connections = ref.watch(liveConnectionsProvider);
    final generation = ++_generation;
    final links = [for (final (prefix, connection) in connections) _Link(prefix, connection)];
    _links = links;
    final lifecycle = links.isEmpty
        ? null
        : AppLifecycleListener(onShow: () => _checkAfterAway(links, generation));
    ref.onDispose(() {
      _generation++;
      lifecycle?.dispose();
      for (final link in links) {
        link.retryTimer?.cancel();
        link.close();
      }
      _refreshTimer?.cancel();
      _refreshTimer = null;
      _listCooldown?.cancel();
      _listCooldown = null;
    });
    if (links.isEmpty) return LiveStatus.off;
    for (final link in links) {
      _open(link, generation);
    }
    return LiveStatus.connecting;
  }

  /// The app is back on screen: a connection that hasn't been heard from in
  /// a while is likely dead (a suspended phone app, a laptop that slept),
  /// and one waiting to retry tries now.
  void _checkAfterAway(List<_Link> links, int generation) {
    if (generation != _generation) return;
    final now = ref.read(wallClockProvider)();
    for (final link in links) {
      if (link.status == LiveStatus.rejected) continue;
      final heard = link.lastHeard;
      final quiet = heard == null || now.difference(heard) > awayLimit;
      if (link.retryTimer?.isActive ?? false) {
        link.retryTimer!.cancel();
        link.attempt = 0;
        _open(link, generation);
      } else if (link.socket != null && quiet) {
        link.attempt = 0;
        _replace(link, generation);
      }
    }
  }

  /// The status of all connections together.
  void _update() {
    state = _links.any((l) => l.status == LiveStatus.rejected)
        ? LiveStatus.rejected
        : _links.every((l) => l.status == LiveStatus.live)
        ? LiveStatus.live
        : LiveStatus.connecting;
  }

  Future<void> _open(_Link link, int generation) async {
    final epoch = ++link.epoch;
    bool current() => generation == _generation && epoch == link.epoch;
    // Without a limit, a phone that moved networks (Wi-Fi to cellular, the
    // server on the LAN) waits out the system's TCP timeout, one to two
    // minutes, "connecting" all along. A socket that opens after all is
    // closed, as this attempt is no longer current.
    link.connectTimer?.cancel();
    link.connectTimer = Timer(connectLimit, () {
      if (!current()) return;
      link.epoch++;
      _retryLater(link, generation);
    });
    try {
      final socket = await ref.read(liveSocketConnectorProvider)(link.connection.liveUri);
      if (!current()) {
        socket.close();
        return;
      }
      link.connectTimer?.cancel();
      link.socket = socket;
      link.subscription = socket.messages.listen(
        (text) {
          _heard(link, generation);
          _onMessage(link, text);
        },
        onError: (Object _) => _lost(link, generation),
        onDone: () => _lost(link, generation),
        cancelOnError: true,
      );
      _heard(link, generation);
      socket.send(jsonEncode({'type': 'auth', 'token': link.connection.token}));
    } catch (_) {
      if (current()) {
        link.connectTimer?.cancel();
        _retryLater(link, generation);
      }
    }
  }

  /// Something came from the server (a ping counts): it is still there.
  void _heard(_Link link, int generation) {
    link.lastHeard = ref.read(wallClockProvider)();
    link.silenceTimer?.cancel();
    link.silenceTimer = Timer(silenceLimit, () => _replace(link, generation));
  }

  /// Drops a connection that went silent and opens a new one at once.
  void _replace(_Link link, int generation) {
    if (generation != _generation || link.status == LiveStatus.rejected) return;
    link.close();
    link.status = LiveStatus.connecting;
    _update();
    _open(link, generation);
  }

  void _lost(_Link link, int generation) {
    if (generation != _generation || link.status == LiveStatus.rejected) return;
    link.close();
    _retryLater(link, generation);
  }

  void _retryLater(_Link link, int generation) {
    link.missed = true;
    link.status = LiveStatus.connecting;
    _update();
    final delay = Duration(seconds: math.min(60, 1 << math.min(link.attempt, 6))); // 1 s … 60 s
    link.attempt++;
    link.retryTimer?.cancel();
    link.retryTimer = Timer(delay, () => _open(link, generation));
  }

  void _onMessage(_Link link, String text) {
    final Object? message;
    try {
      message = jsonDecode(text);
    } on FormatException {
      return;
    }
    if (message is! Map<String, Object?>) return;
    switch (message['type']) {
      case 'ready':
        link.attempt = 0;
        if (link.missed) _refreshEverything();
        link.missed = true;
        link.status = LiveStatus.live;
        _update();
      case 'error':
        link.status = LiveStatus.rejected;
        link.close();
        _update();
      case 'dataset':
        ref.invalidate(datasetsProvider);
        if (message['datasetId'] case final String id) ref.invalidate(datasetProvider(link.id(id)));
      case 'run':
        _onRunChange(link, message);
      case 'board':
        // Another device (or an agent) changed a card.
        ref.invalidate(boardProvider);
      case 'agent':
        // Agent tokens made or deleted, what agents did, suggested runs.
        switch (message['event']) {
          case 'tokens':
            ref.invalidate(agentTokensProvider);
          case 'activity':
            ref.invalidate(agentActivityProvider);
          case 'suggestions':
            ref.invalidate(suggestionsProvider);
        }
    }
  }

  void _onRunChange(_Link link, Map<String, Object?> message) {
    final raw = message['runId'];
    if (raw is! String) return;
    final runId = link.id(raw);
    _changedRuns.add(runId);
    _scheduleRefresh(list: true);
    // Datasets list the runs that used them.
    if (message['event'] == 'deleted') ref.invalidate(datasetsProvider);

    final kind = AlertKind.ofEvent(message['event']);
    // Nothing to alert about, e.g. a queued job you cancelled yourself.
    if (kind != null && message['notify'] != false) {
      ref
          .read(runAlertsProvider.notifier)
          .show(
            RunAlert(
              runId: runId,
              name: message['name'] as String? ?? raw,
              kind: kind,
              message: message['statusMessage'] as String?,
            ),
          );
    }
  }

  /// Everything live updates keep fresh, for every run shown (logged
  /// field snapshots and pictures never change).
  void _refreshEverything() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _changedRuns.clear();
    _refreshList = false;
    ref
      ..invalidate(allRunsProvider)
      ..invalidate(latestMetricsProvider)
      ..invalidate(runProvider)
      ..invalidate(runMetricsProvider)
      ..invalidate(layerStatsProvider)
      ..invalidate(layerGradNormsProvider)
      ..invalidate(fieldsProvider)
      ..invalidate(imagesProvider)
      ..invalidate(evalsProvider)
      ..invalidate(curvesProvider)
      ..invalidate(runOutputProvider)
      ..invalidate(datasetsProvider)
      ..invalidate(datasetProvider)
      ..invalidate(boardProvider)
      ..invalidate(runChecksProvider)
      ..invalidate(agentTokensProvider)
      ..invalidate(agentActivityProvider)
      ..invalidate(suggestionsProvider);
  }

  void _scheduleRefresh({required bool list}) {
    _refreshList |= list;
    _refreshTimer ??= Timer(refreshDelay, _refresh);
  }

  void _refresh() {
    _refreshTimer = null;
    if (_refreshList) _refreshListSoon();
    if (_changedRuns.isNotEmpty) ref.invalidate(latestMetricsProvider);
    for (final runId in _changedRuns) {
      ref.invalidate(runProvider(runId));
      ref.invalidate(runMetricsProvider(runId));
      ref.invalidate(layerStatsProvider(runId));
      ref.invalidate(layerGradNormsProvider(runId));
      ref.invalidate(fieldsProvider(runId));
      ref.invalidate(imagesProvider(runId));
      ref.invalidate(evalsProvider(runId));
      ref.invalidate(curvesProvider(runId));
      ref.invalidate(runOutputProvider(runId));
      ref.invalidate(runChecksProvider(runId));
    }
    _changedRuns.clear();
  }

  /// Reloads the runs list now if it may, else as soon as it may.
  void _refreshListSoon() {
    if (_listCooldown != null) return; // Its end reloads the list.
    if (ref.read(allRunsProvider.exists) && ref.read(allRunsProvider).isLoading) {
      // Still loading: look again shortly.
      _refreshTimer ??= Timer(refreshDelay, _refresh);
      return;
    }
    _refreshList = false;
    ref.invalidate(allRunsProvider);
    _listCooldown = Timer(listInterval, () {
      _listCooldown = null;
      if (_refreshList) _scheduleRefresh(list: true);
    });
  }
}
