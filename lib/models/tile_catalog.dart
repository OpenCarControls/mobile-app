import 'package:flutter/widgets.dart';
import 'package:protobuf/protobuf.dart';

import 'package:open_car_app/models/vehicle_definition.dart';
import 'package:open_car_app/models/vehicle_description.dart';
import 'package:open_car_app/models/vehicle_history.dart';
import 'package:open_car_app/providers/command_availability_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/widgets/tiles/tile_grid.dart';
import 'package:open_car_app/widgets/tiles/tile_icon.dart';

/// Which tiles a transport can show. Advanced tiles need advanced state or
/// commands, which only Bluetooth carries; over MQTT they are left out.
enum TileTier { basic, advanced }

/// The two dashboard layouts: remote (MQTT) shows basic tiles only, Bluetooth
/// shows both tiers. See `docs/ui.md`.
enum DashboardTier {
  remote({TileTier.basic}),
  bluetooth({TileTier.basic, TileTier.advanced});

  const DashboardTier(this.tileTiers);

  /// The tiles this tier can show.
  final Set<TileTier> tileTiers;
}

/// The layouts a tile can take. Each kind supports a fixed set of sizes; a
/// tile may offer fewer.
enum TileKind {
  command([TileSpan(1, 1), TileSpan(2, 1)]),
  state([TileSpan(1, 1), TileSpan(2, 1), TileSpan(2, 2)]),
  energy([TileSpan(4, 1)]),
  // It grows to 4×3 while climate is on, by itself (see [spanFor]).
  climate([TileSpan(4, 1)]),
  choice([TileSpan(4, 2)]),
  chart([TileSpan(2, 1), TileSpan(2, 2), TileSpan(4, 1), TileSpan(4, 2)]),
  custom([TileSpan(1, 1), TileSpan(2, 1), TileSpan(2, 2), TileSpan(4, 1)]),
  carView([TileSpan(2, 2), TileSpan(4, 2)]);

  const TileKind(this.sizes);

  /// The sizes a tile of this kind can be given.
  final List<TileSpan> sizes;
}

/// A command a tile sends: its key, for availability, and the message, built
/// from the state when tapped (a lock tile locks when unlocked).
@immutable
class TileCommand {
  const TileCommand({
    required this.key,
    required this.build,
    required this.activityName,
  });

  final CommandKey key;
  final GeneratedMessage Function(VehicleSnapshot snapshot) build;

  /// What tapping does, for the connection activity, like "Unlock doors".
  /// Follows the same state as [build].
  final String Function(VehicleSnapshot snapshot) activityName;
}

/// The state a tile shows, from the vehicle state.
@immutable
class TileState {
  const TileState({required this.on, required this.caption});

  /// Gives the tile the accent fill and the icon's "on" look.
  final bool on;

  /// The state in words ("Locked"): the 2×1 caption, and part of the
  /// accessible label ("Doors, locked").
  final String caption;
}

/// The state of a tile the vehicle doesn't report yet.
const kUnknownTileState = TileState(on: false, caption: 'Unknown');

/// A value a state tile shows.
@immutable
class TileValue {
  const TileValue(this.value, {this.unit, this.note});

  /// Splits a formatted quantity ("336 km") at its last space into the value
  /// and the unit.
  factory TileValue.formatted(String formatted, {String? note}) {
    final split = formatted.lastIndexOf(' ');
    if (split < 0) return TileValue(formatted, note: note);
    return TileValue(
      formatted.substring(0, split),
      unit: formatted.substring(split + 1),
      note: note,
    );
  }

  /// The value ("697"), without its unit.
  final String value;

  /// The unit, drawn smaller after the value ("V").
  final String? unit;

  /// A short line under the value at 2×2 ("charging").
  final String? note;

  @override
  String toString() => [value, ?unit, ?note].join(' ');
}

