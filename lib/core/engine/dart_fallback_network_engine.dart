import 'dart:async';

import '../../models/device_model.dart';
import '../../models/transfer_model.dart';
import '../networking/discovery_service.dart';
import '../networking/tcp_transfer_service.dart';
import 'network_engine_contract.dart';

/// Clean [DropNetNetworkEngine] adapter backed by the legacy Dart
/// [DiscoveryService] and [TcpTransferService]. Used on Web and in widget/unit
/// tests where native Rust assets are not loaded or explicitly overridden.
class DartFallbackNetworkEngine implements DropNetNetworkEngine {
  DartFallbackNetworkEngine({
    required this.discovery,
    required this.transfer,
  }) {
    _completedSub = transfer.completedTransfersStream.listen((t) {
      final start = t.transferStartedAt;
      final end = t.completedAt ?? DateTime.now();
      final dur = start == null
          ? Duration.zero
          : (end.isAfter(start) ? end.difference(start) : Duration.zero);
      if (!_completedCtrl.isClosed) {
        _completedCtrl.add((transfer: t, duration: dur));
      }
    });
    _unpairSub = transfer.remoteUnpairNoticesStream.listen((list) {
      for (final n in list) {
        if (!_unpairCtrl.isClosed) _unpairCtrl.add(n);
      }
    });
    _disconnectSub = transfer.remoteManualDisconnectNoticesStream.listen((list) {
      for (final n in list) {
        if (!_disconnectCtrl.isClosed) _disconnectCtrl.add(n);
      }
    });
  }

  final DiscoveryService discovery;
  final TcpTransferService transfer;

  NetworkEngineConfig? _lastConfig;
  StreamSubscription<TransferModel>? _completedSub;
  StreamSubscription<List<RemoteUnpairNotice>>? _unpairSub;
  StreamSubscription<List<RemoteManualDisconnectNotice>>? _disconnectSub;

  final _completedCtrl =
      StreamController<({TransferModel transfer, Duration duration})>.broadcast();
  final _unpairCtrl = StreamController<RemoteUnpairNotice>.broadcast();
  final _disconnectCtrl =
      StreamController<RemoteManualDisconnectNotice>.broadcast();
  final _localIpsCtrl =
      StreamController<({String primaryIp, List<String> allIps})>.broadcast();

  @override
  bool get isRustBacked => false;

  @override
  bool isManualDevice(DeviceModel device) => discovery.isManualDevice(device);

  @override
  Stream<List<DeviceModel>> get devicesStream => discovery.devicesStream;

  @override
  Stream<List<TransferModel>> get activeTransfersStream =>
      transfer.activeTransfersStream;

  @override
  Stream<({TransferModel transfer, Duration duration})>
  get completedTransfersStream => _completedCtrl.stream;

  @override
  Stream<List<IncomingTransferRequest>> get incomingRequestsStream =>
      transfer.incomingRequestsStream;

  @override
  Stream<List<IncomingPairingRequest>> get incomingPairingRequestsStream =>
      transfer.incomingPairingRequestsStream;

  @override
  Stream<List<IncomingManualConnectRequest>>
  get incomingManualConnectRequestsStream =>
      transfer.incomingManualConnectRequestsStream;

  @override
  Stream<RemoteUnpairNotice> get remoteUnpairNoticesStream =>
      _unpairCtrl.stream;

  @override
  Stream<RemoteManualDisconnectNotice> get remoteManualDisconnectNoticesStream =>
      _disconnectCtrl.stream;

  @override
  Stream<({String primaryIp, List<String> allIps})> get localIpsStream =>
      _localIpsCtrl.stream;

