import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../data/providers.dart';
import '../../../models/field_snapshot.dart';
import 'fields_wording.dart';
import '../../../shared/widgets/async_value_view.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/spaced_list_view.dart';
import 'volume_card.dart';
import 'field_heatmap.dart';
import 'images_card.dart';
import 'field_controls.dart';
import 'field_maps.dart';
import 'field_charts.dart';
import 'layer_fields.dart';
import 'validation_card.dart';
import 'curves_cards.dart';

/// Snapshots of the fields a run predicts (e.g. a PDE solution), logged with
/// `run.log_field(...)` and `run.log_rollout(...)`: the prediction, the true
/// field and their difference at any logged step (over time for a rollout,
/// in slices for 3D), the relative L2 error over training, and what each
/// layer makes of the field (`run.capture_layers(...)`).
class FieldsTab extends ConsumerStatefulWidget {
  const FieldsTab({super.key, required this.runId});

  final String runId;

  @override
  ConsumerState<FieldsTab> createState() => _FieldsTabState();
}

class _FieldsTabState extends ConsumerState<FieldsTab> {
  String? _name;

  /// The step shown; null follows the latest one as new snapshots arrive.
  int? _step;

  GridPoint? _point;

  /// The frame of a rollout, and whether it is playing.
  int _frame = 0;
  Timer? _player;

  /// The axis a 3D field is cut across (null: its shortest, so the cut is
  /// as large as it gets: for an (x, y, t) volume, a snapshot in time), and
  /// where along it (null: the middle).
  int? _axis;
  int? _slice;

  /// 3D fields: slices instead of the 3D view.
  bool _sliced = false;

  /// The layer shown large below the filmstrip.
  String? _layer;

  /// The last snapshot loaded, shown while the next one loads (so the
  /// sliders don't flash a spinner at every step).
  FieldSnapshot? _shown;

  @override
  void dispose() {
    _player?.cancel();
    super.dispose();
  }

  void _togglePlay(int frames) {
    if (_player != null) {
      setState(() {
        _player!.cancel();
        _player = null;
      });
      return;
    }
    setState(() {
      if (_frame >= frames - 1) _frame = 0;
      _player = Timer.periodic(const Duration(milliseconds: 160), (timer) {
        if (!mounted) return timer.cancel();
        setState(() {
          final frames = _shown?.frames ?? 1;
          if (_frame >= frames - 1) {
            timer.cancel();
            _player = null;
          } else {
            _frame++;
          }
        });
      });
    });
  }

  void _stopPlaying() {
    _player?.cancel();
    _player = null;
  }

