import '../../models/device_model.dart';
import '../../models/transfer_model.dart';

/// Immutable snapshot of all networking configuration applied to the engine.
class NetworkEngineConfig {
  const NetworkEngineConfig({
    required this.supportDir,
    required this.downloadDir,
    required this.deviceBaseName,
    required this.deviceNumber,
    required this.manufacturerTag,
    required this.platformTag,
    required this.deviceType,
    required this.deviceId,
    this.discoveryPort = 45454,
    this.listeningPort = 45455,
    this.broadcastingEnabled = true,
    this.fullPrivateMode = false,
    this.pairingModeEnabled = false,
    this.manualConnectEnabled = false,
    this.categorizeFiles = true,
    this.speedLimitBytesPerSec = 0,
    this.trustedPeers = const <({String deviceId, String tlsSha256})>[],
  });

  final String supportDir;
  final String downloadDir;
  final String deviceBaseName;
  final int deviceNumber;
  final String manufacturerTag;
  final String platformTag;
  final String deviceType;
  final String deviceId;
  final int discoveryPort;
  final int listeningPort;
  final bool broadcastingEnabled;
  final bool fullPrivateMode;
  final bool pairingModeEnabled;
  final bool manualConnectEnabled;
  final bool categorizeFiles;
  final int speedLimitBytesPerSec;
  final List<({String deviceId, String tlsSha256})> trustedPeers;

  Map<String, dynamic> toJson() => {
    'supportDir': supportDir,
    'downloadDir': downloadDir,
    'deviceBaseName': deviceBaseName,
    'deviceNumber': deviceNumber,
    'manufacturerTag': manufacturerTag,
    'platformTag': platformTag,
    'deviceType': deviceType,
    'deviceId': deviceId,
    'discoveryPort': discoveryPort,
    'listeningPort': listeningPort,
    'broadcastingEnabled': broadcastingEnabled,
    'fullPrivateMode': fullPrivateMode,
    'pairingModeEnabled': pairingModeEnabled,
    'manualConnectEnabled': manualConnectEnabled,
    'categorizeFiles': categorizeFiles,
    'speedLimitBytesPerSec': speedLimitBytesPerSec,
    'trustedPeers': trustedPeers
        .map(
          (p) => {
            'deviceId': p.deviceId,
            'tlsCertificateSha256': p.tlsSha256,
          },
        )
        .toList(growable: false),
  };
}

/// Clean domain boundary decoupling all UI & Riverpod state controllers from
/// underlying transport implementation (Rust Native Assets FFI or test doubles).
abstract interface class DropNetNetworkEngine {
  Stream<List<DeviceModel>> get devicesStream;
  Stream<List<TransferModel>> get activeTransfersStream;
  Stream<({TransferModel transfer, Duration duration})> get completedTransfersStream;
  Stream<List<IncomingTransferRequest>> get incomingRequestsStream;
  Stream<List<IncomingPairingRequest>> get incomingPairingRequestsStream;
  Stream<List<IncomingManualConnectRequest>> get incomingManualConnectRequestsStream;
  Stream<RemoteUnpairNotice> get remoteUnpairNoticesStream;
  Stream<RemoteManualDisconnectNotice> get remoteManualDisconnectNoticesStream;
  Stream<({String primaryIp, List<String> allIps})> get localIpsStream;

  bool get isRustBacked;
  bool isManualDevice(DeviceModel device);

  Future<({String deviceId, String tlsCertificateSha256})> start(
    NetworkEngineConfig config,
  );
  Future<void> stop();
  Future<void> configure(NetworkEngineConfig config);
  Future<void> refreshNearbyDevices();
  Future<void> scanLocalSubnet();
  Future<void> onAppResumed();

  Future<DeviceModel> checkDirectDevice(
    String ip,
    int port, {
    bool userInitiatedDirectIp = true,
  });
  Future<void> addManualDevice(DeviceModel device);
  Future<void> removeManualDevice(String deviceId);
  Future<void> clearManualDevices();
  Future<void> injectMdnsPeer(DeviceModel device);
  Future<void> removeMdnsPeer(String deviceId);

  Future<void> sendFiles({
    required DeviceModel target,
    required List<String> filePaths,
    String? pairingCode,
  });
  Future<void> sendFilesParallel({
    required List<DeviceModel> targets,
    required List<String> filePaths,
    String? pairingCode,
  });
  Future<void> approveIncomingRequest(String id);
  Future<void> rejectIncomingRequest(String id);
  Future<void> cancelTransfer(String id);
  Future<void> cancelTransferSession(String sessionId);
  Future<void> cancelTransferByReceiver(String id);

  Future<({bool accepted, String peerFingerprint})> requestPairing({
    required DeviceModel target,
    required String pairingCode,
  });
  Future<void> respondPairing(String id, {required bool approved});
  Future<bool> requestUnpair(DeviceModel target);
  Future<bool> requestManualConnect(DeviceModel target);
  Future<bool> requestManualDisconnect(DeviceModel target);
  Future<void> respondManualConnect(String id, {required bool approved});

  Future<({String primaryIp, List<String> allIps})> getLocalIps();
  Future<void> dispose();
}
