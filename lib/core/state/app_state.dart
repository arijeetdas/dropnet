import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/device_model.dart';
import '../../models/favorite_peer_model.dart';
import '../../models/private_network_profile.dart';
import '../../models/trusted_peer_model.dart';
import '../../models/transfer_model.dart';
import '../networking/private_profile_manager.dart';
import '../platform/media_store_service.dart';
import '../platform/share_intent_service.dart';
import '../platform/android_saf_service.dart';
import '../platform/android_storage_service.dart';
import '../platform/device_environment.dart';
import '../storage/history_database_service.dart';
import '../networking/discovery_service.dart';
import '../networking/temporary_link_share_service.dart';
import '../networking/tcp_transfer_service.dart';
import '../utils/cache_cleanup_service.dart';
import '../utils/file_utils.dart';
import '../utils/transfer_visuals.dart';
import '../networking/web_server_service.dart';

bool isTransferPreviewEligible(TransferModel transfer) {
  if (transfer.direction != TransferDirection.received ||
      transfer.status != TransferStatus.completed) {
    return false;
  }
  final sessionFileCount = transfer.sessionFileCount ?? 1;
  if (sessionFileCount != 1) {
    return false;
  }

  final localPath = transfer.localPath?.trim() ?? '';
  if (localPath.isEmpty) {
    return false;
  }

  return TransferVisuals.isTextPreviewType(localPath) ||
      TransferVisuals.supportsReceivedPreview(localPath);
}

/// Android-only: a received `.apk` gets its own dedicated preview screen
/// (package/version/size details, install eligibility), but only when it's
/// the sole file in its transfer session — a batch of files never triggers
/// it, matching [isTransferPreviewEligible]'s single-file rule.
bool isApkPreviewEligible(TransferModel transfer) {
  if (!Platform.isAndroid) {
    return false;
  }
  if (transfer.direction != TransferDirection.received ||
      transfer.status != TransferStatus.completed) {
    return false;
  }
  final sessionFileCount = transfer.sessionFileCount ?? 1;
  if (sessionFileCount != 1) {
    return false;
  }
  final localPath = transfer.localPath?.trim() ?? '';
  return localPath.toLowerCase().endsWith('.apk');
}

String trustedPeerKey(String deviceId, String tlsCertificateSha256) {
  return '${deviceId.trim().toLowerCase()}|${tlsCertificateSha256.trim().toLowerCase()}';
}

bool isDeviceTrusted({
  required List<TrustedPeer> trustedPeers,
  required DeviceModel device,
}) {
  final deviceId = device.deviceId.trim();
  final fingerprint = (device.tlsCertificateSha256 ?? '').trim().toLowerCase();
  if (deviceId.isEmpty || fingerprint.isEmpty) {
    return false;
  }
  final expected = trustedPeerKey(deviceId, fingerprint);
  return trustedPeers.any(
    (peer) =>
        trustedPeerKey(peer.deviceId, peer.tlsCertificateSha256) == expected,
  );
}

class RecipientCancellationNotice {
  final String sessionId;
  final String deviceName;
  const RecipientCancellationNotice({
    required this.sessionId,
    required this.deviceName,
  });
}

enum QuickSaveMode { off, favorites, on }

class AppState {
  const AppState({
    required this.devices,
    required this.activeTransfers,
    required this.history,
    required this.webState,
    required this.downloadDirectory,
    required this.pendingIncomingRequests,
    required this.pendingPairingRequests,
    required this.themeMode,
    required this.themeSeed,
    required this.useSystemAccent,
    required this.useDefaultDeviceIcon,
    required this.customDeviceIcon,
    required this.localDeviceName,
    required this.localDeviceId,
    required this.localDeviceManufacturer,
    required this.localDevicePlatform,
    required this.localDeviceCpuArchitecture,
    required this.installedApkType,
    required this.localDeviceBaseName,
    required this.localDeviceNumber,
    required this.localIp,
    required this.localIps,
    required this.pendingWebPeerRequests,
    required this.connectedWebPeers,
    required this.pendingWebIncomingUploads,
    required this.tempLinkShare,
    required this.transferSessionItems,
    required this.transferSessionActive,
    required this.pendingSharedFilePaths,
    required this.pendingSharedTexts,
    this.sharedImportInProgress = false,
    required this.pendingTransferPreviewTexts,
    required this.pendingTransferPreviewFiles,
    required this.pendingApkPreviewFiles,
    required this.pendingSystemMessages,
    required this.trustedPeers,
    required this.favoritePeers,
    required this.quickSaveMode,
    required this.quickSaveInfoDismissedModes,
    required this.saveMediaToGallery,
    required this.requirePairingCodeForDirectTransfers,
    required this.showIncomingRequestList,
    required this.maxIncomingRequests,
    required this.incomingRequestTimeoutSeconds,
    required this.advancedFeaturesEnabled,
    required this.parallelSendingEnabled,
    required this.manualConnectEnabled,
    required this.semiPrivateModeEnabled,
    required this.customListeningPort,
    required this.fullPrivateModeEnabled,
    required this.privateDiscoveryPort,
    required this.privateListeningPort,
    required this.pendingRecipientCancellationNotices,
    required this.pendingManualConnectRequests,
    required this.pendingManualDisconnectNotices,
    required this.privateNetworkProfiles,
    required this.activePrivateProfileId,
    required this.categorizeReceivedFiles,
    required this.rememberCategorizeFilesChoice,
  });

  final List<DeviceModel> devices;
  final List<TransferModel> activeTransfers;
  final List<TransferHistoryEntry> history;
  final WebShareState webState;
  final String downloadDirectory;
  final List<IncomingTransferRequest> pendingIncomingRequests;
  final List<IncomingPairingRequest> pendingPairingRequests;
  final List<IncomingManualConnectRequest> pendingManualConnectRequests;
  final ThemeMode themeMode;
  final Color themeSeed;
  final bool useSystemAccent;
  final bool useDefaultDeviceIcon;
  final DeviceType customDeviceIcon;
  final String localDeviceName;
  final String localDeviceId;
  final String localDeviceManufacturer;
  final String localDevicePlatform;
  final String localDeviceCpuArchitecture;
  final String installedApkType;
  final String localDeviceBaseName;
  final int localDeviceNumber;
  final String localIp;

  /// All eligible local IPv4 addresses, sorted by preference.
  final List<String> localIps;
  final List<WebPeerConnectRequest> pendingWebPeerRequests;
  final List<WebPeer> connectedWebPeers;
  final List<WebIncomingUploadRequest> pendingWebIncomingUploads;
  final TemporaryLinkShareState tempLinkShare;
  final List<TransferModel> transferSessionItems;
  final bool transferSessionActive;
  final List<String> pendingSharedFilePaths;
  final List<String> pendingSharedTexts;

  /// Android: shared content is still being copied in by the native share
  /// handler (large files from apps without a direct file path).
  final bool sharedImportInProgress;
  final List<String> pendingTransferPreviewTexts;
  final List<TransferModel> pendingTransferPreviewFiles;
  final List<TransferModel> pendingApkPreviewFiles;
  final List<String> pendingSystemMessages;
  final List<TrustedPeer> trustedPeers;
  final List<FavoritePeer> favoritePeers;
  final QuickSaveMode quickSaveMode;
  final Set<QuickSaveMode> quickSaveInfoDismissedModes;
  final bool saveMediaToGallery;
  final bool requirePairingCodeForDirectTransfers;
  final bool showIncomingRequestList;
  final int maxIncomingRequests;
  final int incomingRequestTimeoutSeconds;

  final bool advancedFeaturesEnabled;
  final bool parallelSendingEnabled;
  final bool manualConnectEnabled;
  final bool semiPrivateModeEnabled;
  final int customListeningPort;
  final bool fullPrivateModeEnabled;
  final int privateDiscoveryPort;
  final int privateListeningPort;
  final List<RecipientCancellationNotice> pendingRecipientCancellationNotices;
  final List<RemoteManualDisconnectNotice> pendingManualDisconnectNotices;

  /// Profile-based private network configuration.
  final List<PrivateNetworkProfile> privateNetworkProfiles;
  final String? activePrivateProfileId;

  /// Whether incoming files should be sorted into category subfolders
  /// (Documents, Image, Audio, Video, Programs, Code, Text, Compressed,
  /// Others) inside the current [downloadDirectory].
  final bool categorizeReceivedFiles;

  /// Whether the user's categorization choice should be applied silently
  /// (without prompting) the next time the save location changes.
  final bool rememberCategorizeFilesChoice;

  static AppState initial() => AppState(
    devices: const [],
    activeTransfers: const [],
    history: const [],
    webState: WebShareState.initial(),
    downloadDirectory: '',
    pendingIncomingRequests: const [],
    pendingPairingRequests: const [],
    themeMode: ThemeMode.system,
    themeSeed: Colors.indigo,
    useSystemAccent: true,
    useDefaultDeviceIcon: true,
    customDeviceIcon: DeviceType.other,
    localDeviceName: '',
    localDeviceId: '',
    localDeviceManufacturer: '',
    localDevicePlatform: '',
    localDeviceCpuArchitecture: '',
    installedApkType: '',
    localDeviceBaseName: '',
    localDeviceNumber: 0,
    localIp: '',
    localIps: const [],
    pendingWebPeerRequests: const [],
    connectedWebPeers: const [],
    pendingWebIncomingUploads: const [],
    tempLinkShare: TemporaryLinkShareState.initial(),
    transferSessionItems: const [],
    transferSessionActive: false,
    pendingSharedFilePaths: const [],
    pendingSharedTexts: const [],
    pendingTransferPreviewTexts: const [],
    pendingTransferPreviewFiles: const [],
    pendingApkPreviewFiles: const [],
    pendingSystemMessages: const [],
    trustedPeers: const [],
    favoritePeers: const [],
    quickSaveMode: QuickSaveMode.off,
    quickSaveInfoDismissedModes: const <QuickSaveMode>{},
    saveMediaToGallery: true,
    requirePairingCodeForDirectTransfers: false,
    showIncomingRequestList: false,
    maxIncomingRequests: 5,
    incomingRequestTimeoutSeconds: 60,
    advancedFeaturesEnabled: false,
    parallelSendingEnabled: false,
    manualConnectEnabled: false,
    semiPrivateModeEnabled: false,
    customListeningPort: 45455,
    fullPrivateModeEnabled: false,
    privateDiscoveryPort: 45454,
    privateListeningPort: 45455,
    pendingRecipientCancellationNotices: const [],
    pendingManualConnectRequests: const [],
    pendingManualDisconnectNotices: const [],
    privateNetworkProfiles: const [],
    activePrivateProfileId: null,
    categorizeReceivedFiles: true,
    rememberCategorizeFilesChoice: false,
  );

  AppState copyWith({
    List<DeviceModel>? devices,
    List<TransferModel>? activeTransfers,
    List<TransferHistoryEntry>? history,
    WebShareState? webState,
    String? downloadDirectory,
    List<IncomingTransferRequest>? pendingIncomingRequests,
    List<IncomingPairingRequest>? pendingPairingRequests,
    ThemeMode? themeMode,
    Color? themeSeed,
    bool? useSystemAccent,
    bool? useDefaultDeviceIcon,
    DeviceType? customDeviceIcon,
    String? localDeviceName,
    String? localDeviceId,
    String? localDeviceManufacturer,
    String? localDevicePlatform,
    String? localDeviceCpuArchitecture,
    String? installedApkType,
    String? localDeviceBaseName,
    int? localDeviceNumber,
    String? localIp,
    List<String>? localIps,
    List<WebPeerConnectRequest>? pendingWebPeerRequests,
    List<WebPeer>? connectedWebPeers,
    List<WebIncomingUploadRequest>? pendingWebIncomingUploads,
    TemporaryLinkShareState? tempLinkShare,
    List<TransferModel>? transferSessionItems,
    bool? transferSessionActive,
    List<String>? pendingSharedFilePaths,
    List<String>? pendingSharedTexts,
    bool? sharedImportInProgress,
    List<String>? pendingTransferPreviewTexts,
    List<TransferModel>? pendingTransferPreviewFiles,
    List<TransferModel>? pendingApkPreviewFiles,
    List<String>? pendingSystemMessages,
    List<TrustedPeer>? trustedPeers,
    List<FavoritePeer>? favoritePeers,
    QuickSaveMode? quickSaveMode,
    Set<QuickSaveMode>? quickSaveInfoDismissedModes,
    bool? saveMediaToGallery,
    bool? requirePairingCodeForDirectTransfers,
    bool? showIncomingRequestList,
    int? maxIncomingRequests,
    int? incomingRequestTimeoutSeconds,
    bool? advancedFeaturesEnabled,
    bool? parallelSendingEnabled,
    bool? manualConnectEnabled,
    bool? semiPrivateModeEnabled,
    int? customListeningPort,
    bool? fullPrivateModeEnabled,
    int? privateDiscoveryPort,
    int? privateListeningPort,
    List<RecipientCancellationNotice>? pendingRecipientCancellationNotices,
    List<IncomingManualConnectRequest>? pendingManualConnectRequests,
    List<RemoteManualDisconnectNotice>? pendingManualDisconnectNotices,
    List<PrivateNetworkProfile>? privateNetworkProfiles,
    Object? activePrivateProfileId = _sentinel,
    bool? categorizeReceivedFiles,
    bool? rememberCategorizeFilesChoice,
  }) {
    return AppState(
      devices: devices ?? this.devices,
      activeTransfers: activeTransfers ?? this.activeTransfers,
      history: history ?? this.history,
      webState: webState ?? this.webState,
      downloadDirectory: downloadDirectory ?? this.downloadDirectory,
      pendingIncomingRequests:
          pendingIncomingRequests ?? this.pendingIncomingRequests,
      pendingPairingRequests:
          pendingPairingRequests ?? this.pendingPairingRequests,
      themeMode: themeMode ?? this.themeMode,
      themeSeed: themeSeed ?? this.themeSeed,
      useSystemAccent: useSystemAccent ?? this.useSystemAccent,
      useDefaultDeviceIcon: useDefaultDeviceIcon ?? this.useDefaultDeviceIcon,
      customDeviceIcon: customDeviceIcon ?? this.customDeviceIcon,
      localDeviceName: localDeviceName ?? this.localDeviceName,
      localDeviceId: localDeviceId ?? this.localDeviceId,
      localDeviceManufacturer:
          localDeviceManufacturer ?? this.localDeviceManufacturer,
      localDevicePlatform: localDevicePlatform ?? this.localDevicePlatform,
      localDeviceCpuArchitecture:
          localDeviceCpuArchitecture ?? this.localDeviceCpuArchitecture,
      installedApkType:
          installedApkType ?? this.installedApkType,
      localDeviceBaseName: localDeviceBaseName ?? this.localDeviceBaseName,
      localDeviceNumber: localDeviceNumber ?? this.localDeviceNumber,
      localIp: localIp ?? this.localIp,
      localIps: localIps ?? this.localIps,
      pendingWebPeerRequests:
          pendingWebPeerRequests ?? this.pendingWebPeerRequests,
      connectedWebPeers: connectedWebPeers ?? this.connectedWebPeers,
      pendingWebIncomingUploads:
          pendingWebIncomingUploads ?? this.pendingWebIncomingUploads,
      tempLinkShare: tempLinkShare ?? this.tempLinkShare,
      transferSessionItems: transferSessionItems ?? this.transferSessionItems,
      transferSessionActive:
          transferSessionActive ?? this.transferSessionActive,
      pendingSharedFilePaths:
          pendingSharedFilePaths ?? this.pendingSharedFilePaths,
      pendingSharedTexts: pendingSharedTexts ?? this.pendingSharedTexts,
      sharedImportInProgress:
          sharedImportInProgress ?? this.sharedImportInProgress,
      pendingTransferPreviewTexts:
          pendingTransferPreviewTexts ?? this.pendingTransferPreviewTexts,
      pendingTransferPreviewFiles:
          pendingTransferPreviewFiles ?? this.pendingTransferPreviewFiles,
      pendingApkPreviewFiles:
          pendingApkPreviewFiles ?? this.pendingApkPreviewFiles,
      pendingSystemMessages:
          pendingSystemMessages ?? this.pendingSystemMessages,
      trustedPeers: trustedPeers ?? this.trustedPeers,
      favoritePeers: favoritePeers ?? this.favoritePeers,
      quickSaveMode: quickSaveMode ?? this.quickSaveMode,
      quickSaveInfoDismissedModes:
          quickSaveInfoDismissedModes ?? this.quickSaveInfoDismissedModes,
      saveMediaToGallery: saveMediaToGallery ?? this.saveMediaToGallery,
      requirePairingCodeForDirectTransfers:
          requirePairingCodeForDirectTransfers ??
          this.requirePairingCodeForDirectTransfers,
      showIncomingRequestList:
          showIncomingRequestList ?? this.showIncomingRequestList,
      maxIncomingRequests: maxIncomingRequests ?? this.maxIncomingRequests,
      incomingRequestTimeoutSeconds:
          incomingRequestTimeoutSeconds ?? this.incomingRequestTimeoutSeconds,
      advancedFeaturesEnabled:
          advancedFeaturesEnabled ?? this.advancedFeaturesEnabled,
      parallelSendingEnabled:
          parallelSendingEnabled ?? this.parallelSendingEnabled,
      manualConnectEnabled: manualConnectEnabled ?? this.manualConnectEnabled,
      semiPrivateModeEnabled:
          semiPrivateModeEnabled ?? this.semiPrivateModeEnabled,
      customListeningPort: customListeningPort ?? this.customListeningPort,
      fullPrivateModeEnabled:
          fullPrivateModeEnabled ?? this.fullPrivateModeEnabled,
      privateDiscoveryPort: privateDiscoveryPort ?? this.privateDiscoveryPort,
      privateListeningPort: privateListeningPort ?? this.privateListeningPort,
      pendingRecipientCancellationNotices:
          pendingRecipientCancellationNotices ??
          this.pendingRecipientCancellationNotices,
      pendingManualConnectRequests:
          pendingManualConnectRequests ?? this.pendingManualConnectRequests,
      pendingManualDisconnectNotices:
          pendingManualDisconnectNotices ?? this.pendingManualDisconnectNotices,
      privateNetworkProfiles:
          privateNetworkProfiles ?? this.privateNetworkProfiles,
      activePrivateProfileId: identical(activePrivateProfileId, _sentinel)
          ? this.activePrivateProfileId
          : activePrivateProfileId as String?,
      categorizeReceivedFiles:
          categorizeReceivedFiles ?? this.categorizeReceivedFiles,
      rememberCategorizeFilesChoice:
          rememberCategorizeFilesChoice ?? this.rememberCategorizeFilesChoice,
    );
  }

