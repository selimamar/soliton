import '../../app/theme.dart';
import '../../models/run.dart';
import '../../shared/formatters.dart';
import 'farm_settings.dart';

// The farm is drawn in two layers: the scene (grass, coop, nest, pond,
// trees), painted once per size and style, and the creatures (ducks, eggs,
// shell shards, labels), repainted every frame. Shapes are drawn in a duck's
// own coordinates, feet at the origin and facing right, about 50 units tall.

/// How a duck or an egg is labelled in the figure: (a), (b)… in Ink, 01,
/// 02… in Lab, nothing in Paper.
String? farmLabel(AppStyle style, int index) => switch (style) {
  AppStyle.paper => null,
  AppStyle.ink => index < 26 ? '(${String.fromCharCode(0x61 + index)})' : '(${index + 1})',
  AppStyle.lab => (index + 1).toString().padLeft(2, '0'),
};

/// What a screen reader says for [run] on the farm, a finished one being
/// [animal].
String farmSemanticsLabel(Run run, {FarmAnimal animal = FarmAnimal.duck}) {
  final kind = switch (run.status) {
    RunStatus.queued => 'egg not yet laid, queued',
    RunStatus.finished => animal.label.toLowerCase(),
    RunStatus.live => 'egg, ${(run.progress * 100).round()}% trained',
    RunStatus.crashed => 'cracked egg, crashed',
  };
  final params = run.parameterCount > 0 ? ', ${formatCount(run.parameterCount)} parameters' : '';
  return '${run.name}, $kind$params';
}
