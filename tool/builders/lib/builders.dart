import 'package:build/build.dart';

import 'src/command_constants_builder.dart';
import 'src/constants_builder.dart';
import 'src/debug_server_config_builder.dart';
import 'src/firmware_update_constants_builder.dart';
import 'src/lan_constants_builder.dart';
import 'src/mqtt_relay_constants_builder.dart';
import 'src/proto_builder.dart';
import 'src/secure_channel_constants_builder.dart';

Builder commandConstantsBuilder(BuilderOptions options) =>
    CommandConstantsBuilder();

Builder constantsBuilder(BuilderOptions options) => ConstantsBuilder();

Builder lanConstantsBuilder(BuilderOptions options) => LanConstantsBuilder();

Builder debugServerConfigBuilder(BuilderOptions options) =>
    DebugServerConfigBuilder();

Builder firmwareUpdateConstantsBuilder(BuilderOptions options) =>
    FirmwareUpdateConstantsBuilder();

Builder mqttRelayConstantsBuilder(BuilderOptions options) =>
    MqttRelayConstantsBuilder();

Builder protoBuilder(BuilderOptions options) => ProtoBuilder();

Builder secureChannelConstantsBuilder(BuilderOptions options) =>
    SecureChannelConstantsBuilder();
