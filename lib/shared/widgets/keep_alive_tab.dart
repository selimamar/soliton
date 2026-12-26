import 'package:material_ui/material_ui.dart';

/// Keeps a tab alive while it is off screen, so switching tabs keeps its
/// scroll position and its (auto-disposed) data. Live updates don't reload
/// a hidden tab: without tickers its providers pause, and catch up when
/// it's back.
class KeepAliveTab extends StatefulWidget {
  const KeepAliveTab({super.key, required this.index, required this.child});

  /// Which tab of the [DefaultTabController] this is.
  final int index;
  final Widget child;

  @override
  State<KeepAliveTab> createState() => _KeepAliveTabState();
}

class _KeepAliveTabState extends State<KeepAliveTab> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final tabs = DefaultTabController.of(context);
    return ListenableBuilder(
      listenable: tabs,
      builder: (context, child) => TickerMode(enabled: tabs.index == widget.index, child: child!),
      child: widget.child,
    );
  }
}
