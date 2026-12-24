import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/providers/notification_settings_provider.dart';
import 'package:open_car_app/widgets/settings_rows.dart';

const kNotificationsOfferTitle = 'Get notified?';

/// What the notifications say and how often the app checks.
const kNotificationsOfferText =
    'The app checks the car about every 15 minutes through your broker and '
    'tells you when charging finishes or stops, and when the battery is low.';

/// Shown when Android's permission was refused.
const kNotificationsRefusedText =
    'Allow notifications for this app in Android settings to turn them on.';

/// Offers notifications for the current vehicle, which just got a broker
/// outside the wizard. Does nothing if they are on, were offered before, or
/// don't exist on this platform.
Future<void> offerNotifications(BuildContext context, WidgetRef ref) async {
  final settings = ref.read(notificationSettingsProvider.notifier);
  if (!ref.read(notificationsSupportedProvider) || settings.current) return;
  if (!await settings.markOffered() || !context.mounted) return;
  final accepted = await confirmSettingsAction(
    context,
    title: kNotificationsOfferTitle,
    message: kNotificationsOfferText,
    action: 'Turn on',
    cancel: 'Not now',
  );
  if (!accepted) return;
  final on = await settings.setCurrent(true);
  if (on || !context.mounted) return;
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(const SnackBar(content: Text(kNotificationsRefusedText)));
}
