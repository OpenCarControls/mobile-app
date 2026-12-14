/// Notifications from the last-known state: each vehicle definition declares
/// rules that compare two states of its basic state and say what changed.
/// The background check (`lib/background/state_check.dart`) evaluates them on
/// each retained state it reads.
library;

import 'package:open_car_app/models/vehicle_description.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';

/// A notification a rule raises.
class VehicleNotification {
  const VehicleNotification({
    required this.ruleId,
    required this.title,
    required this.body,
  });

  /// The rule that raised it. A newer notification of the same rule for the
  /// same vehicle replaces the older one.
  final String ruleId;

  final String title;
  final String body;

  @override
  String toString() => '$ruleId: $title, $body';
}

/// One watched change of a vehicle's basic state.
class NotificationRule {
  const NotificationRule({required this.id, required this.evaluate});

  /// Stable and unique among the vehicle's rules.
  final String id;

  /// What to notify about going from [previous] to [current], or null when
  /// nothing this rule watches changed.
  final VehicleNotification? Function(
    VehicleSnapshot previous,
    VehicleSnapshot current,
  )
  evaluate;
}

/// The notifications [rules] raise for the change from [previous] to
/// [current].
List<VehicleNotification> evaluateNotificationRules(
  List<NotificationRule> rules,
  VehicleSnapshot previous,
  VehicleSnapshot current,
) => [for (final rule in rules) ?rule.evaluate(previous, current)];

/// Below this level, in percent, the low level rule notifies.
const kLowEnergyLevelPercent = 20;

/// The rules any energy store gets: charging finished (or stopped before the
/// limit), and the level falling below [kLowEnergyLevelPercent].
List<NotificationRule> energyNotificationRules(EnergyDescription energy) {
  final noun = switch (energy.kind) {
    EnergyKind.battery => 'Battery',
    EnergyKind.fuel => 'Fuel',
  };
  return [
    if (energy.status case final status?)
      NotificationRule(
        id: '${energy.kind.name}_charging_ended',
        evaluate: (previous, current) {
          final before = status(previous);
          final after = status(current);
          if (before.flow != EnergyFlow.charging ||
              after.flow == EnergyFlow.charging) {
            return null;
          }
          final level = energy.levelPercent(current);
          final limit = before.limitPercent ?? after.limitPercent;
          final finished = level != null && limit != null && level >= limit;
          return VehicleNotification(
            ruleId: '${energy.kind.name}_charging_ended',
            title: finished ? 'Charging finished' : 'Charging stopped',
            body: level == null
                ? (finished ? 'The charge limit is reached.' : 'Not charging.')
                : '$noun at $level%.',
          );
        },
      ),
    NotificationRule(
      id: '${energy.kind.name}_low',
      evaluate: (previous, current) {
        final before = energy.levelPercent(previous);
        final after = energy.levelPercent(current);
        if (before == null ||
            after == null ||
            before < kLowEnergyLevelPercent ||
            after >= kLowEnergyLevelPercent) {
          return null;
        }
        return VehicleNotification(
          ruleId: '${energy.kind.name}_low',
          title: '$noun low',
          body: '$noun at $after%.',
        );
      },
    ),
  ];
}
