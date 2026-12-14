import 'model_helpers.dart';

/// What people call an agent's provider: "anthropic" → "Claude", "openai" →
/// "OpenAI"; another provider as it is, capitalised; "Agent" for none.
String agentProviderLabel(String provider) => switch (provider.trim().toLowerCase()) {
  'anthropic' => 'Claude',
  'openai' => 'OpenAI',
  'google' => 'Gemini',
  'cursor' => 'Cursor',
  'github' => 'Copilot',
  'mistral' => 'Mistral',
  '' => 'Agent',
  final other => other[0].toUpperCase() + other.substring(1),
};

/// The providers offered when making an agent token, by the server's key.
const agentProviders = ['anthropic', 'openai', 'google', 'cursor', 'github'];

/// A coding agent (Claude Code, Codex, ...): its provider (the server's
/// key, e.g. `anthropic`), its name, and the project (code repository or
/// workspace) it works in. Any of them may be empty.
class AgentInfo {
  const AgentInfo({this.provider = '', this.name = '', this.project = ''});

  factory AgentInfo.fromJson(Map<String, Object?> json) => AgentInfo(
    provider: json['provider'] as String? ?? '',
    name: json['name'] as String? ?? '',
    project: json['project'] as String? ?? '',
  );

  final String provider;

  /// E.g. "Claude Code".
  final String name;

  /// E.g. "fno-experiments".
  final String project;

  /// "Claude", "OpenAI", ... (see [agentProviderLabel]).
  String get providerLabel => agentProviderLabel(provider);

  /// "Claude · fno-experiments", or "Claude" without a project.
  String get label => project.isEmpty ? providerLabel : '$providerLabel · $project';

  /// What search looks through: the provider's name, the agent's, its project.
  List<String> get searchFields => [providerLabel, name, project];

  Map<String, Object?> toJson() => {'provider': provider, 'name': name, 'project': project};

  @override
  bool operator ==(Object other) =>
      other is AgentInfo &&
      other.provider == provider &&
      other.name == name &&
      other.project == project;

  @override
  int get hashCode => Object.hash(provider, name, project);
}

/// A note an agent wrote on a run (apart from the person's own notes).
class AgentNote {
  const AgentNote({required this.seq, required this.agent, required this.text, this.at});

  factory AgentNote.fromJson(Map<String, Object?> json) => AgentNote(
    seq: (json['seq'] as num?)?.toInt() ?? 0,
    at: _time(json['at']),
    agent: AgentInfo(
      provider: json['provider'] as String? ?? '',
      name: json['agent'] as String? ?? '',
      project: json['project'] as String? ?? '',
    ),
    text: json['text'] as String? ?? '',
  );

  /// 1 for a run's first note, then 2, 3, ...
  final int seq;
  final DateTime? at;
  final AgentInfo agent;
  final String text;

  Map<String, Object?> toJson() => {
    'seq': seq,
    'at': at?.toUtc().toIso8601String(),
    'agent': agent.name,
    'provider': agent.provider,
    'project': agent.project,
    'text': text,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentNote &&
      other.seq == seq &&
      other.at == at &&
      other.agent == agent &&
      other.text == text;

  @override
  int get hashCode => Object.hash(seq, at, agent, text);
}

/// What an agent token may do: [read] runs, data and the board, or as an
/// [agent] also write notes on runs, update board cards and suggest runs.
/// No agent token can delete anything or change tokens.
enum AgentAccess {
  read('Read only'),
  agent('Agent');

  const AgentAccess(this.label);

  final String label;

  static AgentAccess parse(Object? value) => value == 'agent' ? agent : read;
}

/// A server's token for one agent (Settings → Agents). The token itself is
/// shown only once, when it is made.
class AgentToken {
  const AgentToken({
    required this.id,
    required this.agent,
    this.access = AgentAccess.read,
    this.createdAt,
    this.lastUsedAt,
  });

  factory AgentToken.fromJson(Map<String, Object?> json) => AgentToken(
    id: json['id'] as String? ?? '',
    agent: AgentInfo.fromJson(json),
    access: AgentAccess.parse(json['access']),
    createdAt: _time(json['createdAt']),
    lastUsedAt: _time(json['lastUsedAt']),
  );

  final String id;

  /// Its name, provider and project.
  final AgentInfo agent;
  final AgentAccess access;
  final DateTime? createdAt;

  /// Null if no agent has used it yet.
  final DateTime? lastUsedAt;

  String get name => agent.name;

