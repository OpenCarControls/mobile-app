/// Finding the device on the LAN (contracts `docs/lan.md`): mDNS, the UDP
/// broadcast probe, then the last known address. An address is only a hint:
/// the secure channel handshake with the pinned device key is what proves it
/// is the device, so a wrong host just fails and the next one is tried.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:open_car_app/transport/lan_constants.g.dart';
import 'package:open_car_app/transport/lan_transport.dart';

/// One way to find addresses for the device with a key ID.
abstract interface class LanDiscoverySource {
  /// Addresses that may be the device with [keyId] (20 hex characters), best
  /// first. Never throws: a source that can't run finds nothing.
  Future<List<LanAddress>> find(String keyId);
}

/// Addresses known in advance: one the user entered, the last one the device
/// reported or answered on.
class KnownAddresses implements LanDiscoverySource {
  const KnownAddresses(this.addresses);

  final List<LanAddress> addresses;

  @override
  Future<List<LanAddress>> find(String keyId) async => addresses;
}

/// Tries each of [sources] in order, and each address it finds, until
/// [connect] succeeds: its result, or null when none did. Stops early when
/// [cancelled] says so. An address that failed isn't tried again.
Future<T?> discoverAndConnect<T>({
  required String keyId,
  required List<LanDiscoverySource> sources,
  required Future<T> Function(LanAddress address) connect,
  bool Function()? cancelled,
}) async {
  final tried = <LanAddress>{};
  for (final source in sources) {
    if (cancelled?.call() ?? false) return null;
    final List<LanAddress> found;
    try {
      found = await source.find(keyId);
    } catch (_) {
      continue;
    }
    for (final address in found) {
      if (cancelled?.call() ?? false) return null;
      if (!tried.add(address)) continue;
      try {
        return await connect(address);
      } catch (_) {
        // Not reachable, or not the device: try the next one.
      }
    }
  }
  return null;
}

// ── Local network ───────────────────────────────────────────────────────────

/// Interface name prefixes of mobile data links, which never reach the LAN.
const _cellularPrefixes = ['rmnet', 'ccmni', 'pdp', 'wwan', 'v4-', 'clat'];

/// Whether [address] is a private IPv4 address (RFC 1918).
bool isPrivateIpv4(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final b = address.rawAddress;
  return b[0] == 10 ||
      (b[0] == 172 && b[1] >= 16 && b[1] < 32) ||
      (b[0] == 192 && b[1] == 168);
}

/// The phone's private IPv4 addresses on a local network (Wi-Fi or
/// Ethernet), none on mobile data alone. Empty means the LAN isn't reachable,
/// so the app doesn't look for the device.
Future<List<InternetAddress>> localNetworkAddresses() async {
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    return [
      for (final interface in interfaces)
        if (!_cellularPrefixes.any(interface.name.startsWith))
          for (final address in interface.addresses)
            if (isPrivateIpv4(address)) address,
    ];
  } catch (_) {
    return const [];
  }
}

// ── UDP probe ───────────────────────────────────────────────────────────────

/// The raw bytes of the hex [keyId], or null if it isn't a key ID.
Uint8List? keyIdBytes(String keyId) {
  if (keyId.length.isOdd) return null;
  final out = Uint8List(keyId.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final byte = int.tryParse(keyId.substring(2 * i, 2 * i + 2), radix: 16);
    if (byte == null) return null;
    out[i] = byte;
  }
  return out;
}

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// The discovery probe for [keyId], or for any device when it's null.
Uint8List encodeLanProbe(String? keyId) {
  final probe = Uint8List(kLanProbeBytes);
  probe.setAll(0, ascii.encode(kLanProbeMagic));
  probe[4] = kLanProtocolVersion;
  final id = keyId == null ? null : keyIdBytes(keyId);
  if (id != null) probe.setAll(5, id);
  return probe;
}

/// A device's answer to the probe: its key ID and TCP port.
typedef LanProbeReply = ({String keyId, int port});

