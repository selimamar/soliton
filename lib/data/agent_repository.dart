import '../models/agent.dart';
import '../models/board_card.dart';
import 'board_repository.dart';
import 'mock/mock_agents.dart';
import 'services/api_client.dart';

/// What a sent or dismissed suggestion became: the suggestion as saved, and
/// the board card made for it (null when dismissed).
typedef SuggestionAnswer = ({SuggestedRun suggestion, BoardCard? card});

/// One server's coding agents: their tokens, what they did, and the runs
/// they suggest. The app shows every server's (see `boardPlacesProvider`).
abstract interface class AgentSource {
  /// Every agent token (without the tokens themselves). Throws
  /// [AgentsNotSupportedException] for a server older than agents.
  Future<List<AgentToken>> fetchTokens();

  /// A new agent token; its secret is shown this once.
  Future<NewAgentToken> createToken({
    required String name,
    required String provider,
    required String project,
    required AgentAccess access,
  });

  /// Its agent can do nothing more. Already gone counts as done.
  Future<void> deleteToken(String tokenId);

  /// What agents did, newest first; empty from an older server.
  Future<List<AgentActivity>> fetchActivity({int limit = 100});

  /// The open suggested runs; empty from an older server.
  Future<List<SuggestedRun>> fetchSuggestions();

  /// Sends a suggestion to an agent ([accept]: a To do card assigned to
  /// [assignee], by default the agent that suggested it) or dismisses it.
  Future<SuggestionAnswer> answerSuggestion(
    String suggestionId, {
    required bool accept,
    String? assignee,
  });
}

/// The server answered 404: it is older than agent tokens.
class AgentsNotSupportedException implements Exception {
  const AgentsNotSupportedException();
}

/// A server's agents (`/api/agent-tokens`, `/api/agent-activity`,
/// `/api/suggestions`).
class ApiAgentSource implements AgentSource {
  ApiAgentSource(this._client);

  final ApiClient _client;

  @override
  Future<List<AgentToken>> fetchTokens() async {
    final Object? json;
    try {
      json = await _client.getJson('/agent-tokens');
    } on NotFoundException {
      throw const AgentsNotSupportedException();
    }
    return [
      for (final item in json! as List)
        if (item is Map<String, Object?>) AgentToken.fromJson(item),
    ];
  }

  @override
  Future<NewAgentToken> createToken({
    required String name,
    required String provider,
    required String project,
    required AgentAccess access,
  }) async {
    final Object? json;
    try {
      json = await _client.postJson(
        '/agent-tokens',
        body: {'name': name, 'provider': provider, 'project': project, 'access': access.name},
      );
    } on NotFoundException {
      throw const AgentsNotSupportedException();
    }
    if (json case {'token': final String secret} && final Map<String, Object?> map) {
      return (token: AgentToken.fromJson(map), secret: secret);
    }
    throw const ServerErrorException(200);
  }

  @override
  Future<void> deleteToken(String tokenId) =>
      _client.delete('/agent-tokens/${Uri.encodeComponent(tokenId)}');

  @override
  Future<List<AgentActivity>> fetchActivity({int limit = 100}) async {
    final Object? json;
    try {
      json = await _client.getJson('/agent-activity', query: {'limit': '$limit'});
    } on NotFoundException {
      return const [];
    }
    return [
      for (final item in json! as List)
        if (item is Map<String, Object?>) AgentActivity.fromJson(item),
    ];
  }

  @override
  Future<List<SuggestedRun>> fetchSuggestions() async {
    final Object? json;
    try {
      json = await _client.getJson('/suggestions', query: {'status': 'open'});
    } on NotFoundException {
      return const [];
    }
    return [
      for (final item in json! as List)
        if (item is Map<String, Object?>) SuggestedRun.fromJson(item),
    ];
  }