  @override
  Future<({String deviceId, String tlsCertificateSha256})> start(
    NetworkEngineConfig config,
  ) async {
    _lastConfig = config;
    discovery.configure(
      discoveryPort: config.discoveryPort,
      listeningPort: config.listeningPort,
      broadcastingEnabled: config.broadcastingEnabled,
      fullPrivateMode: config.fullPrivateMode,
    );
    await Future.wait<void>([
      discovery.start(),
      transfer.startReceiver(
        saveDirectory: config.downloadDir,
        port: config.listeningPort,
        categorizeFiles: config.categorizeFiles,
      ),
    ]);
    final fp = await discovery.ensureLocalTlsCertificateSha256();
    return (deviceId: discovery.deviceId, tlsCertificateSha256: fp);
  }

  @override
  Future<void> stop() async {
    await discovery.stop();
    await transfer.stopReceiver();
  }

  @override
  Future<void> configure(NetworkEngineConfig config) async {
    final prev = _lastConfig;
    _lastConfig = config;
    final needsRebind = prev == null ||
        prev.discoveryPort != config.discoveryPort ||
        prev.listeningPort != config.listeningPort ||
        prev.broadcastingEnabled != config.broadcastingEnabled ||
        prev.fullPrivateMode != config.fullPrivateMode;
    transfer.updateSaveDirectory(
      config.downloadDir,
      categorizeFiles: config.categorizeFiles,
    );
    if (needsRebind) {
      await stop();
      await start(config);
    }
  }

  @override
  Future<void> refreshNearbyDevices() async {
    await discovery.refreshNow();
    await _emitCurrentLocalIps();
  }

  @override
  Future<void> scanLocalSubnet() async {
    // Handled by AppController's Dart fallback subnet scanner when not Rust-backed.
  }

  @override
  Future<void> onAppResumed() async {
    final cfg = _lastConfig;
    await Future.wait<void>([
      discovery.ensureHealthyAfterResume(),
      if (cfg != null && cfg.downloadDir.isNotEmpty)
        transfer.ensureReceiverHealthyAfterResume(
          saveDirectory: cfg.downloadDir,
          port: cfg.listeningPort,
          categorizeFiles: cfg.categorizeFiles,
        ),
    ]);
    await _emitCurrentLocalIps();
  }

  Future<void> _emitCurrentLocalIps() async {
    if (_localIpsCtrl.isClosed) return;
    try {
      final ips = await getLocalIps();
      if (!_localIpsCtrl.isClosed) {
        _localIpsCtrl.add(ips);
      }
    } catch (_) {}
  }

  @override
  Future<DeviceModel> checkDirectDevice(
    String ip,
    int port, {
    bool userInitiatedDirectIp = true,
  }) {
    return transfer.checkDirectDevice(
      ip,
      port,
      userInitiatedDirectIp: userInitiatedDirectIp,
    );
  }

  @override
  Future<void> addManualDevice(DeviceModel device) async {
    discovery.addManualDevice(device);
  }

  @override
  Future<void> removeManualDevice(String deviceId) async {
    discovery.removeManualDevice(
      DeviceModel(
        deviceId: deviceId,
        deviceName: '',
        manufacturer: '',
        platform: '',
        ipAddress: '',
        deviceType: DeviceType.other,
        isOnline: false,
        lastSeen: DateTime.now(),
      ),
    );
  }

  @override
  Future<void> clearManualDevices() async {
    discovery.clearManualDevices();
  }

  @override
  Future<void> injectMdnsPeer(DeviceModel device) async {
    // Handled internally by DiscoveryService when running Dart fallback.
  }

  @override
  Future<void> removeMdnsPeer(String deviceId) async {}

  @override
  Future<void> sendFiles({
    required DeviceModel target,
    required List<String> filePaths,
    String? pairingCode,
  }) async {
    final fp = await discovery.ensureLocalTlsCertificateSha256();
    await transfer.sendFiles(
      target: target,
      filePaths: filePaths,
      senderDeviceName: discovery.taggedDeviceName,
      senderDeviceId: discovery.deviceId,
      senderTlsCertificateSha256: fp,
      pairingCode: pairingCode,
      port: target.port ?? TcpTransferService.defaultPort,
    );
  }

