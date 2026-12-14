import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/agent.dart';
import 'agent_repository.dart';
import 'board_providers.dart';
import 'combined_run_repository.dart';
import 'providers.dart';
import 'services/saved_servers.dart';

/// The board place of server [serverId] (null: the demo's), if it is there.
BoardPlace? _placeOf(Ref ref, String? serverId) =>
    ref.watch(boardPlacesProvider).where((p) => p.server?.id == serverId).firstOrNull;

/// A server's agent tokens (null: the demo's), in the order they were made.
/// Throws [AgentsNotSupportedException] for a server older than agents.
final agentTokensProvider = FutureProvider.autoDispose.family<List<AgentToken>, String?>((
  ref,
  serverId,
) async {
  final place = _placeOf(ref, serverId);
  if (place == null) return const [];
  return place.agents.fetchTokens();
}, retry: retryDataRequest);

/// The tokens a card on [serverId] can be assigned to: those with agent
/// access. Empty when they can't be read (an older server, say).
final assignableAgentsProvider = FutureProvider.autoDispose.family<List<AgentToken>, String?>((
  ref,
  serverId,
) async {
  try {
    return [
      for (final token in await ref.watch(agentTokensProvider(serverId).future))
        if (token.access == AgentAccess.agent) token,
    ];
  } catch (_) {
    return const [];
  }
});

/// One thing an agent did, and the server it did it on (null on demo data).
class PlacedActivity {
  const PlacedActivity(this.server, this.activity);

  final SavedServer? server;
  final AgentActivity activity;
}

/// What agents did on every server (or in the demo), newest first. A
/// server that can't be reached or is too old has nothing to add.
final agentActivityProvider = FutureProvider.autoDispose<List<PlacedActivity>>((ref) async {
  final places = ref.watch(boardPlacesProvider);
  final lists = await Future.wait([
    for (final place in places)
      place.agents.fetchActivity().then(
        (found) => [for (final a in found) PlacedActivity(place.server, a)],
        onError: (Object _) => const <PlacedActivity>[],
      ),
  ]);
  final all = [for (final list in lists) ...list];
  final epoch = DateTime.fromMillisecondsSinceEpoch(0);
  return all..sort((a, b) => (b.activity.at ?? epoch).compareTo(a.activity.at ?? epoch));
});

/// A suggested run, the server it is on (null on demo data), and its
/// parent's id as the runs list shows it.
class PlacedSuggestion {
  const PlacedSuggestion(this.server, this.suggestion, {this.combined = false});

  final SavedServer? server;

  /// Its ids as on its server.
  final SuggestedRun suggestion;

  /// Whether run ids carry their server's ("All servers").
  final bool combined;

  /// The parent run's id in the app (see [CombinedRunRepository]).
  String? get parentId => switch (suggestion.parent) {
    final parent? when combined && server != null => CombinedRunRepository.combinedId(
      server!.id,
      parent,
    ),
    final parent => parent,
  };
}

/// The open suggested runs for the runs the app shows: the current
/// server's (every server's with "All servers"), or the demo's. Quietly
/// empty for a server that is too old or can't be reached.
final suggestionsProvider = FutureProvider<List<PlacedSuggestion>>((ref) async {
  final list = ref.watch(serversProvider);
  final places = [
    for (final place in ref.watch(boardPlacesProvider))
      if (list.showsAll || place.server?.id == list.current?.id) place,
  ];
  final lists = await Future.wait([
    for (final place in places)
      place.agents.fetchSuggestions().then(
        (found) => [
          for (final s in found) PlacedSuggestion(place.server, s, combined: list.showsAll),
        ],
        onError: (Object _) => const <PlacedSuggestion>[],
      ),
  ]);
  return [for (final found in lists) ...found];
});

/// Makes and deletes agent tokens, and answers suggested runs, then
/// refreshes what shows them.
final agentActionsProvider = Provider<AgentActions>(AgentActions.new);

class AgentActions {
  AgentActions(this._ref);

  final Ref _ref;

  AgentSource _source(SavedServer? server) {
    final place = _ref
        .read(boardPlacesProvider)
        .where((p) => p.server?.id == server?.id)
        .firstOrNull;
    if (place == null) throw const AgentsNotSupportedException();
    return place.agents;
  }

  Future<NewAgentToken> createToken(
    SavedServer? server, {
    required String name,
    required String provider,
    required String project,
    required AgentAccess access,
  }) async {
    final made = await _source(server)
        .createToken(name: name, provider: provider, project: project, access: access);
    _ref.invalidate(agentTokensProvider(server?.id));
    return made;
  }

  Future<void> deleteToken(SavedServer? server, String tokenId) async {
    await _source(server).deleteToken(tokenId);
    _ref
      ..invalidate(agentTokensProvider(server?.id))
      ..invalidate(boardProvider); // Its cards now show a removed agent.
  }

  /// Sends [placed] to an agent ([accept]: a To do card on the board) or
  /// dismisses it.
  Future<SuggestionAnswer> answer(PlacedSuggestion placed, {required bool accept}) async {
    final answer = await _source(placed.server)
        .answerSuggestion(placed.suggestion.id, accept: accept);
    _ref.invalidate(suggestionsProvider);
    if (answer.card != null) _ref.invalidate(boardProvider);
    return answer;
  }
}