  PrivateNetworkProfile? get activePrivateProfile {
    if (activePrivateProfileId == null) return null;
    for (final p in privateNetworkProfiles) {
      if (p.id == activePrivateProfileId) {
        return p;
      }
    }
    return null;
  }
}

// Sentinel value used by copyWith to distinguish between 'not provided' and
// explicit null for nullable fields.
const Object _sentinel = Object();

final discoveryServiceProvider = Provider<DiscoveryService>((ref) {
  final service = DiscoveryService();
  ref.onDispose(() {
    service.dispose();
  });
  return service;
});

final tcpTransferServiceProvider = Provider<TcpTransferService>((ref) {
  final service = TcpTransferService();
  ref.onDispose(() {
    service.dispose();
  });
  return service;
});

final androidSafServiceProvider = Provider<AndroidSafService>((ref) {
  return AndroidSafService();
});

final webServerServiceProvider = Provider<WebServerService>((ref) {
  final service = WebServerService();
  ref.onDispose(() {
    service.dispose();
  });
  return service;
});

final temporaryLinkShareServiceProvider = Provider<TemporaryLinkShareService>((
  ref,
) {
  final service = TemporaryLinkShareService();
  ref.onDispose(() {
    service.dispose();
  });
  return service;
});

/// Custom device icons offered on a Chromebook, in display order.
const chromeOSCustomDeviceIcons = <DeviceType>[
  DeviceType.chromeos,
  DeviceType.laptop,
  DeviceType.desktop,
  DeviceType.tablet,
];

final shareIntentServiceProvider = Provider<ShareIntentService>((ref) {
  final service = ShareIntentService();
  ref.onDispose(() {
    service.dispose();
  });
  return service;
});

final mediaStoreServiceProvider = Provider<MediaStoreService>((ref) {
  return const MediaStoreService();
});

final historyDatabaseServiceProvider = Provider<HistoryDatabaseService>((ref) {
  final db = HistoryDatabaseService();
  ref.onDispose(() {
    unawaited(db.close());
  });
  return db;
});

final appControllerProvider = NotifierProvider<AppController, AppState>(
  AppController.new,
);

class AppController extends Notifier<AppState> {
  late final DiscoveryService _discovery;
  late final TcpTransferService _transfer;
  late final WebServerService _web;
  late final TemporaryLinkShareService _tempShare;
  late final ShareIntentService _shareIntent;
  late final MediaStoreService _mediaStore;
  late final HistoryDatabaseService _historyDb;

  @override
  AppState build() {
    _discovery = ref.read(discoveryServiceProvider);
    _transfer = ref.read(tcpTransferServiceProvider);
    _web = ref.read(webServerServiceProvider);
    _tempShare = ref.read(temporaryLinkShareServiceProvider);
    _shareIntent = ref.read(shareIntentServiceProvider);
    _mediaStore = ref.read(mediaStoreServiceProvider);
    _historyDb = ref.read(historyDatabaseServiceProvider);
    ref.onDispose(_disposeResources);
    return AppState.initial();
  }
  final PrivateProfileManager _profileManager = PrivateProfileManager();
  SharedPreferences? _prefs;
  bool _updatingNetworkServices = false;
  bool _networkServicesUpdatePending = false;
  static const _themeModeKey = 'settings.themeMode';
  static const _themeSeedKey = 'settings.themeSeed';
  static const _useSystemAccentKey = 'settings.useSystemAccent';
  static const _useDefaultDeviceIconKey = 'settings.useDefaultDeviceIcon';
  static const _customDeviceIconKey = 'settings.customDeviceIcon';
  static const _downloadDirectoryKey = 'settings.downloadDirectory';
  static const _saveMediaToGalleryKey = 'settings.saveMediaToGallery';
  static const _categorizeReceivedFilesKey = 'receive.categorizeReceivedFiles';
  static const _rememberCategorizeFilesChoiceKey =
      'receive.rememberCategorizeFilesChoice';
  static const _trustedPeersKey = 'security.trustedPeers';
  static const _favoritePeersKey = 'peers.favoritePeers';
  static const _historyKey = 'history.entries';
  static const _requirePairingCodeKey = 'security.requirePairingCode';
  static const _quickSaveModeKey = 'receive.quickSaveMode';
  static const _quickSaveDismissedModesKey = 'receive.quickSaveDismissedModes';
  static const _showIncomingRequestListKey = 'receive.showIncomingRequestList';
  static const _maxIncomingRequestsKey = 'receive.maxIncomingRequests';
  static const _incomingRequestTimeoutSecondsKey =
      'receive.incomingRequestTimeoutSeconds';

  static const _advancedFeaturesEnabledKey = 'advanced.advancedFeaturesEnabled';
  static const _parallelSendingEnabledKey = 'advanced.parallelSendingEnabled';
  static const _manualConnectEnabledKey = 'advanced.manualConnectEnabled';
  static const _semiPrivateModeEnabledKey = 'advanced.semiPrivateModeEnabled';
  static const _customListeningPortKey = 'advanced.customListeningPort';
  static const _fullPrivateModeEnabledKey = 'advanced.fullPrivateModeEnabled';
  static const _privateDiscoveryPortKey = 'advanced.privateDiscoveryPort';
  static const _privateListeningPortKey = 'advanced.privateListeningPort';

  StreamSubscription<List<DeviceModel>>? _devicesSub;
  StreamSubscription<List<TransferModel>>? _activeSub;
  StreamSubscription<TransferModel>? _completedTransferSub;
  StreamSubscription<List<TransferHistoryEntry>>? _historySub;
  StreamSubscription<List<IncomingTransferRequest>>? _incomingSub;
  StreamSubscription<List<IncomingPairingRequest>>? _incomingPairingSub;
  StreamSubscription<List<RemoteUnpairNotice>>? _remoteUnpairSub;
  StreamSubscription<List<IncomingManualConnectRequest>>? _incomingManualConnectSub;
  StreamSubscription<List<RemoteManualDisconnectNotice>>? _remoteManualDisconnectSub;
  StreamSubscription<WebShareState>? _webSub;
  StreamSubscription<List<WebPeerConnectRequest>>? _webPeerReqSub;
  StreamSubscription<List<WebPeer>>? _webPeerSub;
  StreamSubscription<List<WebIncomingUploadRequest>>? _webIncomingUploadSub;
  StreamSubscription<List<TransferHistoryEntry>>? _webHistorySub;
  StreamSubscription<TransferModel>? _webCompletedTransferSub;
  StreamSubscription<TemporaryLinkShareState>? _tempShareSub;
  StreamSubscription<SharedIntentPayload>? _sharedPayloadSub;
  StreamSubscription<bool>? _sharedImportSub;

  List<TransferHistoryEntry> _tcpHistory = const [];
  List<TransferHistoryEntry> _webHistory = const [];
  List<TransferHistoryEntry> _persistedHistory = const [];
  final Map<String, TransferModel> _transferSessionMap =
      <String, TransferModel>{};
  final Set<String> _gallerySyncedPaths = <String>{};
  final Set<String> _processedRemoteUnpairNoticeIds = <String>{};
  final Set<String> _processedRemoteManualDisconnectNoticeIds = <String>{};
  final Set<String> _knownIncomingRequestIds = <String>{};
  bool _scanningSubnet = false;
  bool _verifyingProbed = false;
  Timer? _probedVerifyTimer;

