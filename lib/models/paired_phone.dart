import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';

/// One phone bonded to the device, as `ListPairedPhones` reports it.
class PairedPhoneInfo {
  /// The firmware's stable identifier for the phone.
  final List<int> deviceId;

  /// How far the device trusts it, for the identified car.
  final PhoneTrustLevel trust;

  /// This is the phone the app runs on. Only the device can tell, since the
  /// app doesn't know its own BLE address.
  final bool isThisPhone;

  /// The phone has a client key enrolled, so it can reach the device over the
  /// secure channel (LAN, relay) as well as Bluetooth.
  final bool remoteKeyEnrolled;

  /// The label the phone enrolled its key with; empty without a key.
  final String remoteKeyLabel;

  const PairedPhoneInfo({
    required this.deviceId,
    required this.trust,
    required this.isThisPhone,
    this.remoteKeyEnrolled = false,
    this.remoteKeyLabel = '',
  });

  factory PairedPhoneInfo.fromProto(PairedPhone phone) => PairedPhoneInfo(
    deviceId: List.unmodifiable(phone.deviceId),
    trust: phone.trust,
    isThisPhone: phone.isRequester,
    remoteKeyEnrolled: phone.remoteKeyEnrolled,
    remoteKeyLabel: phone.remoteKeyLabel,
  );

  bool get isValidated => trust == PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED;
}
