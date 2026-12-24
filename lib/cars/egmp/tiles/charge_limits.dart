import 'package:open_car_app/cars/egmp/command_ids.dart';
import 'package:open_car_app/cars/egmp/state_access.dart';
import 'package:open_car_app/generated/opencar/cars/egmp/v1/egmp.pb.dart';
import 'package:open_car_app/models/tile_catalog.dart';

typedef _Charger = ChargeLimitCommand_ChargerType;

/// The limits the car's own settings offer; the device refuses others.
const _limits = [50, 60, 70, 80, 90, 100];

BasicCommand _setLimit(_Charger charger, int percent) => BasicCommand(
  chargeLimitCommand: ChargeLimitCommand(
    chargerType: charger,
    limitPercent: percent,
  ),
);

/// The AC and DC charge limits. The device answers once the car reports the
/// new limit, so the button pressed pulses until then.
final egmpChargeLimitsTile = ChoiceTileDefinition(
  id: 'charge_limits',
  label: 'Charge limits',
  tier: TileTier.basic,
  choiceCommand: kChargeLimitCommand,
  choices: [
    TileChoice(
      id: 'ac',
      label: 'AC',
      accessibleLabel: 'AC charge limit',
      options: _limits,
      format: (percent) => '$percent%',
      selected: (s) => egmpBasic(s).hasAcChargeLimitPercent()
          ? egmpBasic(s).acChargeLimitPercent
          : null,
      build: (percent) => _setLimit(_Charger.CHARGER_TYPE_AC, percent),
    ),
    TileChoice(
      id: 'dc',
      label: 'DC',
      accessibleLabel: 'DC charge limit',
      options: _limits,
      format: (percent) => '$percent%',
      selected: (s) => egmpBasic(s).hasDcChargeLimitPercent()
          ? egmpBasic(s).dcChargeLimitPercent
          : null,
      build: (percent) => _setLimit(_Charger.CHARGER_TYPE_DC, percent),
    ),
  ],
);
