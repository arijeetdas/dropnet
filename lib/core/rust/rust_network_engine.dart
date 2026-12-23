import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../../models/device_model.dart';
import '../../models/transfer_model.dart';
import '../engine/network_engine_contract.dart';
import 'dropnet_ffi.dart' as ffi;

/// Production [DropNetNetworkEngine] backed by `rust/dropnet_core` over Dart
/// Native Assets FFI. All Tokio async I/O, UDP/mDNS discovery, TLS 1.3
/// transfers, and control handshakes execute off the Dart UI thread.
class RustNetworkEngine implements DropNetNetworkEngine {
  RustNetworkEngine() {
    _registerCallback();
  }

  /// Returns true when the native Rust library is loaded and responsive.
  static bool get isAvailable {
    if (kIsWeb) return false;
    try {
      final ptr = ffi.dropnetCoreVersion();
      final ver = ptr.toDartString();
      ffi.dropnetFreeString(ptr);
      return ver.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  static String get coreVersion {
    final ptr = ffi.dropnetCoreVersion();
    try {
      return ptr.toDartString();
    } finally {
      ffi.dropnetFreeString(ptr);
    }
  }

  NativeCallable<Void Function(Pointer<Utf8>)>? _listenerCallable;
  final Set<String> _manualDeviceKeys = <String>{};

  @override
  bool get isRustBacked => true;

  @override
  bool isManualDevice(DeviceModel device) {
    final key = device.deviceId.trim().isEmpty
        ? device.ipAddress.trim()
        : device.deviceId.trim();
    return _manualDeviceKeys.contains(key);
  }

  final _devicesCtrl = StreamController<List<DeviceModel>>.broadcast();
  final _activeCtrl = StreamController<List<TransferModel>>.broadcast();
  final _completedCtrl =
      StreamController<({TransferModel transfer, Duration duration})>.broadcast();
  final _incomingCtrl =
      StreamController<List<IncomingTransferRequest>>.broadcast();
  final _pairingCtrl =
      StreamController<List<IncomingPairingRequest>>.broadcast();
  final _manualCtrl =
      StreamController<List<IncomingManualConnectRequest>>.broadcast();
  final _unpairCtrl = StreamController<RemoteUnpairNotice>.broadcast();
  final _disconnectCtrl =
      StreamController<RemoteManualDisconnectNotice>.broadcast();
  final _localIpsCtrl =
      StreamController<({String primaryIp, List<String> allIps})>.broadcast();

  @override
  Stream<List<DeviceModel>> get devicesStream => _devicesCtrl.stream;
  @override
  Stream<List<TransferModel>> get activeTransfersStream => _activeCtrl.stream;
  @override
  Stream<({TransferModel transfer, Duration duration})>
  get completedTransfersStream => _completedCtrl.stream;
  @override
  Stream<List<IncomingTransferRequest>> get incomingRequestsStream =>
      _incomingCtrl.stream;
  @override
  Stream<List<IncomingPairingRequest>> get incomingPairingRequestsStream =>
      _pairingCtrl.stream;
  @override
  Stream<List<IncomingManualConnectRequest>>
  get incomingManualConnectRequestsStream => _manualCtrl.stream;
  @override
  Stream<RemoteUnpairNotice> get remoteUnpairNoticesStream =>
      _unpairCtrl.stream;
  @override
  Stream<RemoteManualDisconnectNotice> get remoteManualDisconnectNoticesStream =>
      _disconnectCtrl.stream;
  @override
  Stream<({String primaryIp, List<String> allIps})> get localIpsStream =>
      _localIpsCtrl.stream;

  void _registerCallback() {
    _listenerCallable = NativeCallable<Void Function(Pointer<Utf8>)>.listener(
      _onNativeEvent,
    );
    ffi.dropnetSetEventCallback(_listenerCallable!.nativeFunction);
  }

  void _onNativeEvent(Pointer<Utf8> rawPtr) {
    String jsonStr;
    try {
      jsonStr = rawPtr.toDartString();
    } finally {
      ffi.dropnetFreeString(rawPtr);
    }
    try {
      final map = jsonDecode(jsonStr) as Map<String, dynamic>;
      final type = map['type']?.toString() ?? '';
      switch (type) {
        case 'devicesUpdated':
          final list = (map['devices'] as List? ?? const [])
              .whereType<Map>()
              .map((m) => _deviceFromRust(m.cast<String, dynamic>()))
              .toList(growable: false);
          if (!_devicesCtrl.isClosed) _devicesCtrl.add(list);
          break;
        case 'activeTransfersUpdated':
          final list = (map['transfers'] as List? ?? const [])
              .whereType<Map>()
              .map((m) => _transferFromRust(m.cast<String, dynamic>()))
              .toList(growable: false);
          if (!_activeCtrl.isClosed) _activeCtrl.add(list);
          break;
        case 'transferCompleted':
          final rawT = (map['transfer'] as Map?)?.cast<String, dynamic>();
          final durMs = (map['durationMs'] as num?)?.toInt() ?? 0;
          if (rawT != null && !_completedCtrl.isClosed) {
            _completedCtrl.add((
              transfer: _transferFromRust(rawT),
              duration: Duration(milliseconds: durMs < 0 ? 0 : durMs),
            ));
          }
          break;
        case 'incomingRequestsUpdated':
          final list = (map['requests'] as List? ?? const [])
              .whereType<Map>()
              .map((m) => _incomingFromRust(m.cast<String, dynamic>()))
              .toList(growable: false);
          if (!_incomingCtrl.isClosed) _incomingCtrl.add(list);
          break;
        case 'incomingPairingRequestsUpdated':
          final list = (map['requests'] as List? ?? const [])
              .whereType<Map>()
              .map((m) => _pairingFromRust(m.cast<String, dynamic>()))
              .toList(growable: false);
          if (!_pairingCtrl.isClosed) _pairingCtrl.add(list);
          break;
        case 'incomingManualConnectRequestsUpdated':
          final list = (map['requests'] as List? ?? const [])
              .whereType<Map>()
              .map((m) => _manualFromRust(m.cast<String, dynamic>()))
              .toList(growable: false);
          if (!_manualCtrl.isClosed) _manualCtrl.add(list);
          break;
        case 'remoteUnpairNotice':
          final raw = (map['notice'] as Map?)?.cast<String, dynamic>();
          if (raw != null && !_unpairCtrl.isClosed) {
            _unpairCtrl.add(
              RemoteUnpairNotice(
                id: raw['id']?.toString() ?? '',
                fromDeviceId: raw['fromDeviceId']?.toString() ?? '',
                fromDeviceName: raw['fromDeviceName']?.toString() ?? '',
                fromAddress: raw['fromAddress']?.toString() ?? '',
                fromTlsCertificateSha256:
                    raw['fromTlsCertificateSha256']?.toString() ?? '',
                notifiedAt: DateTime.fromMillisecondsSinceEpoch(
                  (raw['atMs'] as num?)?.toInt() ??
                      DateTime.now().millisecondsSinceEpoch,
                ),
              ),
            );
          }
          break;
        case 'remoteManualDisconnectNotice':
          final raw = (map['notice'] as Map?)?.cast<String, dynamic>();
          if (raw != null && !_disconnectCtrl.isClosed) {
            _disconnectCtrl.add(
              RemoteManualDisconnectNotice(
                id: raw['id']?.toString() ?? '',
                fromDeviceId: raw['fromDeviceId']?.toString() ?? '',
                fromDeviceName: raw['fromDeviceName']?.toString() ?? '',
                fromAddress: raw['fromAddress']?.toString() ?? '',
                fromTlsCertificateSha256:
                    raw['fromTlsCertificateSha256']?.toString() ?? '',
                notifiedAt: DateTime.fromMillisecondsSinceEpoch(
                  (raw['atMs'] as num?)?.toInt() ??
                      DateTime.now().millisecondsSinceEpoch,
                ),
              ),
            );
          }
          break;
        case 'localIpsUpdated':
          final primary = map['primaryIp']?.toString() ?? '';
          final all = (map['allIps'] as List? ?? const [])
              .map((e) => e.toString())
              .toList(growable: false);
          if (!_localIpsCtrl.isClosed) {
            _localIpsCtrl.add((primaryIp: primary, allIps: all));
          }
          break;
      }
    } catch (e) {
      if (kDebugMode) {
        print('[RustNetworkEngine] Event parse error: $e');
      }
    }
  }

  static Map<String, dynamic> _dispatchSync(Map<String, dynamic> command) {
    final encoded = jsonEncode(command);
    final cmdPtr = encoded.toNativeUtf8();
    Pointer<Utf8>? respPtr;
    try {
      respPtr = ffi.dropnetDispatch(cmdPtr);
      final respJson = respPtr.toDartString();
      final map = jsonDecode(respJson) as Map<String, dynamic>;
      if (map['ok'] != true) {
        throw StateError(
          map['error']?.toString() ?? 'Rust engine command failed.',
        );
      }
      return (map['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    } finally {
      malloc.free(cmdPtr);
      if (respPtr != null) {
        ffi.dropnetFreeString(respPtr);
      }
    }
  }

  /// Dispatches potentially blocking commands (e.g. control round-trips) off the
  /// UI isolate via [Isolate.run].
  Future<Map<String, dynamic>> _dispatchAsync(Map<String, dynamic> command) {
    return Isolate.run(() => _dispatchSync(command));
  }

  @override
  Future<({String deviceId, String tlsCertificateSha256})> start(
    NetworkEngineConfig config,
  ) async {
    final data = await _dispatchAsync({
      'cmd': 'start',
      'config': config.toJson(),
    });
    return (
      deviceId: data['deviceId']?.toString() ?? config.deviceId,
      tlsCertificateSha256: data['tlsCertificateSha256']?.toString() ?? '',
    );
  }

  @override
  Future<void> stop() async {
    _dispatchSync({'cmd': 'stop'});
  }

  @override
  Future<void> configure(NetworkEngineConfig config) async {
    await _dispatchAsync({'cmd': 'configure', 'config': config.toJson()});
  }

  @override
  Future<void> refreshNearbyDevices() async {
    _dispatchSync({'cmd': 'refresh'});
  }

  @override
  Future<void> scanLocalSubnet() async {
    _dispatchSync({'cmd': 'scanSubnet'});
  }

  @override
  Future<void> onAppResumed() async {
    await _dispatchAsync({'cmd': 'onAppResumed'});
  }

  @override
  Future<DeviceModel> checkDirectDevice(
    String ip,
    int port, {
    bool userInitiatedDirectIp = true,
  }) async {
    final data = await _dispatchAsync({
      'cmd': 'checkDirectDevice',
      'ip': ip,
      'port': port,
      'userInitiatedDirectIp': userInitiatedDirectIp,
    });
    return _deviceFromRust(data);
  }

  @override
  Future<void> addManualDevice(DeviceModel device) async {
    final key = device.deviceId.trim().isEmpty
        ? device.ipAddress.trim()
        : device.deviceId.trim();
    if (key.isNotEmpty) {
      _manualDeviceKeys.add(key);
    }
    _dispatchSync({
      'cmd': 'addManualDevice',
      'device': _deviceToRust(device, isManual: true),
    });
  }

  @override
  Future<void> removeManualDevice(String deviceId) async {
    _manualDeviceKeys.remove(deviceId.trim());
    _dispatchSync({'cmd': 'removeManualDevice', 'deviceId': deviceId});
  }

  @override
  Future<void> clearManualDevices() async {
    _manualDeviceKeys.clear();
    _dispatchSync({'cmd': 'clearManualDevices'});
  }

  @override
  Future<void> injectMdnsPeer(DeviceModel device) async {
    _dispatchSync({
      'cmd': 'injectMdnsPeer',
      'device': _deviceToRust(device, isManual: false),
    });
  }

  @override
  Future<void> removeMdnsPeer(String deviceId) async {
    _dispatchSync({'cmd': 'removeMdnsPeer', 'deviceId': deviceId});
  }

  @override
  Future<void> sendFiles({
    required DeviceModel target,
    required List<String> filePaths,
    String? pairingCode,
  }) async {
    _dispatchSync({
      'cmd': 'sendFiles',
      'target': _deviceToRust(target),
      'filePaths': filePaths,
      'pairingCode': ?pairingCode,
    });
  }

  @override
  Future<void> sendFilesParallel({
    required List<DeviceModel> targets,
    required List<String> filePaths,
    String? pairingCode,
  }) async {
    _dispatchSync({
      'cmd': 'sendFilesParallel',
      'targets': targets.map(_deviceToRust).toList(growable: false),
      'filePaths': filePaths,
      'pairingCode': ?pairingCode,
    });
  }

  @override
  Future<void> approveIncomingRequest(String id) async {
    _dispatchSync({'cmd': 'approveIncoming', 'id': id});
  }

  @override
  Future<void> rejectIncomingRequest(String id) async {
    _dispatchSync({'cmd': 'rejectIncoming', 'id': id});
  }

  @override
  Future<void> cancelTransfer(String id) async {
    _dispatchSync({'cmd': 'cancelTransfer', 'id': id});
  }

  @override
  Future<void> cancelTransferSession(String sessionId) async {
    _dispatchSync({'cmd': 'cancelSession', 'sessionId': sessionId});
  }

  @override
  Future<void> cancelTransferByReceiver(String id) async {
    _dispatchSync({'cmd': 'cancelByRecipient', 'id': id});
  }

  @override
  Future<({bool accepted, String peerFingerprint})> requestPairing({
    required DeviceModel target,
    required String pairingCode,
  }) async {
    final data = await _dispatchAsync({
      'cmd': 'requestPairing',
      'target': _deviceToRust(target),
      'pairingCode': pairingCode,
    });
    return (
      accepted: data['accepted'] == true,
      peerFingerprint: data['peerFingerprint']?.toString() ?? '',
    );
  }

  @override
  Future<void> respondPairing(String id, {required bool approved}) async {
    _dispatchSync({'cmd': 'respondPairing', 'id': id, 'approved': approved});
  }

  @override
  Future<bool> requestUnpair(DeviceModel target) async {
    final data = await _dispatchAsync({
      'cmd': 'requestUnpair',
      'target': _deviceToRust(target),
    });
    return data['accepted'] == true;
  }

  @override
  Future<bool> requestManualConnect(DeviceModel target) async {
    final data = await _dispatchAsync({
      'cmd': 'requestManualConnect',
      'target': _deviceToRust(target),
    });
    return data['accepted'] == true;
  }

  @override
  Future<bool> requestManualDisconnect(DeviceModel target) async {
    final data = await _dispatchAsync({
      'cmd': 'requestManualDisconnect',
      'target': _deviceToRust(target),
    });
    return data['accepted'] == true;
  }

  @override
  Future<void> respondManualConnect(String id, {required bool approved}) async {
    _dispatchSync({
      'cmd': 'respondManualConnect',
      'id': id,
      'approved': approved,
    });
  }

  @override
  Future<({String primaryIp, List<String> allIps})> getLocalIps() async {
    final data = await _dispatchAsync({'cmd': 'getLocalIps'});
    return (
      primaryIp: data['primaryIp']?.toString() ?? '',
      allIps: (data['allIps'] as List? ?? const [])
          .map((e) => e.toString())
          .toList(growable: false),
    );
  }

  @override
  Future<void> dispose() async {
    try {
      await stop();
    } catch (_) {}
    ffi.dropnetSetEventCallback(nullptr);
    _listenerCallable?.close();
    _listenerCallable = null;
    await _devicesCtrl.close();
    await _activeCtrl.close();
    await _completedCtrl.close();
    await _incomingCtrl.close();
    await _pairingCtrl.close();
    await _manualCtrl.close();
    await _unpairCtrl.close();
    await _disconnectCtrl.close();
    await _localIpsCtrl.close();
  }

  static Map<String, dynamic> _deviceToRust(
    DeviceModel d, {
    bool isManual = false,
  }) => {
    'deviceId': d.deviceId,
    'deviceName': d.deviceName,
    'manufacturer': d.manufacturer,
    'platform': d.platform,
    'ipAddress': d.ipAddress,
    'deviceType': d.deviceType.name,
    'isOnline': d.isOnline,
    'lastSeenMs': d.lastSeen.millisecondsSinceEpoch,
    'tlsCertificateSha256': d.tlsCertificateSha256 ?? '',
    'port': d.port ?? 45455,
    'isManual': isManual,
    'isProbed': false,
  };

  static DeviceModel _deviceFromRust(Map<String, dynamic> m) {
    final typeStr = m['deviceType']?.toString() ?? 'other';
    final devType = DeviceType.values.firstWhere(
      (e) => e.name == typeStr,
      orElse: () => DeviceType.other,
    );
    return DeviceModel(
      deviceId: m['deviceId']?.toString() ?? '',
      deviceName: m['deviceName']?.toString() ?? 'DropNet Device',
      manufacturer: m['manufacturer']?.toString() ?? '',
      platform: m['platform']?.toString() ?? 'Other',
      ipAddress: m['ipAddress']?.toString() ?? '',
      deviceType: devType,
      isOnline: m['isOnline'] != false,
      lastSeen: DateTime.fromMillisecondsSinceEpoch(
        (m['lastSeenMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch,
      ),
      tlsCertificateSha256: m['tlsCertificateSha256']?.toString(),
      port: (m['port'] as num?)?.toInt() ?? 45455,
    );
  }

  static TransferModel _transferFromRust(Map<String, dynamic> m) {
    final statusStr = m['status']?.toString() ?? 'connecting';
    final status = TransferStatus.values.firstWhere(
      (s) => s.name == statusStr,
      orElse: () => TransferStatus.connecting,
    );
    final dirStr = m['direction']?.toString() ?? 'sent';
    final direction = dirStr == 'received'
        ? TransferDirection.received
        : TransferDirection.sent;
    final startedMs = (m['startedAtMs'] as num?)?.toInt();
    final completedMs = (m['completedAtMs'] as num?)?.toInt();
    final etaSec = (m['etaSeconds'] as num?)?.toInt();

    return TransferModel(
      id: m['id']?.toString() ?? '',
      fileName: m['fileName']?.toString() ?? '',
      size: (m['size'] as num?)?.toInt() ?? 0,
      progress: (m['progress'] as num?)?.toDouble() ?? 0.0,
      speed: (m['speed'] as num?)?.toDouble() ?? 0.0,
      status: status,
      deviceName: m['deviceName']?.toString() ?? '',
      startedAt: startedMs != null
          ? DateTime.fromMillisecondsSinceEpoch(startedMs)
          : DateTime.now(),
      transferStartedAt: startedMs != null
          ? DateTime.fromMillisecondsSinceEpoch(startedMs)
          : null,
      completedAt: completedMs != null
          ? DateTime.fromMillisecondsSinceEpoch(completedMs)
          : null,
      direction: direction,
      localPath: m['localPath']?.toString(),
      eta: etaSec != null ? Duration(seconds: etaSec) : null,
      sha256: m['sha256']?.toString(),
      verified: m['verified'] == true,
      errorMessage: m['errorMessage']?.toString(),
      sessionId: m['sessionId']?.toString(),
      sessionFileCount: (m['sessionFileCount'] as num?)?.toInt(),
      sessionFileIndex: (m['sessionFileIndex'] as num?)?.toInt(),
      sessionTotalBytes: (m['sessionTotalBytes'] as num?)?.toInt(),
    );
  }

  static IncomingTransferRequest _incomingFromRust(Map<String, dynamic> m) {
    return IncomingTransferRequest(
      id: m['id']?.toString() ?? '',
      fileName: m['fileName']?.toString() ?? '',
      size: (m['size'] as num?)?.toInt() ?? 0,
      fromAddress: m['fromAddress']?.toString() ?? '',
      fromDeviceName: m['fromDeviceName']?.toString() ?? '',
      requestedAt: DateTime.fromMillisecondsSinceEpoch(
        (m['requestedAtMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch,
      ),
      fromDeviceId: m['fromDeviceId']?.toString(),
      fromTlsCertificateSha256: m['fromTlsCertificateSha256']?.toString(),
      batchId: m['batchId']?.toString(),
      batchFileCount: (m['batchFileCount'] as num?)?.toInt(),
      batchIndex: (m['batchIndex'] as num?)?.toInt(),
      batchTotalBytes: (m['batchTotalBytes'] as num?)?.toInt(),
      pairingCode: m['pairingCode']?.toString(),
    );
  }

  static IncomingPairingRequest _pairingFromRust(Map<String, dynamic> m) {
    return IncomingPairingRequest(
      id: m['id']?.toString() ?? '',
      fromAddress: m['fromAddress']?.toString() ?? '',
      fromDeviceName: m['fromDeviceName']?.toString() ?? '',
      fromDeviceId: m['fromDeviceId']?.toString() ?? '',
      fromTlsCertificateSha256:
          m['fromTlsCertificateSha256']?.toString() ?? '',
      pairingCode: m['pairingCode']?.toString() ?? '',
      requestedAt: DateTime.fromMillisecondsSinceEpoch(
        (m['requestedAtMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  static IncomingManualConnectRequest _manualFromRust(Map<String, dynamic> m) {
    return IncomingManualConnectRequest(
      id: m['id']?.toString() ?? '',
      fromAddress: m['fromAddress']?.toString() ?? '',
      fromDeviceName: m['fromDeviceName']?.toString() ?? '',
      fromDeviceId: m['fromDeviceId']?.toString() ?? '',
      fromDevicePlatform: m['fromDevicePlatform']?.toString() ?? 'other',
      fromDeviceType: m['fromDeviceType']?.toString() ?? 'other',
      fromTlsCertificateSha256:
          m['fromTlsCertificateSha256']?.toString() ?? '',
      requestedAt: DateTime.fromMillisecondsSinceEpoch(
        (m['requestedAtMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch,
      ),
      fromPort: (m['fromPort'] as num?)?.toInt(),
    );
  }
}