  @override
  Widget build(BuildContext context) {
    return AsyncValueView(
      value: ref.watch(fieldsProvider(widget.runId)),
      onRetry: () => ref.invalidate(fieldsProvider(widget.runId)),
      data: (fields) {
        final usable = [
          for (final f in fields)
            if (f.steps.isNotEmpty) f,
        ];
        // Pictures the script drew (run.log_image), after the fields.
        final images = ref.watch(imagesProvider(widget.runId)).value ?? const [];
        final hasImages = images.any((s) => s.steps.isNotEmpty);
        if (usable.isEmpty) {
          return hasImages
              ? SpacedListView(children: [ImagesCards(runId: widget.runId)])
              : const _NoFields();
        }
        final outputs = [
          for (final f in usable)
            if (f.kind == FieldKind.output) f,
        ];
        final layers = [
          for (final f in usable)
            if (f.kind == FieldKind.layer) f,
        ];
        final weights = [
          for (final f in usable)
            if (f.kind == FieldKind.weights) f,
        ];
        final choices = outputs.isNotEmpty
            ? outputs
            : layers.isNotEmpty
            ? layers
            : weights.isNotEmpty
            ? weights
            : usable;
        final field = choices.firstWhere((f) => f.name == _name, orElse: () => choices.first);
        final index = _stepIndex(field);
        final step = field.steps[index];
        final key = (runId: widget.runId, name: field.name, step: step.step);
        final snapshotValue = ref.watch(fieldSnapshotProvider(key));
        if (snapshotValue.value case final loaded?) _shown = loaded;
        final snapshot = switch (_shown) {
          final s? when s.name == field.name => s,
          _ => null,
        };
        final failed = snapshotValue.hasError && !snapshotValue.isLoading;
        final loading = !failed && (snapshotValue.isLoading || snapshot?.step != step.step);

        return SpacedListView(
          children: [
            if (choices.length > 1)
              _FieldPicker(
                fields: choices,
                selected: field.name,
                onSelected: (name) => setState(() {
                  _stopPlaying();
                  _name = name;
                  _point = null;
                  _frame = 0;
                  _axis = null;
                  _slice = null;
                }),
              ),
            FieldStepCard(
              field: field,
              index: index,
              hasTarget: snapshot?.hasTarget ?? step.stats.isNotEmpty,
              onChanged: (i) =>
                  setState(() => _step = i == field.steps.length - 1 ? null : field.steps[i].step),
            ),
            if (failed)
              _SnapshotError(onRetry: () => ref.invalidate(fieldSnapshotProvider(key)))
            else if (snapshot == null)
              const SectionCard(
                child: SizedBox(height: 240, child: Center(child: CircularProgressIndicator())),
              )
            else
              ..._snapshotViews(snapshot, loading),
            if (field.steps.any((s) => s.relL2 != null)) ErrorOverTrainingChart(field: field),
            if (snapshot?.spectrum case final spectrum?)
              FieldSpectrumCard(snapshot: snapshot!, spectrum: spectrum),
            ValidationCard(
              runId: widget.runId,
              field: field.name,
              atStep: step.step,
              worstFields: [
                for (final f in usable)
                  if (f.kind == FieldKind.worst && f.worstOf == field.name) f,
              ],
            ),
            // A simulation shows its curves on its Diagnostics tab instead.
            if (FieldsWording.of(context).compares) CurvesCards(runId: widget.runId),
            if (hasImages) ImagesCards(runId: widget.runId),
            if (outputs.isNotEmpty && layers.isNotEmpty)
              LayerFieldsCard(
                runId: widget.runId,
                layers: layers,
                atStep: step.step,
                selected: _layer,
                onSelected: (layer) => setState(() => _layer = _layer == layer ? null : layer),
              ),
            if (choices != weights && weights.isNotEmpty)
              LayerFieldsCard(
                runId: widget.runId,
                layers: weights,
                atStep: step.step,
                selected: _layer,
                onSelected: (layer) => setState(() => _layer = _layer == layer ? null : layer),
                title: 'Fourier weights',
                description:
                    'How large each layer\'s learned Fourier weights are, by mode (|w| '
                    'averaged over channels; low modes at the top left). Still large at '
                    'the edge: more modes may help.',
                arrows: false,
              ),
          ],
        );
      },
    );
  }

  /// The index of the step shown: [_step] if it was logged, else the latest.
  int _stepIndex(FieldSummary field) {
    if (_step == null) return field.steps.length - 1;
    final i = field.steps.indexWhere((s) => s.step == _step);
    return i < 0 ? field.steps.length - 1 : i;
  }