  Future<void> bootstrap() async {
    _prefs ??= await SharedPreferences.getInstance();

    // Batch all SharedPreferences reads
    final restoredThemeMode =
        _themeModeFromName(_prefs!.getString(_themeModeKey)) ??
        ThemeMode.system;
    final restoredUseSystemAccent =
        _prefs!.getBool(_useSystemAccentKey) ?? true;
    final restoredUseDefaultDeviceIcon =
        _prefs!.getBool(_useDefaultDeviceIconKey) ?? true;
    final restoredCustomDeviceIconStr =
        _prefs!.getString(_customDeviceIconKey) ?? '';
    DeviceType restoredCustomDeviceIcon = DeviceType.other;
    if (restoredCustomDeviceIconStr.isNotEmpty) {
      try {
        restoredCustomDeviceIcon = DeviceType.values.firstWhere(
          (e) => e.name == restoredCustomDeviceIconStr,
        );
      } catch (_) {}
    }
    // A Chromebook only offers ChromeOS / Laptop / Desktop / Tablet as custom
    // icons (no phone), with ChromeOS preselected.
    if (DeviceEnvironment.isChromeOS &&
        !chromeOSCustomDeviceIcons.contains(restoredCustomDeviceIcon)) {
      restoredCustomDeviceIcon = DeviceType.chromeos;
    }
    final restoredThemeSeedValue =
        _prefs!.getInt(_themeSeedKey) ?? Colors.indigo.toARGB32();
    final restoredSaveMediaToGallery =
        _prefs!.getBool(_saveMediaToGalleryKey) ?? true;
    final restoredCategorizeReceivedFiles =
        _prefs!.getBool(_categorizeReceivedFilesKey) ?? true;
    final restoredRememberCategorizeFilesChoice =
        _prefs!.getBool(_rememberCategorizeFilesChoiceKey) ?? false;
    final restoredTrustedPeers = _restoreTrustedPeers(
      _prefs!.getStringList(_trustedPeersKey) ?? const <String>[],
    );
    final restoredFavoritePeers = _restoreFavoritePeers(
      _prefs!.getStringList(_favoritePeersKey) ?? const <String>[],
    );
    final restoredRequirePairingCode =
        _prefs!.getBool(_requirePairingCodeKey) ?? false;
    final restoredQuickSaveMode = _quickSaveModeFromName(
      _prefs!.getString(_quickSaveModeKey),
    );
    final restoredDismissedModes = _restoreQuickSaveDismissedModes(
      _prefs!.getStringList(_quickSaveDismissedModesKey) ?? const <String>[],
    );
    final restoredShowIncomingRequestList =
        _prefs!.getBool(_showIncomingRequestListKey) ?? false;
    final restoredMaxIncomingRequests =
        _prefs!.getInt(_maxIncomingRequestsKey) ?? 5;
    final restoredIncomingRequestTimeoutSeconds =
        _prefs!.getInt(_incomingRequestTimeoutSecondsKey) ?? 60;
    _persistedHistory = await _loadHistory();

    final restoredAdvancedFeaturesEnabled = _prefs!.getBool(_advancedFeaturesEnabledKey) ?? false;
    final restoredParallelSendingEnabled = _prefs!.getBool(_parallelSendingEnabledKey) ?? false;
    final restoredManualConnectEnabled = restoredRequirePairingCode ? false : (_prefs!.getBool(_manualConnectEnabledKey) ?? false);
    final restoredSemiPrivateModeEnabled = restoredRequirePairingCode ? false : (_prefs!.getBool(_semiPrivateModeEnabledKey) ?? false);
    final restoredCustomListeningPort = _prefs!.getInt(_customListeningPortKey) ?? TcpTransferService.defaultPort;
    final restoredFullPrivateModeEnabled = restoredRequirePairingCode ? false : (_prefs!.getBool(_fullPrivateModeEnabledKey) ?? false);
    final restoredPrivateDiscoveryPort = _prefs!.getInt(_privateDiscoveryPortKey) ?? 45454;
    final restoredPrivateListeningPort = _prefs!.getInt(_privateListeningPortKey) ?? TcpTransferService.defaultPort;

    // Load private network profiles (includes migration).
    await _profileManager.load(_prefs!);

    // Parallelize async operations that don't depend on each other
    final downloadDirFuture = _resolveDownloadDirectory(
      preferred: _prefs!.getString(_downloadDirectoryKey),
    );
    final localIpFuture = _discovery.getLocalIp();
    final localIpsFuture = _discovery.getAllLocalIps();
    final shareIntentFuture = Future<void>(() async {
      await _shareIntent.initialize();
      // Subscribed immediately, not deferred with the other stream listeners
      // below: sharedPayloadStream is a broadcast stream with no replay, so a
      // share-intent event arriving in the gap before a listener existed was
      // silently dropped — the app just opened with nothing imported.
      _sharedPayloadSub ??= _shareIntent.sharedPayloadStream.listen((payload) {
        _reportFailedSharedImports(payload.failedCount);
        if (payload.isEmpty) {
          return;
        }
        final mergedFiles = _mergeUnique(
          state.pendingSharedFilePaths,
          payload.filePaths,
        );
        final mergedTexts = _mergeUnique(
          state.pendingSharedTexts,
          payload.texts,
        );
        state = state.copyWith(
          pendingSharedFilePaths: mergedFiles,
          pendingSharedTexts: mergedTexts,
        );
      });
      _sharedImportSub ??= _shareIntent.importInProgressStream.listen((
        importing,
      ) {
        if (state.sharedImportInProgress != importing) {
          state = state.copyWith(sharedImportInProgress: importing);
        }
      });
    });

    final downloadDir = await downloadDirFuture;
    if (restoredCategorizeReceivedFiles) {
      unawaited(FileUtils.ensureCategoryFoldersExist(downloadDir));
    }
    final installedApkType = await Future<String>(() async {
      if (kIsWeb || !Platform.isAndroid) return '';
      return AndroidStorageService().getInstalledApkType();
    });
    await shareIntentFuture;
    final initialShared = await _shareIntent.consumePendingSharedPayload();
    // Applied right away (not with the big state update below) so a later
    // "import finished" event from the stream can't be overwritten by this
    // older snapshot.
    if (initialShared.importing && !state.sharedImportInProgress) {
      state = state.copyWith(sharedImportInProgress: true);
    }
    _reportFailedSharedImports(initialShared.failedCount);
    // Only safe now, after any share-intent file has been claimed above —
    // this wipes the OS temp/cache directory, which on Android is the same
    // directory a cold "share to DropNet" launch just staged a file into.
    final shareExtensionInboxPath = await _shareIntent.getShareExtensionInboxPath();
    unawaited(
      CacheCleanupService.sweepColdStart(
        excludePaths: initialShared.filePaths,
        shareExtensionInboxPath: shareExtensionInboxPath,
      ),
    );

    await _discovery.updateDeviceNumber(1000 + Random.secure().nextInt(9000));
    await _discovery.updatePairingModeEnabled(restoredRequirePairingCode);
    if (!restoredUseDefaultDeviceIcon) {
      await _discovery.updateCustomDeviceType(restoredCustomDeviceIcon);
    }

    final effectiveQuickSaveMode =
        restoredRequirePairingCode ||
            (restoredShowIncomingRequestList &&
                restoredQuickSaveMode == QuickSaveMode.on)
        ? QuickSaveMode.off
        : restoredQuickSaveMode;

    // Save download directory if changed
    final restoredDownloadDir = _prefs!.getString(_downloadDirectoryKey);
    if ((restoredDownloadDir ?? '').trim() != downloadDir.trim()) {
      unawaited(_saveDownloadDirectory(downloadDir));
    }

    // Configure ports and modes before starting.
    // When Full Private Mode is on, prefer the active profile's ports.
    final activeProfile = _profileManager.activeProfile;
    final listeningPort = restoredFullPrivateModeEnabled
        ? (activeProfile?.listeningPort ?? restoredPrivateListeningPort)
        : restoredCustomListeningPort;

    final discoveryPort = restoredFullPrivateModeEnabled
        ? (activeProfile?.discoveryPort ?? restoredPrivateDiscoveryPort)
        : 45454;

    final broadcastingEnabled = !restoredSemiPrivateModeEnabled;

    _discovery.configure(
      discoveryPort: discoveryPort,
      listeningPort: listeningPort,
      broadcastingEnabled: broadcastingEnabled,
      fullPrivateMode: restoredFullPrivateModeEnabled,
    );

    // Parallelize discovery and transfer startup
    try {
      await Future.wait<void>([
        _discovery.start(),
        _transfer.startReceiver(
          saveDirectory: downloadDir,
          port: listeningPort,
          categorizeFiles: restoredCategorizeReceivedFiles,
        ),
      ]);
    } catch (e) {
      if (kDebugMode) {
        print('Error starting network services: $e');
      }
    }

    final localIp = await localIpFuture;
    final localIps = await localIpsFuture;

    // Update state with all settings (now that identity/discovery is started and loaded)
    state = state.copyWith(
      downloadDirectory: downloadDir,
      themeMode: restoredThemeMode,
      useSystemAccent: restoredUseSystemAccent,
      themeSeed: Color(restoredThemeSeedValue),
      localDeviceName: _discovery.deviceName,
      localDeviceId: _discovery.deviceId,
      localDeviceManufacturer: _discovery.manufacturerTag,
      localDevicePlatform: _discovery.platformTag,
      localDeviceCpuArchitecture: _discovery.cpuArchitectureTag,
      installedApkType: installedApkType,
      localDeviceBaseName: _discovery.deviceBaseName,
      localDeviceNumber: _discovery.deviceNumber,
      localIp: localIp,
      localIps: localIps,
      history: _persistedHistory,
      saveMediaToGallery: restoredSaveMediaToGallery,
      categorizeReceivedFiles: restoredCategorizeReceivedFiles,
      rememberCategorizeFilesChoice: restoredRememberCategorizeFilesChoice,
      // Merged, not assigned: a share delivered through the live stream
      // while bootstrap was still running (warm share, or a slow cold-start
      // copy finishing early) is already in state and must not be wiped.
      pendingSharedFilePaths: _mergeUnique(
        state.pendingSharedFilePaths,
        initialShared.filePaths,
      ),
      pendingSharedTexts: _mergeUnique(
        state.pendingSharedTexts,
        initialShared.texts,
      ),
      trustedPeers: restoredTrustedPeers,
      favoritePeers: restoredFavoritePeers,
      quickSaveMode: effectiveQuickSaveMode,
      useDefaultDeviceIcon: restoredUseDefaultDeviceIcon,
      customDeviceIcon: restoredCustomDeviceIcon,
      quickSaveInfoDismissedModes: restoredDismissedModes,
      requirePairingCodeForDirectTransfers: restoredRequirePairingCode,
      showIncomingRequestList: restoredShowIncomingRequestList,
      maxIncomingRequests: restoredMaxIncomingRequests,
      incomingRequestTimeoutSeconds: restoredIncomingRequestTimeoutSeconds,
      advancedFeaturesEnabled: restoredAdvancedFeaturesEnabled,
      parallelSendingEnabled: restoredParallelSendingEnabled,
      manualConnectEnabled: restoredManualConnectEnabled,
      semiPrivateModeEnabled: restoredSemiPrivateModeEnabled,
      customListeningPort: restoredCustomListeningPort,
      fullPrivateModeEnabled: restoredFullPrivateModeEnabled,
      privateDiscoveryPort: restoredPrivateDiscoveryPort,
      privateListeningPort: restoredPrivateListeningPort,
      pendingRecipientCancellationNotices: const [],
      pendingManualDisconnectNotices: const [],
      privateNetworkProfiles: _profileManager.profiles,
      activePrivateProfileId: _profileManager.activeProfileId,
    );

    if (effectiveQuickSaveMode != restoredQuickSaveMode) {
      unawaited(_saveQuickSaveMode(effectiveQuickSaveMode));
    }

    // Defer stream subscriber setup to avoid blocking app startup
    unawaited(
      Future<void>(() async {
        await Future<void>.delayed(
          Duration.zero,
        ); // Yield to allow UI to render
        _setupStreamSubscribers();
        unawaited(_updateTransferIdentity());
      }),
    );

    // Fallback for networks that block UDP broadcast/mDNS between clients
    // (e.g. some ISP routers' "client isolation") but still route normal
    // unicast TCP: if broadcast/mDNS discovery hasn't found anyone after a
    // few announce cycles, try a one-time subnet probe in the background.
    unawaited(
      Future<void>(() async {
        await Future<void>.delayed(const Duration(seconds: 6));
        if (state.devices.isEmpty) {
          await scanLocalSubnetForDevices();
        }
      }),
    );

    _probedVerifyTimer ??= Timer.periodic(
      const Duration(seconds: 8),
      (_) {
        if (!state.fullPrivateModeEnabled &&
            _discovery.probedDevices.isNotEmpty) {
          unawaited(verifyProbedDevices());
        }
      },
    );
  }

  void _setupStreamSubscribers() {
    _devicesSub ??= _discovery.devicesStream.listen((devices) {
      final previousFavorites = state.favoritePeers;
      final syncedFavorites = _syncFavoritePeersWithDevices(
        previousFavorites,
        devices,
      );
      state = state.copyWith(devices: devices, favoritePeers: syncedFavorites);
      if (!_sameFavoritePeerList(syncedFavorites, previousFavorites)) {
        unawaited(_saveFavoritePeers(syncedFavorites));
      }
    });

    _activeSub ??= _transfer.activeTransfersStream.listen((activeTransfers) {
      if (activeTransfers.isNotEmpty && !state.transferSessionActive) {
        _transferSessionMap.clear();
        for (final transfer in activeTransfers) {
          _transferSessionMap[transfer.id] = transfer;
        }
        state = state.copyWith(
          activeTransfers: activeTransfers,
          transferSessionActive: true,
          transferSessionItems: _sortedTransferSessionItems(),
        );
        return;
      }

      if (state.transferSessionActive) {
        for (final transfer in activeTransfers) {
          _transferSessionMap[transfer.id] = transfer;
        }
      }

      state = state.copyWith(
        activeTransfers: activeTransfers,
        transferSessionItems: state.transferSessionActive
            ? _sortedTransferSessionItems()
            : state.transferSessionItems,
      );
    });

    _completedTransferSub ??= _transfer.completedTransfersStream.listen((
      completedTransfer,
    ) {
      if (!state.transferSessionActive && state.activeTransfers.isEmpty) {
        _transferSessionMap.clear();
        state = state.copyWith(transferSessionActive: true);
      }
      _transferSessionMap[completedTransfer.id] = completedTransfer;
      state = state.copyWith(
        transferSessionItems: _sortedTransferSessionItems(),
      );
      if (completedTransfer.direction == TransferDirection.received &&
          completedTransfer.status == TransferStatus.completed &&
          state.saveMediaToGallery) {
        final localPath = completedTransfer.localPath;
        if (localPath != null && localPath.trim().isNotEmpty) {
          unawaited(_saveMediaToGalleryIfEligible(localPath));
        }
      }
      if (completedTransfer.direction == TransferDirection.sent &&
          completedTransfer.status == TransferStatus.canceled &&
          completedTransfer.errorMessage == 'Cancelled by recipient.') {
        final notices = List<RecipientCancellationNotice>.from(state.pendingRecipientCancellationNotices)
          ..add(RecipientCancellationNotice(
            sessionId: completedTransfer.sessionId ?? completedTransfer.id,
            deviceName: completedTransfer.deviceName,
          ));
        state = state.copyWith(pendingRecipientCancellationNotices: notices);
      }
      unawaited(_enqueueTransferPreviewIfEligible(completedTransfer));
    });

    _historySub ??= _transfer.historyStream.listen((history) {
      _tcpHistory = history;
      _emitCombinedHistory();
    });

    _incomingSub ??= _transfer.incomingRequestsStream.listen(
      _onIncomingTransferRequests,
    );
    // The TCP receiver starts during bootstrap, before this subscription
    // exists, and its request stream doesn't replay. A request that arrived
    // in that window was never shown to the user and silently expired into a
    // rejection, so catch up with whatever is already waiting.
    final alreadyPending = _transfer.pendingIncomingRequests;
    if (alreadyPending.isNotEmpty) {
      _onIncomingTransferRequests(alreadyPending);
    }

    _incomingPairingSub ??= _transfer.incomingPairingRequestsStream.listen((
      requests,
    ) {
      state = state.copyWith(pendingPairingRequests: requests);
    });

    _incomingManualConnectSub ??= _transfer.incomingManualConnectRequestsStream.listen((
      requests,
    ) {
      state = state.copyWith(pendingManualConnectRequests: requests);
    });

    _setupRemainingStreamSubscribers();
  }

  void _onIncomingTransferRequests(List<IncomingTransferRequest> requests) {
      var incomingRequests = requests;

      if (state.requirePairingCodeForDirectTransfers) {
        final trustedRequests = <IncomingTransferRequest>[];
        for (final request in requests) {
          if (_isIncomingRequestTrusted(request)) {
            trustedRequests.add(request);
            continue;
          }
          _transfer.rejectIncomingRequest(request.id);
        }
        incomingRequests = trustedRequests;
      }

      if (state.showIncomingRequestList) {
        final maxRequests = state.maxIncomingRequests.clamp(1, 100);
        if (incomingRequests.length > maxRequests) {
          final overflow = incomingRequests.skip(maxRequests);
          for (final request in overflow) {
            _transfer.rejectIncomingRequest(request.id);
          }
          incomingRequests = incomingRequests
              .take(maxRequests)
              .toList(growable: false);
        }
      }

      final nextIds = incomingRequests.map((request) => request.id).toSet();
      final hasNewIncoming = nextIds.any(
        (requestId) => !_knownIncomingRequestIds.contains(requestId),
      );
      _knownIncomingRequestIds
        ..clear()
        ..addAll(nextIds);

      if (state.showIncomingRequestList && hasNewIncoming) {
        final pendingMessages = List<String>.from(state.pendingSystemMessages)
          ..add('New incoming request detected');
        state = state.copyWith(
          pendingIncomingRequests: incomingRequests,
          pendingSystemMessages: pendingMessages,
        );
        return;
      }

      state = state.copyWith(pendingIncomingRequests: incomingRequests);
  }

