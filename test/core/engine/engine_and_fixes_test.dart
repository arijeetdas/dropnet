import 'package:dropnet/core/engine/network_config_coordinator.dart';
import 'package:dropnet/core/engine/peer_trust_coordinator.dart';
import 'package:dropnet/core/engine/transfer_session_coordinator.dart';
import 'package:dropnet/core/networking/discovery_service.dart';
import 'package:dropnet/core/rust/rust_network_engine.dart';
import 'package:dropnet/features/transfers/transfer_session_presenter.dart';
import 'package:dropnet/models/device_model.dart';
import 'package:dropnet/models/private_network_profile.dart';
import 'package:dropnet/models/transfer_model.dart';
import 'package:dropnet/models/trusted_peer_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('TransferSessionPresenter synchronized timer', () {
    test('elapsed is Duration.zero while waiting for receiver approval (connecting)', () {
      final requestedAt = DateTime(2026, 1, 1, 12, 0, 0);
      final now = requestedAt.add(const Duration(seconds: 12));
      final item = TransferModel(
        id: 't1',
        fileName: 'video.mp4',
        size: 10 * 1024 * 1024,
        progress: 0,
        speed: 0,
        status: TransferStatus.connecting,
        deviceName: 'Peer #1234',
        startedAt: requestedAt,
        transferStartedAt: null,
        direction: TransferDirection.sent,
      );

      final view = TransferSessionPresenter.build(
        [item],
        parallelSendingEnabled: false,
        now: now,
      );

      expect(view.elapsed, Duration.zero);
    });

    test('elapsed counts strictly from transferStartedAt and freezes at completedAt', () {
      final requestedAt = DateTime(2026, 1, 1, 12, 0, 0);
      final approvedAt = requestedAt.add(const Duration(seconds: 9));
      final finishedAt = approvedAt.add(const Duration(seconds: 4));

      final transferring = TransferModel(
        id: 't1',
        fileName: 'video.mp4',
        size: 10 * 1024 * 1024,
        progress: 0.5,
        speed: 2.5 * 1024 * 1024,
        status: TransferStatus.transferring,
        deviceName: 'Peer #1234',
        startedAt: requestedAt,
        transferStartedAt: approvedAt,
        direction: TransferDirection.sent,
      );

      final activeView = TransferSessionPresenter.build(
        [transferring],
        parallelSendingEnabled: false,
        now: approvedAt.add(const Duration(seconds: 2)),
      );
      expect(activeView.elapsed, const Duration(seconds: 2));

      final completed = transferring.copyWith(
        progress: 1.0,
        status: TransferStatus.completed,
        completedAt: finishedAt,
      );
      final doneView = TransferSessionPresenter.build(
        [completed],
        parallelSendingEnabled: false,
        now: finishedAt.add(const Duration(seconds: 30)),
      );
      expect(doneView.allDone, isTrue);
      expect(doneView.elapsed, const Duration(seconds: 4));
    });
  });

  group('DiscoveryService self-discovery filter', () {
    test('rejects self by deviceId, tlsFingerprint, loopback, and secondary local IPs', () async {
      final svc = DiscoveryService(deviceName: 'MyPC');
      svc.setLocalIdentityForTest(
        deviceId: 'local-id-1',
        tlsCertificateSha256: 'aa11bb22cc33',
        localIps: const ['192.168.1.50', '172.25.0.1'],
      );

      final emissions = <List<DeviceModel>>[];
      final sub = svc.devicesStream.listen(emissions.add);
      addTearDown(() async {
        await sub.cancel();
        await svc.dispose();
      });

      final now = DateTime.now();
      // 1) Same deviceId
      svc.addProbedDevice(
        DeviceModel(
          deviceId: 'local-id-1',
          deviceName: 'MyPC #1234',
          manufacturer: '',
          platform: 'Windows',
          ipAddress: '192.168.1.99',
          deviceType: DeviceType.desktop,
          isOnline: true,
          lastSeen: now,
          tlsCertificateSha256: 'other-fp',
        ),
      );
      // 2) Same TLS fingerprint
      svc.addManualDevice(
        DeviceModel(
          deviceId: 'other-id',
          deviceName: 'Clone #1234',
          manufacturer: '',
          platform: 'Windows',
          ipAddress: '192.168.1.99',
          deviceType: DeviceType.desktop,
          isOnline: true,
          lastSeen: now,
          tlsCertificateSha256: 'AA11BB22CC33',
        ),
      );
      // 3) Loopback IP
      svc.upsertProbedDevice(
        DeviceModel(
          deviceId: 'other-id-2',
          deviceName: 'Loop #1234',
          manufacturer: '',
          platform: 'Windows',
          ipAddress: '127.0.0.1',
          deviceType: DeviceType.desktop,
          isOnline: true,
          lastSeen: now,
          tlsCertificateSha256: 'other-fp-2',
        ),
      );
      // 4) Secondary local adapter IP (e.g., WSL/Docker bridge)
      svc.upsertDiscoveredDeviceForTest(
        'other-id-3',
        DeviceModel(
          deviceId: 'other-id-3',
          deviceName: 'Bridge #1234',
          manufacturer: '',
          platform: 'Windows',
          ipAddress: '172.25.0.1',
          deviceType: DeviceType.desktop,
          isOnline: true,
          lastSeen: now,
          tlsCertificateSha256: 'other-fp-3',
        ),
      );

      await Future<void>.delayed(Duration.zero);
      expect(emissions, isEmpty);

      // 5) Genuine remote peer IS accepted
      svc.addProbedDevice(
        DeviceModel(
          deviceId: 'remote-peer-1',
          deviceName: 'Phone #5678',
          manufacturer: '',
          platform: 'Android',
          ipAddress: '192.168.1.88',
          deviceType: DeviceType.phone,
          isOnline: true,
          lastSeen: now,
          tlsCertificateSha256: 'remote-fp-1',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(emissions.length, 1);
      expect(emissions.last.single.deviceId, 'remote-peer-1');
    });
  });

  group('Decoupled coordinators', () {
    test('NetworkConfigCoordinator resolves custom, semi-private, and full-private modes', () {
      const coord = NetworkConfigCoordinator();
      final profile = PrivateNetworkProfile(
        id: 'p1',
        name: 'Office',
        description: '',
        discoveryPort: 46100,
        listeningPort: 46101,
        profileFingerprint: 'fp-office',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

      final normalCfg = coord.buildConfig(
        supportDir: '/tmp/s',
        downloadDir: '/tmp/d',
        deviceBaseName: 'Nova',
        deviceNumber: 1234,
        manufacturerTag: '',
        platformTag: 'Windows',
        effectiveDeviceType: DeviceType.desktop,
        deviceId: 'id-1',
        fullPrivateModeEnabled: false,
        activeProfile: profile,
        privateDiscoveryPort: 46000,
        privateListeningPort: 46001,
        customListeningPort: 49999,
        semiPrivateModeEnabled: true,
        requirePairingCodeForDirectTransfers: false,
        manualConnectEnabled: true,
        categorizeReceivedFiles: true,
        trustedPeers: const [],
      );
      expect(normalCfg.listeningPort, 49999);
      expect(normalCfg.discoveryPort, 45454);
      expect(normalCfg.broadcastingEnabled, isFalse);
      expect(normalCfg.fullPrivateMode, isFalse);
      expect(normalCfg.manualConnectEnabled, isTrue);

      final privateCfg = coord.buildConfig(
        supportDir: '/tmp/s',
        downloadDir: '/tmp/d',
        deviceBaseName: 'Nova',
        deviceNumber: 1234,
        manufacturerTag: '',
        platformTag: 'Windows',
        effectiveDeviceType: DeviceType.desktop,
        deviceId: 'id-1',
        fullPrivateModeEnabled: true,
        activeProfile: profile,
        privateDiscoveryPort: 46000,
        privateListeningPort: 46001,
        customListeningPort: 49999,
        semiPrivateModeEnabled: false,
        requirePairingCodeForDirectTransfers: true,
        manualConnectEnabled: false,
        categorizeReceivedFiles: false,
        trustedPeers: [
          TrustedPeer(
            deviceId: 'peer-1',
            deviceName: 'Peer',
            tlsCertificateSha256: 'AABB',
            pairedAt: DateTime(2026),
          ),
        ],
      );
      expect(privateCfg.listeningPort, 46101);
      expect(privateCfg.discoveryPort, 46100);
      expect(privateCfg.broadcastingEnabled, isTrue);
      expect(privateCfg.fullPrivateMode, isTrue);
      expect(privateCfg.pairingModeEnabled, isTrue);
      expect(privateCfg.trustedPeers.single.tlsSha256, 'aabb');
    });

    test('PeerTrustCoordinator enforces pairing trust and request cap', () {
      const trust = PeerTrustCoordinator();
      final trusted = [
        TrustedPeer(
          deviceId: 'trusted-1',
          deviceName: 'Trusted',
          tlsCertificateSha256: 'fp1',
          pairedAt: DateTime(2026),
        ),
      ];
      final req1 = IncomingTransferRequest(
        id: 'r1',
        fileName: 'a.txt',
        size: 10,
        fromDeviceName: 'Trusted',
        fromAddress: '192.168.1.2',
        fromDeviceId: 'trusted-1',
        fromTlsCertificateSha256: 'FP1',
        requestedAt: DateTime(2026),
      );
      final req2 = IncomingTransferRequest(
        id: 'r2',
        fileName: 'b.txt',
        size: 10,
        fromDeviceName: 'Stranger',
        fromAddress: '192.168.1.3',
        fromDeviceId: 'stranger-1',
        fromTlsCertificateSha256: 'fp2',
        requestedAt: DateTime(2026),
      );

      final res = trust.filterIncomingRequests(
        requests: [req1, req2],
        trustedPeers: trusted,
        requirePairingCode: true,
        showIncomingRequestList: true,
        maxIncomingRequests: 5,
      );
      expect(res.acceptedRequests.map((r) => r.id), ['r1']);
      expect(res.rejectedIds, ['r2']);
    });

    test('TransferSessionCoordinator tracks active/completed items and history duration', () {
      final session = TransferSessionCoordinator();
      final t1 = TransferModel(
        id: 'id-1',
        fileName: 'doc.pdf',
        size: 1024,
        progress: 0.4,
        speed: 512,
        status: TransferStatus.transferring,
        deviceName: 'Peer',
        startedAt: DateTime(2026, 1, 1, 10, 0, 0),
        transferStartedAt: DateTime(2026, 1, 1, 10, 0, 5),
        direction: TransferDirection.sent,
      );
      final act = session.onActiveTransfers(
        activeTransfers: [t1],
        currentlyActive: false,
      );
      expect(act.becameActive, isTrue);
      expect(act.items.length, 1);

      final done = t1.copyWith(
        progress: 1.0,
        status: TransferStatus.completed,
        completedAt: DateTime(2026, 1, 1, 10, 0, 7),
      );
      session.onCompletedTransfer(
        completed: done,
        currentlyActive: true,
        activeTransfersEmpty: true,
      );
      final entry = session.buildHistoryEntry(
        transfer: done,
        duration: const Duration(seconds: 2),
      );
      expect(entry.duration, const Duration(seconds: 2));
      expect(entry.fileName, 'doc.pdf');
    });
  });

  group('Rust Native Assets FFI bridge', () {
    test('loads rust/dropnet_core, reports coreVersion, and queries local IPs', () async {
      expect(RustNetworkEngine.isAvailable, isTrue);
      expect(RustNetworkEngine.coreVersion, isNotEmpty);

      final engine = RustNetworkEngine();
      try {
        final ips = await engine.getLocalIps();
        expect(ips.allIps, isA<List<String>>());
      } finally {
        await engine.dispose();
      }
    });
  });
}
