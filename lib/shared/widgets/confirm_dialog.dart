import 'package:material_ui/material_ui.dart';

/// Asks a yes-or-no question: Cancel, or a button named [action] ([filled]
/// when it takes something away). Closing it counts as no.
Future<bool> confirm(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
  bool filled = false,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) {
        void yes() => Navigator.pop(context, true);
        return AlertDialog(
          scrollable: true, // Long questions on a short window.
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            if (filled)
              FilledButton(onPressed: yes, child: Text(action))
            else
              TextButton(onPressed: yes, child: Text(action)),
          ],
        );
      },
    ) ??
    false;

extension Say on ScaffoldMessengerState {
  /// Shows [message] at the bottom, in place of the one showing.
  void say(String message) => this
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}