/// [bytes] as a probe reply, or null if it isn't one.
LanProbeReply? parseLanProbeReply(List<int> bytes) {
  if (bytes.length != kLanReplyBytes) return null;
  final magic = ascii.decode(bytes.sublist(0, 4), allowInvalid: true);
  if (magic != kLanReplyMagic) return null;
  if (bytes[4] != kLanProtocolVersion) return null;
  final keyId = _hex(bytes.sublist(5, kLanProbeBytes));
  final port = (bytes[kLanProbeBytes] << 8) | bytes[kLanProbeBytes + 1];
  return (keyId: keyId, port: port);
}

/// The broadcast addresses to probe: the limited broadcast address, and the
/// /24 broadcast address of each of [local] (Dart doesn't give the netmask;
/// /24 is what home routers use).
List<InternetAddress> probeTargets(List<InternetAddress> local) {
  final targets = <String>{'255.255.255.255'};
  for (final address in local) {
    final b = address.rawAddress;
    targets.add('${b[0]}.${b[1]}.${b[2]}.255');
  }
  return [for (final t in targets) InternetAddress(t)];
}

/// Broadcasts the UDP probe for the device and collects its answers.
class UdpProbeDiscovery implements LanDiscoverySource {
  const UdpProbeDiscovery();

  @override
  Future<List<LanAddress>> find(String keyId) async {
    final local = await localNetworkAddresses();
    if (local.isEmpty) return const [];
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;
      final found = <LanAddress>[];
      final s = socket;
      final subscription = s.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = s.receive();
        if (datagram == null) return;
        final reply = parseLanProbeReply(datagram.data);
        if (reply == null || reply.keyId != keyId) return;
        final address = LanAddress(datagram.address.address, reply.port);
        if (!found.contains(address)) found.add(address);
      });
      final probe = encodeLanProbe(keyId);
      final targets = probeTargets(local);
      for (var i = 0; i < kLanProbeCount && found.isEmpty; i++) {
        if (i > 0) {
          await Future<void>.delayed(
            const Duration(milliseconds: kLanProbeIntervalMs),
          );
        }
        for (final target in targets) {
          s.send(probe, target, kLanUdpDiscoveryPort);
        }
      }
      final end = DateTime.now().add(
        const Duration(milliseconds: kLanReplyTimeoutMs),
      );
      while (found.isEmpty && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await subscription.cancel();
      return found;
    } catch (_) {
      return const [];
    } finally {
      socket?.close();
    }
  }
}

// ── mDNS ────────────────────────────────────────────────────────────────────

const _mdnsGroup = '224.0.0.251';
const _mdnsPort = 5353;
const _typePtr = 12;
const _typeTxt = 16;
const _typeSrv = 33;
const _typeA = 1;