  Map<String, Object?> toJson() => {
    'id': id,
    ...agent.toJson(),
    'access': access.name,
    'createdAt': createdAt?.toUtc().toIso8601String(),
    'lastUsedAt': lastUsedAt?.toUtc().toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      other is AgentToken &&
      other.id == id &&
      other.agent == agent &&
      other.access == access &&
      other.createdAt == createdAt &&
      other.lastUsedAt == lastUsedAt;

  @override
  int get hashCode => Object.hash(id, agent, access, createdAt, lastUsedAt);
}

/// What an agent token gives the agent: the token (starting `sa_`), shown
/// this once, and the token's description.
typedef NewAgentToken = ({AgentToken token, String secret});

/// The agent a board card is assigned to: an agent token's id, with its
/// agent; [removed] once that token was deleted.
class CardAssignee {
  const CardAssignee({required this.id, this.agent = const AgentInfo(), this.removed = false});

  /// From the server's object, or a bare token id (as the app sends it).
  static CardAssignee? fromJson(Object? json) => switch (json) {
    final Map<String, Object?> map when map['id'] is String => CardAssignee(
      id: map['id']! as String,
      agent: AgentInfo.fromJson(map),
      removed: map['removed'] == true,
    ),
    final String id when id.isNotEmpty => CardAssignee(id: id),
    _ => null,
  };

  factory CardAssignee.of(AgentToken token) => CardAssignee(id: token.id, agent: token.agent);

  final String id;
  final AgentInfo agent;
  final bool removed;

  /// "Removed agent", or the agent's name ("Claude Code").
  String get label => removed
      ? 'Removed agent'
      : agent.name.isNotEmpty
      ? agent.name
      : agent.providerLabel;

  Map<String, Object?> toJson() => {'id': id, ...agent.toJson(), if (removed) 'removed': true};

  @override
  bool operator ==(Object other) =>
      other is CardAssignee && other.id == id && other.agent == agent && other.removed == removed;

  @override
  int get hashCode => Object.hash(id, agent, removed);
}

/// What an agent did, for the activity list.
enum AgentAction {
  runStarted('run-started'),
  runNote('run-note'),
  cardCreated('card-created'),
  cardUpdated('card-updated'),
  suggested('suggested'),
  other('');

  const AgentAction(this.key);

  /// The server's name for it.
  final String key;

  static AgentAction parse(Object? value) =>
      values.where((a) => a.key == value && a != other).firstOrNull ?? other;
}

/// One thing an agent did (newest first in the activity list).
class AgentActivity {
  const AgentActivity({
    required this.id,
    required this.agent,
    required this.action,
    required this.summary,
    this.at,
    this.tokenId,
    this.targetKind = '',
    this.targetId = '',
  });

  factory AgentActivity.fromJson(Map<String, Object?> json) => AgentActivity(
    id: (json['id'] as num?)?.toInt() ?? 0,
    at: _time(json['at']),
    tokenId: json['tokenId'] as String?,
    agent: AgentInfo(
      provider: json['provider'] as String? ?? '',
      name: json['agent'] as String? ?? '',
      project: json['project'] as String? ?? '',
    ),
    action: AgentAction.parse(json['action']),
    targetKind: json['targetKind'] as String? ?? '',
    targetId: json['targetId'] as String? ?? '',
    summary: json['summary'] as String? ?? '',
  );

  final int id;
  final DateTime? at;

  /// The agent token used (null: the main token, or a job's run).
  final String? tokenId;
  final AgentInfo agent;
  final AgentAction action;

  /// `run`, `card` or `suggestion`, with its id.
  final String targetKind;
  final String targetId;

  /// E.g. "Wrote on fno-ns-m16-w64: modes help more than width".
  final String summary;

  Map<String, Object?> toJson() => {
    'id': id,
    'at': at?.toUtc().toIso8601String(),
    'tokenId': tokenId,
    'agent': agent.name,
    'provider': agent.provider,
    'project': agent.project,
    'action': action.key,
    'targetKind': targetKind,
    'targetId': targetId,
    'summary': summary,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentActivity &&
      other.id == id &&
      other.at == at &&
      other.tokenId == tokenId &&
      other.agent == agent &&
      other.action == action &&
      other.targetKind == targetKind &&
      other.targetId == targetId &&
      other.summary == summary;

  @override
  int get hashCode => Object.hash(id, at, tokenId, agent, action, targetKind, targetId, summary);
}

enum SuggestionStatus { open, accepted, dismissed }

/// A run an agent suggests trying next: [parent]'s settings with
/// [changes], and why. Shown in the Overview's family tree until it is sent
/// to an agent (a board card) or dismissed.
class SuggestedRun {
  const SuggestedRun({
    required this.id,
    required this.changes,
    required this.agent,
    this.project = '',
    this.parent,
    this.reason = '',
    this.status = SuggestionStatus.open,
    this.cardId,
    this.createdAt,
    this.tokenId,
  });