  void _setupRemainingStreamSubscribers() {
    _remoteManualDisconnectSub ??= _transfer.remoteManualDisconnectNoticesStream.listen((notices) {
      final nextNotices = List<RemoteManualDisconnectNotice>.from(state.pendingManualDisconnectNotices);
      var updated = false;

      for (final notice in notices) {
        if (!_processedRemoteManualDisconnectNoticeIds.add(notice.id)) {
          continue;
        }

        final matchedDevice = state.devices.where(
          (d) {
            final key = d.deviceId.trim().isEmpty ? d.ipAddress : d.deviceId.trim();
            final noticeKey = notice.fromDeviceId.trim().isEmpty ? notice.fromAddress : notice.fromDeviceId.trim();
            return key.toLowerCase() == noticeKey.toLowerCase();
          },
        ).firstOrNull;
        // Older builds labelled subnet-probed peers as manual and let the
        // user "disconnect" them. If we only know this peer through normal
        // discovery there was never a manual connection on our side: don't
        // drop it from the list or tell the user one was disconnected.
        if (matchedDevice != null && !_discovery.isManualDevice(matchedDevice)) {
          continue;
        }

        nextNotices.add(notice);
        updated = true;

        if (matchedDevice != null) {
          _discovery.removeManualDevice(matchedDevice);
        }
      }

      if (updated) {
        state = state.copyWith(pendingManualDisconnectNotices: nextNotices);
      }
    });

    _remoteUnpairSub ??= _transfer.remoteUnpairNoticesStream.listen((notices) {
      var trustedPeers = state.trustedPeers;
      var trustedPeersUpdated = false;
      var messagesAdded = false;
      final pendingMessages = List<String>.from(state.pendingSystemMessages);

      for (final notice in notices) {
        if (!_processedRemoteUnpairNoticeIds.add(notice.id)) {
          continue;
        }

        final peerKey = trustedPeerKey(
          notice.fromDeviceId,
          notice.fromTlsCertificateSha256,
        );
        final next = trustedPeers
            .where(
              (peer) =>
                  trustedPeerKey(peer.deviceId, peer.tlsCertificateSha256) !=
                  peerKey,
            )
            .toList(growable: false);
        if (next.length != trustedPeers.length) {
          trustedPeers = next;
          trustedPeersUpdated = true;
          final fromName = notice.fromDeviceName.trim().isEmpty
              ? 'A paired device'
              : notice.fromDeviceName.trim();
          pendingMessages.add('$fromName unpaired this device.');
          messagesAdded = true;
        }
      }

      if (trustedPeersUpdated) {
        unawaited(_saveTrustedPeers(trustedPeers));
      }

      if (trustedPeersUpdated || messagesAdded) {
        state = state.copyWith(
          trustedPeers: trustedPeers,
          pendingSystemMessages: pendingMessages,
        );
      }
    });

    _webSub ??= _web.stateStream.listen((webState) {
      state = state.copyWith(webState: webState);
    });

    _webPeerReqSub ??= _web.pendingPeerRequestsStream.listen((requests) {
      state = state.copyWith(pendingWebPeerRequests: requests);
    });

    _webPeerSub ??= _web.connectedPeersStream.listen((peers) {
      state = state.copyWith(connectedWebPeers: peers);
    });

    _webIncomingUploadSub ??= _web.incomingUploadRequestsStream.listen((
      requests,
    ) {
      state = state.copyWith(pendingWebIncomingUploads: requests);
    });

    _webHistorySub ??= _web.historyStream.listen((history) {
      final previousWebHistory = _webHistory;
      _webHistory = history;
      unawaited(
        _syncNewWebReceivedMediaToGallery(
          previous: previousWebHistory,
          current: history,
        ),
      );
      _emitCombinedHistory();
    });

    _webCompletedTransferSub ??= _web.completedWebTransferStream.listen((
      completedTransfer,
    ) {
      if (!state.transferSessionActive && state.activeTransfers.isEmpty) {
        _transferSessionMap.clear();
        state = state.copyWith(transferSessionActive: true);
      }
      _transferSessionMap[completedTransfer.id] = completedTransfer;
      state = state.copyWith(
        transferSessionItems: _sortedTransferSessionItems(),
      );
      if (completedTransfer.direction == TransferDirection.received &&
          completedTransfer.status == TransferStatus.completed &&
          state.saveMediaToGallery) {
        final localPath = completedTransfer.localPath;
        if (localPath != null && localPath.trim().isNotEmpty) {
          unawaited(_saveMediaToGalleryIfEligible(localPath));
        }
      }
      unawaited(_enqueueTransferPreviewIfEligible(completedTransfer));
    });

    _tempShareSub ??= _tempShare.stateStream.listen((tempShareState) {
      state = state.copyWith(tempLinkShare: tempShareState);
    });
  }

  void addManualDevice(DeviceModel device) {
    _discovery.addManualDevice(device);
  }

  bool isManualDevice(DeviceModel device) {
    return state.manualConnectEnabled && _discovery.isManualDevice(device);
  }

  void removeManualDevice(DeviceModel device) {
    unawaited(() async {
      try {
        final localFingerprint = await _discovery.ensureLocalTlsCertificateSha256();
        await _transfer.requestManualDisconnect(
          target: device,
          senderDeviceName: _taggedLocalName(),
          senderDeviceId: state.localDeviceId,
          senderTlsCertificateSha256: localFingerprint,
          port: device.port ?? TcpTransferService.defaultPort,
        );
      } catch (_) {}
    }());
    _discovery.removeManualDevice(device);
  }

  void dismissManualDisconnectNotice(String id) {
    final nextNotices = state.pendingManualDisconnectNotices
        .where((n) => n.id != id)
        .toList(growable: false);
    state = state.copyWith(pendingManualDisconnectNotices: nextNotices);
  }

  Future<String> getLocalTlsCertificateSha256() async {
    return _discovery.ensureLocalTlsCertificateSha256();
  }

  /// Gives the sender the freshest discovery record for a target right
  /// before each connection attempt (see [TcpTransferService.targetResolver]).
  DeviceModel? _latestDiscoveredTarget(DeviceModel target) {
    final id = target.deviceId.trim();
    if (id.isEmpty) {
      return null;
    }
    final fresh = state.devices
        .where((device) => device.deviceId.trim() == id)
        .firstOrNull;
    if (fresh == null) {
      return null;
    }
    if ((fresh.tlsCertificateSha256 ?? '').trim().isEmpty ||
        fresh.ipAddress.trim().isEmpty) {
      return null;
    }
    // Paired devices stay pinned to the identity recorded when pairing; a
    // discovery record claiming a different one is never trusted silently.
    if (state.requirePairingCodeForDirectTransfers && !isTargetTrusted(fresh)) {
      return null;
    }
    return fresh;
  }

  Future<void> _updateTransferIdentity() async {
    _transfer.targetResolver = _latestDiscoveredTarget;
    final fingerprint = await _discovery.ensureLocalTlsCertificateSha256();
    _transfer.setIdentity(
      name: _discovery.deviceName,
      id: _discovery.deviceId,
      platform: _discovery.platformTag,
      type: state.customDeviceIcon.name,
      tls: fingerprint,
      manufacturer: _discovery.manufacturerTag,
    );
  }

  Future<DeviceModel> checkDirectDevice(String ip, int port) async {
    return _transfer.checkDirectDevice(
      ip,
      port,
      userInitiatedDirectIp: state.manualConnectEnabled,
    );
  }

  /// Re-checks already-known subnet-probed peers via direct TCP so their
  /// presence, absence, and updated metadata stay accurate even when UDP
  /// broadcast and mDNS multicast are unavailable.
  Future<void> verifyProbedDevices() async {
    if (state.fullPrivateModeEnabled || _verifyingProbed) {
      return;
    }
    final probed = _discovery.probedDevices;
    if (probed.isEmpty) {
      return;
    }
    _verifyingProbed = true;
    try {
      await Future.wait(
        probed.map((peer) async {
          try {
            final updated = await _transfer.checkDirectDevice(
              peer.ipAddress,
              peer.port ?? TcpTransferService.defaultPort,
              connectTimeout: const Duration(milliseconds: 350),
              responseTimeout: const Duration(milliseconds: 350),
              userInitiatedDirectIp: false,
            );
            if (updated.deviceId != _discovery.deviceId) {
              _discovery.upsertProbedDevice(updated);
            }
          } catch (_) {
            _discovery.removeProbedDevice(peer);
          }
        }),
      );
    } finally {
      _verifyingProbed = false;
    }
  }

