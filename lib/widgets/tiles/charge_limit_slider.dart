import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/models/vehicle_description.dart';
import 'package:open_car_app/providers/command_availability_provider.dart';
import 'package:open_car_app/providers/pending_command_controls_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/theme/app_text_styles.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/widgets/tiles/command_control.dart';
import 'package:open_car_app/widgets/tiles/state_tile.dart';
import 'package:open_car_app/widgets/tiles/tile_context.dart';

const _handleWidth = 58.0;
const _handleHeight = 56.0;

/// Between the handle and the level bar.
const _pointerLength = 10.0;
const _pointerWidth = 3.0;

/// How far past the bar's end the handle can go, so that the pointer meets its
/// flat side at 100%. Less than the tile's padding.
const _handleOverhang = 10.0;
const _snapDuration = Duration(milliseconds: 120);
const _failureDuration = Duration(milliseconds: 1500);

/// One charge limit: a handle on one side of the level bar, pointing at the
/// limit on the bar's 0 to 100% scale. It slides between the limits the
/// vehicle accepts.
///
/// Dragging moves it from anywhere in its area, by as much as the finger
/// moves, and letting go sends the limit. A tap does nothing, so that a stray
/// one can't change the limit. The handle stays where it was left, pulsing,
/// until the vehicle answers, then shows what the vehicle reports: if it
/// didn't accept, the handle goes back and is red for a moment.
class ChargeLimitSlider extends ConsumerStatefulWidget {
  const ChargeLimitSlider({
    super.key,
    required this.id,
    required this.current,
    required this.limits,
    required this.snapshot,
    required this.above,
    required this.barHeight,
  });

  /// What is pending while a limit is being set.
  final String id;
  final ChargeCurrent current;
  final ChargeLimitsDescription limits;
  final VehicleSnapshot snapshot;

  /// Whether the slider is above the bar, whose middle is at this widget's
  /// bottom edge, or below it.
  final bool above;
  final double barHeight;

  @override
  ConsumerState<ChargeLimitSlider> createState() => _ChargeLimitSliderState();
}

class _ChargeLimitSliderState extends ConsumerState<ChargeLimitSlider> {
  /// The limit being chosen or sent; null to show the vehicle's.
  int? _chosen;

  /// Where the handle would be without snapping, in percent, during a drag.
  double? _dragPercent;
  double _lastLongPressX = 0;

  bool _failed = false;
  Timer? _failure;

  List<int> get _options => widget.limits.options;
  int? get _reported => widget.limits.percent(widget.snapshot, widget.current);
  String get _name => '${widget.current.label} charge limit';

  bool get _enabled =>
      ref.read(commandUiStateProvider(widget.limits.command)) ==
      CommandUiState.enabled;
  bool get _pending =>
      ref.read(pendingCommandControlsProvider).contains(widget.id);

  @override
  void dispose() {
    _failure?.cancel();
    super.dispose();
  }

  int _snap(double percent) => _options.reduce(
    (a, b) => (b - percent).abs() < (a - percent).abs() ? b : a,
  );

  void _dragStart() {
    if (!_enabled || _pending) return;
    _dragPercent = (_reported ?? _options.first).toDouble();
  }

  void _dragBy(double dx, double width) {
    final from = _dragPercent;
    if (from == null) return;
    _dragPercent = from + dx / width * 100;
    final chosen = _snap(_dragPercent!);
    if (chosen == (_chosen ?? _reported)) return;
    HapticFeedback.selectionClick();
    setState(() => _chosen = chosen);
  }

  void _dragEnd() {
    // Greyed out, letting go says why.
    if (!_enabled) {
      _explain();
      return;
    }
    if (_dragPercent == null) return;
    _dragPercent = null;
    final chosen = _chosen;
    if (chosen == null) return;
    if (chosen == _reported) {
      setState(() => _chosen = null);
      return;
    }
    _set(chosen);
  }

  void _dragCancel() {
    if (_dragPercent == null) return;
    _dragPercent = null;
    setState(() => _chosen = null);
  }

  /// Sends nothing: the device doesn't accept the command.
  void _explain() => _set(_reported ?? _options.first);