  factory SuggestedRun.fromJson(Map<String, Object?> json) {
    final agent = (json['agent'] as Map?)?.cast<String, Object?>() ?? const {};
    return SuggestedRun(
      id: json['id'] as String? ?? '',
      project: json['project'] as String? ?? '',
      parent: json['parent'] as String?,
      changes: Map.unmodifiable({
        for (final MapEntry(:key, :value) in ((json['changes'] as Map?) ?? const {}).entries)
          '$key': '${value ?? ''}',
      }),
      reason: json['reason'] as String? ?? '',
      status: SuggestionStatus.values.asNameMap()[json['status']] ?? SuggestionStatus.open,
      cardId: json['cardId'] as String?,
      createdAt: _time(json['createdAt']),
      tokenId: agent['tokenId'] as String?,
      agent: AgentInfo.fromJson(agent),
    );
  }

  final String id;
  final String project;

  /// The run it starts from (its id on the server); null for a new start.
  final String? parent;

  /// Setting → new value; an empty value removes the setting.
  final Map<String, String> changes;
  final String reason;
  final SuggestionStatus status;

  /// The board card it became, once sent to an agent.
  final String? cardId;
  final DateTime? createdAt;

  /// The agent token that suggested it, and its agent.
  final String? tokenId;
  final AgentInfo agent;

  /// What it changes, against [before] (the parent's settings, when
  /// known): "Width 32 → 64", "Dropout 0.1" (added), "no Dropout"
  /// (removed). Settings are matched ignoring case, and named as the
  /// parent names them.
  List<String> changeLabels([Map<String, String> before = const {}]) {
    final byLower = {for (final key in before.keys) key.toLowerCase(): key};
    return [
      for (final MapEntry(:key, :value) in changes.entries)
        switch ((byLower[key.toLowerCase()], value)) {
          (final known?, '') => 'no $known',
          (null, '') => 'no $key',
          (final known?, _) when before[known] == value => '$known $value',
          (final known?, _) => '$known ${before[known]} → $value',
          (null, _) => '$key $value',
        },
    ];
  }

  SuggestedRun withIds({required String id, String? parent}) => SuggestedRun(
    id: id,
    changes: changes,
    agent: agent,
    project: project,
    parent: parent,
    reason: reason,
    status: status,
    cardId: cardId,
    createdAt: createdAt,
    tokenId: tokenId,
  );

  SuggestedRun withStatus(SuggestionStatus status, {String? cardId}) => SuggestedRun(
    id: id,
    changes: changes,
    agent: agent,
    project: project,
    parent: parent,
    reason: reason,
    status: status,
    cardId: cardId ?? this.cardId,
    createdAt: createdAt,
    tokenId: tokenId,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'project': project,
    'parent': parent,
    'changes': changes,
    'reason': reason,
    'status': status.name,
    'cardId': cardId,
    'createdAt': createdAt?.toUtc().toIso8601String(),
    'agent': {'tokenId': tokenId, ...agent.toJson()},
  };

  @override
  bool operator ==(Object other) =>
      other is SuggestedRun &&
      other.id == id &&
      other.project == project &&
      other.parent == parent &&
      deepMapEquals(other.changes, changes) &&
      other.reason == reason &&
      other.status == status &&
      other.cardId == cardId &&
      other.createdAt == createdAt &&
      other.tokenId == tokenId &&
      other.agent == agent;

  @override
  int get hashCode => Object.hash(
    id,
    project,
    parent,
    Object.hashAllUnordered(changes.entries.map((e) => Object.hash(e.key, e.value))),
    reason,
    status,
    cardId,
    createdAt,
    tokenId,
    agent,
  );
}

enum CheckLevel { warning, info }

/// Something a run's monitoring is missing or got wrong (no total number
/// of steps, Stop ignored, ...), with what to do about it.
class RunCheck {
  const RunCheck({
    required this.id,
    required this.level,
    required this.title,
    this.detail = '',
    this.fix = '',
  });

  factory RunCheck.fromJson(Map<String, Object?> json) => RunCheck(
    id: json['id'] as String? ?? '',
    level: json['level'] == 'warning' ? CheckLevel.warning : CheckLevel.info,
    title: json['title'] as String? ?? '',
    detail: json['detail'] as String? ?? '',
    fix: json['fix'] as String? ?? '',
  );

  final String id;
  final CheckLevel level;

  /// E.g. "No total number of steps".
  final String title;

  /// Why it matters.
  final String detail;

  /// What to change, e.g. "Pass total_steps= (or total_epochs=) to soliton.init()."
  final String fix;

  Map<String, Object?> toJson() => {
    'id': id,
    'level': level.name,
    'title': title,
    'detail': detail,
    'fix': fix,
  };

  @override
  bool operator ==(Object other) =>
      other is RunCheck &&
      other.id == id &&
      other.level == level &&
      other.title == title &&
      other.detail == detail &&
      other.fix == fix;

  @override
  int get hashCode => Object.hash(id, level, title, detail, fix);
}

DateTime? _time(Object? value) => value is String ? DateTime.tryParse(value) : null;