  /// Fallback discovery for networks that block UDP broadcast/mDNS
  /// multicast between clients (or recover peers that vanished during mobile
  /// Wi-Fi sleep). First verifies existing probed peers, then probes recently
  /// seen peer endpoints in <350ms, then gently sweeps the /24 subnet in
  /// small non-blocking batches so UI frames on iOS/Android stay responsive. A
  /// no-op while Full Private Mode is on.
  Future<void> scanLocalSubnetForDevices() async {
    if (state.fullPrivateModeEnabled || _scanningSubnet) {
      return;
    }
    _scanningSubnet = true;
    try {
      await verifyProbedDevices();
      final knownIps = state.devices
          .map((d) => d.ipAddress.trim())
          .where((ip) => ip.isNotEmpty)
          .toSet();
      final knownIds = state.devices.map((d) => d.deviceId.trim()).toSet();

      void recordProbed(DeviceModel? device) {
        if (device == null || device.deviceId == _discovery.deviceId) {
          return;
        }
        final devId = device.deviceId.trim();
        final devIp = device.ipAddress.trim();
        if (knownIds.contains(devId) || knownIps.contains(devIp)) {
          return;
        }
        knownIds.add(devId);
        knownIps.add(devIp);
        _discovery.addProbedDevice(device);
      }

      // 1) Fast unicast recovery of recently known LAN peers.
      final remembered = _discovery.knownPeerEndpoints
          .where((peer) => !knownIps.contains(peer.ip))
          .toList(growable: false);
      if (remembered.isNotEmpty) {
        final fastResults = await Future.wait(
          remembered.map((peer) async {
            try {
              return await _transfer.checkDirectDevice(
                peer.ip,
                peer.listeningPort,
                connectTimeout: const Duration(milliseconds: 350),
                responseTimeout: const Duration(milliseconds: 350),
                userInitiatedDirectIp: false,
              );
            } catch (_) {
              return null;
            }
          }),
        );
        for (final device in fastResults) {
          recordProbed(device);
        }
      }

      // 2) Gentle /24 subnet sweep skipping IPs already present in state.devices.
      final localIp = await _discovery.getLocalIp();
      final parts = localIp.split('.');
      if (parts.length != 4) {
        return;
      }
      final selfLastOctet = int.tryParse(parts[3]);
      final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';

      const perProbeTimeout = Duration(milliseconds: 350);
      const batchSize = 12;
      final candidates = [
        for (var i = 1; i <= 254; i++)
          if (i != selfLastOctet && !knownIps.contains('$prefix.$i')) '$prefix.$i',
      ];

      for (var i = 0; i < candidates.length; i += batchSize) {
        if (state.fullPrivateModeEnabled) {
          return;
        }
        final batch = candidates.skip(i).take(batchSize);
        final results = await Future.wait(
          batch.map((ip) async {
            try {
              return await _transfer.checkDirectDevice(
                ip,
                TcpTransferService.defaultPort,
                connectTimeout: perProbeTimeout,
                responseTimeout: perProbeTimeout,
                userInitiatedDirectIp: false,
              );
            } catch (_) {
              return null;
            }
          }),
        );
        for (final device in results) {
          recordProbed(device);
        }
        // Yield briefly between batches so UI animations never stutter on iOS.
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    } catch (_) {
    } finally {
      _scanningSubnet = false;
    }
  }

  int getActiveListeningPort() {
    if (state.fullPrivateModeEnabled) {
      return state.activePrivateProfile?.listeningPort ?? state.privateListeningPort;
    }
    return state.customListeningPort;
  }

  Future<void> sendFiles(
    DeviceModel target,
    List<String> filePaths, {
    String? pairingCode,
  }) async {
    if (state.requirePairingCodeForDirectTransfers &&
        !isTargetTrusted(target)) {
      throw StateError(
        'Device is not paired yet. Pair this device before sending files.',
      );
    }

    final localFingerprint = await _discovery.ensureLocalTlsCertificateSha256();
    return _transfer.sendFiles(
      target: target,
      filePaths: filePaths,
      senderDeviceName: _taggedLocalName(),
      senderDeviceId: state.localDeviceId,
      senderTlsCertificateSha256: localFingerprint,
      pairingCode: pairingCode,
      port: target.port ?? TcpTransferService.defaultPort,
    );
  }

  bool isTargetTrusted(DeviceModel target) {
    return isDeviceTrusted(trustedPeers: state.trustedPeers, device: target);
  }

  String? consumeNextPendingSystemMessage() {
    if (state.pendingSystemMessages.isEmpty) {
      return null;
    }
    final next = state.pendingSystemMessages.first;
    final remaining = state.pendingSystemMessages
        .skip(1)
        .toList(growable: false);
    state = state.copyWith(pendingSystemMessages: remaining);
    return next;
  }

  Future<void> respondToIncomingPairingRequest(
    IncomingPairingRequest request, {
    required bool approved,
  }) async {
    if (approved) {
      await _upsertTrustedPeer(
        deviceId: request.fromDeviceId,
        deviceName: request.fromDeviceName,
        tlsCertificateSha256: request.fromTlsCertificateSha256,
      );
      _transfer.approveIncomingPairingRequest(request.id);
      return;
    }
    _transfer.rejectIncomingPairingRequest(request.id);
  }

  Future<bool> requestManualConnect(DeviceModel target) async {
    final localFingerprint = await _discovery.ensureLocalTlsCertificateSha256();
    return _transfer.requestManualConnect(
      target: target,
      senderDeviceName: _taggedLocalName(),
      senderDeviceId: state.localDeviceId,
      senderTlsCertificateSha256: localFingerprint,
      senderDevicePlatform: state.localDevicePlatform,
      senderDeviceType: state.customDeviceIcon.name,
      senderPort: getActiveListeningPort(),
      port: target.port ?? TcpTransferService.defaultPort,
    );
  }

  Future<void> respondToIncomingManualConnectRequest(
    IncomingManualConnectRequest request, {
    required bool approved,
  }) async {
    if (approved) {
      final deviceType = DeviceType.values.firstWhere(
        (e) => e.name == request.fromDeviceType,
        orElse: () => DeviceType.other,
      );
      final device = DeviceModel(
        deviceId: request.fromDeviceId,
        deviceName: request.fromDeviceName,
        manufacturer: 'Manual Connection',
        platform: request.fromDevicePlatform,
        ipAddress: request.fromAddress,
        deviceType: deviceType,
        isOnline: true,
        lastSeen: DateTime.now(),
        tlsCertificateSha256: request.fromTlsCertificateSha256,
        port: request.fromPort ?? TcpTransferService.defaultPort,
      );
      addManualDevice(device);
      _transfer.approveIncomingManualConnectRequest(request.id);
      return;
    }
    _transfer.rejectIncomingManualConnectRequest(request.id);
  }

  void cancelPairing(String targetDeviceId) {
    _transfer.cancelPairing(targetDeviceId);
  }

  Future<void> pairDeviceWithVerification(
    DeviceModel device, {
    required String pairingCode,
  }) async {
    if (!state.requirePairingCodeForDirectTransfers) {
      await pairDevice(device);
      return;
    }

    if (!device.isOnline) {
      throw StateError('Device must be online on the same network to pair.');
    }

    final deviceId = device.deviceId.trim();
    if (deviceId.isEmpty || device.ipAddress.trim().isEmpty) {
      throw StateError(
        'Cannot pair this device because identity metadata is incomplete.',
      );
    }

    final localFingerprint = await _discovery.ensureLocalTlsCertificateSha256();
    final pairingResult = await _transfer.requestPairing(
      target: device,
      senderDeviceName: _taggedLocalName(),
      senderDeviceId: state.localDeviceId,
      senderTlsCertificateSha256: localFingerprint,
      pairingCode: pairingCode,
      port: device.port ?? TcpTransferService.defaultPort,
    );
    if (!pairingResult.accepted) {
      throw StateError('Pairing was rejected or timed out.');
    }

    final trustedFingerprint = pairingResult.peerFingerprint
        .trim()
        .toLowerCase();
    if (trustedFingerprint.isEmpty) {
      throw const HandshakeException(
        'Pairing failed because peer fingerprint could not be verified.',
      );
    }

    await _upsertTrustedPeer(
      deviceId: deviceId,
      deviceName: device.taggedName.trim().isEmpty
          ? device.deviceName.trim()
          : device.taggedName.trim(),
      tlsCertificateSha256: trustedFingerprint,
    );
  }

  Future<void> pairDevice(DeviceModel device) async {
    final deviceId = device.deviceId.trim();
    final fingerprint = (device.tlsCertificateSha256 ?? '')
        .trim()
        .toLowerCase();
    if (deviceId.isEmpty || fingerprint.isEmpty) {
      throw StateError(
        'Cannot pair this device because identity metadata is incomplete.',
      );
    }

    final displayName = device.taggedName.trim().isEmpty
        ? device.deviceName.trim()
        : device.taggedName.trim();
    await _upsertTrustedPeer(
      deviceId: deviceId,
      deviceName: displayName.isEmpty ? deviceId : displayName,
      tlsCertificateSha256: fingerprint,
    );
  }

  Future<void> unpairDevice(DeviceModel device) async {
    final deviceId = device.deviceId.trim().toLowerCase();
    final fingerprint = (device.tlsCertificateSha256 ?? '')
        .trim()
        .toLowerCase();
    if (deviceId.isEmpty || fingerprint.isEmpty) {
      return;
    }

    if (state.requirePairingCodeForDirectTransfers) {
      if (!device.isOnline) {
        throw StateError(
          'Unpairing requires both devices on the same network with the app open.',
        );
      }

      final localFingerprint = await _discovery
          .ensureLocalTlsCertificateSha256();
      final accepted = await _transfer.requestUnpair(
        target: device,
        senderDeviceName: _taggedLocalName(),
        senderDeviceId: state.localDeviceId,
        senderTlsCertificateSha256: localFingerprint,
        port: device.port ?? TcpTransferService.defaultPort,
      );
      if (!accepted) {
        throw StateError(
          'Unpair request failed. Ensure both devices are online and open.',
        );
      }
    }

    // First try exact key (deviceId + current fingerprint).
    final exactKey = trustedPeerKey(deviceId, fingerprint);
    final beforeCount = state.trustedPeers.length;
    await _removeTrustedPeerByKey(exactKey);

    // If nothing was removed the stored entry has a stale fingerprint (cert
    // rotation). Remove the orphan by deviceId alone so it doesn't get stuck.
    if (state.trustedPeers.length == beforeCount) {
      final updated = state.trustedPeers
          .where((peer) => peer.deviceId.trim().toLowerCase() != deviceId)
          .toList(growable: false);
      state = state.copyWith(trustedPeers: updated);
      await _saveTrustedPeers(updated);
    }
  }

  Future<void> unpairTrustedPeer(TrustedPeer target) async {
    final targetKey = trustedPeerKey(
      target.deviceId,
      target.tlsCertificateSha256,
    );
    final normalizedTargetId = target.deviceId.trim().toLowerCase();

    if (state.requirePairingCodeForDirectTransfers) {
      // Try to find the device by the stored fingerprint first; if the peer
      // has rotated its cert, fall back to matching by deviceId alone so an
      // online peer with a new cert can still be remotely unpaired.
      final matchedDevice = state.devices.where((device) {
        if (!device.isOnline || device.deviceId.trim().isEmpty) {
          return false;
        }
        final fp = (device.tlsCertificateSha256 ?? '').trim().toLowerCase();
        if (fp.isNotEmpty && trustedPeerKey(device.deviceId, fp) == targetKey) {
          return true;
        }
        // Cert-rotation fallback: match by deviceId only.
        return device.deviceId.trim().toLowerCase() == normalizedTargetId;
      }).firstOrNull;

      if (matchedDevice == null) {
        throw StateError(
          'Unpairing requires both devices on the same network with the app open.',
        );
      }

      await unpairDevice(matchedDevice);
      return;
    }

    await _removeTrustedPeerByKey(targetKey);
  }

  Future<void> toggleFavoriteDevice(DeviceModel device) async {
    final normalizedId = device.deviceId.trim();
    if (normalizedId.isEmpty) {
      return;
    }

    final lowerId = normalizedId.toLowerCase();
    final existing = state.favoritePeers.where(
      (peer) => peer.deviceId.trim().toLowerCase() == lowerId,
    );
    if (existing.isNotEmpty) {
      await removeFavoritePeerByDeviceId(normalizedId);
      return;
    }

    final now = DateTime.now();
    final updated = <FavoritePeer>[
      FavoritePeer(
        deviceId: normalizedId,
        deviceName: device.taggedName.trim().isEmpty
            ? device.deviceName.trim()
            : device.taggedName.trim(),
        manufacturer: device.manufacturer.trim(),
        platform: device.platform.trim(),
        lastKnownIp: device.ipAddress.trim(),
        addedAt: now,
        lastSeenAt: device.lastSeen,
      ),
      ...state.favoritePeers,
    ];
    state = state.copyWith(favoritePeers: updated);
    await _saveFavoritePeers(updated);
  }

  Future<void> removeFavoritePeerByDeviceId(String deviceId) async {
    final normalized = deviceId.trim().toLowerCase();
    if (normalized.isEmpty) {
      return;
    }
    final updated = state.favoritePeers
        .where((peer) => peer.deviceId.trim().toLowerCase() != normalized)
        .toList(growable: false);
    state = state.copyWith(favoritePeers: updated);
    await _saveFavoritePeers(updated);
  }

  Future<void> _upsertTrustedPeer({
    required String deviceId,
    required String deviceName,
    required String tlsCertificateSha256,
  }) async {
    final normalizedDeviceId = deviceId.trim();
    final normalizedFingerprint = tlsCertificateSha256.trim().toLowerCase();
    if (normalizedDeviceId.isEmpty || normalizedFingerprint.isEmpty) {
      return;
    }

    final updated = <TrustedPeer>[];
    for (final peer in state.trustedPeers) {
      if (peer.deviceId.trim().toLowerCase() ==
          normalizedDeviceId.toLowerCase()) {
        continue;
      }
      updated.add(peer);
    }
    updated.insert(
      0,
      TrustedPeer(
        deviceId: normalizedDeviceId,
        deviceName: deviceName.trim().isEmpty
            ? normalizedDeviceId
            : deviceName.trim(),
        tlsCertificateSha256: normalizedFingerprint,
        pairedAt: DateTime.now(),
      ),
    );

    state = state.copyWith(trustedPeers: updated);
    await _saveTrustedPeers(updated);
  }

  Future<void> _removeTrustedPeerByKey(String targetKey) async {
    final updated = state.trustedPeers
        .where(
          (peer) =>
              trustedPeerKey(peer.deviceId, peer.tlsCertificateSha256) !=
              targetKey,
        )
        .toList(growable: false);
    state = state.copyWith(trustedPeers: updated);
    await _saveTrustedPeers(updated);
  }

  Future<bool> ensureStoragePermission({
    bool openSettingsIfDenied = false,
    String? targetPath,
  }) async {
    if (kIsWeb) {
      return true;
    }

    if (Platform.isAndroid) {
      final normalizedTarget = (targetPath ?? '').trim();
      final needsSharedStorageAccess = normalizedTarget.startsWith('/storage/');

      var manageStatus = await Permission.manageExternalStorage.status;
      if (!manageStatus.isGranted) {
        manageStatus = await Permission.manageExternalStorage.request();
      }
      if (manageStatus.isGranted) {
        return true;
      }

      if (needsSharedStorageAccess) {
        if (openSettingsIfDenied &&
            (manageStatus.isPermanentlyDenied ||
                manageStatus.isRestricted ||
                manageStatus.isDenied)) {
          await openAppSettings();
        }
        return false;
      }

      var storageStatus = await Permission.storage.status;
      if (!storageStatus.isGranted) {
        storageStatus = await Permission.storage.request();
      }
      if (storageStatus.isGranted) {
        return true;
      }

      if (openSettingsIfDenied &&
          (manageStatus.isPermanentlyDenied ||
              storageStatus.isPermanentlyDenied ||
              manageStatus.isRestricted ||
              storageStatus.isRestricted)) {
        await openAppSettings();
      }
      return false;
    }

    if (Platform.isIOS) {
      var photosStatus = await Permission.photos.status;
      if (!photosStatus.isGranted && !photosStatus.isLimited) {
        photosStatus = await Permission.photos.request();
      }
      final granted = photosStatus.isGranted || photosStatus.isLimited;
      if (!granted &&
          openSettingsIfDenied &&
          photosStatus.isPermanentlyDenied) {
        await openAppSettings();
      }
      return granted;
    }

    return true;
  }

  Future<void> refreshNearbyDevices() async {
    await _discovery.refreshNow();
    // Always run gentle unicast/subnet fallback on explicit refresh (skipping
    // already-visible IPs) so a vanished peer reappears even when other peers
    // remain online in state.devices.
    await scanLocalSubnetForDevices();
  }

  /// Just the fast broadcast/mDNS re-announce, deliberately without the
  /// subnet-probe fallback above — safe to call frequently (e.g. from a
  /// periodic background timer). Probing all ~253 addresses on the subnet
  /// every couple of seconds would peg the network/CPU and make the app feel
  /// like it's frozen; that fallback is only appropriate for a one-off,
  /// user-initiated refresh.
  Future<void> refreshNearbyDevicesLightweight() {
    return _discovery.refreshNow();
  }

  Future<int> stageFilesForWebPeers({
    required List<String> filePaths,
    required List<String> peerIds,
  }) {
    return _web.offerFilesToPeers(filePaths: filePaths, peerIds: peerIds);
  }

  void cancelTransfer(String id) {
    _transfer.cancelTransfer(id);
  }

  Future<void> cancelTransferSession(String sessionId) {
    return cancelTransferSessions([sessionId]);
  }

  Future<void> cancelTransferSessions(Iterable<String> sessionIds) async {
    final targetIds = sessionIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    if (targetIds.isEmpty) return;

    final sessionItems = state.transferSessionItems
        .where((t) => t.sessionId != null && targetIds.contains(t.sessionId))
        .toList();
    if (sessionItems.isEmpty) return;

    // Tell the TCP layer to stop queuing new files for all active sessions.
    for (final sessionId in targetIds) {
      _transfer.cancelTransferSession(sessionId);
    }

    for (final item in sessionItems) {
      if (item.status == TransferStatus.transferring ||
          item.status == TransferStatus.connecting) {
        if (item.direction == TransferDirection.received) {
          await _transfer.cancelTransferByReceiver(item.id);
        } else {
          _transfer.cancelTransfer(item.id);
        }
      }
    }

    // Mark every non-terminal session item as cancelled immediately in the map.
    for (final item in sessionItems) {
      if (!_isTerminalStatus(item.status)) {
        final current = _transferSessionMap[item.id];
        if (current != null) {
          _transferSessionMap[item.id] = current.copyWith(
            status: TransferStatus.canceled,
            errorMessage: item.direction == TransferDirection.received
                ? 'Cancelled by recipient.'
                : 'Cancelled by sender.',
          );
        }
      }
    }

    state = state.copyWith(
      transferSessionItems: _sortedTransferSessionItems(),
    );
  }

  void setAdvancedFeaturesEnabled(bool value) {
    if (!value) {
      state = state.copyWith(
        advancedFeaturesEnabled: false,
        parallelSendingEnabled: false,
        manualConnectEnabled: false,
        semiPrivateModeEnabled: false,
        customListeningPort: TcpTransferService.defaultPort,
        fullPrivateModeEnabled: false,
        privateDiscoveryPort: 45454,
        privateListeningPort: TcpTransferService.defaultPort,
      );
      _prefs?.setBool(_advancedFeaturesEnabledKey, false);
      _prefs?.setBool(_parallelSendingEnabledKey, false);
      _prefs?.setBool(_manualConnectEnabledKey, false);
      _prefs?.setBool(_semiPrivateModeEnabledKey, false);
      _prefs?.setInt(_customListeningPortKey, TcpTransferService.defaultPort);
      _prefs?.setBool(_fullPrivateModeEnabledKey, false);
      _prefs?.setInt(_privateDiscoveryPortKey, 45454);
      _prefs?.setInt(_privateListeningPortKey, TcpTransferService.defaultPort);
      _discovery.clearManualDevices();
      unawaited(_updateNetworkServices());
    } else {
      state = state.copyWith(advancedFeaturesEnabled: true);
      _prefs?.setBool(_advancedFeaturesEnabledKey, true);
    }
  }

  void setParallelSendingEnabled(bool value) {
    state = state.copyWith(parallelSendingEnabled: value);
    _prefs?.setBool(_parallelSendingEnabledKey, value);
  }

  void setManualConnectEnabled(bool value) {
    state = state.copyWith(manualConnectEnabled: value);
    _prefs?.setBool(_manualConnectEnabledKey, value);
    if (!value) {
      _discovery.clearManualDevices();
    }
  }

  void setSemiPrivateModeEnabled(bool value) {
    state = state.copyWith(semiPrivateModeEnabled: value);
    _prefs?.setBool(_semiPrivateModeEnabledKey, value);
    unawaited(_updateNetworkServices());
  }

  void setCustomListeningPort(int value) {
    state = state.copyWith(customListeningPort: value);
    _prefs?.setInt(_customListeningPortKey, value);
    unawaited(_updateNetworkServices());
  }

  void setFullPrivateModeEnabled(bool value) {
    state = state.copyWith(fullPrivateModeEnabled: value);
    _prefs?.setBool(_fullPrivateModeEnabledKey, value);
    unawaited(_updateNetworkServices());
  }

  void setPrivateDiscoveryPort(int value) {
    state = state.copyWith(privateDiscoveryPort: value);
    _prefs?.setInt(_privateDiscoveryPortKey, value);
    unawaited(_updateNetworkServices());
  }

  void setPrivateListeningPort(int value) {
    state = state.copyWith(privateListeningPort: value);
    _prefs?.setInt(_privateListeningPortKey, value);
    unawaited(_updateNetworkServices());
  }

  void dismissRecipientCancellationNotice(String sessionId) {
    final updated = state.pendingRecipientCancellationNotices
        .where((n) => n.sessionId != sessionId)
        .toList(growable: false);
    state = state.copyWith(pendingRecipientCancellationNotices: updated);
  }

  Future<void> resetAdvancedSettings() async {
    state = state.copyWith(
      advancedFeaturesEnabled: false,
      parallelSendingEnabled: false,
      manualConnectEnabled: false,
      semiPrivateModeEnabled: false,
      customListeningPort: TcpTransferService.defaultPort,
      fullPrivateModeEnabled: false,
      privateDiscoveryPort: 45454,
      privateListeningPort: TcpTransferService.defaultPort,
    );

    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_advancedFeaturesEnabledKey, false);
    await _prefs!.setBool(_parallelSendingEnabledKey, false);
    await _prefs!.setBool(_manualConnectEnabledKey, false);
    await _prefs!.setBool(_semiPrivateModeEnabledKey, false);
    await _prefs!.setInt(_customListeningPortKey, TcpTransferService.defaultPort);
    await _prefs!.setBool(_fullPrivateModeEnabledKey, false);
    await _prefs!.setInt(_privateDiscoveryPortKey, 45454);
    await _prefs!.setInt(_privateListeningPortKey, TcpTransferService.defaultPort);
    _discovery.clearManualDevices();

    await _updateNetworkServices();
  }

  void approveIncomingRequest(String id) {
    _transfer.approveIncomingRequest(id);
  }

  void rejectIncomingRequest(String id) {
    _transfer.rejectIncomingRequest(id);
  }

  Future<void> startWebShare({
    int port = 8080,
    String pin = '',
    bool stopTemporaryShareIfRunning = false,
  }) async {
    if (state.tempLinkShare.running) {
      if (!stopTemporaryShareIfRunning) {
        throw StateError(
          'Temporary link share is active. Stop it first or allow replacing it.',
        );
      }
      await _tempShare.stop();
      state = state.copyWith(tempLinkShare: _tempShare.currentState);
    }

    int effectivePort = port;
    if (state.fullPrivateModeEnabled) {
      final activeProfile = state.activePrivateProfile;
      if (activeProfile?.webPortalPort != null) {
        effectivePort = activeProfile!.webPortalPort!;
      }
    }

    await _web.start(
      rootDirectory: state.downloadDirectory,
      hostDeviceName: _taggedLocalName(),
      port: effectivePort,
      pin: pin,
      categorizeFiles: state.categorizeReceivedFiles,
    );
    state = state.copyWith(webState: _web.currentState);
  }