  Future<void> _set(int percent) async {
    if (_pending) return;
    if (_enabled) setState(() => _chosen = percent);
    final limits = widget.limits;
    final sender = ref.read(tileCommandSenderProvider);
    final sent = await sendFromControl(
      context,
      ref,
      id: widget.id,
      command: limits.command,
      send: () => sender(limits.command, limits.build(widget.current, percent)),
      activityName: 'Set $_name to $percent%',
    );
    if (!mounted) return;
    setState(() {
      _chosen = null;
      _failed = sent == false;
    });
    _failure?.cancel();
    if (!_failed) return;
    _failure = Timer(_failureDuration, () => setState(() => _failed = false));
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final enabled =
        ref.watch(commandUiStateProvider(widget.limits.command)) ==
        CommandUiState.enabled;
    final pending = ref.watch(
      pendingCommandControlsProvider.select((ids) => ids.contains(widget.id)),
    );
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final value = _chosen ?? _reported;
    final active = enabled && !pending;

    // The next limits, for screen readers. An unknown one starts from below.
    final lower = value == null
        ? null
        : _options.where((o) => o < value).lastOrNull;
    final higher = _options.where((o) => o > (value ?? 0)).firstOrNull;
    String? percent(int? value) => value == null ? null : '$value%';

    final color = _failed ? tokens.danger : tokens.accentContainer;
    final onColor = _failed ? tokens.onDanger : tokens.onAccentContainer;
    final border = _failed ? tokens.danger : tokens.accent;

    return Semantics(
      container: true,
      slider: true,
      label: [
        _name,
        if (pending) 'sending' else if (!enabled) 'not available',
      ].join(', '),
      value: percent(value) ?? 'unknown',
      increasedValue: active ? percent(higher) : null,
      decreasedValue: active ? percent(lower) : null,
      onIncrease: active && higher != null ? () => _set(higher) : null,
      onDecrease: active && lower != null ? () => _set(lower) : null,
      onTap: enabled ? null : _explain,
      excludeSemantics: true,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final handleWidth = _handleWidth * scale;
          final x = width * (value ?? _options.first) / 100;
          final left = (x - handleWidth / 2).clamp(
            0.0,
            width - handleWidth + _handleOverhang,
          );
          final duration = reduceMotion ? Duration.zero : _snapDuration;
          final barEdge = widget.barHeight / 2;

          final pointer = AnimatedPositioned(
            duration: duration,
            left: (x - _pointerWidth / 2).clamp(0.0, width - _pointerWidth),
            top: widget.above ? null : barEdge,
            bottom: widget.above ? barEdge : null,
            width: _pointerWidth,
            height: _pointerLength + _handleHeight * scale / 2,
            child: ColoredBox(color: border),
          );
          final handle = AnimatedPositioned(
            duration: duration,
            left: left,
            top: widget.above ? null : barEdge + _pointerLength,
            bottom: widget.above ? barEdge + _pointerLength : null,
            width: handleWidth,
            height: _handleHeight * scale,
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: color,
                shape: tokens.radiusSmall.shape(
                  side: BorderSide(color: border, width: 1.5),
                ),
              ),
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text.rich(
                    TextSpan(
                      text: '${widget.current.label}\n',
                      style: AppTextStyles.buttonTitle.copyWith(color: onColor),
                      children: [
                        TextSpan(
                          text: percent(value) ?? kNoValue,
                          style: AppTextStyles.statValue,
                        ),
                      ],
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ),
          );

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            // The handle stays under the finger from where it touched.
            dragStartBehavior: DragStartBehavior.down,
            onTap: enabled ? null : _explain,
            onHorizontalDragStart: (_) => _dragStart(),
            onHorizontalDragUpdate: (d) => _dragBy(d.delta.dx, width),
            onHorizontalDragEnd: (_) => _dragEnd(),
            onHorizontalDragCancel: _dragCancel,
            // Holding the handle before moving it is a drag too: without this
            // the grid would take it, to move the tile.
            onLongPressStart: (_) {
              _lastLongPressX = 0;
              _dragStart();
            },
            onLongPressMoveUpdate: (d) {
              final dx = d.localOffsetFromOrigin.dx;
              _dragBy(dx - _lastLongPressX, width);
              _lastLongPressX = dx;
            },
            onLongPressEnd: (_) => _dragEnd(),
            child: PendingPulse(
              active: pending && !reduceMotion,
              child: Opacity(
                opacity: enabled ? 1 : kUnavailableOpacity,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [pointer, handle],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
