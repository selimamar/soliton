import 'package:material_ui/material_ui.dart';

import 'section_card.dart';

/// A [header] that opens and closes [child] below it when tapped, with a
/// chevron that turns. Closed to start unless [initiallyOpen].
class FoldOpen extends StatefulWidget {
  const FoldOpen({
    super.key,
    required this.header,
    this.openHeader,
    required this.child,
    required this.label,
    this.initiallyOpen = false,
    this.headerPadding = EdgeInsets.zero,
  });

  final Widget header;

  /// The header while open, if not [header] (e.g. without a summary that
  /// [child] repeats).
  final Widget? openHeader;
  final Widget child;

  /// What it holds, for screen readers, e.g. "Compute by project".
  final String label;
  final bool initiallyOpen;
  final EdgeInsetsGeometry headerPadding;

  @override
  State<FoldOpen> createState() => _FoldOpenState();
}

class _FoldOpenState extends State<FoldOpen> {
  late var _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          button: true,
          expanded: _open,
          label: widget.label,
          hint: _open ? 'Hides it' : 'Shows it',
          child: InkWell(
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              padding: widget.headerPadding,
              child: Row(
                children: [
                  Expanded(child: _open ? widget.openHeader ?? widget.header : widget.header),
                  const SizedBox(width: 8),
                  ExcludeSemantics(
                    child: AnimatedRotation(
                      turns: _open ? 0.5 : 0,
                      duration: const Duration(milliseconds: 200),
                      child: Icon(Icons.expand_more, color: scheme.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          alignment: Alignment.topCenter,
          child: _open ? widget.child : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

/// A [SectionCard] that shows only its [title] (and [summary]) until it's
/// tapped open; tapped again, it closes.
class FoldingCard extends StatelessWidget {
  const FoldingCard({super.key, required this.title, this.summary, required this.child});

  final String title;

  /// One line under the title, e.g. what the card would show.
  final String? summary;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SectionCard(
      padding: EdgeInsets.zero,
      child: FoldOpen(
        label: title,
        headerPadding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
        header: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SectionLabel(title),
            if (summary case final summary?) ...[
              const SizedBox(height: 4),
              Text(
                summary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
        child: Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 16), child: child),
      ),
    );
  }
}
