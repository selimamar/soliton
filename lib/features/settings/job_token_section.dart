import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/providers.dart';
import '../../data/services/api_client.dart';
import '../../data/services/server_connection.dart';
import '../../shared/widgets/async_value_view.dart';

/// Whether the connected server has a job token: null while not connected,
/// or for a server too old to have them.
final jobTokenProvider = FutureProvider<bool?>((ref) async {
  final connection = ref.watch(connectionProvider);
  if (connection == null) return null;
  final client = ref.watch(apiClientFactoryProvider)(connection);
  try {
    return await client.jobTokenEnabled();
  } finally {
    client.close();
  }
});

/// Settings → Advanced security: a new main token if it may have leaked,
/// and a separate token for jobs on clusters,
/// which can only add and update runs and data (what a logger does), so a
/// leaked job script or env file can't read, retag or delete what is on the
/// server, nor change a run without that run's own key (kept in the run's
/// folder by the logger that started it). Off by default: one
/// token for everything. Only while connected to a server.
class JobTokenSection extends ConsumerStatefulWidget {
  const JobTokenSection({super.key});

  @override
  ConsumerState<JobTokenSection> createState() => _JobTokenSectionState();
}

class _JobTokenSectionState extends ConsumerState<JobTokenSection> {
  var _busy = false;

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(jobTokenProvider);
    final enabled = state.value;
    final supported = !state.isLoading && !state.hasError && enabled != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          secondary: const Icon(Icons.key_outlined),
          title: const Text('Separate token for jobs'),
          subtitle: Text(switch (state) {
            AsyncValue(isLoading: true) => 'Checking the server…',
            AsyncValue(hasError: true) => "Couldn't ask the server.",
            _ when enabled == null => 'Needs a newer server.',
            _ =>
              'Jobs get a token that can only add and update runs and data: a leaked job '
                  "script can't read your runs, change tags and notes, or delete anything. The "
                  "server's main token stays on your devices.",
          }),
          value: enabled ?? false,
          onChanged: supported && !_busy
              ? (on) => on ? _create(replacing: false) : _turnOff()
              : null,
        ),
        if (enabled ?? false)
          ListTile(
            leading: const Icon(Icons.autorenew),
            title: const Text('New job token'),
            subtitle: const Text('The current one stops working.'),
            enabled: !_busy,
            onTap: () => _create(replacing: true),
          ),
        ListTile(
          leading: const Icon(Icons.lock_reset),
          title: const Text('New main token'),
          subtitle: const Text(
            'If the main token may have leaked: it stops working everywhere, and this device '
            "switches to the new one. Agents' tokens and the job token can go with it.",
          ),
          enabled: supported && !_busy,
          onTap: _rotateMainToken,
        ),
      ],
    );
  }

  Future<void> _rotateMainToken() async {
    final revokeOthers = await showDialog<bool>(
      context: context,
      builder: (_) => const _RotateDialog(),
    );
    if (revokeOthers == null || !mounted) return;
    final connection = ref.read(connectionProvider);
    // Taken now: once the server has a new token, the app needs it, even if
    // Settings was left meanwhile.
    final servers = ref.read(serversProvider.notifier);
    final navigator = Navigator.of(context, rootNavigator: true);
    final result = await _call((client) => client.rotateToken(revokeOthers: revokeOthers));
    if (result == null || connection == null) return;
    final token = result.token;
    final others = switch ((revokeOthers, result.revoked)) {
      (true, true) =>
        " Agents' tokens and the job token were revoked too: make new ones for those you "
            'still use.',
      (true, false) =>
        " This server is too old to revoke agents' tokens and the job token: remove them "
            'yourself (Settings → Agents, and the job token switch above).',
      _ => '',
    };
    final rotated = ServerConnection.parse(connection.address, token);
    if (rotated != null) servers.changeToken(rotated);
    if (!navigator.mounted) return;
    await showDialog<void>(
      context: navigator.context,
      builder: (_) => _TokenDialog(
        title: 'New main token',
        token: token,
        message:
            'This device now uses it. Enter it on your other devices (Settings → Server), and '
            'wherever else the old one was (the token file of a server you start by hand, a job '
            "script without the job token): the old one doesn't work anymore.$others",
      ),
    );
  }

  Future<void> _create({required bool replacing}) async {
    if (replacing &&
        !await _confirm(
          title: 'Make a new job token?',
          message: 'Jobs using the current one are refused until they use the new one.',
          action: 'Make new token',
        )) {
      return;
    }
    if (!mounted) return;
    final navigator = Navigator.of(context, rootNavigator: true);
    final token = await _call((client) => client.createJobToken());
    if (token == null || !navigator.mounted) return;
    await showDialog<void>(
      context: navigator.context,
      builder: (_) => _TokenDialog(
        title: 'Job token',
        token: token,
        message:
            'Use it in place of SOLITON_TOKEN on your clusters and in job scripts, for example in '
            '~/.soliton_env. Then remove the main token from those files: it can still do '
            'everything.',
      ),
    );
  }

  Future<void> _turnOff() async {
    if (!await _confirm(
      title: 'Turn off the job token?',
      message:
          "Jobs using it are refused until they use the server's main token again, which "
          'can do everything.',
      action: 'Turn off',
    )) {
      return;
    }
    await _call((client) => client.deleteJobToken().then((_) => true));
  }

  /// Runs [request] against the server; null (after saying why) if it failed.
  Future<T?> _call<T>(Future<T> Function(ApiClient client) request) async {
    if (!mounted) return null;
    final connection = ref.read(connectionProvider);
    if (connection == null) return null;
    setState(() => _busy = true);
    final container = ProviderScope.containerOf(context, listen: false);
    final client = ref.read(apiClientFactoryProvider)(connection);
    try {
      return await request(client);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(describeError(error).message)));
      }
      return null;
    } finally {
      client.close();
      container.invalidate(jobTokenProvider);
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String action,
  }) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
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

