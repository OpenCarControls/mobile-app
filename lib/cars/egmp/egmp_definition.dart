import 'package:flutter/widgets.dart';
import 'package:protobuf/protobuf.dart';

import 'package:open_car_app/cars/egmp/catalog.dart';
import 'package:open_car_app/cars/egmp/constants.g.dart';
import 'package:open_car_app/cars/egmp/hero/egmp_hero.dart';
import 'package:open_car_app/cars/egmp/widgets/debug_controls_drawer.dart';
import 'package:open_car_app/cars/egmp/samples.dart';
import 'package:open_car_app/cars/egmp/stub_transport.dart';
import 'package:open_car_app/cars/egmp/tiles/battery.dart';
import 'package:open_car_app/cars/egmp/tiles/climate.dart';
import 'package:open_car_app/generated/opencar/cars/egmp/v1/egmp.pb.dart';
import 'package:open_car_app/models/command_delivery.dart';
import 'package:open_car_app/models/tile_catalog.dart';
import 'package:open_car_app/models/vehicle_definition.dart';
import 'package:open_car_app/models/vehicle_description.dart';
import 'package:open_car_app/models/vehicle_notifications.dart';
import 'package:open_car_app/providers/command_availability_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/theme/vehicle_skin.dart';
import 'package:open_car_app/transport/car_transport.dart';

class EgmpDefinition implements VehicleDefinition {
  const EgmpDefinition();

  @override
  String get platformName => kPlatformName;

  @override
  int get platformId => kPlatformId;

  @override
  int get canBusCount => kCanBusCount;

  @override
  String get displayName => 'E-GMP';

  @override
  String get platformLabel => 'Hyundai Motor Group E-GMP';

  @override
  VehicleSkin get skin => defaultSkin;

  @override
  String get bleServiceUuid => kBleServiceUuid;

  @override
  String get bleAppToDeviceCharacteristicUuid =>
      kBleAppToDeviceCharacteristicUuid;

  @override
  String get bleDeviceToAppCharacteristicUuid =>
      kBleDeviceToAppCharacteristicUuid;

  @override
  GeneratedMessage decodeBasicState(List<int> bytes) =>
      BasicState.fromBuffer(bytes);

  @override
  GeneratedMessage decodeAdvancedState(List<int> bytes) =>
      AdvancedState.fromBuffer(bytes);

  @override
  CommandDelivery commandDelivery(CommandSet set, List<int> bytes) =>
      switch (set) {
        CommandSet.basic => commandDeliveryOf(
          bytes,
          BasicCommand.fromBuffer,
          kBasicCommandDelivery,
        ),
        CommandSet.advanced => commandDeliveryOf(
          bytes,
          AdvancedCommand.fromBuffer,
          kAdvancedCommandDelivery,
        ),
      };

  @override
  Widget? buildDebugDrawer() => const DebugControlsDrawer();

  @override
  CarTransport? createStubTransport() => StubCarTransport();

  @override
  Widget buildHero(BuildContext context, VehicleSnapshot snapshot) =>
      EgmpHero(snapshot: snapshot);

  @override
  VehicleUnits units(VehicleSnapshot snapshot) => egmpUnits(snapshot);

  @override
  List<EnergyDescription> get energy => [egmpBattery];

  @override
  List<NotificationRule> get notificationRules =>
      energyNotificationRules(egmpBattery);

  @override
  int? drivingSpeedKmh(VehicleSnapshot snapshot) =>
      egmpDrivingSpeedKmh(snapshot);

  @override
  String? statusLine(VehicleSnapshot snapshot) => egmpStatusLine(snapshot);

  @override
  List<TileDefinition> get tiles => egmpTiles;

  @override
  List<TileLayoutEntry> defaultLayout(DashboardTier tier) => switch (tier) {
    DashboardTier.remote => egmpRemoteLayout,
    DashboardTier.bluetooth => egmpBluetoothLayout,
  };

  @override
  ClimateDescription? get climate => egmpClimate;

  @override
  List<({String name, VehicleSnapshot snapshot})> get sampleSnapshots =>
      egmpSamples();
}
