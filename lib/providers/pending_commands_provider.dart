import 'dart:async';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/models/command_delivery.dart';
import 'package:open_car_app/transport/car_transport.dart';

/// A command waiting for the vehicle's answer.
class PendingCommand {
  PendingCommand._(this._owner, this.envelope, this._vehicleKey, this._timeout)
    : _completer = Completer<CommandResponse>() {
    // Nobody listens yet while the command is still being written.
    _completer.future.ignore();
  }

  final PendingCommands _owner;
  final AppToDevice envelope;
  final String _vehicleKey;
  final Duration _timeout;
  final Completer<CommandResponse> _completer;
  Timer? _timer;
  bool _resendable = false;
  bool _linkLost = false;
  bool _waitingForLink = false;

  /// The vehicle's answer. Fails with a [TimeoutException] when there is none,
  /// or a [CarLinkLostException] when the link went down meanwhile: the
  /// command may then have run or not.
  Future<CommandResponse> get answer => _completer.future;

  /// Starts the wait for the answer, unless it already runs. A resend doesn't
  /// extend it: the car must not act long after the tap.
  void startTimeout() {
    if (_completer.isCompleted) return;
    _timer ??= Timer(
      _timeout,
      () => fail(
        _linkLost
            ? const CarLinkLostException()
            : TimeoutException('Command timed out'),
      ),
    );
  }

  /// Whether the command goes on although writing it failed with [error]:
  /// its link went down, and it will be sent again or was already failed.
  bool survivesWriteError(Object error) {
    if (_linkLost) return true;
    if (error is! CarLinkLostException || !_resendable) return false;
    // The app is about to hear that the link is gone (linkChanged).
    _linkLost = true;
    return true;
  }

  void fail(Object error) {
    _owner._remove(this);
    if (!_completer.isCompleted) _completer.completeError(error);
  }
}

/// The commands waiting for the vehicle's answer. Kept apart from the link, so
/// they outlive it: when it changes, a command that sets a target value is sent
/// again on the new one with the same `message_id` (the device ignores it if it
/// got the first), and any other is reported as unknown. See the contracts'
/// `docs/commands.md`.
class PendingCommands {
  final _byId = <Int64, PendingCommand>{};

  /// Tracks [envelope], about to be sent to the vehicle [vehicleKey].
  PendingCommand add(
    AppToDevice envelope, {
    required String vehicleKey,
    required CommandDelivery delivery,
    required Duration timeout,
  }) => _byId[envelope.messageId] = PendingCommand._(
    this,
    envelope,
    vehicleKey,
    timeout,
  ).._resendable = delivery == CommandDelivery.setTarget;

  /// Completes the command [response] answers, if it is still waited for.
  void complete(
    CommandResponse response,
    Object Function(CommandResponse) error,
  ) {
    final command = _byId[response.messageId];
    if (command == null) return;
    if (!response.success) return command.fail(error(response));
    _remove(command);
    command._completer.complete(response);
  }

  /// The link went down or is being replaced. The commands that are never sent
  /// again fail at once, their result unknown; the others wait for
  /// [linkChanged].
  void linkLost() {
    for (final command in _byId.values.toList()) {
      command._linkLost = true;
      if (command._resendable) {
        command.startTimeout();
      } else {
        command.fail(const CarLinkLostException());
      }
    }
  }

  /// After [linkLost], the new link is of type [transport], to [vehicleKey]. The
  /// commands that may be sent again on it wait for [takeResendable]; the
  /// others fail, their result unknown. One sent since [linkLost] already went
  /// over the new link, and is left alone.
  void linkChanged(TransportType transport, {required String vehicleKey}) {
    for (final command in _byId.values.toList()) {
      if (!command._linkLost) continue;
      if (command._vehicleKey == vehicleKey &&
          _carries(transport, command.envelope)) {
        command._waitingForLink = true;
      } else {
        command.fail(const CarLinkLostException());
      }
    }
  }

  /// The commands to send again now that the vehicle was heard from on the new
  /// link. Each is given once per link change.
  List<PendingCommand> takeResendable() => [
    for (final command in _byId.values)
      if (command._waitingForLink) command.._waitingForLink = false,
  ];

  /// Sending [command] again failed: it waits for the next message.
  void resendFailed(PendingCommand command) => command._waitingForLink = true;

  void dispose() {
    for (final command in _byId.values.toList()) {
      command.fail(const CarLinkLostException());
    }
  }

  /// Basic commands go over every link, and without one the next may still
  /// come up (the LAN is searched when Bluetooth drops). Advanced commands
  /// need Bluetooth.
  static bool _carries(TransportType transport, AppToDevice envelope) =>
      envelope.hasBasicCommandBytes() || !transport.isRemote;

  void _remove(PendingCommand command) {
    command._timer?.cancel();
    if (_byId[command.envelope.messageId] == command) {
      _byId.remove(command.envelope.messageId);
    }
  }
}

final pendingCommandsProvider = Provider<PendingCommands>((ref) {
  final commands = PendingCommands();
  ref.onDispose(commands.dispose);
  return commands;
});
