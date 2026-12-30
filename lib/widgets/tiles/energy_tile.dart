import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_symbols_icons/symbols.dart';

import 'package:open_car_app/formatting/units.dart';
import 'package:open_car_app/models/tile_catalog.dart';
import 'package:open_car_app/models/vehicle_description.dart';
import 'package:open_car_app/providers/command_availability_provider.dart';
import 'package:open_car_app/providers/expanded_tiles_provider.dart';
import 'package:open_car_app/theme/app_text_styles.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/widgets/tiles/charge_limit_slider.dart';
import 'package:open_car_app/widgets/tiles/state_tile.dart';
import 'package:open_car_app/widgets/tiles/tile_context.dart';
import 'package:open_car_app/widgets/tiles/tile_surface.dart';

/// The Battery or Fuel tile: the level bar with a tick at the charge limit,
/// over a line that depends on the state. Idle, it gives the level and the
/// range; charging, the power and the time to the limit; exporting (V2L), the
/// power going out.
///
/// When the vehicle has charge limits to set, a tap opens the tile
/// ([EnergyTileDefinition.expandedSpan]): the AC limit slides above the bar
/// and the DC one below it, on the bar's own scale.
class EnergyTile extends ConsumerWidget {
  const EnergyTile({super.key, required this.tile, required this.data});

  final EnergyTileDefinition tile;
  final TileContext data;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = context.tokens;
    final snapshot = data.snapshot;
    final energy = tile.energy;
    final level = energy.levelPercent(snapshot);
    final range = energy.rangeKm(snapshot);
    final status = energy.status?.call(snapshot) ?? const EnergyStatus();
    final levelText = level == null ? kNoValue : '$level%';
    final rangeText = range == null
        ? null
        : formatRange(range, data.units.distance);
    final power = status.powerWatts;

    final (
      String headline,
      String? detail,
      bool accent,
    ) = switch (status.flow) {
      EnergyFlow.idle => (
        [levelText, ?rangeText].join(' · '),
        tile.label,
        false,
      ),
      EnergyFlow.charging => (
        ['Charging', if (power != null) formatKilowatts(power)].join(' · '),
        status.timeText,
        true,
      ),
      EnergyFlow.exporting => (
        ['Exporting', if (power != null) formatKilowatts(power)].join(' · '),
        levelText,
        true,
      ),
    };

    final spoken = [
      tile.accessibleLabel,
      if (level != null) '$level percent' else 'level unknown',
      ?rangeText,
      if (status.flow != EnergyFlow.idle) headline.toLowerCase(),
      if (status.flow == EnergyFlow.charging) ?detail,
      if (status.limitPercent case final limit?) 'limit $limit percent',
    ].join(', ');

    final limits = tile.chargeLimits;
    final canOpen =
        limits != null &&
        ref.watch(commandUiStateProvider(limits.command)) !=
            CommandUiState.hidden;
    final open = canOpen && data.expanded.contains(tile.id);
    void toggle() => ref.read(expandedTilesProvider.notifier).toggle(tile.id);

    final header = Row(
      children: [
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  headline,
                  style: AppTextStyles.statValue.copyWith(
                    color: accent ? tokens.accent : null,
                  ),
                ),
                if (detail != null) ...[
                  const SizedBox(width: 12),
                  Text(detail, style: TextStyle(color: tokens.textSecondary)),
                ],
              ],
            ),
          ),
        ),
        if (canOpen)
          Icon(
            open ? Symbols.expand_less : Symbols.expand_more,
            size: 20,
            color: tokens.textSecondary,
          ),
      ],
    );

    // Closed, the whole tile opens it; open, the top row closes it.
    Widget toggles(Widget child) => Semantics(
      container: true,
      label: spoken,
      button: canOpen ? true : null,
      expanded: canOpen ? open : null,
      onTap: canOpen ? toggle : null,
      excludeSemantics: true,
      child: canOpen
          ? GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: toggle,
              child: child,
            )
          : child,
    );

    if (open) {
      // Follows the text size like the grid's rows, which it fills: 4×2.
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final sliderHeight = 42 * scale + 4;
      Widget slider(ChargeCurrent current) => SizedBox(
        height: sliderHeight,
        child: ChargeLimitSlider(
          id: '${tile.id}.limit.${current.name}',
          current: current,
          limits: limits,
          snapshot: snapshot,
          above: current == ChargeCurrent.ac,
          barHeight: _LevelBar.openHeight,
        ),
      );
      return TileSurface(
        padding: EdgeInsets.zero,
        child: SingleChildScrollView(
          // The sliders are cut off while the tile grows, not laid out smaller.
          physics: const NeverScrollableScrollPhysics(),
          // Inside, as a handle at 100% goes a little into it.
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(height: 44 * scale, child: toggles(header)),
              Stack(
                alignment: Alignment.center,
                children: [
                  _LevelBar(
                    level: level,
                    height: _LevelBar.openHeight,
                    stops: limits.options,
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      slider(ChargeCurrent.ac),
                      slider(ChargeCurrent.dc),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return toggles(
      TileSurface(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            Flexible(child: header),
            const SizedBox(height: 6),
            _LevelBar(level: level, limit: status.limitPercent),
          ],
        ),
      ),
    );
  }
}

/// The level as a bar on the outline track, with a tick at the [limit] and a
/// dot at each of the [stops].
class _LevelBar extends StatelessWidget {
  const _LevelBar({
    required this.level,
    this.limit,
    this.height = 6,
    this.stops = const [],
  });

  final int? level;
  final int? limit;
  final double height;

  /// In percent.
  final List<int> stops;

  /// The height between the sliders.
  static const openHeight = 8.0;
  static const _stopSize = 3.0;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final radius = BorderRadius.circular(height / 2);
    return SizedBox(
      height: height + 6,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          return Stack(
            alignment: Alignment.centerLeft,
            children: [
              Container(
                height: height,
                decoration: BoxDecoration(
                  color: tokens.outline,
                  borderRadius: radius,
                ),
              ),
              if (level case final level?)
                Container(
                  height: height,
                  width: width * level.clamp(0, 100) / 100,
                  decoration: BoxDecoration(
                    color: tokens.accent,
                    borderRadius: radius,
                  ),
                ),
              for (final stop in stops)
                if (stop < 100)
                  Positioned(
                    left: width * stop / 100 - _stopSize / 2,
                    child: Container(
                      width: _stopSize,
                      height: _stopSize,
                      decoration: BoxDecoration(
                        color: tokens.text,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              if (limit case final limit? when limit > 0 && limit < 100)
                Positioned(
                  left: width * limit / 100 - 1,
                  top: 0,
                  bottom: 0,
                  child: Container(width: 2, color: tokens.text),
                ),
            ],
          );
        },
      ),
    );
  }
}