  Future<void> stopWebShare() async {
    await _web.stop();
    state = state.copyWith(webState: _web.currentState);
  }

  Future<void> startTemporaryLinkShare({
    required List<String> filePaths,
    Duration? ttl,
    String pin = '',
    bool stopWebShareIfRunning = false,
  }) async {
    if (state.webState.running) {
      if (!stopWebShareIfRunning) {
        throw StateError(
          'Web server is active. Stop it first or allow replacing it.',
        );
      }
      await _web.stop();
      state = state.copyWith(webState: _web.currentState);
    }

    final resolvedIp = await _discovery.getLocalIp();
    final hostIp = resolvedIp.isEmpty ? state.localIp : resolvedIp;
    if (hostIp.isEmpty) {
      throw StateError(
        'Local IP is unavailable. Connect to a LAN/Wi-Fi network and try again.',
      );
    }
    await _tempShare.start(
      filePaths: filePaths,
      host: hostIp,
      deviceName: _taggedLocalName(),
      platformLabel: state.localDevicePlatform.isEmpty
          ? 'Unknown'
          : state.localDevicePlatform,
      idSuffix: '#${state.localDeviceNumber}',
      ttl: ttl,
      pin: pin,
    );
    state = state.copyWith(
      localIp: hostIp,
      tempLinkShare: _tempShare.currentState,
    );
  }

  Future<void> stopTemporaryLinkShare() async {
    await _tempShare.stop();
    state = state.copyWith(tempLinkShare: _tempShare.currentState);
  }

  void approveWebPeerRequest(String id) {
    _web.approvePeerRequest(id);
  }

  void rejectWebPeerRequest(String id) {
    _web.rejectPeerRequest(id);
  }

  void approveWebIncomingUpload(String id) {
    _web.approveIncomingUploadRequest(id);
  }

  void rejectWebIncomingUpload(String id) {
    _web.rejectIncomingUploadRequest(id);
  }

  void setThemeMode(ThemeMode mode) {
    state = state.copyWith(themeMode: mode);
    unawaited(_saveThemeMode(mode));
  }

  void setThemeSeed(Color color) {
    state = state.copyWith(themeSeed: color, useSystemAccent: false);
    unawaited(_saveThemeSeed(color));
    unawaited(_saveUseSystemAccent(false));
  }

  void setUseSystemAccent(bool value) {
    state = state.copyWith(useSystemAccent: value);
    unawaited(_saveUseSystemAccent(value));
  }

  void setUseDefaultDeviceIcon(bool value) {
    state = state.copyWith(useDefaultDeviceIcon: value);
    _prefs?.setBool(_useDefaultDeviceIconKey, value);
    if (value) {
      unawaited(_discovery.updateCustomDeviceType(null));
    } else {
      unawaited(_discovery.updateCustomDeviceType(state.customDeviceIcon));
    }
    unawaited(_updateTransferIdentity());
  }

  void setCustomDeviceIcon(DeviceType iconType) {
    state = state.copyWith(customDeviceIcon: iconType);
    _prefs?.setString(_customDeviceIconKey, iconType.name);
    if (!state.useDefaultDeviceIcon) {
      unawaited(_discovery.updateCustomDeviceType(iconType));
    }
    unawaited(_updateTransferIdentity());
  }

  Future<void> setDownloadDirectory(
    String path, {
    bool? categorizeReceivedFiles,
    bool? rememberCategorizeChoice,
  }) async {
    final target = Directory(path);
    await target.create(recursive: true);
    final categorize = categorizeReceivedFiles ?? state.categorizeReceivedFiles;
    if (categorize) {
      await FileUtils.ensureCategoryFoldersExist(target.path);
    }
    _transfer.updateSaveDirectory(target.path, categorizeFiles: categorize);
    state = state.copyWith(
      downloadDirectory: target.path,
      categorizeReceivedFiles: categorize,
      rememberCategorizeFilesChoice:
          rememberCategorizeChoice ?? state.rememberCategorizeFilesChoice,
    );
    await _saveDownloadDirectory(target.path);
    unawaited(_saveCategorizeReceivedFiles(categorize));
    if (rememberCategorizeChoice != null) {
      unawaited(_saveRememberCategorizeFilesChoice(rememberCategorizeChoice));
    }
  }

  void setSaveMediaToGallery(bool value) {
    state = state.copyWith(saveMediaToGallery: value);
    unawaited(_saveSaveMediaToGallery(value));
  }

  /// Lets the user change their folder-categorization preference at any
  /// time, independent of the one-time prompt shown when picking a new save
  /// location (see [setDownloadDirectory]).
  Future<void> setCategorizeReceivedFiles(bool value) async {
    if (value && state.downloadDirectory.isNotEmpty) {
      await FileUtils.ensureCategoryFoldersExist(state.downloadDirectory);
    }
    _transfer.updateSaveDirectory(state.downloadDirectory, categorizeFiles: value);
    state = state.copyWith(categorizeReceivedFiles: value);
    unawaited(_saveCategorizeReceivedFiles(value));
  }

  /// Rate-limited background sweep of self-cleaning temp/staging locations
  /// (safe to call on every app resume; internally a no-op unless enough
  /// time has passed since the last run). Never touches received files.
  Future<void> runAutomaticCacheCleanupIfDue() async {
    await CacheCleanupService.sweepOnResumeIfDue(
      dropNetRootDirectory: state.downloadDirectory,
    );
  }

  /// Recovers discovery/listener sockets after OS sleep or app backgrounding
  /// (critical on iOS/Android where suspended UDP/TCP sockets silently die)
  /// alongside routine cache cleanup.
  Future<void> onAppResumed() async {
    await Future.wait<void>([
      runAutomaticCacheCleanupIfDue(),
      _discovery.ensureHealthyAfterResume(),
      if (state.downloadDirectory.isNotEmpty)
        _transfer.ensureReceiverHealthyAfterResume(
          saveDirectory: state.downloadDirectory,
          port: getActiveListeningPort(),
          categorizeFiles: state.categorizeReceivedFiles,
        ),
    ]);
    await verifyProbedDevices();
    if (!state.fullPrivateModeEnabled && state.devices.isEmpty) {
      unawaited(
        Future<void>.delayed(const Duration(seconds: 2), () {
          if (!state.fullPrivateModeEnabled && state.devices.isEmpty) {
            return scanLocalSubnetForDevices();
          }
          return Future<void>.value();
        }),
      );
    }
  }

  /// User-triggered "Clear App Cache" action from Advanced Settings: an
  /// immediate, unconditional sweep since the user explicitly confirmed it.
  Future<void> clearAppCacheNow() async {
    await CacheCleanupService.clearAllNow(
      dropNetRootDirectory: state.downloadDirectory,
    );
  }

  void setRequirePairingCodeForDirectTransfers(bool value) {
    final forcedMode = value ? QuickSaveMode.off : state.quickSaveMode;
    state = state.copyWith(
      requirePairingCodeForDirectTransfers: value,
      quickSaveMode: forcedMode,
    );
    unawaited(_discovery.updatePairingModeEnabled(value));
    unawaited(_saveRequirePairingCode(value));
    if (value) {
      unawaited(_saveQuickSaveMode(QuickSaveMode.off));
    }
  }

  void setQuickSaveMode(QuickSaveMode mode) {
    final nextMode =
        state.requirePairingCodeForDirectTransfers ||
            (state.showIncomingRequestList && mode == QuickSaveMode.on)
        ? QuickSaveMode.off
        : mode;
    if (nextMode == state.quickSaveMode) {
      return;
    }
    state = state.copyWith(quickSaveMode: nextMode);
    unawaited(_saveQuickSaveMode(nextMode));
  }

  void setQuickSaveInfoDismissed({
    required QuickSaveMode mode,
    required bool dismissed,
  }) {
    final updated = Set<QuickSaveMode>.from(state.quickSaveInfoDismissedModes);
    if (dismissed) {
      updated.add(mode);
    } else {
      updated.remove(mode);
    }
    state = state.copyWith(quickSaveInfoDismissedModes: updated);
    unawaited(_saveQuickSaveDismissedModes(updated));
  }

  void setShowIncomingRequestList(bool value) {
    final previousMode = state.quickSaveMode;
    final forcedMode = value && previousMode == QuickSaveMode.on
        ? QuickSaveMode.off
        : previousMode;
    state = state.copyWith(
      showIncomingRequestList: value,
      quickSaveMode: forcedMode,
    );
    unawaited(_saveShowIncomingRequestList(value));
    if (forcedMode != previousMode) {
      unawaited(_saveQuickSaveMode(forcedMode));
    }
  }

  void setMaxIncomingRequests(int value) {
    final validValue = value.clamp(1, 100);
    state = state.copyWith(maxIncomingRequests: validValue);
    unawaited(_saveMaxIncomingRequests(validValue));
  }

  void setIncomingRequestTimeoutSeconds(int value) {
    final validValue = value.clamp(10, 600);
    state = state.copyWith(incomingRequestTimeoutSeconds: validValue);
    unawaited(_saveIncomingRequestTimeoutSeconds(validValue));
  }

  /// A share that can't be read used to just vanish; tell the user instead.
  void _reportFailedSharedImports(int failedCount) {
    if (failedCount <= 0) {
      return;
    }
    final message = failedCount == 1
        ? 'A shared file could not be imported. Check free storage and try sharing it again.'
        : '$failedCount shared files could not be imported. Check free storage and try sharing them again.';
    state = state.copyWith(
      pendingSystemMessages: List<String>.from(state.pendingSystemMessages)
        ..add(message),
    );
  }

  void addPendingSharedFiles(List<String> filePaths) {
    if (filePaths.isEmpty) {
      return;
    }
    final merged = _mergeUnique(state.pendingSharedFilePaths, filePaths);
    state = state.copyWith(pendingSharedFilePaths: merged);
  }

  List<String> consumePendingSharedFiles() {
    final pending = state.pendingSharedFilePaths;
    if (pending.isEmpty) {
      return const <String>[];
    }
    state = state.copyWith(pendingSharedFilePaths: const <String>[]);
    return pending;
  }

  List<String> consumePendingSharedTexts() {
    final pending = state.pendingSharedTexts;
    if (pending.isEmpty) {
      return const <String>[];
    }
    state = state.copyWith(pendingSharedTexts: const <String>[]);
    return pending;
  }

  String? consumeNextPendingSharedText() {
    final pending = state.pendingSharedTexts;
    if (pending.isEmpty) {
      return null;
    }
    final next = pending.first;
    final remaining = pending.length == 1
        ? const <String>[]
        : pending.sublist(1);
    state = state.copyWith(pendingSharedTexts: remaining);
    return next;
  }

  String? consumeNextPendingTransferPreviewText() {
    final pending = state.pendingTransferPreviewTexts;
    if (pending.isEmpty) {
      return null;
    }
    final next = pending.first;
    final remaining = pending.length == 1
        ? const <String>[]
        : pending.sublist(1);
    state = state.copyWith(pendingTransferPreviewTexts: remaining);
    return next;
  }

  TransferModel? consumeNextPendingTransferPreviewFile() {
    final pending = state.pendingTransferPreviewFiles;
    if (pending.isEmpty) {
      return null;
    }
    final next = pending.first;
    final remaining = pending.length == 1
        ? const <TransferModel>[]
        : pending.sublist(1);
    state = state.copyWith(pendingTransferPreviewFiles: remaining);
    return next;
  }

  TransferModel? consumeNextPendingApkPreviewFile() {
    final pending = state.pendingApkPreviewFiles;
    if (pending.isEmpty) {
      return null;
    }
    final next = pending.first;
    final remaining = pending.length == 1
        ? const <TransferModel>[]
        : pending.sublist(1);
    state = state.copyWith(pendingApkPreviewFiles: remaining);
    return next;
  }

  Future<void> setDeviceName(String name) async {
    await _discovery.updateDeviceName(name);
    state = state.copyWith(
      localDeviceName: _discovery.deviceName,
      localDeviceManufacturer: _discovery.manufacturerTag,
      localDevicePlatform: _discovery.platformTag,
      localDeviceCpuArchitecture: _discovery.cpuArchitectureTag,
      localDeviceBaseName: _discovery.deviceBaseName,
      localDeviceNumber: _discovery.deviceNumber,
    );
    unawaited(_updateTransferIdentity());
  }

  Future<void> setDeviceManufacturer(String value) async {
    await _discovery.updateManufacturerTag(value);
    state = state.copyWith(
      localDeviceName: _discovery.deviceName,
      localDeviceManufacturer: _discovery.manufacturerTag,
      localDevicePlatform: _discovery.platformTag,
      localDeviceCpuArchitecture: _discovery.cpuArchitectureTag,
      localDeviceBaseName: _discovery.deviceBaseName,
      localDeviceNumber: _discovery.deviceNumber,
    );
    unawaited(_updateTransferIdentity());
  }

  Future<void> resetDeviceManufacturerToAuto() async {
    await _discovery.resetManufacturerTagToAuto();
    state = state.copyWith(
      localDeviceName: _discovery.deviceName,
      localDeviceManufacturer: _discovery.manufacturerTag,
      localDevicePlatform: _discovery.platformTag,
      localDeviceCpuArchitecture: _discovery.cpuArchitectureTag,
      localDeviceBaseName: _discovery.deviceBaseName,
      localDeviceNumber: _discovery.deviceNumber,
    );
    unawaited(_updateTransferIdentity());
  }

  Future<void> setDeviceNumber(int value) async {
    await _discovery.updateDeviceNumber(value);
    state = state.copyWith(
      localDeviceName: _discovery.deviceName,
      localDeviceManufacturer: _discovery.manufacturerTag,
      localDevicePlatform: _discovery.platformTag,
      localDeviceCpuArchitecture: _discovery.cpuArchitectureTag,
      localDeviceBaseName: _discovery.deviceBaseName,
      localDeviceNumber: _discovery.deviceNumber,
    );
    unawaited(_updateTransferIdentity());
  }

  Future<void> randomizeDeviceName() async {
    await _discovery.randomizeBaseName();
    state = state.copyWith(
      localDeviceName: _discovery.deviceName,
      localDeviceManufacturer: _discovery.manufacturerTag,
      localDeviceBaseName: _discovery.deviceBaseName,
      localDeviceNumber: _discovery.deviceNumber,
    );
    unawaited(_updateTransferIdentity());
  }

  Future<void> shutdownNetworkServices() async {
    await _discovery.stop();
    await _tempShare.stop();
    await _web.stop();
    await _transfer.stopReceiver();
  }

  Future<void> clearAllHistory() async {
    await _transfer.clearHistory();
    await _web.clearHistory();
    _tcpHistory = const [];
    _webHistory = const [];
    _persistedHistory = const [];
    final clearedInDb = await _historyDb.clearAll();
    if (!clearedInDb) {
      await _saveHistory(const <TransferHistoryEntry>[]);
    }
    _emitCombinedHistory();
  }