/// Asks before making a new main token, and whether to revoke the agents'
/// tokens and the job token with it: whoever had the old main token could
/// have made some of their own, which a new main token alone leaves working.
/// Pops true or false (revoke them or not), or null when cancelled.
class _RotateDialog extends StatefulWidget {
  const _RotateDialog();

  @override
  State<_RotateDialog> createState() => _RotateDialogState();
}

class _RotateDialogState extends State<_RotateDialog> {
  bool _revokeOthers = false;

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Make a new main token?'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'The current main token stops working at once: on your other devices and in any job '
          'script still using it, until you enter the new one. This device switches by itself.',
        ),
        const SizedBox(height: 8),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          value: _revokeOthers,
          onChanged: (value) => setState(() => _revokeOthers = value ?? false),
          title: const Text("Also revoke agents' tokens and the job token"),
          subtitle: const Text(
            'If someone else had the main token, they could have made these. Agents and jobs '
            'then need new ones.',
          ),
        ),
      ],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      TextButton(
        onPressed: () => Navigator.pop(context, _revokeOthers),
        child: const Text('Make new token'),
      ),
    ],
  );
}

/// A new token, shown this once (the server keeps only its hash), with
/// where to use it.
class _TokenDialog extends StatelessWidget {
  const _TokenDialog({required this.title, required this.token, required this.message});

  final String title;
  final String token;
  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(token, style: AppText.mono(context).copyWith(fontSize: 13)),
            const SizedBox(height: 12),
            Text(message),
            const SizedBox(height: 8),
            Text(
              "It's shown only this once. If you lose it, make a new one.",
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          icon: const Icon(Icons.copy_outlined, size: 18),
          label: const Text('Copy'),
          onPressed: () => copySecret(context, token),
        ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
      ],
    );
  }
}

/// How long a copied token stays on the clipboard.
const secretClipboardTime = Duration(minutes: 1);

/// Copies [secret], then clears the clipboard after [secretClipboardTime]
/// if it still holds it (the clipboard may sync to other devices, and other
/// apps can read it). Not on iOS and macOS: reading the clipboard back there
/// asks the user for permission to paste.
Future<void> copySecret(BuildContext context, String secret) async {
  await Clipboard.setData(ClipboardData(text: secret));
  final clears =
      !kIsWeb &&
      defaultTargetPlatform != TargetPlatform.iOS &&
      defaultTargetPlatform != TargetPlatform.macOS;
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          clears
              ? 'Copied. It leaves the clipboard in a minute.'
              : 'Copied. Copy something else once you have pasted it.',
        ),
      ),
    );
  }
  if (!clears) return;
  Future<void>.delayed(secretClipboardTime, () async {
    final now = await Clipboard.getData(Clipboard.kTextPlain);
    if (now?.text == secret) await Clipboard.setData(const ClipboardData(text: ''));
  }).ignore();
}