/// One tile a platform offers. The catalog of a vehicle lists every tile it
/// has; a layout picks and orders them.
///
/// Tiles describe data and commands; the shared tile widgets draw them, so
/// every platform looks the same. Chart tiles are the exception: each chart is
/// its own custom tile with its own [ChartTileDefinition.builder].
@immutable
sealed class TileDefinition {
  const TileDefinition({
    required this.id,
    required this.label,
    required this.tier,
    this.icon,
    String? accessibleLabel,
    List<TileSpan>? sizes,
  }) : _accessibleLabel = accessibleLabel,
       _sizes = sizes;

  /// Stable and unique in the catalog: saved layouts reference it.
  final String id;

  /// The tile's one-word title ("Doors").
  final String label;

  final TileTier tier;
  final TileIcon? icon;

  /// For screen readers when [label] is too short to be clear ("Charge port"
  /// for "Port"). Tiles add their state to it.
  String get accessibleLabel => _accessibleLabel ?? label;
  final String? _accessibleLabel;

  TileKind get kind;

  /// The sizes this tile supports, from its [kind]'s.
  List<TileSpan> get sizes => _sizes ?? kind.sizes;
  final List<TileSpan>? _sizes;

  /// The command a tap sends, if any.
  TileCommand? get command => null;

  /// The series the tile draws, which the history records.
  List<HistorySeries> get series => const [];

  /// The span the tile takes at [span] for this state. Only the climate tile
  /// changes it by itself.
  TileSpan spanFor(TileSpan span, VehicleSnapshot snapshot) => span;
}

/// A tile that sends a command when tapped and shows its state by fill and
/// icon. Titled or icon-only; at 2×1 it adds a caption. A custom [content]
/// replaces that face and keeps the command's behaviour.
final class CommandTileDefinition extends TileDefinition {
  const CommandTileDefinition({
    required super.id,
    required super.label,
    required super.tier,
    required super.icon,
    super.accessibleLabel,
    super.sizes,
    required this.command,
    required this.state,
    this.content,
  }) : assert(icon != null);

  @override
  TileKind get kind => TileKind.command;

  @override
  TileIcon get icon => super.icon!;

  @override
  final TileCommand command;

  final TileState Function(VehicleSnapshot snapshot) state;

  /// What the tile shows, when it isn't the icon and title.
  final Widget Function(BuildContext context, CommandTileContent content)?
  content;
}

/// What a custom command tile's [CommandTileDefinition.content] gets.
typedef CommandTileContent = ({
  VehicleSnapshot snapshot,
  VehicleUnits units,
  TileSpan span,
  TileState state,
});

/// A value with a label. 2×1 adds a sparkline of [series]; 2×2 a large value,
/// a note and a chart.
final class StateTileDefinition extends TileDefinition {
  const StateTileDefinition({
    required super.id,
    required super.label,
    required super.tier,
    super.icon,
    super.accessibleLabel,
    super.sizes,
    required this.value,
    this.history,
  });

  @override
  TileKind get kind => TileKind.state;

  /// The value now, or null when unknown (shown as a dash).
  final TileValue? Function(VehicleSnapshot snapshot, VehicleUnits units) value;

  /// What the sparkline and the chart draw.
  final HistorySeries? history;

  @override
  List<HistorySeries> get series => [?history];
}

/// The level, range and charging state of one of the vehicle's energy stores.
final class EnergyTileDefinition extends TileDefinition {
  const EnergyTileDefinition({
    required super.id,
    required super.label,
    required super.tier,
    super.accessibleLabel,
    required this.energy,
  });

  @override
  TileKind get kind => TileKind.energy;

  /// One of the vehicle's [VehicleDefinition.energy] stores.
  final EnergyDescription energy;
}

/// The climate bar, and while climate is on, the target and the extras.
final class ClimateTileDefinition extends TileDefinition {
  const ClimateTileDefinition({
    required super.id,
    required super.label,
    required super.tier,
    super.icon,
    super.accessibleLabel,
    required this.climate,
  });

  /// The span while climate is on: the bar and two rows of panel.
  static const onSpan = TileSpan(4, 3);

