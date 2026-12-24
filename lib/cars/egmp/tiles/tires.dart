import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';

import 'package:open_car_app/cars/egmp/state_access.dart';
import 'package:open_car_app/cars/egmp/units.dart';
import 'package:open_car_app/formatting/units.dart';
import 'package:open_car_app/generated/opencar/cars/egmp/v1/egmp.pb.dart';
import 'package:open_car_app/models/tile_catalog.dart';
import 'package:open_car_app/theme/app_text_styles.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/widgets/tiles/state_tile.dart';
import 'package:open_car_app/widgets/tiles/tile_grid.dart';

/// Below this a tire is marked low: about 20% under the 250 kPa (36 psi) on
/// most E-GMP door labels. The car's own warning isn't decoded.
const kLowTirePressureKpa = 200.0;

typedef _Tire = ({String name, double? kpa});

bool _isLow(_Tire tire) => tire.kpa != null && tire.kpa! < kLowTirePressureKpa;

/// The four tires in reading order: front left, front right, rear left, rear
/// right.
List<_Tire> _tires(BasicState b) => [
  (
    name: 'front left',
    kpa: b.hasFrontLeftTirePressureKpa() ? b.frontLeftTirePressureKpa : null,
  ),
  (
    name: 'front right',
    kpa: b.hasFrontRightTirePressureKpa() ? b.frontRightTirePressureKpa : null,
  ),
  (
    name: 'rear left',
    kpa: b.hasRearLeftTirePressureKpa() ? b.rearLeftTirePressureKpa : null,
  ),
  (
    name: 'rear right',
    kpa: b.hasRearRightTirePressureKpa() ? b.rearRightTirePressureKpa : null,
  ),
];

/// The four tire pressures, placed as on the car seen from above, in the unit
/// the car shows them in. Low ones are marked.
final egmpTiresTile = CustomTileDefinition(
  id: 'tires',
  label: 'Tires',
  accessibleLabel: 'Tire pressures',
  tier: TileTier.basic,
  sizes: const [TileSpan(2, 1), TileSpan(2, 2)],
  describe: (data) {
    final b = egmpBasic(data.snapshot);
    final unit = b.displayPressureUnit;
    return [
      for (final tire in _tires(b))
        [
          tire.name,
          switch (tire.kpa) {
            final kpa? => '${formatPressure(kpa, unit)} ${unit.symbol}',
            null => 'unknown',
          },
          if (_isLow(tire)) 'low',
        ].join(' '),
    ].join(', ');
  },
  builder: (context, data) {
    final b = egmpBasic(data.snapshot);
    final tires = _tires(b);
    final unit = b.displayPressureUnit;
    final anyLow = tires.any(_isLow);
    final tokens = context.tokens;
    final label = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'Tires',
          maxLines: 1,
          style: TextStyle(color: tokens.textSecondary),
        ),
        if (anyLow) ...[
          const SizedBox(width: 4),
          Icon(Symbols.warning, size: 16, color: tokens.danger),
        ],
      ],
    );
    final unitText = Text(unit.symbol, style: const TextStyle(fontSize: 13));
    Widget pressure(_Tire tire) => Expanded(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          switch (tire.kpa) {
            final kpa? => formatPressure(kpa, unit),
            null => kNoValue,
          },
          style: AppTextStyles.statValue.copyWith(
            height: 1.1,
            color: _isLow(tire) ? tokens.danger : null,
          ),
        ),
      ),
    );
    final pressures = Column(
      children: [
        for (final row in [tires.sublist(0, 2), tires.sublist(2)])
          Expanded(child: Row(children: [for (final t in row) pressure(t)])),
      ],
    );
    if (data.span.rows >= 2) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [label, unitText],
          ),
          Expanded(child: pressures),
        ],
      );
    }
    return Row(
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [label, unitText],
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: pressures),
      ],
    );
  },
);
