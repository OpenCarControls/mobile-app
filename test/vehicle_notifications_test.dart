import 'package:flutter_test/flutter_test.dart';

import 'package:open_car_app/cars/egmp/egmp_definition.dart';
import 'package:open_car_app/cars/virtual_car/virtual_car_definition.dart';
import 'package:open_car_app/generated/opencar/cars/egmp/v1/egmp.pb.dart';
import 'package:open_car_app/models/vehicle_notifications.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';

typedef _Port = BasicState_ChargePortState;

VehicleSnapshot _egmp({
  int? soc,
  _Port port = _Port.CHARGE_PORT_STATE_CLOSED,
  int? acLimit,
  int? dcLimit,
}) => VehicleSnapshot(
  basicState: BasicState(
    batterySoc: soc,
    chargePortState: port,
    acChargeLimitPercent: acLimit,
    dcChargeLimitPercent: dcLimit,
  ),
  advancedState: AdvancedState(),
);

List<VehicleNotification> _notify(VehicleSnapshot from, VehicleSnapshot to) =>
    evaluateNotificationRules(
      const EgmpDefinition().notificationRules,
      from,
      to,
    );

void main() {
  test('charging that ends at the limit is finished', () {
    final notifications = _notify(
      _egmp(soc: 78, port: _Port.CHARGE_PORT_STATE_AC_CHARGING, acLimit: 80),
      _egmp(soc: 80, port: _Port.CHARGE_PORT_STATE_AC_CONNECTED, acLimit: 80),
    );
    expect(notifications.single.ruleId, 'battery_charging_ended');
    expect(notifications.single.title, 'Charging finished');
    expect(notifications.single.body, 'Battery at 80%.');
  });

  test('charging that ends before the limit stopped', () {
    final notifications = _notify(
      _egmp(soc: 60, port: _Port.CHARGE_PORT_STATE_DC_CHARGING, dcLimit: 90),
      _egmp(soc: 62, port: _Port.CHARGE_PORT_STATE_AC_CONNECTED, acLimit: 100),
    );
    expect(notifications.single.title, 'Charging stopped');
  });

  test('still charging, or never charging, says nothing', () {
    expect(
      _notify(
        _egmp(soc: 50, port: _Port.CHARGE_PORT_STATE_AC_CHARGING),
        _egmp(soc: 60, port: _Port.CHARGE_PORT_STATE_AC_CHARGING),
      ),
      isEmpty,
    );
    expect(_notify(_egmp(soc: 50), _egmp(soc: 49)), isEmpty);
  });

  test('the level falling below 20% notifies once', () {
    final low = _notify(_egmp(soc: 21), _egmp(soc: 19));
    expect(low.single.ruleId, 'battery_low');
    expect(low.single.body, 'Battery at 19%.');
    expect(_notify(_egmp(soc: 19), _egmp(soc: 15)), isEmpty);
    expect(_notify(_egmp(), _egmp(soc: 15)), isEmpty);
  });

  test('the virtual car has no rules', () {
    expect(const VirtualCarDefinition().notificationRules, isEmpty);
  });
}