  Future<void> clearHistoryByDirection(TransferDirection direction) async {
    await _transfer.clearHistoryByDirection(direction);
    await _web.clearHistoryByDirection(direction);

    _tcpHistory = _tcpHistory
        .where((entry) => entry.direction != direction)
        .toList(growable: false);
    _webHistory = _webHistory
        .where((entry) => entry.direction != direction)
        .toList(growable: false);
    _persistedHistory = _persistedHistory
        .where((entry) => entry.direction != direction)
        .toList(growable: false);

    final clearedInDb = await _historyDb.clearByDirection(direction);
    if (!clearedInDb) {
      await _saveHistory(_persistedHistory);
    }
    _emitCombinedHistory();
  }

  void closeTransferSession() {
    _transferSessionMap.clear();
    state = state.copyWith(
      transferSessionActive: false,
      transferSessionItems: const <TransferModel>[],
    );
  }

  Future<void> removeHistoryEntry(TransferHistoryEntry entry) async {
    await _transfer.removeHistoryEntry(entry);
    await _web.removeHistoryEntry(entry);
    _persistedHistory = _persistedHistory
        .where((item) => !_sameHistoryEntry(item, entry))
        .toList(growable: false);
    final removedInDb = await _historyDb.removeEntry(entry);
    if (!removedInDb) {
      await _saveHistory(_persistedHistory);
    }
    _emitCombinedHistory();
  }

  Map<String, dynamic> analytics() {
    final sent = state.history
        .where((entry) => entry.status == TransferStatus.completed)
        .length;
    final totalBytes = state.history.fold<int>(
      0,
      (sum, item) => sum + item.size,
    );
    final avgSpeed = state.history.isEmpty
        ? 0.0
        : state.history.fold<double>(
                0,
                (sum, item) =>
                    sum +
                    (item.size /
                        item.duration.inMilliseconds.clamp(1, 1 << 30) *
                        1000),
              ) /
              state.history.length;

    final byDevice = <String, int>{};
    for (final item in state.history) {
      byDevice[item.deviceName] = (byDevice[item.deviceName] ?? 0) + 1;
    }
    String mostActive = 'N/A';
    var max = 0;
    byDevice.forEach((key, value) {
      if (value > max) {
        max = value;
        mostActive = key;
      }
    });

    return {
      'totalFiles': state.history.length,
      'totalSentOrReceived': sent,
      'totalBytes': totalBytes,
      'avgSpeed': avgSpeed,
      'mostActive': mostActive,
    };
  }

  List<TransferModel> _sortedTransferSessionItems() {
    final items = _transferSessionMap.values.toList(growable: false)
      ..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return items;
  }

  static bool _isTerminalStatus(TransferStatus status) {
    return status == TransferStatus.completed ||
        status == TransferStatus.failed ||
        status == TransferStatus.canceled;
  }

  Future<void> _updateNetworkServices() async {
    // Guard against overlapping stop/start cycles: rapidly toggling settings
    // (e.g. Full Private Mode) can otherwise race two concurrent teardown +
    // recreate cycles against the same native discovery objects, which is
    // especially unsafe on iOS/macOS's Bonjour implementation.
    if (_updatingNetworkServices) {
      _networkServicesUpdatePending = true;
      return;
    }
    _updatingNetworkServices = true;
    try {
      do {
        _networkServicesUpdatePending = false;
        try {
          await _discovery.stop().timeout(const Duration(seconds: 5));
          await _transfer.stopReceiver().timeout(const Duration(seconds: 5));

          // When Full Private Mode is active, derive ports from the active profile.
          final activeProfile = _profileManager.activeProfile;
          final listeningPort = state.fullPrivateModeEnabled
              ? (activeProfile?.listeningPort ?? state.privateListeningPort)
              : state.customListeningPort;

          final discoveryPort = state.fullPrivateModeEnabled
              ? (activeProfile?.discoveryPort ?? state.privateDiscoveryPort)
              : 45454;

          final broadcastingEnabled = !state.semiPrivateModeEnabled;

          _discovery.configure(
            discoveryPort: discoveryPort,
            listeningPort: listeningPort,
            broadcastingEnabled: broadcastingEnabled,
            fullPrivateMode: state.fullPrivateModeEnabled,
          );

          await Future.wait<void>([
            _discovery.start(),
            _transfer.startReceiver(
              saveDirectory: state.downloadDirectory,
              port: listeningPort,
              categorizeFiles: state.categorizeReceivedFiles,
            ),
          ]).timeout(const Duration(seconds: 10));
        } catch (e) {
          if (kDebugMode) {
            print('Error updating network services: $e');
          }
        }
      } while (_networkServicesUpdatePending);
    } finally {
      _updatingNetworkServices = false;
    }
  }

  // ── Private Network Profile management ────────────────────────────────────

  /// Returns all private network profiles.
  List<PrivateNetworkProfile> get privateNetworkProfiles =>
      _profileManager.profiles;

  /// Returns the currently active private network profile, or null.
  PrivateNetworkProfile? get activePrivateProfile =>
      _profileManager.activeProfile;

  Future<({PrivateNetworkProfile? profile, String? error})> createPrivateProfile({
    required String name,
    required String description,
    required int discoveryPort,
    required int listeningPort,
    int? webPortalPort,
    bool activateImmediately = false,
  }) async {
    _prefs ??= await SharedPreferences.getInstance();
    final result = await _profileManager.createProfile(
      prefs: _prefs!,
      name: name,
      description: description,
      discoveryPort: discoveryPort,
      listeningPort: listeningPort,
      webPortalPort: webPortalPort,
      activate: activateImmediately,
    );
    state = state.copyWith(
      privateNetworkProfiles: _profileManager.profiles,
      activePrivateProfileId: _profileManager.activeProfileId,
    );
    if (activateImmediately && state.fullPrivateModeEnabled) {
      unawaited(_updateNetworkServices());
    }
    return result;
  }

  Future<String?> updatePrivateProfile(PrivateNetworkProfile updated) async {
    _prefs ??= await SharedPreferences.getInstance();
    final error = await _profileManager.updateProfile(
      prefs: _prefs!,
      updated: updated,
    );
    state = state.copyWith(
      privateNetworkProfiles: _profileManager.profiles,
    );
    // If the active profile was updated and full private mode is on, restart.
    if (error == null &&
        updated.id == _profileManager.activeProfileId &&
        state.fullPrivateModeEnabled) {
      unawaited(_updateNetworkServices());
    }
    return error;
  }

  Future<String?> deletePrivateProfile(String id) async {
    _prefs ??= await SharedPreferences.getInstance();
    final wasActive = id == _profileManager.activeProfileId;
    final error = await _profileManager.deleteProfile(
      prefs: _prefs!,
      id: id,
    );
    state = state.copyWith(
      privateNetworkProfiles: _profileManager.profiles,
      activePrivateProfileId: _profileManager.activeProfileId,
    );
    if (error == null && wasActive && state.fullPrivateModeEnabled) {
      unawaited(_updateNetworkServices());
    }
    return error;
  }

  Future<PrivateNetworkProfile?> duplicatePrivateProfile(String id) async {
    _prefs ??= await SharedPreferences.getInstance();
    final copy = await _profileManager.duplicateProfile(
      prefs: _prefs!,
      id: id,
    );
    state = state.copyWith(
      privateNetworkProfiles: _profileManager.profiles,
    );
    return copy;
  }

  Future<PrivateNetworkProfile?> activatePrivateProfile(String id) async {
    _prefs ??= await SharedPreferences.getInstance();
    final activated = await _profileManager.activateProfile(
      prefs: _prefs!,
      id: id,
    );
    state = state.copyWith(
      privateNetworkProfiles: _profileManager.profiles,
      activePrivateProfileId: _profileManager.activeProfileId,
    );
    if (activated != null && state.fullPrivateModeEnabled) {
      unawaited(_updateNetworkServices());
    }
    return activated;
  }

  Future<String> exportPrivateProfile(String id) async {
    return _profileManager.exportProfile(id: id);
  }

  Future<({Map<String, dynamic>? data, String? error})> readProfileDataFromFile(
    String filePath,
  ) async {
    return _profileManager.readProfileDataFromFile(filePath);
  }

  PrivateNetworkProfile? checkDuplicateProfile(Map<String, dynamic> data) {
    return _profileManager.findDuplicateProfile(
      name: (data['name']?.toString() ?? '').trim(),
      discoveryPort: data['discoveryPort'] as int? ?? 0,
      listeningPort: data['listeningPort'] as int? ?? 0,
    );
  }

  Future<({PrivateNetworkProfile? profile, String? error})> importProfileWithDetails({
    required Map<String, dynamic> profileData,
    required String mode,
    String? replaceProfileId,
    bool activate = false,
  }) async {
    _prefs ??= await SharedPreferences.getInstance();
    final result = await _profileManager.importProfile(
      prefs: _prefs!,
      profileData: profileData,
      mode: mode,
      replaceProfileId: replaceProfileId,
      activate: activate,
    );
    state = state.copyWith(
      privateNetworkProfiles: _profileManager.profiles,
      activePrivateProfileId: _profileManager.activeProfileId,
    );
    if (activate && state.fullPrivateModeEnabled) {
      unawaited(_updateNetworkServices());
    }
    return result;
  }

  Future<({PrivateNetworkProfile? profile, String? error})> importPrivateProfile(
    String filePath,
  ) async {
    _prefs ??= await SharedPreferences.getInstance();
    final result = await _profileManager.importProfileFromFile(
      prefs: _prefs!,
      filePath: filePath,
    );
    state = state.copyWith(
      privateNetworkProfiles: _profileManager.profiles,
      activePrivateProfileId: _profileManager.activeProfileId,
    );
    return result;
  }

  Future<({PrivateNetworkProfile? profile, String? error})> importPrivateProfileFromJson(
    String jsonContent,
  ) async {
    _prefs ??= await SharedPreferences.getInstance();
    final result = await _profileManager.importProfileFromJson(
      prefs: _prefs!,
      jsonContent: jsonContent,
    );
    state = state.copyWith(
      privateNetworkProfiles: _profileManager.profiles,
      activePrivateProfileId: _profileManager.activeProfileId,
    );
    return result;
  }


  void _emitCombinedHistory() {
    final previous = _persistedHistory;
    final all = <TransferHistoryEntry>[
      ..._persistedHistory,
      ..._tcpHistory,
      ..._webHistory,
    ];
    final deduped = <TransferHistoryEntry>[];
    for (final entry in all) {
      final exists = deduped.any((item) => _sameHistoryEntry(item, entry));
      if (!exists) {
        deduped.add(entry);
      }
    }
    deduped.sort((a, b) => b.date.compareTo(a.date));
    final newlyAdded = deduped
        .where(
          (entry) => !previous.any((prev) => _sameHistoryEntry(prev, entry)),
        )
        .toList(growable: false);
    _persistedHistory = deduped;
    if (newlyAdded.isNotEmpty) {
      unawaited(_persistNewHistoryEntries(newlyAdded, deduped));
    }
    state = state.copyWith(history: deduped);
  }

  Future<void> _persistNewHistoryEntries(
    List<TransferHistoryEntry> added,
    List<TransferHistoryEntry> fullFallback,
  ) async {
    final ok = await _historyDb.upsertEntries(added);
    if (!ok) {
      await _saveHistory(fullFallback);
    }
  }

  Future<void> _enqueueTransferPreviewIfEligible(TransferModel transfer) async {
    if (isApkPreviewEligible(transfer)) {
      final apkPath = transfer.localPath!.trim();
      if (await File(apkPath).exists()) {
        final queued = List<TransferModel>.from(state.pendingApkPreviewFiles)
          ..add(transfer);
        state = state.copyWith(pendingApkPreviewFiles: queued);
      }
      return;
    }

    if (!isTransferPreviewEligible(transfer)) {
      return;
    }

    final localPath = transfer.localPath!.trim();

    final file = File(localPath);
    if (!await file.exists()) {
      return;
    }

    if (TransferVisuals.supportsReceivedPreview(localPath)) {
      final queued = List<TransferModel>.from(state.pendingTransferPreviewFiles)
        ..add(transfer);
      state = state.copyWith(pendingTransferPreviewFiles: queued);
      return;
    }

    const maxPreviewBytes = 1024 * 512;
    final length = await file.length();
    if (length <= 0 || length > maxPreviewBytes) {
      return;
    }

    String text;
    try {
      text = await file.readAsString();
    } catch (_) {
      return;
    }

    final normalized = text.trim();
    if (normalized.isEmpty) {
      return;
    }

    final queued = List<String>.from(state.pendingTransferPreviewTexts)
      ..add(normalized);
    state = state.copyWith(pendingTransferPreviewTexts: queued);
  }

  Future<void> _syncNewWebReceivedMediaToGallery({
    required List<TransferHistoryEntry> previous,
    required List<TransferHistoryEntry> current,
  }) async {
    if (!state.saveMediaToGallery || current.isEmpty) {
      return;
    }

    for (final entry in current) {
      if (entry.direction != TransferDirection.received ||
          entry.status != TransferStatus.completed) {
        continue;
      }

      final localPath = (entry.localPath ?? '').trim();
      if (localPath.isEmpty) {
        continue;
      }

      final alreadyKnown = previous.any(
        (item) => _sameHistoryEntry(item, entry),
      );
      if (alreadyKnown) {
        continue;
      }

      await _saveMediaToGalleryIfEligible(localPath);
    }
  }

  Future<void> _saveMediaToGalleryIfEligible(String path) async {
    final normalizedPath = path.trim();
    if (normalizedPath.isEmpty || !_isGalleryMediaPath(normalizedPath)) {
      return;
    }
    if (!_gallerySyncedPaths.add(normalizedPath)) {
      return;
    }

    await _mediaStore.saveToGallery(normalizedPath);
  }

  bool _isGalleryMediaPath(String path) {
    final lowerPath = path.toLowerCase();
    const imageExtensions = <String>{
      '.jpg',
      '.jpeg',
      '.png',
      '.gif',
      '.bmp',
      '.webp',
      '.heic',
      '.heif',
      '.tif',
      '.tiff',
    };
    const videoExtensions = <String>{
      '.mp4',
      '.mov',
      '.mkv',
      '.avi',
      '.webm',
      '.m4v',
      '.3gp',
    };

    for (final extension in imageExtensions) {
      if (lowerPath.endsWith(extension)) {
        return true;
      }
    }
    for (final extension in videoExtensions) {
      if (lowerPath.endsWith(extension)) {
        return true;
      }
    }
    return false;
  }

  bool _isIncomingRequestTrusted(IncomingTransferRequest request) {
    final fromDeviceId = (request.fromDeviceId ?? '').trim();
    final fingerprint = (request.fromTlsCertificateSha256 ?? '')
        .trim()
        .toLowerCase();
    if (fromDeviceId.isEmpty || fingerprint.isEmpty) {
      return false;
    }
    final expected = trustedPeerKey(fromDeviceId, fingerprint);
    return state.trustedPeers.any(
      (peer) =>
          trustedPeerKey(peer.deviceId, peer.tlsCertificateSha256) == expected,
    );
  }

  List<TrustedPeer> _restoreTrustedPeers(List<String> encodedItems) {
    final restored = <TrustedPeer>[];
    final seen = <String>{};
    for (final encoded in encodedItems) {
      try {
        final decoded = jsonDecode(encoded);
        if (decoded is! Map<String, dynamic>) {
          continue;
        }
        final peer = TrustedPeer.fromJson(decoded);
        if (peer == null) {
          continue;
        }
        final key = trustedPeerKey(peer.deviceId, peer.tlsCertificateSha256);
        if (!seen.add(key)) {
          continue;
        }
        restored.add(peer);
      } catch (_) {}
    }
    restored.sort((a, b) => b.pairedAt.compareTo(a.pairedAt));
    return restored;
  }