  @override
  Future<void> sendFilesParallel({
    required List<DeviceModel> targets,
    required List<String> filePaths,
    String? pairingCode,
  }) async {
    await Future.wait(
      targets.map(
        (t) => sendFiles(
          target: t,
          filePaths: filePaths,
          pairingCode: pairingCode,
        ),
      ),
    );
  }

  @override
  Future<void> approveIncomingRequest(String id) async {
    transfer.approveIncomingRequest(id);
  }

  @override
  Future<void> rejectIncomingRequest(String id) async {
    transfer.rejectIncomingRequest(id);
  }

  @override
  Future<void> cancelTransfer(String id) async {
    transfer.cancelTransfer(id);
  }

  @override
  Future<void> cancelTransferSession(String sessionId) async {
    transfer.cancelTransferSession(sessionId);
  }

  @override
  Future<void> cancelTransferByReceiver(String id) async {
    await transfer.cancelTransferByReceiver(id);
  }

  @override
  Future<({bool accepted, String peerFingerprint})> requestPairing({
    required DeviceModel target,
    required String pairingCode,
  }) async {
    final fp = await discovery.ensureLocalTlsCertificateSha256();
    final res = await transfer.requestPairing(
      target: target,
      senderDeviceName: discovery.taggedDeviceName,
      senderDeviceId: discovery.deviceId,
      senderTlsCertificateSha256: fp,
      pairingCode: pairingCode,
      port: target.port ?? TcpTransferService.defaultPort,
    );
    return (accepted: res.accepted, peerFingerprint: res.peerFingerprint);
  }

  @override
  Future<void> respondPairing(String id, {required bool approved}) async {
    if (approved) {
      transfer.approveIncomingPairingRequest(id);
    } else {
      transfer.rejectIncomingPairingRequest(id);
    }
  }

  @override
  Future<bool> requestUnpair(DeviceModel target) async {
    final fp = await discovery.ensureLocalTlsCertificateSha256();
    return transfer.requestUnpair(
      target: target,
      senderDeviceName: discovery.taggedDeviceName,
      senderDeviceId: discovery.deviceId,
      senderTlsCertificateSha256: fp,
      port: target.port ?? TcpTransferService.defaultPort,
    );
  }

  @override
  Future<bool> requestManualConnect(DeviceModel target) async {
    final fp = await discovery.ensureLocalTlsCertificateSha256();
    final cfg = _lastConfig;
    return transfer.requestManualConnect(
      target: target,
      senderDeviceName: discovery.taggedDeviceName,
      senderDeviceId: discovery.deviceId,
      senderTlsCertificateSha256: fp,
      senderDevicePlatform: discovery.platformTag,
      senderDeviceType: cfg?.deviceType ?? DeviceType.other.name,
      senderPort: cfg?.listeningPort ?? TcpTransferService.defaultPort,
      port: target.port ?? TcpTransferService.defaultPort,
    );
  }

  @override
  Future<bool> requestManualDisconnect(DeviceModel target) async {
    final fp = await discovery.ensureLocalTlsCertificateSha256();
    await transfer.requestManualDisconnect(
      target: target,
      senderDeviceName: discovery.taggedDeviceName,
      senderDeviceId: discovery.deviceId,
      senderTlsCertificateSha256: fp,
      port: target.port ?? TcpTransferService.defaultPort,
    );
    return true;
  }

  @override
  Future<void> respondManualConnect(String id, {required bool approved}) async {
    if (approved) {
      transfer.approveIncomingManualConnectRequest(id);
    } else {
      transfer.rejectIncomingManualConnectRequest(id);
    }
  }

  @override
  Future<({String primaryIp, List<String> allIps})> getLocalIps() async {
    final primary = await discovery.getLocalIp();
    final all = await discovery.getAllLocalIps();
    return (primaryIp: primary, allIps: all);
  }

  @override
  Future<void> dispose() async {
    await _completedSub?.cancel();
    await _unpairSub?.cancel();
    await _disconnectSub?.cancel();
    await _completedCtrl.close();
    await _unpairCtrl.close();
    await _disconnectCtrl.close();
    await _localIpsCtrl.close();
  }
}