  List<Widget> _snapshotViews(FieldSnapshot snapshot, bool loading) {
    final frame = _frame.clamp(0, snapshot.frames - 1);
    final frameControls = snapshot.isRollout
        ? FieldFrameControls(
            snapshot: snapshot,
            frame: frame,
            playing: _player != null,
            onPlay: () => _togglePlay(snapshot.frames),
            onChanged: (f) => setState(() {
              _stopPlaying();
              _frame = f;
            }),
          )
        : null;
    final rolloutError = switch (snapshot.frameStats[FieldStatKeys.relL2]) {
      final errors? => RolloutErrorChart(snapshot: snapshot, errors: errors, frame: frame),
      null => null,
    };

    if (snapshot.dimensions == 1 && !snapshot.isRollout) return _lineCharts(snapshot, frame: 0);

    final List<Widget> views;
    if (snapshot.dimensions == 1) {
      // A 1D rollout: space-time maps, then the current frame as lines.
      views = [
        FieldMapsCard(
          snapshot: snapshot,
          planes: (data) => snapshot.spaceTime(data),
          subtitle:
              'Time runs down, from t = ${formatFieldTime(snapshot.times.first)} '
              'to ${formatFieldTime(snapshot.times.last)}',
          loading: loading,
          point: _point,
          onSelect: (p) => setState(() {
            _stopPlaying();
            _point = p;
            _frame = p.row;
          }),
          describePoint: (p) =>
              't = ${formatFieldTime(snapshot.times[p.row.clamp(0, snapshot.frames - 1)])}, '
              '${describeFieldPoint(snapshot, {0: p.column})}',
          axesNote: fieldAxesNote(snapshot, columnAxis: 0, rows: 'time'),
          markedRow: frame,
          // Few frames of many points: stretch time so the map is readable.
          aspectRatio: (snapshot.shape.single / snapshot.frames).clamp(0.5, 1.6),
        ),
        ?frameControls,
        ..._lineCharts(snapshot, frame: frame),
      ];
    } else {
      final axis = (_axis ?? shortestAxis(snapshot.shape)).clamp(0, snapshot.dimensions - 1);
      final slice = (_slice ?? snapshot.shape[axis] ~/ 2).clamp(0, snapshot.shape[axis] - 1);
      final toggle = VolumeViewToggle(
        sliced: _sliced,
        onChanged: (v) => setState(() => _sliced = v),
      );
      if (snapshot.dimensions == 3 && !_sliced) {
        return [
          toggle,
          ?frameControls,
          VolumeCard(snapshot: snapshot, frame: frame, playing: _player != null, loading: loading),
          ?rolloutError,
          if (snapshot.isRollout) FieldPhysicsCard(snapshot: snapshot),
        ];
      }
      views = [
        if (snapshot.dimensions == 3) toggle,
        if (snapshot.dimensions == 3)
          FieldSliceControls(
            shape: snapshot.shape,
            axis: axis,
            index: slice,
            onAxis: (a) => setState(() {
              _axis = a;
              _slice = null;
              _point = null;
            }),
            onIndex: (i) => setState(() => _slice = i),
          ),
        ?frameControls,
        FieldMapsCard(
          snapshot: snapshot,
          planes: (data) => snapshot.plane(data, frame: frame, axis: axis, index: slice),
          subtitle: [
            if (snapshot.isRollout) 't = ${formatFieldTime(snapshot.times[frame])}',
            if (snapshot.dimensions == 3)
              'slice ${slice + 1} of ${snapshot.shape[axis]} across '
                  '${snapshot.domain.isEmpty ? 'axis $axis' : describeFieldPoint(snapshot, {axis: slice})}',
          ].join(' · '),
          loading: loading,
          point: _point,
          onSelect: (p) => setState(() => _point = p),
          describePoint: (p) {
            if (snapshot.dimensions == 2) {
              return describeFieldPoint(snapshot, {0: p.row, 1: p.column});
            }
            final (rowAxis, columnAxis) = fieldPlaneAxes(axis);
            return describeFieldPoint(snapshot, {
              axis: slice,
              rowAxis: p.row,
              columnAxis: p.column,
            });
          },
          axesNote: snapshot.dimensions == 2
              ? fieldAxesNote(snapshot, rowAxis: 0, columnAxis: 1)
              : fieldAxesNote(
                  snapshot,
                  rowAxis: fieldPlaneAxes(axis).$1,
                  columnAxis: fieldPlaneAxes(axis).$2,
                ),
        ),
      ];
    }
    return [...views, ?rolloutError, if (snapshot.isRollout) FieldPhysicsCard(snapshot: snapshot)];
  }

  List<Widget> _lineCharts(FieldSnapshot snapshot, {required int frame}) =>
      fieldLineCharts(snapshot, frame: frame, prediction: FieldsWording.of(context).prediction);
}

class _NoFields extends StatelessWidget {
  const _NoFields();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.grid_on, size: 40, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              FieldsWording.of(context).compares
                  ? 'This run logs no fields'
                  : 'This simulation logs no fields',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              FieldsWording.of(context).compares
                  ? 'To see a predicted field next to the true one, log snapshots with '
                        'run.log_field("u", prediction, target), or a rollout with '
                        'run.log_rollout. Any plot of your own: run.log_image(name, figure).'
                  : 'To see its fields, log snapshots with sim.log_field("u", u), or several '
                        'times at once with sim.log_rollout. Any plot of your own: '
                        'sim.log_image(name, figure).',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FieldPicker extends StatelessWidget {
  const _FieldPicker({required this.fields, required this.selected, required this.onSelected});

  final List<FieldSummary> fields;
  final String selected;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      for (final field in fields)
        ChoiceChip(
          avatar: switch (field) {
            FieldSummary(isRollout: true) => const Icon(Icons.movie_outlined, size: 18),
            FieldSummary(shape: [_, _, _]) => const Icon(Icons.view_in_ar_outlined, size: 18),
            _ => null,
          },
          label: Text(field.label),
          tooltip: [
            if (field.isRollout) 'Rollout of ${field.frames} frames',
            '${field.shape.length}D, ${field.shape.join(' × ')}',
          ].join(', '),
          selected: field.name == selected,
          onSelected: (_) => onSelected(field.name),
        ),
    ],
  );
}

class _SnapshotError extends StatelessWidget {
  const _SnapshotError({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => SectionCard(
    child: Row(
      children: [
        const Expanded(child: Text("Couldn't load this snapshot.")),
        TextButton(onPressed: onRetry, child: const Text('Retry')),
      ],
    ),
  );
}