  @override
  TileKind get kind => TileKind.climate;

  /// The vehicle's [VehicleDefinition.climate].
  final ClimateDescription climate;

  @override
  TileSpan spanFor(TileSpan span, VehicleSnapshot snapshot) =>
      climate.isOn(snapshot) ?? false ? onSpan : span;
}

/// One setting of a [ChoiceTileDefinition], with the values it can take.
@immutable
class TileChoice {
  const TileChoice({
    required this.id,
    required this.label,
    required this.accessibleLabel,
    required this.options,
    required this.format,
    required this.selected,
    required this.build,
  });

  /// Unique in the tile.
  final String id;

  /// A very short title, beside the values ("AC").
  final String label;

  /// For screen readers and the connection activity ("AC charge limit").
  final String accessibleLabel;

  /// The values offered, in order.
  final List<int> options;

  /// A value as shown ("80%").
  final String Function(int value) format;

  /// The value the vehicle reports, or null when unknown.
  final int? Function(VehicleSnapshot snapshot) selected;

  /// The message that sets a value.
  final GeneratedMessage Function(int value) build;
}

/// Settings with a few values each, all on show: a tap on one sets it. Every
/// value sends the same [choiceCommand], so only the one pressed pulses.
final class ChoiceTileDefinition extends TileDefinition {
  const ChoiceTileDefinition({
    required super.id,
    required super.label,
    required super.tier,
    super.accessibleLabel,
    required this.choiceCommand,
    required this.choices,
  });

  @override
  TileKind get kind => TileKind.choice;

  /// The command the values send, for its availability.
  final CommandKey choiceCommand;

  /// The settings, one row each.
  final List<TileChoice> choices;
}

/// What a chart tile's builder gets.
typedef ChartTileData = ({
  VehicleSnapshot snapshot,
  VehicleUnits units,
  TileSpan span,

  /// The recorded samples of each of the tile's series, by series id.
  Map<String, List<HistorySample>> history,
});

/// A chart, built per chart rather than from one generic graph tile.
final class ChartTileDefinition extends TileDefinition {
  const ChartTileDefinition({
    required super.id,
    required super.label,
    required super.tier,
    super.icon,
    super.accessibleLabel,
    super.sizes,
    required this.series,
    required this.describe,
    required this.builder,
  });

  @override
  TileKind get kind => TileKind.chart;

  @override
  final List<HistorySeries> series;

  /// The current value in words for screen readers ("7.2 kilowatts").
  final String Function(ChartTileData data) describe;

  /// The chart's content, drawn inside the shared tile surface.
  final Widget Function(BuildContext context, ChartTileData data) builder;
}

/// What a custom tile's builder gets.
typedef CustomTileData = ({
  VehicleSnapshot snapshot,
  VehicleUnits units,
  TileSpan span,
});

/// A tile that draws itself, for a layout no shared tile has (two values side
/// by side). Unlike a chart it records no history.
final class CustomTileDefinition extends TileDefinition {
  const CustomTileDefinition({
    required super.id,
    required super.label,
    required super.tier,
    super.icon,
    super.accessibleLabel,
    super.sizes,
    required this.describe,
    required this.builder,
  });

  @override
  TileKind get kind => TileKind.custom;

  /// The current values in words for screen readers ("inside 19.5 °C").
  final String Function(CustomTileData data) describe;

  /// The tile's content, drawn inside the shared tile surface.
  final Widget Function(BuildContext context, CustomTileData data) builder;
}

/// The vehicle's hero as a tile. A placeholder until the hero is built.
final class CarViewTileDefinition extends TileDefinition {
  const CarViewTileDefinition({
    required super.id,
    required super.label,
    required super.tier,
    super.accessibleLabel,
  });

  @override
  TileKind get kind => TileKind.carView;
}

/// A tile in a layout: which tile, at what size.
typedef TileLayoutEntry = ({String tileId, TileSpan span});
