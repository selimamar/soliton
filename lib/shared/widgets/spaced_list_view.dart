import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'style_decor.dart';

/// Content wider than this is centred, so cards don't stretch across tablets
/// and desktop windows.
const maxContentWidth = 720.0;

/// [padding] plus the horizontal space that centres a [maxContentWidth]
/// column in [width]. The list itself stays full width, so it still scrolls
/// from anywhere in the window and its scrollbar stays at the edge.
///
/// [safeArea] (`MediaQuery.paddingOf`) keeps the last item clear of an
/// iPhone's home indicator or Android's gesture bar, and the sides clear of
/// a notch in landscape: a list given its own padding doesn't add it.
EdgeInsetsGeometry centeredPadding(
  double width,
  EdgeInsetsGeometry padding, {
  EdgeInsets safeArea = EdgeInsets.zero,
}) {
  final extra = math.max(0.0, (width - maxContentWidth) / 2);
  return padding.add(
    EdgeInsets.fromLTRB(
      math.max(extra, safeArea.left),
      0,
      math.max(extra, safeArea.right),
      safeArea.bottom,
    ),
  );
}

/// A padded [ListView] with equal vertical spacing between its children,
/// centred at [maxContentWidth] on wide screens.
class SpacedListView extends StatelessWidget {
  const SpacedListView({
    super.key,
    required this.children,
    this.spacing = 12,
    this.padding = const EdgeInsets.all(16),
    this.physics,
  });

  final List<Widget> children;
  final double spacing;
  final EdgeInsetsGeometry padding;
  final ScrollPhysics? physics;

  @override
  Widget build(BuildContext context) {
    return StyleBackground(
      child: LayoutBuilder(
        builder: (context, constraints) => ListView.separated(
          padding: centeredPadding(
            constraints.maxWidth,
            padding,
            safeArea: MediaQuery.paddingOf(context),
          ),
          physics: physics,
          itemCount: children.length,
          separatorBuilder: (context, index) => SizedBox(height: spacing),
          itemBuilder: (context, index) => children[index],
        ),
      ),
    );
  }
}

/// A padded [ListView] of cards that bring their own spacing, in a column of
/// at most [maxContentWidth]. Only the children near the screen are built.
class CenteredListView extends StatelessWidget {
  const CenteredListView({super.key, required this.children, this.top = 16});

  final List<Widget> children;

  /// The space above the first child.
  final double top;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final side = math.max(16.0, (constraints.maxWidth - maxContentWidth) / 2);
      return ListView(padding: EdgeInsets.fromLTRB(side, top, side, 16), children: children);
    },
  );
}
