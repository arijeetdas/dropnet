import 'dart:io';

import 'package:dropnet/core/networking/discovery_service.dart';
import 'package:dropnet/core/networking/tcp_transfer_service.dart';
import 'package:dropnet/models/device_model.dart';
import 'package:flutter_test/flutter_test.dart';

// Regression tests: peers found automatically (including by the subnet-probe
// fallback) must never be treated or labelled as Direct IP / manual
// connections. Only peers the user explicitly connected to count.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  DeviceModel device(String id, {String manufacturer = 'Lenovo'}) =>
      DeviceModel(
        deviceId: id,
        deviceName: 'Peer $id',
        manufacturer: manufacturer,
        platform: 'Windows',
        ipAddress: '192.168.1.${id.hashCode % 200 + 2}',
        deviceType: DeviceType.desktop,
        isOnline: true,
        lastSeen: DateTime.now(),
      );

  group('DiscoveryService manual vs probed devices', () {
    test('subnet-probed device is listed but not manual', () async {
      final discovery = DiscoveryService(deviceName: 'self');
      final emitted = expectLater(
        discovery.devicesStream,
        emits(predicate<List<DeviceModel>>((d) => d.any((e) => e.deviceId == 'p1'))),
      );
      final probed = device('p1');
      discovery.addProbedDevice(probed);
      await emitted;
      expect(discovery.isManualDevice(probed), isFalse);
    });

    test('explicit manual connect is manual', () {
      final discovery = DiscoveryService(deviceName: 'self');
      final manual = device('m1');
      discovery.addManualDevice(manual);
      expect(discovery.isManualDevice(manual), isTrue);
    });

    test('probe never downgrades an existing manual connection', () {
      final discovery = DiscoveryService(deviceName: 'self');
      final manual = device('m2');
      discovery.addManualDevice(manual);
      discovery.addProbedDevice(manual);
      expect(discovery.isManualDevice(manual), isTrue);
    });

    test('probed device later connected manually becomes manual', () {
      final discovery = DiscoveryService(deviceName: 'self');
      final peer = device('p2');
      discovery.addProbedDevice(peer);
      discovery.addManualDevice(peer);
      expect(discovery.isManualDevice(peer), isTrue);
    });

    test('probed device and clearManualDevices never keep Direct IP label', () async {
      final discovery = DiscoveryService(deviceName: 'self');
      final polluted = device(
        'p3',
        manufacturer: TcpTransferService.directIpConnectionLabel,
      );
      discovery.addProbedDevice(polluted);
      expect(discovery.isManualDevice(polluted), isFalse);
      expect(discovery.knownPeerEndpoints.length, 1);

      discovery.addManualDevice(polluted);
      expect(discovery.isManualDevice(polluted), isTrue);
      discovery.clearManualDevices();
      expect(discovery.isManualDevice(polluted), isFalse);
      await discovery.dispose();
    });
  });

  group('TcpTransferService.checkDirectDevice labelling', () {
    late TcpTransferService receiver;
    late TcpTransferService prober;
    late Directory tempDir;
    const port = 45561;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('dropnet_probe_');
      receiver = TcpTransferService()
        ..setIdentity(
          name: 'Receiver',
          id: 'receiver-id',
          platform: 'Linux',
          type: DeviceType.desktop.name,
          tls: '',
          manufacturer: 'Framework',
        );
      prober = TcpTransferService();
      await receiver.startReceiver(saveDirectory: tempDir.path, port: port);
    });

    tearDown(() async {
      await prober.dispose();
      await receiver.dispose();
      await tempDir.delete(recursive: true);
    });

    test('automatic probe keeps the peer\'s own manufacturer', () async {
      final result = await prober.checkDirectDevice(
        '127.0.0.1',
        port,
        userInitiatedDirectIp: false,
      );
      expect(result.deviceId, 'receiver-id');
      expect(result.manufacturer, 'Framework');
      expect(result.taggedName, isNot(contains('Direct IP')));
    });

    test('user-typed Direct IP connect is labelled as such', () async {
      final result = await prober.checkDirectDevice('127.0.0.1', port);
      expect(result.manufacturer, TcpTransferService.directIpConnectionLabel);
    });

    test('automatic probe strips misleading Direct IP Connection manufacturer', () async {
      receiver.setIdentity(
        name: 'Receiver',
        id: 'receiver-id',
        platform: 'iOS',
        type: DeviceType.phone.name,
        tls: '',
        manufacturer: TcpTransferService.directIpConnectionLabel,
      );
      final result = await prober.checkDirectDevice(
        '127.0.0.1',
        port,
        userInitiatedDirectIp: false,
      );
      expect(result.manufacturer, isEmpty);
      expect(result.taggedName, isNot(contains('Direct IP')));
    });
  });
}