/// A one-shot mDNS query for the [service] PTR records (RFC 6762). Sent from
/// an ephemeral port, so responders answer by unicast to it ("legacy
/// unicast", section 6.7): no multicast group to join, and no multicast lock
/// on Android.
Uint8List encodeMdnsQuery(String service) {
  final out = BytesBuilder();
  // Header: ID 0, no flags, one question.
  out.add([0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
  out.add(encodeDnsName('$service.local'));
  // Type PTR, class IN.
  out.add([0, _typePtr, 0, 1]);
  return out.takeBytes();
}

/// [name] in DNS wire format: length-prefixed labels and a zero.
Uint8List encodeDnsName(String name) {
  final out = BytesBuilder();
  for (final label in name.split('.')) {
    if (label.isEmpty) continue;
    final bytes = utf8.encode(label);
    out.addByte(bytes.length);
    out.add(bytes);
  }
  out.addByte(0);
  return out.takeBytes();
}

/// One mDNS instance of the service, as far as one response describes it.
typedef MdnsInstance = ({
  String? keyId,
  String? version,
  int? port,
  String? host,
});

/// The instances [response] describes, from its PTR, SRV, TXT and A records,
/// with the A records' address as host. Malformed responses give nothing.
List<MdnsInstance> parseMdnsResponse(Uint8List response) {
  try {
    final data = ByteData.sublistView(response);
    final questions = data.getUint16(4);
    final records = data.getUint16(6) + data.getUint16(8) + data.getUint16(10);
    var offset = 12;
    for (var i = 0; i < questions; i++) {
      offset = _readName(response, offset).$2 + 4;
    }
    final txt = <String, Map<String, String>>{};
    final srv = <String, (int, String)>{};
    final a = <String, String>{};
    final instances = <String>[];
    for (var i = 0; i < records; i++) {
      final (name, afterName) = _readName(response, offset);
      final type = data.getUint16(afterName);
      final length = data.getUint16(afterName + 8);
      final start = afterName + 10;
      switch (type) {
        case _typePtr:
          instances.add(_readName(response, start).$1);
        case _typeSrv:
          srv[name] = (
            data.getUint16(start + 4),
            _readName(response, start + 6).$1,
          );
        case _typeTxt:
          txt[name] = _readTxt(response.sublist(start, start + length));
        case _typeA when length == 4:
          a[name] = response.sublist(start, start + 4).join('.');
      }
      offset = start + length;
    }
    final names = {...instances, ...srv.keys, ...txt.keys};
    return [
      for (final name in names)
        (
          keyId: txt[name]?[kLanMdnsTxtDeviceId],
          version: txt[name]?[kLanMdnsTxtVersion],
          port: srv[name]?.$1,
          host: a[srv[name]?.$2] ?? (a.length == 1 ? a.values.first : null),
        ),
    ];
  } catch (_) {
    return const [];
  }
}

/// A (possibly compressed) DNS name at [offset], and the offset after it.
(String, int) _readName(Uint8List bytes, int offset) {
  final labels = <String>[];
  var position = offset;
  int? end;
  for (var jumps = 0; jumps < 32; jumps++) {
    final length = bytes[position];
    if (length == 0) {
      return (labels.join('.'), end ?? position + 1);
    }
    if (length & 0xC0 == 0xC0) {
      end ??= position + 2;
      position = ((length & 0x3F) << 8) | bytes[position + 1];
      continue;
    }
    labels.add(
      utf8.decode(
        bytes.sublist(position + 1, position + 1 + length),
        allowMalformed: true,
      ),
    );
    position += 1 + length;
  }
  throw const FormatException('DNS name loop');
}

Map<String, String> _readTxt(Uint8List bytes) {
  final out = <String, String>{};
  var i = 0;
  while (i < bytes.length) {
    final length = bytes[i];
    final entry = utf8.decode(
      bytes.sublist(i + 1, i + 1 + length),
      allowMalformed: true,
    );
    final equals = entry.indexOf('=');
    if (equals > 0) {
      out[entry.substring(0, equals)] = entry.substring(equals + 1);
    }
    i += 1 + length;
  }
  return out;
}

/// Asks the LAN over mDNS who offers the service, and keeps the instances
/// whose `id` is the device's key ID. The instance name isn't trusted.
class MdnsDiscovery implements LanDiscoverySource {
  const MdnsDiscovery();

  @override
  Future<List<LanAddress>> find(String keyId) async {
    final local = await localNetworkAddresses();
    if (local.isEmpty) return const [];
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final s = socket;
      final found = <LanAddress>[];
      final subscription = s.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = s.receive();
        if (datagram == null) return;
        for (final instance in parseMdnsResponse(datagram.data)) {
          if (instance.keyId != keyId) continue;
          if (instance.version != '$kLanProtocolVersion') continue;
          final address = LanAddress(
            instance.host ?? datagram.address.address,
            instance.port ?? kLanTcpPort,
          );
          if (!found.contains(address)) found.add(address);
        }
      });
      s.send(
        encodeMdnsQuery(kLanMdnsService),
        InternetAddress(_mdnsGroup),
        _mdnsPort,
      );
      final end = DateTime.now().add(
        const Duration(milliseconds: kLanMdnsBrowseTimeoutMs),
      );
      while (found.isEmpty && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await subscription.cancel();
      return found;
    } catch (_) {
      return const [];
    } finally {
      socket?.close();
    }
  }
}
