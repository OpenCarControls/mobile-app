import 'package:protobuf/protobuf.dart';

/// How a command is delivered, declared for each one in the contracts
/// (`[command_delivery]` in the vehicle's `meta.toml`, see the contracts'
/// `docs/commands.md`). It decides what happens to a command whose link is lost
/// before its answer.
enum CommandDelivery {
  /// Losing or repeating it is acceptable. Not resent.
  sendAndForget,

  /// It carries the state to reach, so it can be sent again on another link.
  setTarget,

  /// It must run once at most: never resent.
  waitForAck,
}

/// How the command in [bytes] is delivered, from the vehicle's [declared]
/// kinds. [decode] is its `BasicCommand` or `AdvancedCommand`. A command that
/// isn't known is never resent.
CommandDelivery commandDeliveryOf(
  List<int> bytes,
  GeneratedMessage Function(List<int> bytes) decode,
  Map<String, CommandDelivery> declared,
) {
  final GeneratedMessage command;
  try {
    command = decode(bytes);
  } on InvalidProtocolBufferException {
    return CommandDelivery.waitForAck;
  }
  for (final field in command.info_.fieldInfo.values) {
    if (command.hasField(field.tagNumber)) {
      return declared[field.protoName] ?? CommandDelivery.waitForAck;
    }
  }
  return CommandDelivery.waitForAck;
}