  @override
  Future<SuggestionAnswer> answerSuggestion(
    String suggestionId, {
    required bool accept,
    String? assignee,
  }) async {
    final json = await _client.patchJson('/suggestions/${Uri.encodeComponent(suggestionId)}', {
      'status': accept ? 'accepted' : 'dismissed',
      'assignee': ?assignee,
    });
    if (json case {'suggestion': final Map<String, Object?> suggestion}) {
      return (
        suggestion: SuggestedRun.fromJson(suggestion),
        card: switch ((json as Map)['card']) {
          final Map<String, Object?> card => BoardCard.fromJson(card),
          _ => null,
        },
      );
    }
    throw const ServerErrorException(200);
  }
}

/// Agents kept in memory: demo data, and tests. A suggestion sent to an
/// agent becomes a card on [board].
class MemoryAgentSource implements AgentSource {
  MemoryAgentSource({
    Iterable<AgentToken> tokens = const [],
    Iterable<AgentActivity> activity = const [],
    Iterable<SuggestedRun> suggestions = const [],
    this.board,
  }) : _tokens = [...tokens],
       _activity = [...activity],
       _suggestions = [...suggestions];

  /// The demo's agents, their activity and suggestions.
  factory MemoryAgentSource.demo({BoardSource? board}) {
    final now = DateTime.now();
    return MemoryAgentSource(
      tokens: demoAgentTokens(now),
      activity: demoAgentActivity(now),
      suggestions: demoSuggestions(now),
      board: board,
    );
  }

  final List<AgentToken> _tokens;
  final List<AgentActivity> _activity;
  final List<SuggestedRun> _suggestions;
  final BoardSource? board;
  var _made = 0;

  @override
  Future<List<AgentToken>> fetchTokens() async => List.unmodifiable(_tokens);

  @override
  Future<NewAgentToken> createToken({
    required String name,
    required String provider,
    required String project,
    required AgentAccess access,
  }) async {
    final token = AgentToken(
      id: 'demo-token-${++_made}',
      agent: AgentInfo(provider: provider.trim().toLowerCase(), name: name, project: project),
      access: access,
      createdAt: DateTime.now(),
    );
    _tokens.add(token);
    // Made up, like everything in the demo: no server would take it.
    return (token: token, secret: 'sa_demo${DateTime.now().microsecondsSinceEpoch}');
  }

  @override
  Future<void> deleteToken(String tokenId) async => _tokens.removeWhere((t) => t.id == tokenId);

  @override
  Future<List<AgentActivity>> fetchActivity({int limit = 100}) async =>
      List.unmodifiable(_activity.take(limit));

  @override
  Future<List<SuggestedRun>> fetchSuggestions() async => List.unmodifiable([
    for (final s in _suggestions)
      if (s.status == SuggestionStatus.open) s,
  ]);

  @override
  Future<SuggestionAnswer> answerSuggestion(
    String suggestionId, {
    required bool accept,
    String? assignee,
  }) async {
    final index = _suggestions.indexWhere((s) => s.id == suggestionId);
    if (index < 0) throw const NotFoundException();
    final suggestion = _suggestions[index];
    BoardCard? card;
    if (accept && suggestion.cardId == null) {
      final agentId = assignee ?? suggestion.tokenId;
      final token = _tokens.where((t) => t.id == agentId).firstOrNull;
      final changes = suggestion.changeLabels();
      card = BoardCard(
        id: 's-${suggestion.id}',
        title:
            'Try ${changes.join(', ')}${suggestion.parent == null ? '' : ' (from ${suggestion.parent})'}',
        project: suggestion.project,
        notes: suggestion.reason,
        links: [
          if (suggestion.parent case final parent?) BoardLink(kind: BoardLinkKind.run, id: parent),
        ],
        position: 1000,
        assignee: switch ((agentId, token)) {
          (_, final token?) => CardAssignee.of(token),
          (final id?, null) => CardAssignee(id: id, removed: true),
          _ => null,
        },
      );
      card = await board?.saveCard(card) ?? card;
    }
    final answered = suggestion.withStatus(
      accept ? SuggestionStatus.accepted : SuggestionStatus.dismissed,
      cardId: card?.id,
    );
    _suggestions[index] = answered;
    return (suggestion: answered, card: card);
  }
}