  Future<void> _saveTrustedPeers(List<TrustedPeer> peers) async {
    _prefs ??= await SharedPreferences.getInstance();
    final encoded = peers
        .map((peer) => jsonEncode(peer.toJson()))
        .toList(growable: false);
    await _prefs!.setStringList(_trustedPeersKey, encoded);
  }

  List<FavoritePeer> _restoreFavoritePeers(List<String> encodedItems) {
    final restored = <FavoritePeer>[];
    final seen = <String>{};
    for (final encoded in encodedItems) {
      try {
        final decoded = jsonDecode(encoded);
        if (decoded is! Map<String, dynamic>) {
          continue;
        }
        final peer = FavoritePeer.fromJson(decoded);
        if (peer == null) {
          continue;
        }
        final key = peer.deviceId.trim().toLowerCase();
        if (key.isEmpty || !seen.add(key)) {
          continue;
        }
        restored.add(peer);
      } catch (_) {}
    }
    restored.sort((a, b) => b.addedAt.compareTo(a.addedAt));
    return restored;
  }

  Future<void> _saveFavoritePeers(List<FavoritePeer> peers) async {
    _prefs ??= await SharedPreferences.getInstance();
    final encoded = peers
        .map((peer) => jsonEncode(peer.toJson()))
        .toList(growable: false);
    await _prefs!.setStringList(_favoritePeersKey, encoded);
  }

  List<FavoritePeer> _syncFavoritePeersWithDevices(
    List<FavoritePeer> favorites,
    List<DeviceModel> devices,
  ) {
    if (favorites.isEmpty || devices.isEmpty) {
      return favorites;
    }

    final byId = <String, DeviceModel>{};
    for (final device in devices) {
      final id = device.deviceId.trim().toLowerCase();
      if (id.isEmpty) {
        continue;
      }
      byId[id] = device;
    }

    if (byId.isEmpty) {
      return favorites;
    }

    var changed = false;
    final updated = favorites
        .map((favorite) {
          final device = byId[favorite.deviceId.trim().toLowerCase()];
          if (device == null) {
            return favorite;
          }

          final next = favorite.copyWith(
            deviceName: device.taggedName.trim().isEmpty
                ? device.deviceName.trim()
                : device.taggedName.trim(),
            manufacturer: device.manufacturer.trim(),
            platform: device.platform.trim(),
            lastKnownIp: device.ipAddress.trim(),
            lastSeenAt: device.lastSeen,
          );
          if (!_sameFavoritePeer(next, favorite)) {
            changed = true;
          }
          return next;
        })
        .toList(growable: false);

    return changed ? updated : favorites;
  }

  bool _sameFavoritePeer(FavoritePeer a, FavoritePeer b) {
    return a.deviceId == b.deviceId &&
        a.deviceName == b.deviceName &&
        a.manufacturer == b.manufacturer &&
        a.platform == b.platform &&
        a.lastKnownIp == b.lastKnownIp &&
        a.addedAt == b.addedAt &&
        a.lastSeenAt == b.lastSeenAt;
  }

  bool _sameFavoritePeerList(List<FavoritePeer> a, List<FavoritePeer> b) {
    if (identical(a, b)) {
      return true;
    }
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (!_sameFavoritePeer(a[i], b[i])) {
        return false;
      }
    }
    return true;
  }

  List<String> _mergeUnique(List<String> current, List<String> incoming) {
    if (incoming.isEmpty) {
      return current;
    }
    final merged = <String>[];
    final seen = <String>{};
    for (final value in current) {
      final normalized = value.trim();
      if (normalized.isEmpty || !seen.add(normalized)) {
        continue;
      }
      merged.add(normalized);
    }
    for (final value in incoming) {
      final normalized = value.trim();
      if (normalized.isEmpty || !seen.add(normalized)) {
        continue;
      }
      merged.add(normalized);
    }
    return merged;
  }

  bool _sameHistoryEntry(TransferHistoryEntry a, TransferHistoryEntry b) {
    return a.fileName == b.fileName &&
        a.size == b.size &&
        a.date.millisecondsSinceEpoch == b.date.millisecondsSinceEpoch &&
        a.deviceName == b.deviceName &&
        a.status == b.status &&
        a.duration == b.duration &&
        a.direction == b.direction;
  }

  List<TransferHistoryEntry> _restoreHistory(List<String> encodedItems) {
    final restored = <TransferHistoryEntry>[];
    for (final item in encodedItems) {
      try {
        final decoded = jsonDecode(item);
        if (decoded is Map<String, dynamic>) {
          final entry = TransferHistoryEntry.fromJson(decoded);
          if (entry != null) {
            restored.add(entry);
          }
        }
      } catch (_) {}
    }
    restored.sort((a, b) => b.date.compareTo(a.date));
    return restored;
  }

  Future<File?> _historyFile() async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      return File(p.join(supportDir.path, 'dropnet_history.json'));
    } catch (_) {
      return null;
    }
  }

  Future<List<TransferHistoryEntry>> _loadHistory() async {
    final dbEntries = await _historyDb.loadAll();
    final legacyFile = await _historyFile();
    final legacyFileEntries = <TransferHistoryEntry>[];
    if (legacyFile != null) {
      try {
        if (await legacyFile.exists()) {
          final raw = await legacyFile.readAsString();
          final decoded = jsonDecode(raw);
          if (decoded is List) {
            for (final item in decoded) {
              if (item is Map) {
                final entry = TransferHistoryEntry.fromJson(
                  item.cast<String, dynamic>(),
                );
                if (entry != null) {
                  legacyFileEntries.add(entry);
                }
              }
            }
          }
        }
      } catch (_) {}
    }

    final legacyPrefsRaw = _prefs?.getStringList(_historyKey) ?? const <String>[];
    final legacyPrefsEntries = _restoreHistory(legacyPrefsRaw);

    if (dbEntries != null) {
      final toMigrate = <TransferHistoryEntry>[
        ...legacyFileEntries,
        ...legacyPrefsEntries,
      ];
      if (toMigrate.isNotEmpty) {
        final migrated = await _historyDb.upsertEntries(toMigrate);
        if (migrated) {
          if (legacyFile != null && await legacyFile.exists()) {
            try {
              await legacyFile.delete();
            } catch (_) {}
          }
          if (legacyPrefsRaw.isNotEmpty) {
            try {
              await _prefs?.remove(_historyKey);
            } catch (_) {}
          }
          return await _historyDb.loadAll() ?? dbEntries;
        }
      }
      return dbEntries;
    }

    // Fallback path when SQLite is unavailable on the current platform/test.
    if (legacyFileEntries.isNotEmpty) {
      legacyFileEntries.sort((a, b) => b.date.compareTo(a.date));
      return legacyFileEntries;
    }

    if (legacyFile != null && legacyPrefsEntries.isNotEmpty) {
      await _saveHistory(legacyPrefsEntries);
      try {
        await _prefs?.remove(_historyKey);
      } catch (_) {}
    }
    return legacyPrefsEntries;
  }

  Future<void> _saveHistory(List<TransferHistoryEntry> history) async {
    final file = await _historyFile();
    if (file != null) {
      try {
        await file.parent.create(recursive: true);
        final payload = jsonEncode(
          history.map((entry) => entry.toJson()).toList(growable: false),
        );
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(payload);
        if (await file.exists()) {
          await file.delete();
        }
        await tmp.rename(file.path);
        return;
      } catch (_) {}
    }
    _prefs ??= await SharedPreferences.getInstance();
    final encoded = history
        .map((entry) => jsonEncode(entry.toJson()))
        .toList(growable: false);
    await _prefs!.setStringList(_historyKey, encoded);
  }

  String _taggedLocalName() {
    final tag = state.localDeviceManufacturer.trim();
    final parts = <String>[state.localDeviceName];
    if (tag.isNotEmpty) {
      parts.add(tag);
    }
    return parts.join(' • ');
  }

  Future<void> _saveThemeMode(ThemeMode mode) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setString(_themeModeKey, mode.name);
  }

  Future<void> _saveThemeSeed(Color color) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setInt(_themeSeedKey, color.toARGB32());
  }

  Future<void> _saveUseSystemAccent(bool value) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_useSystemAccentKey, value);
  }

  Future<void> _saveDownloadDirectory(String path) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setString(_downloadDirectoryKey, path);
  }

  Future<void> _saveSaveMediaToGallery(bool value) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_saveMediaToGalleryKey, value);
  }

  Future<void> _saveCategorizeReceivedFiles(bool value) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_categorizeReceivedFilesKey, value);
  }

  Future<void> _saveRememberCategorizeFilesChoice(bool value) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_rememberCategorizeFilesChoiceKey, value);
  }

  Future<void> _saveRequirePairingCode(bool value) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_requirePairingCodeKey, value);
  }

  Future<void> _saveShowIncomingRequestList(bool value) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_showIncomingRequestListKey, value);
  }

  Future<void> _saveMaxIncomingRequests(int value) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setInt(_maxIncomingRequestsKey, value);
  }

  Future<void> _saveIncomingRequestTimeoutSeconds(int value) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setInt(_incomingRequestTimeoutSecondsKey, value);
  }

  QuickSaveMode _quickSaveModeFromName(String? name) {
    switch ((name ?? '').trim().toLowerCase()) {
      case 'on':
        return QuickSaveMode.on;
      case 'favorites':
        return QuickSaveMode.favorites;
      case 'off':
      default:
        return QuickSaveMode.off;
    }
  }

  Set<QuickSaveMode> _restoreQuickSaveDismissedModes(List<String> names) {
    final restored = <QuickSaveMode>{};
    for (final name in names) {
      restored.add(_quickSaveModeFromName(name));
    }
    return restored;
  }

  Future<void> _saveQuickSaveMode(QuickSaveMode mode) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setString(_quickSaveModeKey, mode.name);
  }

  Future<void> _saveQuickSaveDismissedModes(Set<QuickSaveMode> modes) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setStringList(
      _quickSaveDismissedModesKey,
      modes.map((mode) => mode.name).toList(growable: false),
    );
  }

  Future<String> _resolveDownloadDirectory({String? preferred}) async {
    final preferredPath = preferred?.trim() ?? '';
    if (Platform.isAndroid) {
      final legacyPrivatePath = await _legacyMobileDownloadDirectory();
      final usingLegacyPrivateDefault =
          preferredPath.isNotEmpty &&
          _isSameNormalizedPath(preferredPath, legacyPrivatePath);

      if (preferredPath.isNotEmpty && !usingLegacyPrivateDefault) {
        try {
          final preferredDir = Directory(preferredPath);
          await preferredDir.create(recursive: true);
          return preferredDir.path;
        } catch (_) {}
      }

      final sharedDownloadPath = await _resolveAndroidSharedDownloadDirectory();
      if (sharedDownloadPath != null) {
        return sharedDownloadPath;
      }

      final fallback = Directory(legacyPrivatePath);
      await fallback.create(recursive: true);
      return fallback.path;
    }

    if (preferredPath.isNotEmpty) {
      try {
        final preferredDir = Directory(preferredPath);
        await preferredDir.create(recursive: true);
        return preferredDir.path;
      } catch (_) {}
    }

    if (Platform.isIOS) {
      final fallback = Directory(await _legacyMobileDownloadDirectory());
      await fallback.create(recursive: true);
      return fallback.path;
    }

    Directory dir;
    try {
      dir =
          await getDownloadsDirectory() ??
          await getApplicationDocumentsDirectory();
    } on UnsupportedError {
      dir = await getApplicationDocumentsDirectory();
    }
    final target = Directory('${dir.path}${Platform.pathSeparator}DropNet');
    try {
      await target.create(recursive: true);
      return target.path;
    } catch (_) {
      final fallbackDir = await getApplicationDocumentsDirectory();
      final fallbackTarget = Directory('${fallbackDir.path}${Platform.pathSeparator}DropNet');
      await fallbackTarget.create(recursive: true);
      return fallbackTarget.path;
    }
  }

  Future<String> _legacyMobileDownloadDirectory() async {
    final dir = await getApplicationDocumentsDirectory();
    return '${dir.path}${Platform.pathSeparator}DropNet';
  }

  bool _isSameNormalizedPath(String a, String b) {
    String normalize(String input) {
      final replaced = input.trim().replaceAll('\\', '/').toLowerCase();
      return replaced.replaceAll(RegExp('/+'), '/');
    }

    return normalize(a) == normalize(b);
  }

  Future<String?> _resolveAndroidSharedDownloadDirectory() async {
    final candidateRoots = <String>{};

    try {
      final externalDownloadDirs =
          await getExternalStorageDirectories(
            type: StorageDirectory.downloads,
          ) ??
          const <Directory>[];
      for (final directory in externalDownloadDirs) {
        final root = _extractAndroidSharedStorageRoot(directory.path);
        if (root.isNotEmpty) {
          candidateRoots.add(root);
        }
      }
    } catch (_) {}

    try {
      final externalDir = await getExternalStorageDirectory();
      if (externalDir != null) {
        final root = _extractAndroidSharedStorageRoot(externalDir.path);
        if (root.isNotEmpty) {
          candidateRoots.add(root);
        }
      }
    } catch (_) {}

    candidateRoots.add('/storage/emulated/0');

    for (final root in candidateRoots) {
      final candidate = Directory('$root/Download/DropNet');
      try {
        await candidate.create(recursive: true);
        return candidate.path;
      } catch (_) {}
    }

    return null;
  }

  String _extractAndroidSharedStorageRoot(String rawPath) {
    final normalized = rawPath.trim().replaceAll('\\', '/');
    if (normalized.isEmpty || !normalized.startsWith('/storage/')) {
      return '';
    }

    if (normalized.startsWith('/storage/emulated/')) {
      final segments = normalized
          .split('/')
          .where((part) => part.isNotEmpty)
          .toList(growable: false);
      if (segments.length >= 3) {
        return '/${segments[0]}/${segments[1]}/${segments[2]}';
      }
    }

    final segments = normalized
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList(growable: false);
    if (segments.length >= 2) {
      return '/${segments[0]}/${segments[1]}';
    }

    return '';
  }

  ThemeMode? _themeModeFromName(String? value) {
    if (value == null) {
      return null;
    }
    for (final mode in ThemeMode.values) {
      if (mode.name == value) {
        return mode;
      }
    }
    return null;
  }

  void _disposeResources() {
    _probedVerifyTimer?.cancel();
    _probedVerifyTimer = null;
    _devicesSub?.cancel();
    _activeSub?.cancel();
    _completedTransferSub?.cancel();
    _historySub?.cancel();
    _incomingSub?.cancel();
    _incomingPairingSub?.cancel();
    _incomingManualConnectSub?.cancel();
    _remoteManualDisconnectSub?.cancel();
    _remoteUnpairSub?.cancel();
    _webSub?.cancel();
    _webPeerReqSub?.cancel();
    _webPeerSub?.cancel();
    _webIncomingUploadSub?.cancel();
    _webHistorySub?.cancel();
    _webCompletedTransferSub?.cancel();
    _tempShareSub?.cancel();
    _sharedPayloadSub?.cancel();
    _sharedImportSub?.cancel();
  }
}
