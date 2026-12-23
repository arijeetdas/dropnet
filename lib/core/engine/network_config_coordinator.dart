import '../../models/device_model.dart';
import '../../models/private_network_profile.dart';
import '../../models/trusted_peer_model.dart';
import '../networking/tcp_transfer_service.dart';
import 'network_engine_contract.dart';

/// Pure business-logic coordinator that derives the effective
/// [NetworkEngineConfig] and port assignments from user settings, active
/// private network profile, and local device identity.
class NetworkConfigCoordinator {
  const NetworkConfigCoordinator();

  static const int defaultDiscoveryPort = 45454;
  static const int defaultListeningPort = TcpTransferService.defaultPort;

  int resolveListeningPort({
    required bool fullPrivateModeEnabled,
    required PrivateNetworkProfile? activeProfile,
    required int privateListeningPort,
    required int customListeningPort,
  }) {
    if (fullPrivateModeEnabled) {
      return activeProfile?.listeningPort ?? privateListeningPort;
    }
    return customListeningPort;
  }

  int resolveDiscoveryPort({
    required bool fullPrivateModeEnabled,
    required PrivateNetworkProfile? activeProfile,
    required int privateDiscoveryPort,
  }) {
    if (fullPrivateModeEnabled) {
      return activeProfile?.discoveryPort ?? privateDiscoveryPort;
    }
    return defaultDiscoveryPort;
  }

  NetworkEngineConfig buildConfig({
    required String supportDir,
    required String downloadDir,
    required String deviceBaseName,
    required int deviceNumber,
    required String manufacturerTag,
    required String platformTag,
    required DeviceType effectiveDeviceType,
    required String deviceId,
    required bool fullPrivateModeEnabled,
    required PrivateNetworkProfile? activeProfile,
    required int privateDiscoveryPort,
    required int privateListeningPort,
    required int customListeningPort,
    required bool semiPrivateModeEnabled,
    required bool requirePairingCodeForDirectTransfers,
    required bool manualConnectEnabled,
    required bool categorizeReceivedFiles,
    required List<TrustedPeer> trustedPeers,
    int speedLimitBytesPerSec = 0,
  }) {
    final listeningPort = resolveListeningPort(
      fullPrivateModeEnabled: fullPrivateModeEnabled,
      activeProfile: activeProfile,
      privateListeningPort: privateListeningPort,
      customListeningPort: customListeningPort,
    );
    final discoveryPort = resolveDiscoveryPort(
      fullPrivateModeEnabled: fullPrivateModeEnabled,
      activeProfile: activeProfile,
      privateDiscoveryPort: privateDiscoveryPort,
    );

    return NetworkEngineConfig(
      supportDir: supportDir,
      downloadDir: downloadDir,
      deviceBaseName: deviceBaseName,
      deviceNumber: deviceNumber,
      manufacturerTag: manufacturerTag,
      platformTag: platformTag,
      deviceType: effectiveDeviceType.name,
      deviceId: deviceId,
      discoveryPort: discoveryPort,
      listeningPort: listeningPort,
      broadcastingEnabled: !semiPrivateModeEnabled,
      fullPrivateMode: fullPrivateModeEnabled,
      pairingModeEnabled: requirePairingCodeForDirectTransfers,
      manualConnectEnabled: manualConnectEnabled,
      categorizeFiles: categorizeReceivedFiles,
      speedLimitBytesPerSec: speedLimitBytesPerSec,
      trustedPeers: trustedPeers
          .map(
            (p) => (
              deviceId: p.deviceId.trim(),
              tlsSha256: p.tlsCertificateSha256.trim().toLowerCase(),
            ),
          )
          .toList(growable: false),
    );
  }
}
