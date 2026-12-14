import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:dropnet/core/networking/discovery_service.dart';
import 'package:dropnet/models/device_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  DeviceModel makeDevice(
    String id, {
    String name = 'Peer',
    String ip = '192.168.1.42',
    DateTime? lastSeen,
    String tls = 'abc123',
  }) {
    return DeviceModel(
      deviceId: id,
      deviceName: name,
      manufacturer: 'Apple',
      platform: 'macOS',
      ipAddress: ip,
      deviceType: DeviceType.macos,
      isOnline: true,
      lastSeen: lastSeen ?? DateTime.now(),
      tlsCertificateSha256: tls,
      port: 45455,
    );
  }

  Map<String, dynamic> makePresencePacket({
    required String deviceId,
    required String deviceName,
    String tls = 'abc123',
    bool pairingModeEnabled = false,
    bool fullPrivateModeEnabled = false,
    bool isOnline = true,
    String nonce = 'nonce-1',
  }) {
    return {
      'kind': 'dropnet_presence',
      'transport': 'broadcast',
      'payload': {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'manufacturer': 'Apple',
        'platform': 'macOS',
        'ipAddress': '192.168.1.42',
        'deviceType': 'macos',
        'isOnline': isOnline,
        'lastSeen': DateTime.now().toIso8601String(),
        'tlsCertificateSha256': tls,
        'port': 45455,
        'pairingModeEnabled': pairingModeEnabled,
        'fullPrivateModeEnabled': fullPrivateModeEnabled,
        'discoveryPort': 45454,
      },
      'security': {
        'version': 1,
        'timestampMs': DateTime.now().millisecondsSinceEpoch,
        'nonce': nonce,
      },
    };
  }

  group('DiscoveryService presence updates and pruning', () {
    test('probed devices can be updated, removed, and pruned when stale', () async {
      final discovery = DiscoveryService(deviceName: 'iPhone');
      final emitted = <List<DeviceModel>>[];
      final sub = discovery.devicesStream.listen(emitted.add);

      final initial = makeDevice('peer-1', name: 'Mac #1001');
      discovery.addProbedDevice(initial);
      await Future<void>.delayed(Duration.zero);
      expect(discovery.probedDevices.map((d) => d.deviceName), ['Mac #1001']);
      expect(discovery.isManualDevice(initial), isFalse);

      // Re-probe updates name/metadata without turning it into a manual device.
      discovery.upsertProbedDevice(makeDevice('peer-1', name: 'Mac #2002'));
      await Future<void>.delayed(Duration.zero);
      expect(discovery.probedDevices.map((d) => d.deviceName), ['Mac #2002']);
      expect(discovery.isManualDevice(initial), isFalse);

      // Explicit removeProbedDevice clears it immediately.
      discovery.removeProbedDevice(initial);
      await Future<void>.delayed(Duration.zero);
      expect(discovery.probedDevices, isEmpty);
      expect(emitted.last, isEmpty);

      // Unverified probed device older than 30s is pruned; manual device is kept.
      discovery.addProbedDevice(
        makeDevice(
          'peer-stale-probed',
          ip: '192.168.1.43',
          lastSeen: DateTime.now().subtract(const Duration(seconds: 35)),
        ),
      );
      discovery.addManualDevice(
        makeDevice(
          'peer-manual',
          ip: '192.168.1.44',
          lastSeen: DateTime.now().subtract(const Duration(minutes: 5)),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      discovery.pruneOfflineDevicesForTest();
      await Future<void>.delayed(Duration.zero);
      expect(emitted.last.map((d) => d.deviceId), ['peer-manual']);

      await sub.cancel();
      await discovery.dispose();
    });

    test('mDNS serviceUpdated refreshes device metadata and serviceLost removes probed peer', () async {
      final discovery = DiscoveryService(deviceName: 'iPhone');
      final emitted = <List<DeviceModel>>[];
      final sub = discovery.devicesStream.listen(emitted.add);

      final resolvedService = BonsoirService.ignoreNorms(
        name: 'Fresh Peer #1111',
        type: '_dropnet._tcp',
        port: 45455,
        hostname: 'fresh-peer.local',
        hostAddresses: ['192.168.1.42'],
        attributes: {
          'deviceId': 'peer-mdns',
          'deviceType': 'macos',
          'manufacturer': 'Apple',
          'platform': 'macOS',
          'tlsCertificateSha256': 'abc123',
          'pairingModeEnabled': '0',
          'fullPrivateModeEnabled': '0',
          'discoveryPort': '45454',
        },
      );
      discovery.handleMdnsEventForTest(
        BonsoirDiscoveryServiceResolvedEvent(service: resolvedService),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(emitted.last.single.deviceName, 'Fresh Peer #1111');
      expect(emitted.last.single.ipAddress, '192.168.1.42');

      final updatedService = BonsoirService.ignoreNorms(
        name: 'New Name #2222',
        type: '_dropnet._tcp',
        port: 45455,
        hostAddresses: ['192.168.1.42'],
        attributes: {
          'deviceId': 'peer-mdns',
          'deviceType': 'macos',
          'manufacturer': 'Apple',
          'platform': 'macOS',
          'tlsCertificateSha256': 'abc123',
          'pairingModeEnabled': '0',
          'fullPrivateModeEnabled': '0',
          'discoveryPort': '45454',
        },
      );
      discovery.handleMdnsEventForTest(
        BonsoirDiscoveryServiceUpdatedEvent(service: updatedService),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(emitted.last.single.deviceName, 'New Name #2222');

      // ServiceLost removes the device even if it originated as a probed peer.
      discovery.addProbedDevice(
        makeDevice('peer-probed-lost', name: 'Ghost Mac #3333', ip: '192.168.1.99'),
      );
      await Future<void>.delayed(Duration.zero);
      discovery.handleMdnsEventForTest(
        BonsoirDiscoveryServiceLostEvent(
          service: BonsoirService.ignoreNorms(
            name: 'Ghost Mac #3333',
            type: '_dropnet._tcp',
            port: 45455,
            attributes: {'deviceId': 'peer-probed-lost'},
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        emitted.last.any((d) => d.deviceId == 'peer-probed-lost'),
        isFalse,
      );

      await sub.cancel();
      await discovery.dispose();
    });

    test('UDP mode mismatch immediately removes non-manual peer', () async {
      final discovery = DiscoveryService(deviceName: 'iPhone');
      final emitted = <List<DeviceModel>>[];
      final sub = discovery.devicesStream.listen(emitted.add);

      discovery.handlePresencePacketForTest(
        parsed: makePresencePacket(
          deviceId: 'peer-udp',
          deviceName: 'Mac #4444',
          nonce: 'n1',
        ),
        senderAddress: InternetAddress('192.168.1.42'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(emitted.last.map((d) => d.deviceId), ['peer-udp']);

      // Peer turns on pairingModeEnabled -> incompatible with local pairingModeEnabled=false.
      discovery.handlePresencePacketForTest(
        parsed: makePresencePacket(
          deviceId: 'peer-udp',
          deviceName: 'Mac #4444',
          pairingModeEnabled: true,
          nonce: 'n2',
        ),
        senderAddress: InternetAddress('192.168.1.42'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(emitted.last, isEmpty);

      await sub.cancel();
      await discovery.dispose();
    });
  });
}
