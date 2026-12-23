import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../models/device_model.dart';
import '../../models/transfer_model.dart';
import '../encryption/aes_service.dart';
import '../security/local_tls_certificate_service.dart';
import '../utils/file_utils.dart';
import 'transfer_crypto_isolate.dart';

class TcpTransferService {
  TcpTransferService({
    AesService? aesService,
    LocalTlsCertificateService? tlsCertificateService,
  }) : _aes = aesService ?? AesService(),
       _tlsCertificates = tlsCertificateService ?? LocalTlsCertificateService() {
    _activeServiceCount++;
  }

  static int _activeServiceCount = 0;

  static const int defaultPort = 45455;
  static const int defaultChunkSize = 1024 * 1024;
  static const int _chunkHashBytes = 32;
  static const int _maxIncomingHeaderBytes = 64 * 1024;
  static const int _maxIncomingFrameBytes = 16 * 1024 * 1024;
  static const Duration _sessionDecisionTtl = Duration(minutes: 12);
  static const Duration _maxControlClockSkew = Duration(minutes: 5);
  static const String _tlsCertCommonName = 'DropNet Local';
  static const List<String> _tlsCertSans = <String>['localhost', '127.0.0.1'];

  /// Wire protocol version this app sends:
  /// - v4 streams chunks natively over verified TLS 1.3 (`_frameTagRawChunk`)
  ///   with a whole-file SHA-256 trailer and receiver-paced `progress_ack`
  ///   flow control so throughput saturates the link while sender/receiver
  ///   progress stays synchronized.
  /// - v3 retains ephemeral P-256 ECDH + AES-CBC fallback when talking to older peers.
  static const int _protocolVersion = 4;
  static const int _frameTagChunk = 0x01;
  static const int _frameTagTrailer = 0x02;
  static const int _frameTagRawChunk = 0x03;
  static const int _progressEmitIntervalMs = 150;
  static const int _ackBytesThreshold = 4 * 1024 * 1024;
  static const int _maxUnackedInFlightBytes = 16 * 1024 * 1024;
  static const int _maxQueuedReceiverWriteBytes = 8 * 1024 * 1024;
  static const int _maxConcurrentSessionFiles = 3;

  /// Exposed for tests verifying backwards compatibility with v3 peers.
  @visibleForTesting
  int maxProtocolVersion = _protocolVersion;

  /// How long the receiver lets an incoming-transfer request sit awaiting
  /// the user's accept/reject decision (see the `decisionCompleter.future`
  /// wait in `_handleIncomingSocket`). The sender must wait at least this
  /// long for the accept/reject response too — pairing and manual-connect
  /// requests already do (both wait `Duration(minutes: 2)`); the file
  /// transfer accept-wait previously waited only 60 seconds, which meant any
  /// response the user gave between 60s and 2 minutes arrived after the
  /// sender had already given up and marked the transfer failed, even
  /// though the receiver's own "Accept" tap had genuinely succeeded.
  static const Duration _incomingDecisionTimeout = Duration(minutes: 2);
  static const Duration _senderAcceptResponseTimeout = Duration(minutes: 2, seconds: 15);

  final AesService _aes;
  final LocalTlsCertificateService _tlsCertificates;
  final _uuid = const Uuid();
  final _activeController = StreamController<List<TransferModel>>.broadcast();
  final _completedController = StreamController<TransferModel>.broadcast();
  final _historyController =
      StreamController<List<TransferHistoryEntry>>.broadcast();
  final _incomingRequestsController =
      StreamController<List<IncomingTransferRequest>>.broadcast();
    final _incomingPairingRequestsController =
      StreamController<List<IncomingPairingRequest>>.broadcast();
    final _remoteUnpairNoticesController =
      StreamController<List<RemoteUnpairNotice>>.broadcast();
    final _remoteManualDisconnectNoticesController =
      StreamController<List<RemoteManualDisconnectNotice>>.broadcast();
  final _incomingManualConnectRequestsController =
      StreamController<List<IncomingManualConnectRequest>>.broadcast();
  final Map<String, TransferModel> _active = {};
  final List<TransferHistoryEntry> _history = [];
  final Map<String, IncomingTransferRequest> _incomingRequests = {};
  final Map<String, Completer<bool>> _incomingDecisions = {};
    final Map<String, IncomingPairingRequest> _incomingPairingRequests = {};
    final Map<String, Completer<bool>> _incomingPairingDecisions = {};
  final Map<String, IncomingManualConnectRequest> _incomingManualConnectRequests = {};
  final Map<String, Completer<bool>> _incomingManualConnectDecisions = {};
    final List<RemoteUnpairNotice> _remoteUnpairNotices = [];
    final List<RemoteManualDisconnectNotice> _remoteManualDisconnectNotices = [];
    final Map<String, SecureSocket> _activePairingSockets = {};
  final Map<String, ({bool accepted, DateTime at})> _sessionDecisions = {};
  final Set<String> _canceled = {};
  final Set<String> _canceledSessions = {};
  final Map<String, Socket> _activeSendSockets = {};
  final Map<String, Socket> _activeReceiverSockets = {};
  final Map<String, String> _activeReceiverSessionKeys = {};
  final Set<String> _canceledByReceiver = {};

  bool _isTransferCanceled(String transferId, String sessionId) =>
      _canceled.contains(transferId) ||
      (sessionId.isNotEmpty && _canceledSessions.contains(sessionId));

  String _localDeviceName = '';
  String _localDeviceId = '';
  String _localDevicePlatform = '';
  String _customDeviceIconName = '';
  String _localDeviceManufacturer = '';
  String _localTlsCertificateSha256 = '';

  /// Label shown for peers the user explicitly connected to by typing their
  /// IP in the Manual Connect dialog. Must never be applied to peers found by
  /// automatic discovery (UDP, mDNS or the subnet-probe fallback).
  static const directIpConnectionLabel = 'Direct IP Connection';

  void setIdentity({
    required String name,
    required String id,
    required String platform,
    required String type,
    required String tls,
    String manufacturer = '',
  }) {
    _localDeviceName = name;
    _localDeviceId = id;
    _localDevicePlatform = platform;
    _customDeviceIconName = type;
    _localTlsCertificateSha256 = tls;
    _localDeviceManufacturer = manufacturer.trim();
  }

  /// Asks a peer at [ip]:[port] to identify itself.
  ///
  /// [userInitiatedDirectIp] must be true only when the user typed the
  /// address in the Manual Connect dialog; the result is then labelled as a
  /// Direct IP connection. Automatic probes (subnet scan) pass false so the
  /// peer keeps its own manufacturer tag and is treated as a normal,
  /// discovered device.
  Future<DeviceModel> checkDirectDevice(
    String ip,
    int port, {
    Duration connectTimeout = const Duration(seconds: 8),
    Duration responseTimeout = const Duration(seconds: 8),
    bool userInitiatedDirectIp = true,
  }) async {
    SecureSocket? socket;
    StreamIterator<String>? lineIterator;
    try {
      final rawSocket = await Socket.connect(
        ip,
        port,
        timeout: connectTimeout,
      );
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
      socket = await SecureSocket.secure(
        rawSocket,
        host: ip,
        onBadCertificate: (certificate) => true,
      );

      final peerFingerprint = _fingerprintFromCertificate(
        socket.peerCertificate,
      );

      lineIterator = StreamIterator<String>(
        utf8.decoder.bind(socket).transform(const LineSplitter()),
      );

      final header = {
        'kind': 'dropnet_info_request',
      };
      socket.add(utf8.encode('${jsonEncode(header)}\n'));
      await socket.flush();

      // Read response
      final response = await _readJsonLineFromIterator(
        lineIterator,
        timeout: responseTimeout,
      );

      if (response['ok'] == true) {
        final typeStr = response['type']?.toString() ?? 'other';
        final deviceType = DeviceType.values.firstWhere(
          (e) => e.name == typeStr,
          orElse: () => DeviceType.other,
        );
        final rawMfg = (response['manufacturer']?.toString() ?? '').trim();
        final lowerMfg = rawMfg.toLowerCase();
        final sanitizedMfg =
            (lowerMfg == 'direct ip connection' ||
                    lowerMfg == 'manual connection')
                ? ''
                : rawMfg;
        return DeviceModel(
          deviceId: response['id']?.toString() ?? 'manual_${DateTime.now().millisecondsSinceEpoch}',
          deviceName: response['name']?.toString() ?? 'Manual Peer',
          manufacturer: userInitiatedDirectIp
              ? directIpConnectionLabel
              : sanitizedMfg,
          platform: response['platform']?.toString() ?? 'other',
          ipAddress: ip,
          deviceType: deviceType,
          isOnline: true,
          lastSeen: DateTime.now(),
          tlsCertificateSha256: response['tls']?.toString() ?? peerFingerprint,
          port: port,
        );
      }
      throw Exception('Invalid response from target device.');
    } finally {
      await lineIterator?.cancel();
      await socket?.close();
    }
  }

  ServerSocket? _server;
  String? _saveDirectory;
  bool _categorizeFiles = true;
  int _chunkSize = defaultChunkSize;
  int _speedLimitBytesPerSec = 0;

  Stream<List<TransferModel>> get activeTransfersStream =>
      _activeController.stream;
  Stream<TransferModel> get completedTransfersStream =>
      _completedController.stream;
  Stream<List<TransferHistoryEntry>> get historyStream =>
      _historyController.stream;
  Stream<List<IncomingTransferRequest>> get incomingRequestsStream =>
      _incomingRequestsController.stream;
    Stream<List<IncomingPairingRequest>> get incomingPairingRequestsStream =>
      _incomingPairingRequestsController.stream;
    Stream<List<RemoteUnpairNotice>> get remoteUnpairNoticesStream =>
      _remoteUnpairNoticesController.stream;
    Stream<List<RemoteManualDisconnectNotice>> get remoteManualDisconnectNoticesStream =>
      _remoteManualDisconnectNoticesController.stream;
  Stream<List<IncomingManualConnectRequest>> get incomingManualConnectRequestsStream =>
      _incomingManualConnectRequestsController.stream;
  bool get isReceiverRunning => _server != null;

  void configure({int? chunkSize, int? speedLimitBytesPerSec}) {
    if (chunkSize != null && chunkSize > 1024) {
      _chunkSize = chunkSize;
    }
    if (speedLimitBytesPerSec != null && speedLimitBytesPerSec >= 0) {
      _speedLimitBytesPerSec = speedLimitBytesPerSec;
    }
  }

  Future<void> startReceiver({
    required String saveDirectory,
    int port = defaultPort,
    bool categorizeFiles = true,
  }) async {
    if (kDebugMode) {
      print('[TcpTransferService] startReceiver called on port $port');
    }
    if (_server != null) {
      if (kDebugMode) {
        print('[TcpTransferService] startReceiver aborted: server already active on ${_server!.port}');
      }
      return;
    }
    _saveDirectory = saveDirectory;
    _categorizeFiles = categorizeFiles;
    try {
      final tlsContext = await _tlsCertificates.createServerContext(
        commonName: _tlsCertCommonName,
        subjectAlternativeNames: _tlsCertSans,
      );
      if (kDebugMode) {
        print('[TcpTransferService] Binding ServerSocket on port $port');
      }
      ServerSocket? boundServer;
      int attempts = 0;
      while (attempts < 5) {
        try {
          boundServer = await ServerSocket.bind(
            InternetAddress.anyIPv4,
            port,
            shared: true,
          );
          break;
        } on SocketException catch (_) {
          attempts++;
          if (attempts >= 5) {
            rethrow;
          }
          await Future<void>.delayed(Duration(milliseconds: 200 * attempts));
        }
      }
      _server = boundServer;
      if (kDebugMode) {
        print('[TcpTransferService] TCP ServerSocket successfully bound on port ${_server!.port}');
      }
      _server!.listen((rawSocket) async {
        rawSocket.setOption(SocketOption.tcpNoDelay, true);
        try {
          final secureSocket = await SecureSocket.secureServer(
            rawSocket,
            tlsContext,
          );
          _handleIncomingSocket(secureSocket);
        } catch (e) {
          await rawSocket.close();
        }
      });
    } on SocketException catch (e) {
      _server = null;
      if (kDebugMode) {
        print('[TcpTransferService] SocketException in startReceiver on port $port: $e');
      }
      return;
    }
  }

  Future<void> stopReceiver() async {
    if (kDebugMode) {
      print('[TcpTransferService] stopReceiver called (server active: ${_server != null})');
    }
    await _server?.close();
    _server = null;
    if (kDebugMode) {
      print('[TcpTransferService] TCP ServerSocket closed');
    }
  }

  /// Re-binds an idle receiver listener after iOS/mobile app suspension if the
  /// OS reclaimed the underlying ServerSocket fd silently while backgrounded.
  Future<void> ensureReceiverHealthyAfterResume({
    required String saveDirectory,
    int port = defaultPort,
    bool categorizeFiles = true,
  }) async {
    if (_server == null) {
      await startReceiver(
        saveDirectory: saveDirectory,
        port: port,
        categorizeFiles: categorizeFiles,
      );
      return;
    }
    if (!kIsWeb &&
        Platform.isIOS &&
        _active.isEmpty &&
        _incomingRequests.isEmpty &&
        _incomingPairingRequests.isEmpty &&
        _incomingManualConnectRequests.isEmpty) {
      await stopReceiver();
      await startReceiver(
        saveDirectory: saveDirectory,
        port: port,
        categorizeFiles: categorizeFiles,
      );
    }
  }

  Future<void> sendFiles({
    required DeviceModel target,
    required List<String> filePaths,
    required String senderDeviceName,
    String senderDeviceId = '',
    String senderTlsCertificateSha256 = '',
    int port = defaultPort,
    String? pairingCode,
  }) async {
    final candidates = <String>[];
    var totalBytes = 0;
    for (final path in filePaths) {
      final file = File(path);
      if (!await file.exists()) {
        continue;
      }
      candidates.add(path);
      totalBytes += await file.length();
    }
    if (candidates.isEmpty) {
      return;
    }

    final sessionId = _uuid.v4();
    // Send the first file before fanning out the rest of the batch so the
    // receiver sees exactly one approval prompt and caches the session decision
    // before concurrent sibling streams arrive.
    final firstOutcome = await _sendSingleFileWithRetry(
      target: target,
      filePath: candidates.first,
      port: port,
      senderDeviceName: senderDeviceName,
      senderDeviceId: senderDeviceId,
      senderTlsCertificateSha256: senderTlsCertificateSha256,
      sessionId: sessionId,
      sessionFileCount: candidates.length,
      sessionFileIndex: 0,
      sessionTotalBytes: totalBytes,
      pairingCode: pairingCode,
    );

    if (candidates.length > 1 &&
        firstOutcome != _SendOutcome.rejected &&
        firstOutcome != _SendOutcome.canceled &&
        !_canceledSessions.contains(sessionId)) {
      var nextIndex = 1;
      final workerCount = min(_maxConcurrentSessionFiles, candidates.length - 1);
      final workers = List<Future<void>>.generate(workerCount, (_) async {
        while (true) {
          if (_canceledSessions.contains(sessionId)) {
            return;
          }
          final index = nextIndex;
          if (index >= candidates.length) {
            return;
          }
          nextIndex++;
          final outcome = await _sendSingleFileWithRetry(
            target: target,
            filePath: candidates[index],
            port: port,
            senderDeviceName: senderDeviceName,
            senderDeviceId: senderDeviceId,
            senderTlsCertificateSha256: senderTlsCertificateSha256,
            sessionId: sessionId,
            sessionFileCount: candidates.length,
            sessionFileIndex: index,
            sessionTotalBytes: totalBytes,
            pairingCode: pairingCode,
          );
          if (outcome == _SendOutcome.rejected ||
              outcome == _SendOutcome.canceled) {
            cancelTransferSession(sessionId);
            return;
          }
        }
      });
      await Future.wait(workers);
    }
    _canceledSessions.remove(sessionId);
  }

  /// Optional hook the app layer uses to hand the sender the freshest
  /// discovery record for a target (current IP, port and advertised TLS
  /// fingerprint) right before every connection attempt. A long send session
  /// otherwise keeps using the snapshot taken when the user tapped Send, which
  /// goes stale if the receiver's address changes (DHCP renewal, MAC
  /// randomization, switching between Wi-Fi and Ethernet) mid-session.
  /// Returning null keeps the current target.
  DeviceModel? Function(DeviceModel target)? targetResolver;

  /// Snapshot of transfer requests currently awaiting a decision. The request
  /// stream is a broadcast stream without replay, so a listener attached after
  /// a request arrived uses this to catch up instead of never seeing it.
  List<IncomingTransferRequest> get pendingIncomingRequests =>
      List<IncomingTransferRequest>.unmodifiable(_incomingRequests.values);

  Future<({bool accepted, String peerFingerprint})> requestPairing({
    required DeviceModel target,
    required String senderDeviceName,
    required String senderDeviceId,
    required String senderTlsCertificateSha256,
    required String pairingCode,
    int port = defaultPort,
  }) async {
    final normalizedCode = pairingCode.trim();
    if (normalizedCode.length != 6) {
      throw StateError('Pairing code must be 6 digits.');
    }

    final expectedPeerFingerprint = (target.tlsCertificateSha256 ?? '')
        .trim()
        .toLowerCase();
    SecureSocket? socket;
    StreamIterator<String>? lineIterator;
    try {
      final rawSocket = await Socket.connect(
        target.ipAddress,
        port,
        timeout: const Duration(seconds: 12),
      );
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
      socket = await SecureSocket.secure(
        rawSocket,
        host: target.ipAddress,
        onBadCertificate: (certificate) {
          if (expectedPeerFingerprint.isEmpty) {
            return true;
          }
          return _matchesExpectedCertificateFingerprint(
            certificate,
            expectedPeerFingerprint,
          );
        },
      );
      _activePairingSockets[target.deviceId] = socket;

      final peerFingerprint = _fingerprintFromCertificate(
        socket.peerCertificate,
      );
      if (peerFingerprint.isEmpty) {
        throw const HandshakeException(
          'Peer did not provide a TLS certificate fingerprint.',
        );
      }

      if (expectedPeerFingerprint.isNotEmpty &&
          !_constantTimeEquals(peerFingerprint, expectedPeerFingerprint)) {
        throw const HandshakeException('Peer certificate fingerprint mismatch.');
      }

      lineIterator = StreamIterator<String>(
        utf8.decoder.bind(socket).transform(const LineSplitter()),
      );

      final requestId = _uuid.v4();
      final header = <String, dynamic>{
        'kind': 'dropnet_pairing_request',
        'requestId': requestId,
        'fromDeviceName': senderDeviceName,
        'fromDeviceId': senderDeviceId.trim(),
        'fromTlsCertificateSha256':
            senderTlsCertificateSha256.trim().toLowerCase(),
        'pairingCode': normalizedCode,
      };
      await _attachSenderSignature(
        header: header,
        kind: 'dropnet_pairing_request',
        uniqueId: requestId,
        deviceId: senderDeviceId.trim(),
        advertisedFingerprint: senderTlsCertificateSha256.trim().toLowerCase(),
      );
      socket.add(utf8.encode('${jsonEncode(header)}\n'));
      await socket.flush();

      final response = await _readJsonLineFromIterator(
        lineIterator,
        timeout: const Duration(minutes: 2),
      );
      return (
        accepted: response['accepted'] as bool? ?? false,
        peerFingerprint: peerFingerprint,
      );
    } finally {
      _activePairingSockets.remove(target.deviceId);
      await lineIterator?.cancel();
      await socket?.close();
    }
  }

  Future<bool> requestManualConnect({
    required DeviceModel target,
    required String senderDeviceName,
    required String senderDeviceId,
    required String senderTlsCertificateSha256,
    required String senderDevicePlatform,
    required String senderDeviceType,
    required int senderPort,
    int port = defaultPort,
  }) async {
    final expectedPeerFingerprint = (target.tlsCertificateSha256 ?? '')
        .trim()
        .toLowerCase();
    SecureSocket? socket;
    StreamIterator<String>? lineIterator;
    try {
      final rawSocket = await Socket.connect(
        target.ipAddress,
        port,
        timeout: const Duration(seconds: 12),
      );
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
      socket = await SecureSocket.secure(
        rawSocket,
        host: target.ipAddress,
        onBadCertificate: (certificate) {
          if (expectedPeerFingerprint.isEmpty) {
            return true;
          }
          return _matchesExpectedCertificateFingerprint(
            certificate,
            expectedPeerFingerprint,
          );
        },
      );

      lineIterator = StreamIterator<String>(
        utf8.decoder.bind(socket).transform(const LineSplitter()),
      );

      final requestId = _uuid.v4();
      final header = <String, dynamic>{
        'kind': 'dropnet_manual_connect_request',
        'requestId': requestId,
        'fromDeviceName': senderDeviceName,
        'fromDeviceId': senderDeviceId.trim(),
        'fromTlsCertificateSha256':
            senderTlsCertificateSha256.trim().toLowerCase(),
        'fromDevicePlatform': senderDevicePlatform,
        'fromDeviceType': senderDeviceType,
        'fromPort': senderPort,
      };
      await _attachSenderSignature(
        header: header,
        kind: 'dropnet_manual_connect_request',
        uniqueId: requestId,
        deviceId: senderDeviceId.trim(),
        advertisedFingerprint: senderTlsCertificateSha256.trim().toLowerCase(),
      );
      socket.add(utf8.encode('${jsonEncode(header)}\n'));
      await socket.flush();

      final response = await _readJsonLineFromIterator(
        lineIterator,
        timeout: const Duration(minutes: 2),
      );
      return response['accepted'] as bool? ?? false;
    } finally {
      await lineIterator?.cancel();
      await socket?.close();
    }
  }

  Future<void> requestManualDisconnect({
    required DeviceModel target,
    required String senderDeviceName,
    required String senderDeviceId,
    required String senderTlsCertificateSha256,
    int port = defaultPort,
  }) async {
    final expectedPeerFingerprint = (target.tlsCertificateSha256 ?? '')
        .trim()
        .toLowerCase();
    SecureSocket? socket;
    try {
      final rawSocket = await Socket.connect(
        target.ipAddress,
        port,
        timeout: const Duration(seconds: 5),
      );
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
      if (expectedPeerFingerprint.isEmpty) {
        socket = await SecureSocket.secure(
          rawSocket,
          host: target.ipAddress,
          onBadCertificate: (cert) => true,
        );
      } else {
        socket = await SecureSocket.secure(
          rawSocket,
          host: target.ipAddress,
          onBadCertificate: (certificate) => _matchesExpectedCertificateFingerprint(
            certificate,
            expectedPeerFingerprint,
          ),
        );
      }

      final requestId = _uuid.v4();
      final header = <String, dynamic>{
        'kind': 'dropnet_manual_disconnect_request',
        'requestId': requestId,
        'fromDeviceName': senderDeviceName,
        'fromDeviceId': senderDeviceId.trim(),
        'fromTlsCertificateSha256': senderTlsCertificateSha256.trim().toLowerCase(),
      };
      await _attachSenderSignature(
        header: header,
        kind: 'dropnet_manual_disconnect_request',
        uniqueId: requestId,
        deviceId: senderDeviceId.trim(),
        advertisedFingerprint: senderTlsCertificateSha256.trim().toLowerCase(),
      );
      socket.add(utf8.encode('${jsonEncode(header)}\n'));
      await socket.flush();
    } catch (_) {
      // Ignored since we are disconnecting anyway
    } finally {
      await socket?.close();
    }
  }

  Future<bool> requestUnpair({
    required DeviceModel target,
    required String senderDeviceName,
    required String senderDeviceId,
    required String senderTlsCertificateSha256,
    int port = defaultPort,
  }) async {
    final expectedPeerFingerprint = (target.tlsCertificateSha256 ?? '')
        .trim()
        .toLowerCase();
    if (expectedPeerFingerprint.isEmpty) {
      throw const HandshakeException(
        'Target does not advertise a TLS certificate fingerprint.',
      );
    }

    SecureSocket? socket;
    StreamIterator<String>? lineIterator;
    try {
      final rawSocket = await Socket.connect(
        target.ipAddress,
        port,
        timeout: const Duration(seconds: 12),
      );
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
      socket = await SecureSocket.secure(
        rawSocket,
        host: target.ipAddress,
        onBadCertificate: (certificate) {
          return _matchesExpectedCertificateFingerprint(
            certificate,
            expectedPeerFingerprint,
          );
        },
      );

      if (!_matchesExpectedCertificateFingerprint(
        socket.peerCertificate,
        expectedPeerFingerprint,
      )) {
        throw const HandshakeException(
          'Peer certificate fingerprint mismatch.',
        );
      }

      lineIterator = StreamIterator<String>(
        utf8.decoder.bind(socket).transform(const LineSplitter()),
      );

      final requestId = _uuid.v4();
      final header = <String, dynamic>{
        'kind': 'dropnet_unpair_request',
        'requestId': requestId,
        'fromDeviceName': senderDeviceName,
        'fromDeviceId': senderDeviceId.trim(),
        'fromTlsCertificateSha256':
            senderTlsCertificateSha256.trim().toLowerCase(),
      };
      await _attachSenderSignature(
        header: header,
        kind: 'dropnet_unpair_request',
        uniqueId: requestId,
        deviceId: senderDeviceId.trim(),
        advertisedFingerprint: senderTlsCertificateSha256.trim().toLowerCase(),
      );
      socket.add(utf8.encode('${jsonEncode(header)}\n'));
      await socket.flush();

      final response = await _readJsonLineFromIterator(
        lineIterator,
        timeout: const Duration(seconds: 30),
      );
      return response['accepted'] as bool? ?? false;
    } finally {
      await lineIterator?.cancel();
      await socket?.close();
    }
  }

  Future<_SendOutcome> _sendSingleFileWithRetry({
    required DeviceModel target,
    required String filePath,
    required int port,
    required String senderDeviceName,
    required String senderDeviceId,
    required String senderTlsCertificateSha256,
    required String sessionId,
    required int sessionFileCount,
    required int sessionFileIndex,
    required int sessionTotalBytes,
    String? pairingCode,
  }) async {
    const maxAttempts = 3;
    var currentTarget = target;
    var currentPort = port;
    var useLegacyProtocol = false;
    for (var attempt = 1; attempt <= maxAttempts;) {
      if (_canceledSessions.contains(sessionId)) {
        return _SendOutcome.canceled;
      }
      // Always connect using the freshest discovery data for this device.
      final resolved = _resolveTarget(currentTarget);
      if (resolved != null) {
        currentTarget = resolved;
        currentPort = resolved.port ?? currentPort;
      }
      final outcome = await _sendSingleFile(
        target: currentTarget,
        filePath: filePath,
        port: currentPort,
        senderDeviceName: senderDeviceName,
        senderDeviceId: senderDeviceId,
        senderTlsCertificateSha256: senderTlsCertificateSha256,
        sessionId: sessionId,
        sessionFileCount: sessionFileCount,
        sessionFileIndex: sessionFileIndex,
        sessionTotalBytes: sessionTotalBytes,
        attempt: attempt,
        maxAttempts: maxAttempts,
        pairingCode: pairingCode,
        useLegacyProtocol: useLegacyProtocol,
      );
      if (outcome == _SendOutcome.retryLegacy &&
          !useLegacyProtocol &&
          !_canceledSessions.contains(sessionId)) {
        useLegacyProtocol = true;
        continue;
      }
      if (outcome != _SendOutcome.retry ||
          _canceledSessions.contains(sessionId)) {
        return outcome == _SendOutcome.retry
            ? _SendOutcome.canceled
            : outcome;
      }
      attempt++;
      await Future<void>.delayed(Duration(milliseconds: 500 * (attempt - 1)));
      if (_canceledSessions.contains(sessionId)) {
        return _SendOutcome.canceled;
      }
    }
    return _SendOutcome.finished;
  }

  DeviceModel? _resolveTarget(DeviceModel target) {
    final resolver = targetResolver;
    if (resolver == null) {
      return null;
    }
    try {
      return resolver(target);
    } catch (_) {
      return null;
    }
  }

  Future<_SendOutcome> _sendSingleFile({
    required DeviceModel target,
    required String filePath,
    required int port,
    required String senderDeviceName,
    required String senderDeviceId,
    required String senderTlsCertificateSha256,
    required String sessionId,
    required int sessionFileCount,
    required int sessionFileIndex,
    required int sessionTotalBytes,
    required int attempt,
    required int maxAttempts,
    String? pairingCode,
    bool useLegacyProtocol = false,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      return _SendOutcome.finished;
    }

    // Set when the TLS handshake reached the certificate check and the
    // presented certificate was not the one discovery advertised. Lets the
    // error handler tell "wrong/changed identity" apart from an ordinary
    // network drop that merely happened during the handshake.
    var certificateMismatch = false;
    final transferId = _uuid.v4();
    final totalSize = await file.length();
    final startedAt = DateTime.now();
    _active[transferId] = TransferModel(
      id: transferId,
      fileName: p.basename(filePath),
      size: totalSize,
      progress: 0,
      speed: 0,
      status: TransferStatus.connecting,
      deviceName: target.deviceName,
      startedAt: startedAt,
      direction: TransferDirection.sent,
      localPath: filePath,
      sessionId: sessionId,
      sessionFileCount: sessionFileCount,
      sessionFileIndex: sessionFileIndex,
      sessionTotalBytes: sessionTotalBytes,
    );
    _emitActive();

    SecureSocket? socket;
    RandomAccessFile? reader;
    StreamIterator<String>? lineIterator;
    var canceledByRecipientSignal = false;
    try {
      if (_isTransferCanceled(transferId, sessionId)) {
        _canceled.remove(transferId);
        _updateTransfer(
          transferId,
          (t) => t.copyWith(
            status: TransferStatus.canceled,
            errorMessage: 'Canceled by sender.',
          ),
        );
        _archiveTransfer(transferId);
        return _SendOutcome.canceled;
      }
      final expectedPeerFingerprint = (target.tlsCertificateSha256 ?? '')
          .trim()
          .toLowerCase();
      if (expectedPeerFingerprint.isEmpty) {
        throw const HandshakeException(
          'Target does not advertise a TLS certificate fingerprint.',
        );
      }

      final rawSocket = await Socket.connect(
        target.ipAddress,
        port,
        timeout: const Duration(seconds: 12),
      );
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
      socket = await SecureSocket.secure(
        rawSocket,
        host: target.ipAddress,
        onBadCertificate: (certificate) {
          final matches = _matchesExpectedCertificateFingerprint(
            certificate,
            expectedPeerFingerprint,
          );
          if (!matches) {
            certificateMismatch = true;
          }
          return matches;
        },
      );
      _activeSendSockets[transferId] = socket;
      if (_isTransferCanceled(transferId, sessionId)) {
        _canceled.remove(transferId);
        _updateTransfer(
          transferId,
          (t) => t.copyWith(
            status: TransferStatus.canceled,
            errorMessage: 'Canceled by sender.',
          ),
        );
        _archiveTransfer(transferId);
        return _SendOutcome.canceled;
      }

      if (!_matchesExpectedCertificateFingerprint(
        socket.peerCertificate,
        expectedPeerFingerprint,
      )) {
        certificateMismatch = true;
        throw const HandshakeException(
          'Peer certificate fingerprint mismatch.',
        );
      }

      reader = await file.open();
      lineIterator = StreamIterator<String>(
        utf8.decoder.bind(socket).transform(const LineSplitter()),
      );

      final sessionKey = _aes.generateSessionKey();
      final normalizedSenderDeviceId = senderDeviceId.trim();
      final normalizedSenderFingerprint = senderTlsCertificateSha256
          .trim()
          .toLowerCase();
      final targetProtocolVersion = useLegacyProtocol ? 2 : maxProtocolVersion;
      final ephemeral = useLegacyProtocol ? null : _aes.generateEphemeralKeyPair();
      final legacyWrapped = useLegacyProtocol ? _aes.wrapSessionKey(sessionKey) : null;
      final header = <String, dynamic>{
        'kind': 'dropnet_transfer',
        'transferId': transferId,
        'fileName': p.basename(file.path),
        'size': totalSize,
        'fromDeviceName': senderDeviceName,
        'fromDeviceId': normalizedSenderDeviceId,
        'fromTlsCertificateSha256': normalizedSenderFingerprint,
        'sessionId': sessionId,
        'sessionFileCount': sessionFileCount,
        'sessionFileIndex': sessionFileIndex,
        'sessionTotalBytes': sessionTotalBytes,
        'wrappedKey': legacyWrapped?['wrappedKey'] ?? '',
        'wrappedIv': legacyWrapped?['wrappedIv'] ?? '',
        if (ephemeral != null) 'senderEphemeralPub': ephemeral.publicKeyBase64,
        if (!useLegacyProtocol && targetProtocolVersion >= 4) 'tlsNative': true,
        'protocolVersion': targetProtocolVersion,
      };
      if (pairingCode != null) {
        header['pairingCode'] = pairingCode;
      }
      await _attachSenderSignature(
        header: header,
        kind: 'dropnet_transfer',
        uniqueId: transferId,
        deviceId: normalizedSenderDeviceId,
        advertisedFingerprint: normalizedSenderFingerprint,
      );
      socket.add(utf8.encode('${jsonEncode(header)}\n'));

      Map<String, dynamic> response;
      try {
        response = await _readJsonLineFromIterator(
          lineIterator,
          timeout: _senderAcceptResponseTimeout,
        );
      } on SocketException catch (_) {
        if (_isTransferCanceled(transferId, sessionId)) {
          return _abortCanceledSend(transferId, byRecipient: false);
        }
        if (!useLegacyProtocol) {
          _discardRetryTransfer(transferId);
          return _SendOutcome.retryLegacy;
        }
        rethrow;
      }
      final accepted = response['accepted'] as bool? ?? false;
      if (!accepted) {
        if (_isTransferCanceled(transferId, sessionId)) {
          return _abortCanceledSend(transferId, byRecipient: false);
        }
        if (!useLegacyProtocol && response['unsupportedProtocol'] == true) {
          _discardRetryTransfer(transferId);
          return _SendOutcome.retryLegacy;
        }
        _canceled.remove(transferId);
        _updateTransfer(
          transferId,
          (t) => t.copyWith(
            status: TransferStatus.canceled,
            errorMessage: 'Rejected by receiver.',
          ),
        );
        _archiveTransfer(transferId);
        return _SendOutcome.rejected;
      }
      final peerProtocolVersion =
          (response['protocolVersion'] as num?)?.toInt() ??
          (useLegacyProtocol ? 2 : 3);
      final useTlsNativeV4 =
          !useLegacyProtocol &&
          targetProtocolVersion >= 4 &&
          peerProtocolVersion >= 4 &&
          response['tlsNative'] == true;

      if (!useLegacyProtocol && !useTlsNativeV4) {
        final receiverEphPub = response['receiverEphemeralPub'];
        if (receiverEphPub is! String || receiverEphPub.trim().isEmpty) {
          _discardRetryTransfer(transferId);
          return _SendOutcome.retryLegacy;
        }
        final wrappingKey = _aes.deriveWrappingKey(
          ownPrivateKey: ephemeral!.privateKey,
          peerPublicKeyBase64: receiverEphPub,
          saltContext: '$transferId|$normalizedSenderDeviceId',
        );
        final wrapped = _aes.wrapSessionKeyWithKey(sessionKey, wrappingKey);
        socket.add(
          utf8.encode(
            '${jsonEncode({
              'kind': 'dropnet_key_exchange',
              'wrappedKey': wrapped['wrappedKey'],
              'wrappedIv': wrapped['wrappedIv'],
            })}\n',
          ),
        );
      }

      // Receiver -> sender messages keep arriving on this same line stream
      // for the rest of the connection: periodic {"kind":"progress_ack",...}
      // lines (consumed here to drive receiver-synchronized progress and
      // sliding-window backpressure) and finally {"ok":...}.
      final receiverResponse = Completer<Map<String, dynamic>>();
      var usingReceiverProgress = false;
      var lastConfirmedWritten = 0;
      Completer<void>? ackWindowWaiter;
      final ackRateTracker = _TransferRateTracker();
      final ackThrottle = _ProgressThrottle();
      unawaited(() async {
        try {
          while (await lineIterator!.moveNext()) {
            final line = lineIterator!.current;
            Map<String, dynamic> map;
            try {
              map = jsonDecode(line) as Map<String, dynamic>;
            } catch (_) {
              continue;
            }
            if (map['kind'] == 'progress_ack') {
              final written = (map['written'] as num?)?.toInt() ?? 0;
              usingReceiverProgress = true;
              if (written > lastConfirmedWritten) {
                lastConfirmedWritten = written;
              }
              if (ackWindowWaiter != null && !ackWindowWaiter!.isCompleted) {
                ackWindowWaiter!.complete();
              }
              if (ackThrottle.due()) {
                final metrics = ackRateTracker.sampleCumulative(
                  totalTransferredBytes: lastConfirmedWritten,
                  totalSize: totalSize,
                );
                // Cap progress below 1.0 until receiver's final {"ok": true}
                // confirms disk flush & SHA-256 verification succeeded.
                final syncedProgress = totalSize == 0
                    ? 0.99
                    : (lastConfirmedWritten / totalSize).clamp(0.0, 0.99);
                _updateTransfer(
                  transferId,
                  (t) => t.copyWith(
                    progress: syncedProgress,
                    speed: metrics.speed,
                    eta: metrics.eta,
                  ),
                );
              }
              continue;
            }
            if (map['error'] == 'cancelled_by_recipient' ||
                (map['error']?.toString().contains('cancelled_by_recipient') ??
                    false)) {
              canceledByRecipientSignal = true;
            }
            if (!receiverResponse.isCompleted) {
              receiverResponse.complete(map);
            }
            if (ackWindowWaiter != null && !ackWindowWaiter!.isCompleted) {
              ackWindowWaiter!.complete();
            }
            return;
          }
          if (!receiverResponse.isCompleted) {
            receiverResponse.complete({'ok': false, 'error': 'Connection closed by peer.'});
          }
          if (ackWindowWaiter != null && !ackWindowWaiter!.isCompleted) {
            ackWindowWaiter!.complete();
          }
        } catch (e) {
          if (!receiverResponse.isCompleted) {
            receiverResponse.complete({'ok': false, 'error': e.toString()});
          }
          if (ackWindowWaiter != null && !ackWindowWaiter!.isCompleted) {
            ackWindowWaiter!.complete();
          }
        }
      }());

      int sentBytes = 0;
      final localRateTracker = _TransferRateTracker();
      final sendThrottle = _ProgressThrottle();
      final hashSink = _IncrementalDigestSink();
      final hashInput = sha256.startChunkedConversion(hashSink);

      final actualTransferStart = DateTime.now();
      _updateTransfer(
        transferId,
        (t) => t.copyWith(
          status: TransferStatus.transferring,
          startedAt: actualTransferStart,
          transferStartedAt: actualTransferStart,
        ),
      );

      final openReader = reader;
      var remainingToRead = totalSize;

      Future<void> enforceSendWindow() async {
        while ((sentBytes - lastConfirmedWritten) >= _maxUnackedInFlightBytes &&
            !_isTransferCanceled(transferId, sessionId) &&
            !receiverResponse.isCompleted) {
          final waiter = Completer<void>();
          ackWindowWaiter = waiter;
          await waiter.future.timeout(
            const Duration(milliseconds: 500),
            onTimeout: () {},
          );
          if (identical(ackWindowWaiter, waiter)) {
            ackWindowWaiter = null;
          }
        }
      }

      if (useTlsNativeV4) {
        // High-speed TLS 1.3 native stream: 1-chunk read-ahead pipelined with
        // single streaming SHA-256, zero pure-Dart AES-CBC overhead, and
        // zero per-chunk frame body allocations.
        Future<Uint8List>? pendingRead = totalSize > 0
            ? openReader.read(min(totalSize, _chunkSize))
            : null;
        while (pendingRead != null &&
            !_isTransferCanceled(transferId, sessionId)) {
          if (receiverResponse.isCompleted) {
            final res = await receiverResponse.future;
            final err = res['error']?.toString() ?? 'cancelled_by_recipient';
            if (canceledByRecipientSignal ||
                err.contains('cancelled_by_recipient')) {
              return _abortCanceledSend(transferId, byRecipient: true);
            }
            throw SocketException(err);
          }

          final plain = await pendingRead;
          if (plain.isEmpty) {
            throw const FileSystemException(
              'Unexpected EOF while reading source file during transfer.',
            );
          }
          remainingToRead -= plain.length;
          pendingRead =
              (remainingToRead > 0 && !_isTransferCanceled(transferId, sessionId))
                  ? openReader.read(min(remainingToRead, _chunkSize))
                  : null;

          hashInput.add(plain);
          socket.add(_buildFrameHeader(_frameTagRawChunk, plain.length));
          socket.add(plain);
          sentBytes += plain.length;

          if (!usingReceiverProgress && sendThrottle.due()) {
            final metrics = localRateTracker.sampleCumulative(
              totalTransferredBytes: sentBytes,
              totalSize: totalSize,
            );
            _updateTransfer(
              transferId,
              (t) => t.copyWith(
                // Hold reported progress conservative until first receiver ack.
                progress: min(0.05, totalSize == 0 ? 0.05 : sentBytes / totalSize),
                speed: metrics.speed,
                eta: metrics.eta,
              ),
            );
          }

          await enforceSendWindow();

          if (_speedLimitBytesPerSec > 0) {
            final waitMs = (plain.length / _speedLimitBytesPerSec * 1000).round();
            if (waitMs > 1) {
              await Future<void>.delayed(Duration(milliseconds: waitMs));
            }
          }
        }
      } else {
        // Legacy v1/v2/v3 compatibility path (ECDH/legacy AES-CBC chunks).
        Future<Uint8List>? pendingRead = totalSize > 0
            ? openReader.read(min(totalSize, _chunkSize))
            : null;

        Future<({int plainLen, Future<Uint8List> crypto})?> readAndStartNextCrypto() async {
          final readFut = pendingRead;
          if (readFut == null) return null;
          final plain = await readFut;
          if (plain.isEmpty) {
            throw const FileSystemException(
              'Unexpected EOF while reading source file during transfer.',
            );
          }
          hashInput.add(plain);
          remainingToRead -= plain.length;
          pendingRead = remainingToRead > 0
              ? openReader.read(min(remainingToRead, _chunkSize))
              : null;
          final iv = _aes.generateIvBytes();
          final cryptoFut = CryptoIsolatePool.instance.encryptCbcWithHash(
            plain: plain,
            key: sessionKey,
            iv: iv,
          );
          return (plainLen: plain.length, crypto: cryptoFut);
        }

        var inFlightCrypto =
            (totalSize > 0 && !_isTransferCanceled(transferId, sessionId))
            ? await readAndStartNextCrypto()
            : null;

        while (inFlightCrypto != null &&
            !_isTransferCanceled(transferId, sessionId)) {
          if (receiverResponse.isCompleted) {
            final res = await receiverResponse.future;
            final err = res['error']?.toString() ?? 'cancelled_by_recipient';
            if (canceledByRecipientSignal ||
                err.contains('cancelled_by_recipient')) {
              return _abortCanceledSend(transferId, byRecipient: true);
            }
            throw SocketException(err);
          }

          final current = inFlightCrypto;
          final next =
              (pendingRead != null && !_isTransferCanceled(transferId, sessionId))
              ? await readAndStartNextCrypto()
              : null;

          final chunkBody = await current.crypto;
          socket.add(_buildFrame(_frameTagChunk, chunkBody));
          inFlightCrypto = next;

          sentBytes += current.plainLen;

          if (!usingReceiverProgress && sendThrottle.due()) {
            final metrics = localRateTracker.sampleCumulative(
              totalTransferredBytes: sentBytes,
              totalSize: totalSize,
            );
            _updateTransfer(
              transferId,
              (t) => t.copyWith(
                progress: (totalSize == 0 ? 0.95 : sentBytes / totalSize).clamp(0.0, 0.95),
                speed: metrics.speed,
                eta: metrics.eta,
              ),
            );
          }

          if (peerProtocolVersion >= 2) {
            await enforceSendWindow();
          }

          if (_speedLimitBytesPerSec > 0) {
            final waitMs = (current.plainLen / _speedLimitBytesPerSec * 1000).round();
            if (waitMs > 1) {
              await Future<void>.delayed(Duration(milliseconds: waitMs));
            }
          }
        }
      }

      hashInput.close();
      if (_isTransferCanceled(transferId, sessionId)) {
        return _abortCanceledSend(transferId, byRecipient: false);
      }
      final checksum = hashSink.digest.toString();
      final trailerBody = Uint8List.fromList(
        utf8.encode(jsonEncode({'sha256': checksum})),
      );
      socket.add(_buildFrame(_frameTagTrailer, trailerBody));

      await socket.flush();

      if (_isTransferCanceled(transferId, sessionId)) {
        return _abortCanceledSend(transferId, byRecipient: false);
      } else {
        final completion = await receiverResponse.future.timeout(
          const Duration(seconds: 30),
          onTimeout: () => {'ok': false, 'error': 'Timeout waiting for receiver confirmation.'},
        );
        final ok = completion['ok'] == true;
        if (!ok) {
          final reason = (completion['error']?.toString().trim() ?? 'Receiver reported transfer failure.');
          final isBySender = _isTransferCanceled(transferId, sessionId);
          final isByRecipient =
              canceledByRecipientSignal ||
              reason.contains('cancelled_by_recipient') ||
              completion['error'] == 'cancelled_by_recipient';
          if (isBySender || isByRecipient) {
            return _abortCanceledSend(
              transferId,
              byRecipient: isByRecipient && !isBySender,
            );
          }
          final willRetry = maxAttempts > attempt;
          if (willRetry) {
            _discardRetryTransfer(transferId);
            return _SendOutcome.retry;
          }
          _updateTransfer(
            transferId,
            (t) => t.copyWith(
              status: TransferStatus.failed,
              errorMessage: reason,
            ),
          );
          _archiveTransfer(transferId);
          return _SendOutcome.finished;
        }
        _updateTransfer(
          transferId,
          (t) => t.copyWith(
            progress: 1,
            status: TransferStatus.completed,
            sha256: checksum,
            verified: true,
            errorMessage: null,
          ),
        );
      }
      _archiveTransfer(transferId);
      return _SendOutcome.finished;
    } catch (error) {
      final isBySender = _isTransferCanceled(transferId, sessionId);
      final isByRecipient =
          canceledByRecipientSignal ||
          error.toString().contains('cancelled_by_recipient');
      if (isBySender || isByRecipient) {
        return _abortCanceledSend(
          transferId,
          byRecipient: isByRecipient && !isBySender,
        );
      }

      // A certificate mismatch is only worth retrying if discovery now has
      // different data for this device (it re-announced with a new address
      // or identity). Retrying with the same stale data would fail the same
      // way, so in that case surface the real cause instead.
      var identityRefreshed = false;
      if (certificateMismatch) {
        final fresh = _resolveTarget(target);
        if (fresh != null) {
          final freshFingerprint = (fresh.tlsCertificateSha256 ?? '')
              .trim()
              .toLowerCase();
          final staleFingerprint = (target.tlsCertificateSha256 ?? '')
              .trim()
              .toLowerCase();
          identityRefreshed =
              freshFingerprint.isNotEmpty &&
              (freshFingerprint != staleFingerprint ||
                  fresh.ipAddress != target.ipAddress);
        }
      }

      // TLS errors that are NOT a certificate mismatch are transport
      // failures that happened to occur during the handshake (Wi-Fi power
      // save, a router dropping an idle flow, the peer app being briefly
      // suspended). They are as transient as any other socket error.
      final transientTlsFailure =
          !certificateMismatch && error is TlsException;
      final retryable =
          error is SocketException ||
          error is TimeoutException ||
          transientTlsFailure ||
          identityRefreshed ||
          (error is FileSystemException &&
              error.message.contains('Unexpected EOF'));
      final willRetry = retryable && maxAttempts > attempt;
      if (willRetry) {
        _discardRetryTransfer(transferId);
        return _SendOutcome.retry;
      }

      final reason = certificateMismatch
          ? 'Security check failed: the device at ${target.ipAddress} did not '
                'present the identity DropNet discovered for '
                '${target.deviceName}. Wait for the device list to refresh and '
                'try again.'
          : transientTlsFailure
          ? 'The secure connection was interrupted by the network.'
          : _humanizeTransferError(error);
      _updateTransfer(
        transferId,
        (t) => t.copyWith(
          status: TransferStatus.failed,
          errorMessage: reason,
        ),
      );
      _archiveTransfer(transferId);
      return _SendOutcome.finished;
    } finally {
      _activeSendSockets.remove(transferId);
      await lineIterator?.cancel();
      await reader?.close();
      await socket?.close();
    }
  }

  _SendOutcome _abortCanceledSend(
    String transferId, {
    required bool byRecipient,
  }) {
    _canceled.remove(transferId);
    _updateTransfer(
      transferId,
      (t) => t.copyWith(
        status: TransferStatus.canceled,
        errorMessage: byRecipient ? 'Cancelled by recipient.' : 'Canceled by sender.',
      ),
    );
    _archiveTransfer(transferId);
    return _SendOutcome.canceled;
  }

  void cancelTransfer(String transferId) {
    _canceled.add(transferId);
    final socket = _activeSendSockets.remove(transferId);
    if (socket != null) {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  void cancelTransferSession(String sessionId) {
    _canceledSessions.add(sessionId);
    final activeIds = _active.values
        .where((t) => t.sessionId == sessionId && t.direction == TransferDirection.sent)
        .map((t) => t.id)
        .toList(growable: false);
    for (final id in activeIds) {
      cancelTransfer(id);
    }
  }

  Future<void> cancelTransferByReceiver(String transferId) async {
    _canceledByReceiver.add(transferId);
    final decisionKey = _activeReceiverSessionKeys.remove(transferId);
    if (decisionKey != null && decisionKey.isNotEmpty) {
      _rememberSessionDecision(decisionKey, false);
    }
    final socket = _activeReceiverSockets.remove(transferId);
    if (socket != null) {
      try {
        socket.add(utf8.encode('${jsonEncode({'ok': false, 'error': 'cancelled_by_recipient'})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {
        try {
          socket.destroy();
        } catch (_) {}
      }
    }
  }

  void _handleIncomingSocket(Socket socket) {
    bool headerParsed = false;
    bool awaitingKeyExchange = false;
    Uint8List? pendingWrappingKey;
    String? pendingTransferId;
    String? pendingFileName;
    int pendingSize = 0;
    String? pendingFromDeviceName;
    String? pendingSessionId;
    int? pendingSessionFileCount;
    int? pendingSessionFileIndex;
    int? pendingSessionTotalBytes;
    String? pendingChecksum;
    String? requestId;
    _IncomingTransfer? transfer;
    bool transferFinalized = false;
    final rxBuffer = _ByteStreamBuffer();
    // Defaults to legacy v1 (no `protocolVersion` field) for interop with a
    // sender that hasn't updated yet; set from the header once parsed.
    int protocolVersion = 1;
    final ackThrottle = _ProgressThrottle();
    final uiThrottle = _ProgressThrottle();
    var lastAckedBytes = 0;
    late final StreamSubscription<List<int>> subscription;

    void emitReceiverProgress({bool forceAck = false}) {
      if (transfer == null ||
          transferFinalized ||
          _canceledByReceiver.contains(transfer!.id)) {
        return;
      }
      final written = transfer!.writtenBytes;
      final shouldUiUpdate = forceAck || uiThrottle.due();
      if (shouldUiUpdate) {
        _updateTransfer(
          transfer!.id,
          (t) => t.copyWith(
            progress: t.size == 0
                ? 1
                : (written / t.size).clamp(0.0, 0.99),
            speed: transfer!.speedBytesPerSec,
            eta: transfer!.eta,
          ),
        );
      }
      final delta = written - lastAckedBytes;
      final shouldSendAck =
          forceAck ||
          (delta > 0 &&
              (lastAckedBytes == 0 ||
                  delta >= _ackBytesThreshold ||
                  ackThrottle.due()));
      if (shouldSendAck && delta > 0) {
        lastAckedBytes = written;
        try {
          socket.add(
            utf8.encode(
              '${jsonEncode({'kind': 'progress_ack', 'transferId': transfer!.id, 'written': written})}\n',
            ),
          );
        } catch (_) {}
      }
    }

    Future<void> abortInvalidFrame(String message) async {
      try {
        await transfer!.close();
        if (await transfer!.file.exists()) {
          await transfer!.file.delete();
        }
      } catch (_) {}
      _updateTransfer(
        transfer!.id,
        (t) => t.copyWith(
          status: TransferStatus.failed,
          errorMessage: message,
        ),
      );
      transferFinalized = true;
      _archiveTransfer(transfer!.id);
      await socket.close();
    }

    Future<void> abortCorruptChunk() async {
      try {
        await transfer!.close();
        if (await transfer!.file.exists()) {
          await transfer!.file.delete();
        }
      } catch (_) {}
      _updateTransfer(
        transfer!.id,
        (t) => t.copyWith(
          status: TransferStatus.failed,
          errorMessage: 'Corrupted chunk detected during transfer.',
        ),
      );
      socket.add(
        utf8.encode(
          '${jsonEncode({'ok': false, 'error': 'Corrupted chunk detected by receiver.'})}\n',
        ),
      );
      await socket.flush();
      transferFinalized = true;
      _archiveTransfer(transfer!.id);
      await socket.close();
    }

    Future<void> finalizeTransfer() async {
      await transfer!.flushWrites();
      if (transfer!.writeError != null) {
        await abortInvalidFrame('Failed writing file to storage.');
        return;
      }
      await transfer!.close();
      final verified = await transfer!.verifySha();
      if (!verified) {
        try {
          if (await transfer!.file.exists()) {
            await transfer!.file.delete();
          }
        } catch (_) {}
        _updateTransfer(
          transfer!.id,
          (t) => t.copyWith(
            progress: 1,
            status: TransferStatus.failed,
            verified: false,
            sha256: transfer!.actualSha,
            errorMessage:
                'Checksum mismatch. File was deleted to prevent corrupted data.',
          ),
        );
        socket.add(
          utf8.encode(
            '${jsonEncode({'ok': false, 'error': 'Checksum mismatch. Receiver rejected corrupted file.'})}\n',
          ),
        );
        await socket.flush();
      } else {
        _updateTransfer(
          transfer!.id,
          (t) => t.copyWith(
            progress: 1,
            status: TransferStatus.completed,
            verified: true,
            sha256: transfer!.actualSha,
            errorMessage: null,
          ),
        );
        socket.add(utf8.encode('${jsonEncode({'ok': true})}\n'));
        await socket.flush();
      }
      transferFinalized = true;
      _archiveTransfer(transfer!.id);
      await socket.close();
    }

    subscription = socket.listen(
      (data) async {
        subscription.pause();
        try {
          rxBuffer.append(data);

          while (rxBuffer.isNotEmpty) {
            if (!headerParsed) {
              final nl = rxBuffer.indexOfByte(10);
              if (nl < 0) {
                if (rxBuffer.length > _maxIncomingHeaderBytes) {
                  await socket.close();
                  return;
                }
                break;
              }
              if (nl > _maxIncomingHeaderBytes) {
                await socket.close();
                return;
              }
              final headerBytes = rxBuffer.consumeBytes(nl);
              rxBuffer.consumeBytes(1); // drop '\n'
              final headerLine = utf8.decode(headerBytes, allowMalformed: true);

              Map<String, dynamic> header;
              try {
                final decoded = jsonDecode(headerLine);
                if (decoded is! Map) {
                  await socket.close();
                  return;
                }
                header = decoded.cast<String, dynamic>();
              } catch (_) {
                await socket.close();
                return;
              }
              final kind = (header['kind']?.toString() ?? '').trim();
              if (kind == 'dropnet_info_request') {
                transferFinalized = true;
                final response = {
                  'ok': true,
                  'name': _localDeviceName,
                  'id': _localDeviceId,
                  'platform': _localDevicePlatform,
                  'type': _customDeviceIconName,
                  'manufacturer': _localDeviceManufacturer,
                  'tls': _localTlsCertificateSha256,
                  'protocolVersion': _protocolVersion,
                };
                try {
                  socket.add(utf8.encode('${jsonEncode(response)}\n'));
                  await socket.flush();
                } catch (_) {}
                try {
                  await socket.close();
                } catch (_) {}
                return;
              }
              if (kind == 'dropnet_pairing_request') {
                transferFinalized = true;
                await _handleIncomingPairingRequest(
                  socket: socket,
                  header: header,
                  subscription: subscription,
                );
                return;
              }
              if (kind == 'dropnet_unpair_request') {
                transferFinalized = true;
                await _handleIncomingUnpairRequest(socket: socket, header: header);
                return;
              }
              if (kind == 'dropnet_manual_disconnect_request') {
                transferFinalized = true;
                await _handleIncomingManualDisconnectRequest(socket: socket, header: header);
                return;
              }
              if (kind == 'dropnet_manual_connect_request') {
                transferFinalized = true;
                await _handleIncomingManualConnectRequest(
                  socket: socket,
                  header: header,
                  subscription: subscription,
                );
                return;
              }
              if (kind != 'dropnet_transfer') {
                await socket.close();
                return;
              }
              final fileName = FileUtils.sanitizeFileName(
                header['fileName'] as String? ?? 'incoming.bin',
              );
              final rawSize = header['size'];
              final size = rawSize is num ? rawSize.toInt() : -1;
              final wrappedKeyRaw = header['wrappedKey'];
              final wrappedIvRaw = header['wrappedIv'];
              final senderEphPubRaw = header['senderEphemeralPub'];
              protocolVersion = (header['protocolVersion'] as num?)?.toInt() ?? 1;
              if (size < 0 ||
                  wrappedKeyRaw is! String ||
                  wrappedIvRaw is! String) {
                await socket.close();
                return;
              }
              final senderEphPub = senderEphPubRaw is String
                  ? senderEphPubRaw.trim()
                  : '';
              final useEcdh =
                  protocolVersion >= 3 && senderEphPub.isNotEmpty;
              // v1 carries the checksum in the header; v2+ sends it in a
              // trailer frame after the last chunk (set on transfer below).
              final checksum =
                  protocolVersion >= 2 ? null : header['checksum'] as String?;
              final fromDeviceName =
                  header['fromDeviceName'] as String? ??
                  socket.remoteAddress.address;
              final fromDeviceId =
                  (header['fromDeviceId']?.toString() ?? '').trim();
              final advertisedSenderFingerprint =
                  (header['fromTlsCertificateSha256']?.toString() ?? '')
                      .trim()
                      .toLowerCase();
              final peerCertificateFingerprint =
                  socket is SecureSocket
                      ? _fingerprintFromCertificate(socket.peerCertificate)
                      : '';
              if (advertisedSenderFingerprint.isNotEmpty &&
                  peerCertificateFingerprint.isNotEmpty &&
                  !_constantTimeEquals(
                    advertisedSenderFingerprint,
                    peerCertificateFingerprint,
                  )) {
                socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
                await socket.flush();
                await socket.close();
                return;
              }
              final effectiveSenderFingerprint =
                  advertisedSenderFingerprint.isNotEmpty
                      ? advertisedSenderFingerprint
                      : peerCertificateFingerprint;
              final transferId = header['transferId'] as String? ?? _uuid.v4();
              requestId = transferId;
              if (!_verifyOptionalSenderSignature(
                header: header,
                kind: 'dropnet_transfer',
                uniqueId: transferId,
                deviceId: fromDeviceId,
                effectiveFingerprint: effectiveSenderFingerprint,
              )) {
                socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
                await socket.flush();
                await socket.close();
                return;
              }
              final sessionId = (header['sessionId']?.toString() ?? '').trim();
              final sessionFileCount =
                  (header['sessionFileCount'] as num?)?.toInt();
              final sessionFileIndex =
                  (header['sessionFileIndex'] as num?)?.toInt();
              final sessionTotalBytes =
                  (header['sessionTotalBytes'] as num?)?.toInt();
              final pairingCode = header['pairingCode'] as String?;
              Uint8List? legacySessionKey;
              if (!useEcdh) {
                if (wrappedKeyRaw.isEmpty || wrappedIvRaw.isEmpty) {
                  socket.add(
                    utf8.encode('${jsonEncode({'accepted': false})}\n'),
                  );
                  await socket.flush();
                  await socket.close();
                  return;
                }
                try {
                  legacySessionKey = _aes.unwrapSessionKey(
                    wrappedKey: wrappedKeyRaw,
                    wrappedIv: wrappedIvRaw,
                  );
                } catch (_) {
                  await socket.close();
                  return;
                }
              }

              final decisionKey = _sessionDecisionKey(
                fromAddress: socket.remoteAddress.address,
                fromDeviceName: fromDeviceName,
                fromDeviceId: fromDeviceId,
                sessionId: sessionId,
              );

              bool accepted;
              // Only a decision the user (or an auto-accept policy) actually
              // made is remembered for the rest of the session. A request
              // that simply expired — the app was in the background, the
              // dialog never got a chance to show — must not silently
              // auto-reject every later file of the same session.
              var decidedExplicitly = true;
              final remembered = _readSessionDecision(decisionKey);
              if (remembered != null) {
                accepted = remembered;
              } else {
                final request = IncomingTransferRequest(
                  id: transferId,
                  fileName: fileName,
                  size: size,
                  fromAddress: socket.remoteAddress.address,
                  fromDeviceName: fromDeviceName,
                  requestedAt: DateTime.now(),
                  fromDeviceId: fromDeviceId.isEmpty ? null : fromDeviceId,
                  fromTlsCertificateSha256: effectiveSenderFingerprint.isEmpty
                      ? null
                      : effectiveSenderFingerprint,
                  batchId: sessionId.isEmpty ? null : sessionId,
                  batchFileCount: sessionFileCount,
                  batchIndex: sessionFileIndex,
                  batchTotalBytes: sessionTotalBytes,
                  pairingCode: pairingCode,
                );
                _incomingRequests[transferId] = request;
                final decisionCompleter = Completer<bool>();
                _incomingDecisions[transferId] = decisionCompleter;
                _emitIncomingRequests();

                accepted = await decisionCompleter.future.timeout(
                  _incomingDecisionTimeout,
                  onTimeout: () {
                    decidedExplicitly = false;
                    return false;
                  },
                );
                _incomingDecisions.remove(transferId);
                _incomingRequests.remove(transferId);
                _emitIncomingRequests();
              }

              if (sessionId.isNotEmpty && decidedExplicitly) {
                _rememberSessionDecision(decisionKey, accepted);
              }

              if (!accepted) {
                try {
                  socket.add(
                    utf8.encode('${jsonEncode({'accepted': false})}\n'),
                  );
                  await socket.flush();
                } catch (_) {}
                await socket.close();
                return;
              }
              if (sessionId.isNotEmpty) {
                _activeReceiverSessionKeys[transferId] = decisionKey;
              }

              final saveDir = _saveDirectory;
              if (saveDir == null || saveDir.isEmpty) {
                socket.destroy();
                return;
              }

              final useTlsNativeV4Incoming =
                  protocolVersion >= 4 &&
        maxProtocolVersion >= 4 &&
        header['tlsNative'] == true &&
        socket is SecureSocket;

    if (useTlsNativeV4Incoming) {
      final savePath = FileUtils.resolveReceivedFileSavePath(
        saveDir: saveDir,
        fileName: fileName,
        categorize: _categorizeFiles,
      );
      transfer = await _IncomingTransfer.create(
        id: transferId,
        file: File(savePath),
        originalFileName: fileName,
        expectedSize: size,
        sessionKey: Uint8List(0),
        expectedSha: checksum,
        requireChecksum: true,
      );
      _activeReceiverSockets[transferId] = socket;
        final now = DateTime.now();
        _active[transfer!.id] = TransferModel(
        id: transfer!.id,
        fileName: transfer!.originalFileName,
        size: transfer!.expectedSize,
        progress: 0,
        speed: 0,
        status: TransferStatus.transferring,
        deviceName: fromDeviceName,
        startedAt: now,
        transferStartedAt: now,
        direction: TransferDirection.received,
        localPath: transfer!.file.path,
        sessionId: sessionId.isEmpty ? null : sessionId,
        sessionFileCount: sessionFileCount,
        sessionFileIndex: sessionFileIndex,
        sessionTotalBytes: sessionTotalBytes,
      );
      _emitActive();
      socket.add(
        utf8.encode(
          '${jsonEncode({'accepted': true, 'protocolVersion': _protocolVersion, 'tlsNative': true})}\n',
        ),
      );
      headerParsed = true;
    } else if (useEcdh) {
                try {
                  final recvEph = _aes.generateEphemeralKeyPair();
                  pendingWrappingKey = _aes.deriveWrappingKey(
                    ownPrivateKey: recvEph.privateKey,
                    peerPublicKeyBase64: senderEphPub,
                    saltContext: '$transferId|$fromDeviceId',
                  );
                  pendingTransferId = transferId;
                  pendingFileName = fileName;
                  pendingSize = size;
                  pendingFromDeviceName = fromDeviceName;
                  pendingSessionId = sessionId;
                  pendingSessionFileCount = sessionFileCount;
                  pendingSessionFileIndex = sessionFileIndex;
                  pendingSessionTotalBytes = sessionTotalBytes;
                  pendingChecksum = checksum;
                  socket.add(
                    utf8.encode(
                      '${jsonEncode({
                        'accepted': true,
                        'protocolVersion': min(_protocolVersion, 3),
                        'receiverEphemeralPub': recvEph.publicKeyBase64,
                      })}\n',
                    ),
                  );
                  _activeReceiverSockets[transferId] = socket;
                  headerParsed = true;
                  awaitingKeyExchange = true;
                } catch (_) {
                  await socket.close();
                  return;
                }
              } else {
                socket.add(utf8.encode('${jsonEncode({'accepted': true})}\n'));
                _activeReceiverSockets[transferId] = socket;
                final savePath = FileUtils.resolveReceivedFileSavePath(
                  saveDir: saveDir,
                  fileName: fileName,
                  categorize: _categorizeFiles,
                );
                transfer = await _IncomingTransfer.create(
                  id: transferId,
                  file: File(savePath),
                  originalFileName: fileName,
                  expectedSize: size,
                  sessionKey: legacySessionKey!,
                  expectedSha: checksum,
                  requireChecksum: protocolVersion >= 2,
                );
                final now = DateTime.now();
                _active[transfer!.id] = TransferModel(
                  id: transfer!.id,
                  fileName: transfer!.originalFileName,
                  size: transfer!.expectedSize,
                  progress: 0,
                  speed: 0,
                  status: TransferStatus.transferring,
                  deviceName: fromDeviceName,
                  startedAt: now,
                  transferStartedAt: now,
                  direction: TransferDirection.received,
                  localPath: transfer!.file.path,
                  sessionId: sessionId.isEmpty ? null : sessionId,
                  sessionFileCount: sessionFileCount,
                  sessionFileIndex: sessionFileIndex,
                  sessionTotalBytes: sessionTotalBytes,
                );
                _emitActive();
                headerParsed = true;
              }
            } else if (awaitingKeyExchange) {
              final nl = rxBuffer.indexOfByte(10);
              if (nl < 0) {
                if (rxBuffer.length > _maxIncomingHeaderBytes) {
                  await socket.close();
                  return;
                }
                break;
              }
              if (nl > _maxIncomingHeaderBytes) {
                await socket.close();
                return;
              }
              final lineBytes = rxBuffer.consumeBytes(nl);
              rxBuffer.consumeBytes(1);
              Uint8List sessionKey;
              try {
                final decoded = jsonDecode(
                  utf8.decode(lineBytes, allowMalformed: true),
                );
                if (decoded is! Map ||
                    decoded['kind'] != 'dropnet_key_exchange' ||
                    decoded['wrappedKey'] is! String ||
                    decoded['wrappedIv'] is! String) {
                  await socket.close();
                  return;
                }
                sessionKey = _aes.unwrapSessionKeyWithKey(
                  wrappedKey: decoded['wrappedKey'] as String,
                  wrappedIv: decoded['wrappedIv'] as String,
                  wrappingKey: pendingWrappingKey!,
                );
                pendingWrappingKey = null;
              } catch (_) {
                pendingWrappingKey = null;
                await socket.close();
                return;
              }
              final saveDir = _saveDirectory;
              if (saveDir == null || saveDir.isEmpty) {
                socket.destroy();
                return;
              }
              final savePath = FileUtils.resolveReceivedFileSavePath(
                saveDir: saveDir,
                fileName: pendingFileName!,
                categorize: _categorizeFiles,
              );
              transfer = await _IncomingTransfer.create(
                id: pendingTransferId!,
                file: File(savePath),
                originalFileName: pendingFileName!,
                expectedSize: pendingSize,
                sessionKey: sessionKey,
                expectedSha: pendingChecksum,
                requireChecksum: true,
              );
              _active[transfer!.id] = TransferModel(
                id: transfer!.id,
                fileName: transfer!.originalFileName,
                size: transfer!.expectedSize,
                progress: 0,
                speed: 0,
                status: TransferStatus.transferring,
                deviceName: pendingFromDeviceName!,
                startedAt: DateTime.now(),
                direction: TransferDirection.received,
                localPath: transfer!.file.path,
                sessionId: (pendingSessionId ?? '').isEmpty
                    ? null
                    : pendingSessionId,
                sessionFileCount: pendingSessionFileCount,
                sessionFileIndex: pendingSessionFileIndex,
                sessionTotalBytes: pendingSessionTotalBytes,
              );
              _emitActive();
              awaitingKeyExchange = false;
            } else {
              if (rxBuffer.length < 4) {
                break;
              }
              final frameLen = rxBuffer.peekUint32BigEndian();
              if (frameLen <= 0 || frameLen > _maxIncomingFrameBytes) {
                await abortInvalidFrame('Invalid payload frame size received.');
                break;
              }
              if (rxBuffer.length < 4 + frameLen) {
                break;
              }
              rxBuffer.consumeBytes(4);
              final payload = rxBuffer.consumeBytes(frameLen);

              if (transfer == null) {
                await socket.close();
                break;
              }
              if (transferFinalized ||
                  _canceledByReceiver.contains(transfer!.id)) {
                break;
              }

              if (protocolVersion >= 2) {
                if (payload.isEmpty) {
                  await abortInvalidFrame('Invalid payload frame received.');
                  break;
                }
                final tag = payload[0];
                if (tag == _frameTagTrailer) {
                  await transfer!.flushWrites();
                  if (transfer!.writeError != null) {
                    await abortInvalidFrame('Failed writing file to storage.');
                    break;
                  }
                  if (transferFinalized ||
                      _canceledByReceiver.contains(transfer!.id)) {
                    break;
                  }
                  emitReceiverProgress(forceAck: true);
                  Map<String, dynamic> trailer;
                  try {
                    final decoded = jsonDecode(utf8.decode(payload.sublist(1)));
                    if (decoded is! Map) {
                      await abortInvalidFrame('Invalid trailer frame received.');
                      break;
                    }
                    trailer = decoded.cast<String, dynamic>();
                  } catch (_) {
                    await abortInvalidFrame('Invalid trailer frame received.');
                    break;
                  }
                  if (transfer!.writtenBytes != transfer!.expectedSize) {
                    await abortInvalidFrame(
                      'Transfer ended before all data was received.',
                    );
                    break;
                  }
                  final trailerSha = trailer['sha256'];
                  if (trailerSha is! String || trailerSha.trim().isEmpty) {
                    await abortInvalidFrame('Missing trailer checksum.');
                    break;
                  }
                  transfer!.expectedSha = trailerSha;
                  await finalizeTransfer();
                  break;
                }
                if (tag == _frameTagRawChunk) {
                  if (protocolVersion < 4 || socket is! SecureSocket) {
                    await abortInvalidFrame('Unexpected raw chunk frame.');
                    break;
                  }
                  final plain = Uint8List.sublistView(payload, 1);
                  if (transfer!.acceptedBytes + plain.length >
                      transfer!.expectedSize) {
                    await abortInvalidFrame('Received more bytes than declared.');
                    break;
                  }
                  transfer!.enqueueWrite(
                    plain,
                    onWritten: () => emitReceiverProgress(),
                  );
                  if (transfer!.pendingWriteBytes >=
                      _maxQueuedReceiverWriteBytes) {
                    await transfer!.flushWrites();
                    if (transfer!.writeError != null) {
                      await abortInvalidFrame('Failed writing file to storage.');
                      break;
                    }
                  }
                  continue;
                }
                if (tag != _frameTagChunk || payload.length < 1 + 16 + _chunkHashBytes + 1) {
                  await abortInvalidFrame('Invalid payload frame received.');
                  break;
                }
                final iv = Uint8List.sublistView(payload, 1, 17);
                final expectedHash = Uint8List.sublistView(
                  payload,
                  17,
                  17 + _chunkHashBytes,
                );
                final cipher = Uint8List.sublistView(
                  payload,
                  17 + _chunkHashBytes,
                );
                Uint8List plain;
                try {
                  plain = await CryptoIsolatePool.instance.decryptCbcAndVerify(
                    cipher: cipher,
                    key: transfer!.sessionKey,
                    iv: iv,
                    expectedHash: expectedHash,
                  );
                } on GcmAuthenticationException {
                  await abortCorruptChunk();
                  break;
                }

                if (transferFinalized ||
                    _canceledByReceiver.contains(transfer!.id)) {
                  break;
                }
                if (transfer!.writtenBytes + plain.length > transfer!.expectedSize) {
                  await abortInvalidFrame('Received more bytes than declared.');
                  break;
                }
                await transfer!.write(plain);
                if (transferFinalized ||
                    _canceledByReceiver.contains(transfer!.id)) {
                  break;
                }
                if (ackThrottle.due()) {
                  _updateTransfer(
                    transfer!.id,
                    (t) => t.copyWith(
                      progress: t.size == 0 ? 0 : transfer!.writtenBytes / t.size,
                      speed: transfer!.speedBytesPerSec,
                      eta: transfer!.eta,
                    ),
                  );
                  try {
                    socket.add(utf8.encode('${jsonEncode({
                      'kind': 'progress_ack',
                      'transferId': transfer!.id,
                      'written': transfer!.writtenBytes,
                    })}\n'));
                  } catch (_) {
                    break;
                  }
                }
                continue;
              }

              // ── Legacy v1: AES-CBC chunk with a separate plaintext SHA-256 ──
              if (payload.length < (16 + _chunkHashBytes + 1)) {
                await abortInvalidFrame('Invalid payload frame received.');
                break;
              }

              final iv = Uint8List.sublistView(payload, 0, 16);
              final expectedPlainHash = Uint8List.sublistView(
                payload,
                16,
                16 + _chunkHashBytes,
              );
              final cipher = Uint8List.sublistView(
                payload,
                16 + _chunkHashBytes,
              );
              Uint8List plain;
              try {
                plain = await CryptoIsolatePool.instance.decryptCbcAndVerify(
                  cipher: cipher,
                  key: transfer!.sessionKey,
                  iv: iv,
                  expectedHash: expectedPlainHash,
                );
              } on GcmAuthenticationException {
                await abortCorruptChunk();
                break;
              }

              if (transfer!.writtenBytes + plain.length > transfer!.expectedSize) {
                await abortInvalidFrame('Received more bytes than declared.');
                break;
              }
              await transfer!.write(plain);
              _updateTransfer(
                transfer!.id,
                (t) => t.copyWith(
                  progress: t.size == 0 ? 0 : transfer!.writtenBytes / t.size,
                  speed: transfer!.speedBytesPerSec,
                  eta: transfer!.eta,
                ),
              );

              if (transfer!.writtenBytes >= transfer!.expectedSize) {
                await finalizeTransfer();
                break;
              }
            }
          }
        } finally {
          if (!transferFinalized) {
            subscription.resume();
          }
        }
      },
      onDone: () async {
        if (transferFinalized) {
          return;
        }
        if (!headerParsed && requestId != null) {
          _rejectPendingDecision(requestId!);
        }
        if (transfer != null) {
          await transfer!.close();
          try {
            if (await transfer!.file.exists()) {
              await transfer!.file.delete();
            }
          } catch (_) {}
          final isByReceiver = _canceledByReceiver.remove(transfer!.id);
          _updateTransfer(
            transfer!.id,
            (t) => t.copyWith(
              status: isByReceiver ? TransferStatus.canceled : TransferStatus.failed,
              errorMessage: isByReceiver
                  ? 'Cancelled by recipient.'
                  : 'Connection closed before transfer completed.',
            ),
          );
          transferFinalized = true;
          _archiveTransfer(transfer!.id);
        }
      },
      onError: (error) async {
        if (transferFinalized) {
          return;
        }
        if (!headerParsed && requestId != null) {
          _rejectPendingDecision(requestId!);
        }
        if (transfer != null) {
          await transfer!.close();
          try {
            if (await transfer!.file.exists()) {
              await transfer!.file.delete();
            }
          } catch (_) {}
          final isByReceiver = _canceledByReceiver.remove(transfer!.id);
          _updateTransfer(
            transfer!.id,
            (t) => t.copyWith(
              status: isByReceiver ? TransferStatus.canceled : TransferStatus.failed,
              errorMessage: isByReceiver
                  ? 'Cancelled by recipient.'
                  : _humanizeTransferError(error),
            ),
          );
          transferFinalized = true;
          _archiveTransfer(transfer!.id);
        }
      },
    );
  }

  Future<void> _handleIncomingPairingRequest({
    required Socket socket,
    required Map<String, dynamic> header,
    required StreamSubscription<List<int>> subscription,
  }) async {
    final requestId = (header['requestId']?.toString() ?? '').trim().isEmpty
        ? _uuid.v4()
        : (header['requestId']?.toString() ?? '').trim();
    final fromDeviceName =
        (header['fromDeviceName']?.toString() ?? '').trim().isEmpty
        ? socket.remoteAddress.address
        : (header['fromDeviceName']?.toString() ?? '').trim();
    final fromDeviceId = (header['fromDeviceId']?.toString() ?? '').trim();
    final pairingCode = (header['pairingCode']?.toString() ?? '').trim();
    final advertisedSenderFingerprint =
        (header['fromTlsCertificateSha256']?.toString() ?? '')
            .trim()
            .toLowerCase();
    final peerCertificateFingerprint = socket is SecureSocket
        ? _fingerprintFromCertificate(socket.peerCertificate)
        : '';

    if (advertisedSenderFingerprint.isNotEmpty &&
        peerCertificateFingerprint.isNotEmpty &&
        !_constantTimeEquals(
          advertisedSenderFingerprint,
          peerCertificateFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    if (advertisedSenderFingerprint.isNotEmpty &&
        peerCertificateFingerprint.isNotEmpty &&
        !_constantTimeEquals(
          advertisedSenderFingerprint,
          peerCertificateFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    final effectiveSenderFingerprint = advertisedSenderFingerprint.isNotEmpty
        ? advertisedSenderFingerprint
        : peerCertificateFingerprint;

    if (fromDeviceId.isEmpty ||
        effectiveSenderFingerprint.isEmpty ||
        !_verifyOptionalSenderSignature(
          header: header,
          kind: 'dropnet_manual_disconnect_request',
          uniqueId: requestId,
          deviceId: fromDeviceId,
          effectiveFingerprint: effectiveSenderFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    if (fromDeviceId.isEmpty ||
        effectiveSenderFingerprint.isEmpty ||
        pairingCode.length != 6 ||
        !_verifyOptionalSenderSignature(
          header: header,
          kind: 'dropnet_pairing_request',
          uniqueId: requestId,
          deviceId: fromDeviceId,
          effectiveFingerprint: effectiveSenderFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    final request = IncomingPairingRequest(
      id: requestId,
      fromAddress: socket.remoteAddress.address,
      fromDeviceName: fromDeviceName,
      fromDeviceId: fromDeviceId,
      fromTlsCertificateSha256: effectiveSenderFingerprint,
      pairingCode: pairingCode,
      requestedAt: DateTime.now(),
    );
    _incomingPairingRequests[requestId] = request;
    final decisionCompleter = Completer<bool>();
    _incomingPairingDecisions[requestId] = decisionCompleter;
    _emitIncomingPairingRequests();

    // Listen for socket closure (cancellation) or error
    subscription.onData((_) {});
    subscription.onDone(() {
      if (!decisionCompleter.isCompleted) {
        decisionCompleter.complete(false);
      }
    });
    subscription.onError((_) {
      if (!decisionCompleter.isCompleted) {
        decisionCompleter.complete(false);
      }
    });
    subscription.resume();

    unawaited(socket.done.then((_) {
      if (!decisionCompleter.isCompleted) {
        decisionCompleter.complete(false);
      }
    }).catchError((_) {
      if (!decisionCompleter.isCompleted) {
        decisionCompleter.complete(false);
      }
    }));

    final accepted = await decisionCompleter.future.timeout(
      const Duration(minutes: 2),
      onTimeout: () => false,
    );
    _incomingPairingDecisions.remove(requestId);
    _incomingPairingRequests.remove(requestId);
    _emitIncomingPairingRequests();

    try {
      await subscription.cancel();
    } catch (_) {}

    try {
      socket.add(utf8.encode('${jsonEncode({'accepted': accepted})}\n'));
      await socket.flush();
      await socket.close();
    } catch (_) {}
  }

  Future<void> _handleIncomingUnpairRequest({
    required Socket socket,
    required Map<String, dynamic> header,
  }) async {
    final requestId = (header['requestId']?.toString() ?? '').trim().isEmpty
        ? _uuid.v4()
        : (header['requestId']?.toString() ?? '').trim();
    final fromDeviceName =
        (header['fromDeviceName']?.toString() ?? '').trim().isEmpty
        ? socket.remoteAddress.address
        : (header['fromDeviceName']?.toString() ?? '').trim();
    final fromDeviceId = (header['fromDeviceId']?.toString() ?? '').trim();
    final advertisedSenderFingerprint =
        (header['fromTlsCertificateSha256']?.toString() ?? '')
            .trim()
            .toLowerCase();
    final peerCertificateFingerprint = socket is SecureSocket
        ? _fingerprintFromCertificate(socket.peerCertificate)
        : '';

    if (advertisedSenderFingerprint.isNotEmpty &&
        peerCertificateFingerprint.isNotEmpty &&
        !_constantTimeEquals(
          advertisedSenderFingerprint,
          peerCertificateFingerprint,
        )) {
      socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
      await socket.flush();
      await socket.close();
      return;
    }

    if (advertisedSenderFingerprint.isNotEmpty &&
        peerCertificateFingerprint.isNotEmpty &&
        !_constantTimeEquals(
          advertisedSenderFingerprint,
          peerCertificateFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    final effectiveSenderFingerprint = advertisedSenderFingerprint.isNotEmpty
        ? advertisedSenderFingerprint
        : peerCertificateFingerprint;

    if (fromDeviceId.isEmpty ||
        effectiveSenderFingerprint.isEmpty ||
        !_verifyOptionalSenderSignature(
          header: header,
          kind: 'dropnet_manual_disconnect_request',
          uniqueId: requestId,
          deviceId: fromDeviceId,
          effectiveFingerprint: effectiveSenderFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    if (fromDeviceId.isEmpty ||
        effectiveSenderFingerprint.isEmpty ||
        !_verifyOptionalSenderSignature(
          header: header,
          kind: 'dropnet_unpair_request',
          uniqueId: requestId,
          deviceId: fromDeviceId,
          effectiveFingerprint: effectiveSenderFingerprint,
        )) {
      socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
      await socket.flush();
      await socket.close();
      return;
    }

    _remoteUnpairNotices.insert(
      0,
      RemoteUnpairNotice(
        id: requestId,
        fromAddress: socket.remoteAddress.address,
        fromDeviceName: fromDeviceName,
        fromDeviceId: fromDeviceId,
        fromTlsCertificateSha256: effectiveSenderFingerprint,
        notifiedAt: DateTime.now(),
      ),
    );
    if (_remoteUnpairNotices.length > 64) {
      _remoteUnpairNotices.removeRange(64, _remoteUnpairNotices.length);
    }
    _emitRemoteUnpairNotices();

    socket.add(utf8.encode('${jsonEncode({'accepted': true})}\n'));
    await socket.flush();
    await socket.close();
  }

  Future<void> _handleIncomingManualDisconnectRequest({
    required Socket socket,
    required Map<String, dynamic> header,
  }) async {
    final requestId = (header['requestId']?.toString() ?? '').trim().isEmpty
        ? _uuid.v4()
        : (header['requestId']?.toString() ?? '').trim();
    final fromDeviceName = (header['fromDeviceName']?.toString() ?? '').trim().isEmpty
        ? socket.remoteAddress.address
        : (header['fromDeviceName']?.toString() ?? '').trim();
    final fromDeviceId = (header['fromDeviceId']?.toString() ?? '').trim();
    final advertisedSenderFingerprint = (header['fromTlsCertificateSha256']?.toString() ?? '').trim().toLowerCase();
    final peerCertificateFingerprint = socket is SecureSocket ? _fingerprintFromCertificate(socket.peerCertificate) : '';

    if (advertisedSenderFingerprint.isNotEmpty &&
        peerCertificateFingerprint.isNotEmpty &&
        !_constantTimeEquals(
          advertisedSenderFingerprint,
          peerCertificateFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    final effectiveSenderFingerprint = advertisedSenderFingerprint.isNotEmpty
        ? advertisedSenderFingerprint
        : peerCertificateFingerprint;

    if (fromDeviceId.isEmpty ||
        effectiveSenderFingerprint.isEmpty ||
        !_verifyOptionalSenderSignature(
          header: header,
          kind: 'dropnet_manual_disconnect_request',
          uniqueId: requestId,
          deviceId: fromDeviceId,
          effectiveFingerprint: effectiveSenderFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    _remoteManualDisconnectNotices.insert(
      0,
      RemoteManualDisconnectNotice(
        id: requestId,
        fromAddress: socket.remoteAddress.address,
        fromDeviceName: fromDeviceName,
        fromDeviceId: fromDeviceId,
        fromTlsCertificateSha256: effectiveSenderFingerprint,
        notifiedAt: DateTime.now(),
      ),
    );
    if (_remoteManualDisconnectNotices.length > 64) {
      _remoteManualDisconnectNotices.removeRange(64, _remoteManualDisconnectNotices.length);
    }
    _emitRemoteManualDisconnectNotices();

    try {
      socket.add(utf8.encode('${jsonEncode({'accepted': true})}\n'));
      await socket.flush();
      await socket.close();
    } catch (_) {}
  }

  void _emitRemoteManualDisconnectNotices() {
    _remoteManualDisconnectNoticesController.add(
      List<RemoteManualDisconnectNotice>.unmodifiable(_remoteManualDisconnectNotices),
    );
  }

  void _rejectPendingDecision(String id) {
    final transferDecision = _incomingDecisions[id];
    if (transferDecision != null && !transferDecision.isCompleted) {
      transferDecision.complete(false);
    }
    final pairingDecision = _incomingPairingDecisions[id];
    if (pairingDecision != null && !pairingDecision.isCompleted) {
      pairingDecision.complete(false);
    }
  }

  String _humanizeTransferError(Object error) {
    final raw = error.toString();
    if (raw.contains('Unexpected EOF while reading source file')) {
      return 'Source file became unavailable while sending. Please reselect the file and try again.';
    }
    if (raw.contains('SocketException')) {
      return 'Network error while transferring file.';
    }
    if (raw.contains('HandshakeException') || raw.contains('TlsException')) {
      return 'Secure channel verification failed. Re-discover the device and try again.';
    }
    if (raw.contains('TimeoutException')) {
      return 'Transfer timed out.';
    }
    return raw;
  }

  bool _matchesExpectedCertificateFingerprint(
    X509Certificate? certificate,
    String expectedFingerprint,
  ) {
    final normalizedExpected = expectedFingerprint.trim().toLowerCase();
    if (certificate == null || normalizedExpected.isEmpty) {
      return false;
    }

    final actualFingerprint = _fingerprintFromCertificate(certificate);
    if (actualFingerprint.isEmpty) {
      return false;
    }
    return _constantTimeEquals(actualFingerprint, normalizedExpected);
  }

  String _fingerprintFromCertificate(X509Certificate? certificate) {
    if (certificate == null) {
      return '';
    }
    final normalizedPem = certificate.pem.replaceAll(RegExp(r'\s+'), '');
    return sha256.convert(utf8.encode(normalizedPem)).toString().toLowerCase();
  }

  bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) {
      return false;
    }

    var diff = 0;
    for (var index = 0; index < a.length; index++) {
      diff |= a.codeUnitAt(index) ^ b.codeUnitAt(index);
    }
    return diff == 0;
  }

  String _sessionDecisionKey({
    required String fromAddress,
    required String fromDeviceName,
    required String fromDeviceId,
    required String sessionId,
  }) {
    final normalizedDeviceId = fromDeviceId.trim().toLowerCase();
    final normalizedSession = sessionId.trim().toLowerCase();
    final normalizedDevice = fromDeviceName.trim().toLowerCase();
    final identityPart = normalizedDeviceId.isEmpty
        ? fromAddress
        : normalizedDeviceId;
    return '$identityPart|$normalizedDevice|$normalizedSession';
  }

  bool? _readSessionDecision(String key) {
    _pruneExpiredSessionDecisions();
    final entry = _sessionDecisions[key];
    if (entry == null) {
      return null;
    }
    return entry.accepted;
  }

  void _rememberSessionDecision(String key, bool accepted) {
    _pruneExpiredSessionDecisions();
    _sessionDecisions[key] = (accepted: accepted, at: DateTime.now());
  }

  void _pruneExpiredSessionDecisions() {
    final now = DateTime.now();
    _sessionDecisions.removeWhere(
      (_, entry) => now.difference(entry.at) > _sessionDecisionTtl,
    );
  }

  Future<Map<String, dynamic>> _readJsonLineFromIterator(
    StreamIterator<String> iterator, {
    required Duration timeout,
  }) async {
    final moved = await iterator.moveNext().timeout(timeout);
    if (!moved) {
      throw const SocketException(
        'Connection closed while waiting for response',
      );
    }
    final line = iterator.current;
    return jsonDecode(line) as Map<String, dynamic>;
  }

  Uint8List _buildFrameHeader(int tag, int bodyLength) {
    final header = Uint8List(5);
    ByteData.sublistView(header).setUint32(0, 1 + bodyLength, Endian.big);
    header[4] = tag;
    return header;
  }

  /// Builds `[4-byte big-endian length][1-byte frame tag][body]` as one
  /// contiguous buffer so callers only need a single `socket.add()`.
  Uint8List _buildFrame(int tag, Uint8List body) {
    final frame = Uint8List(4 + 1 + body.length);
    ByteData.sublistView(frame).setUint32(0, 1 + body.length, Endian.big);
    frame[4] = tag;
    frame.setRange(5, 5 + body.length, body);
    return frame;
  }

  void _updateTransfer(
    String id,
    TransferModel Function(TransferModel current) updater,
  ) {
    final current = _active[id];
    if (current == null) {
      return;
    }
    _active[id] = updater(current);
    _emitActive();
  }

  void _archiveTransfer(String id) {
    _activeReceiverSockets.remove(id);
    _activeReceiverSessionKeys.remove(id);
    _activeSendSockets.remove(id);
    final rawTransfer = _active.remove(id);
    if (rawTransfer == null) {
      return;
    }
    final completedAt = rawTransfer.completedAt ?? DateTime.now();
    final transfer = rawTransfer.completedAt != null
        ? rawTransfer
        : rawTransfer.copyWith(completedAt: completedAt);
    if (!_completedController.isClosed) {
      _completedController.add(transfer);
    }
    final effectiveStart = transfer.transferStartedAt;
    final rawDuration = effectiveStart != null
        ? completedAt.difference(effectiveStart)
        : Duration.zero;
    final duration = rawDuration.isNegative ? Duration.zero : rawDuration;
    _history.insert(
      0,
      TransferHistoryEntry(
        fileName: transfer.fileName,
        size: transfer.size,
        date: completedAt,
        deviceName: transfer.deviceName,
        status: transfer.status,
        duration: duration,
        direction: transfer.direction,
        localPath: transfer.localPath,
      ),
    );
    if (!_historyController.isClosed) {
      _historyController.add(List<TransferHistoryEntry>.unmodifiable(_history));
    }
    _emitActive();
  }

  void _emitActive() {
    if (_activeController.isClosed) {
      return;
    }
    _activeController.add(
      List<TransferModel>.unmodifiable(_active.values.toList()),
    );
  }

  void approveIncomingRequest(String id) {
    final completer = _incomingDecisions[id];
    if (completer != null && !completer.isCompleted) {
      completer.complete(true);
    }
  }

  void rejectIncomingRequest(String id) {
    final completer = _incomingDecisions[id];
    if (completer != null && !completer.isCompleted) {
      completer.complete(false);
    }
  }

  void approveIncomingPairingRequest(String id) {
    final completer = _incomingPairingDecisions[id];
    if (completer != null && !completer.isCompleted) {
      completer.complete(true);
    }
  }

  void rejectIncomingPairingRequest(String id) {
    final completer = _incomingPairingDecisions[id];
    if (completer != null && !completer.isCompleted) {
      completer.complete(false);
    }
  }

  void cancelPairing(String targetDeviceId) {
    final socket = _activePairingSockets.remove(targetDeviceId);
    socket?.close();
  }

  void _emitIncomingRequests() {
    _incomingRequestsController.add(
      List<IncomingTransferRequest>.unmodifiable(
        _incomingRequests.values.toList(),
      ),
    );
  }

  void _emitIncomingPairingRequests() {
    _incomingPairingRequestsController.add(
      List<IncomingPairingRequest>.unmodifiable(
        _incomingPairingRequests.values.toList(),
      ),
    );
  }

  void _emitRemoteUnpairNotices() {
    _remoteUnpairNoticesController.add(
      List<RemoteUnpairNotice>.unmodifiable(_remoteUnpairNotices),
    );
  }

  void updateSaveDirectory(String path, {bool? categorizeFiles}) {
    _saveDirectory = path;
    if (categorizeFiles != null) {
      _categorizeFiles = categorizeFiles;
    }
  }

  Future<void> clearHistory() async {
    _history.clear();
    _historyController.add(const <TransferHistoryEntry>[]);
  }

  Future<void> clearHistoryByDirection(TransferDirection direction) async {
    _history.removeWhere((entry) => entry.direction == direction);
    _historyController.add(List<TransferHistoryEntry>.unmodifiable(_history));
  }

  Future<void> removeHistoryEntry(TransferHistoryEntry target) async {
    final index = _history.indexWhere(
      (entry) => _sameHistoryEntry(entry, target),
    );
    if (index < 0) {
      return;
    }
    _history.removeAt(index);
    _historyController.add(List<TransferHistoryEntry>.unmodifiable(_history));
  }

  bool _sameHistoryEntry(TransferHistoryEntry a, TransferHistoryEntry b) {
    return a.fileName == b.fileName &&
        a.size == b.size &&
        a.date == b.date &&
        a.deviceName == b.deviceName &&
        a.status == b.status &&
        a.duration == b.duration &&
        a.direction == b.direction;
  }

  void _discardRetryTransfer(String id) {
    _activeReceiverSockets.remove(id);
    _activeReceiverSessionKeys.remove(id);
    _activeSendSockets.remove(id);
    if (_active.remove(id) != null) {
      _emitActive();
    }
  }

  Future<void> _attachSenderSignature({
    required Map<String, dynamic> header,
    required String kind,
    required String uniqueId,
    required String deviceId,
    required String advertisedFingerprint,
  }) async {
    try {
      final localFp = (await _tlsCertificates.readCertificateSha256Fingerprint())
          .trim()
          .toLowerCase();
      if (localFp.isEmpty) {
        return;
      }
      if (advertisedFingerprint.isNotEmpty &&
          !_constantTimeEquals(localFp, advertisedFingerprint)) {
        return;
      }
      final ts = DateTime.now().millisecondsSinceEpoch;
      final pem = await _tlsCertificates.readCertificatePem();
      final sig = await _tlsCertificates.signPayloadSha256Base64Url(
        payload: '$kind|$uniqueId|$deviceId|$localFp|$ts',
      );
      header['timestampMs'] = ts;
      header['senderCertificatePem'] = pem;
      header['senderSignature'] = sig;
    } catch (_) {
      // Best-effort if local cert is unavailable in minimal mocks.
    }
  }

  bool _verifyOptionalSenderSignature({
    required Map<String, dynamic> header,
    required String kind,
    required String uniqueId,
    required String deviceId,
    required String effectiveFingerprint,
  }) {
    final hasSig = header.containsKey('senderSignature') ||
        header.containsKey('senderCertificatePem');
    if (!hasSig) {
      return true;
    }
    final sig = header['senderSignature'];
    final pem = header['senderCertificatePem'];
    final tsRaw = header['timestampMs'];
    if (sig is! String ||
        sig.trim().isEmpty ||
        pem is! String ||
        pem.trim().isEmpty ||
        tsRaw is! num) {
      return false;
    }
    final tsMs = tsRaw.toInt();
    final diff = DateTime.now()
        .difference(DateTime.fromMillisecondsSinceEpoch(tsMs))
        .abs();
    if (diff > _maxControlClockSkew) {
      return false;
    }
    final actualFp = _tlsCertificates
        .readCertificateSha256FingerprintFromPem(pem)
        .trim()
        .toLowerCase();
    if (actualFp.isEmpty) {
      return false;
    }
    if (effectiveFingerprint.isNotEmpty &&
        !_constantTimeEquals(actualFp, effectiveFingerprint)) {
      return false;
    }
    final fpForPayload = effectiveFingerprint.isNotEmpty
        ? effectiveFingerprint
        : actualFp;
    return _tlsCertificates.verifyPayloadSha256SignatureFromCertificate(
      payload: '$kind|$uniqueId|$deviceId|$fpForPayload|$tsMs',
      signatureBase64Url: sig,
      certificatePem: pem,
    );
  }

  Future<void> dispose() async {
    _activeServiceCount = (_activeServiceCount - 1).clamp(0, 1 << 30);
    if (_activeServiceCount == 0) {
      await CryptoIsolatePool.instance.disposeAll();
    }
    for (final completer in _incomingDecisions.values) {
      if (!completer.isCompleted) {
        completer.complete(false);
      }
    }
    for (final completer in _incomingPairingDecisions.values) {
      if (!completer.isCompleted) {
        completer.complete(false);
      }
    }
    for (final completer in _incomingManualConnectDecisions.values) {
      if (!completer.isCompleted) {
        completer.complete(false);
      }
    }
    await stopReceiver();
    await _activeController.close();
    await _completedController.close();
    await _historyController.close();
    await _incomingRequestsController.close();
    await _incomingPairingRequestsController.close();
    await _remoteUnpairNoticesController.close();
    await _remoteManualDisconnectNoticesController.close();
    await _incomingManualConnectRequestsController.close();
  }

  Future<void> _handleIncomingManualConnectRequest({
    required Socket socket,
    required Map<String, dynamic> header,
    required StreamSubscription<List<int>> subscription,
  }) async {
    final requestId = (header['requestId']?.toString() ?? '').trim().isEmpty
        ? _uuid.v4()
        : (header['requestId']?.toString() ?? '').trim();
    final fromDeviceName =
        (header['fromDeviceName']?.toString() ?? '').trim().isEmpty
        ? socket.remoteAddress.address
        : (header['fromDeviceName']?.toString() ?? '').trim();
    final fromDeviceId = (header['fromDeviceId']?.toString() ?? '').trim();
    final advertisedSenderFingerprint =
        (header['fromTlsCertificateSha256']?.toString() ?? '')
            .trim()
            .toLowerCase();
    final peerCertificateFingerprint = socket is SecureSocket
        ? _fingerprintFromCertificate(socket.peerCertificate)
        : '';

    if (advertisedSenderFingerprint.isNotEmpty &&
        peerCertificateFingerprint.isNotEmpty &&
        !_constantTimeEquals(
          advertisedSenderFingerprint,
          peerCertificateFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    final effectiveSenderFingerprint = advertisedSenderFingerprint.isNotEmpty
        ? advertisedSenderFingerprint
        : peerCertificateFingerprint;

    if (fromDeviceId.isEmpty ||
        effectiveSenderFingerprint.isEmpty ||
        !_verifyOptionalSenderSignature(
          header: header,
          kind: 'dropnet_manual_disconnect_request',
          uniqueId: requestId,
          deviceId: fromDeviceId,
          effectiveFingerprint: effectiveSenderFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    final fromDevicePlatform = header['fromDevicePlatform']?.toString() ?? 'other';
    final fromDeviceType = header['fromDeviceType']?.toString() ?? 'other';
    final fromPort = (header['fromPort'] as num?)?.toInt();

    if (fromDeviceId.isEmpty ||
        effectiveSenderFingerprint.isEmpty ||
        !_verifyOptionalSenderSignature(
          header: header,
          kind: 'dropnet_manual_connect_request',
          uniqueId: requestId,
          deviceId: fromDeviceId,
          effectiveFingerprint: effectiveSenderFingerprint,
        )) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    // Deduplicate: if a request from the same device is already pending, reject the new one
    final alreadyPending = _incomingManualConnectRequests.values
        .any((r) => r.fromDeviceId == fromDeviceId);
    if (alreadyPending) {
      try {
        socket.add(utf8.encode('${jsonEncode({'accepted': false})}\n'));
        await socket.flush();
        await socket.close();
      } catch (_) {}
      return;
    }

    final request = IncomingManualConnectRequest(
      id: requestId,
      fromAddress: socket.remoteAddress.address,
      fromDeviceName: fromDeviceName,
      fromDeviceId: fromDeviceId,
      fromTlsCertificateSha256: effectiveSenderFingerprint,
      fromDevicePlatform: fromDevicePlatform,
      fromDeviceType: fromDeviceType,
      requestedAt: DateTime.now(),
      fromPort: fromPort,
    );
    _incomingManualConnectRequests[requestId] = request;
    final decisionCompleter = Completer<bool>();
    _incomingManualConnectDecisions[requestId] = decisionCompleter;
    _emitIncomingManualConnectRequests();

    // Listen for socket closure (cancellation) or error
    subscription.onData((_) {});
    subscription.onDone(() {
      if (!decisionCompleter.isCompleted) {
        decisionCompleter.complete(false);
      }
    });
    subscription.onError((_) {
      if (!decisionCompleter.isCompleted) {
        decisionCompleter.complete(false);
      }
    });
    subscription.resume();

    final approved = await decisionCompleter.future;
    _incomingManualConnectRequests.remove(requestId);
    _incomingManualConnectDecisions.remove(requestId);
    _emitIncomingManualConnectRequests();

    try {
      socket.add(utf8.encode('${jsonEncode({'accepted': approved})}\n'));
      await socket.flush();
    } catch (_) {}
    try {
      await socket.close();
    } catch (_) {}
  }

  void _emitIncomingManualConnectRequests() {
    _incomingManualConnectRequestsController.add(
      _incomingManualConnectRequests.values.toList(),
    );
  }

  void approveIncomingManualConnectRequest(String requestId) {
    final completer = _incomingManualConnectDecisions[requestId];
    if (completer != null && !completer.isCompleted) {
      completer.complete(true);
    }
  }

  void rejectIncomingManualConnectRequest(String requestId) {
    final completer = _incomingManualConnectDecisions[requestId];
    if (completer != null && !completer.isCompleted) {
      completer.complete(false);
    }
  }
}

class _IncomingTransfer {
  _IncomingTransfer._({
    required this.id,
    required this.file,
    required this.originalFileName,
    required this.expectedSize,
    required this.sessionKey,
    required this.expectedSha,
    required this.requireChecksum,
    required this._sink,
  });

  final String id;
  final File file;
  final String originalFileName;
  final int expectedSize;
  final Uint8List sessionKey;
  /// For protocol v1 this is known up front (from the header). For v2+ it
  /// arrives in a trailer frame after the last chunk, so it's settable.
  String? expectedSha;
  final bool requireChecksum;
  final RandomAccessFile _sink;
  int acceptedBytes = 0;
  int writtenBytes = 0;
  int pendingWriteBytes = 0;
  Object? writeError;
  Future<void> _writeQueue = Future<void>.value();
  final _TransferRateTracker _rateTracker = _TransferRateTracker();
  double speedBytesPerSec = 0;
  Duration? _lastEta;
  String? actualSha;
  final _IncrementalDigestSink _hashSink = _IncrementalDigestSink();
  late final ByteConversionSink _hashInput = sha256.startChunkedConversion(_hashSink);

  Duration? get eta => _lastEta;

  static Future<_IncomingTransfer> create({
    required String id,
    required File file,
    required String originalFileName,
    required int expectedSize,
    required Uint8List sessionKey,
    required String? expectedSha,
    bool requireChecksum = false,
  }) async {
    await file.parent.create(recursive: true);
    final sink = await file.open(mode: FileMode.writeOnly);
    return _IncomingTransfer._(
      id: id,
      file: file,
      originalFileName: originalFileName,
      expectedSize: expectedSize,
      sessionKey: sessionKey,
      expectedSha: expectedSha,
      requireChecksum: requireChecksum,
      sink: sink,
    );
  }

  void enqueueWrite(Uint8List bytes, {void Function()? onWritten}) {
    acceptedBytes += bytes.length;
    pendingWriteBytes += bytes.length;
    _hashInput.add(bytes);
    _writeQueue = _writeQueue.then((_) async {
      if (writeError != null) {
        pendingWriteBytes = max(0, pendingWriteBytes - bytes.length);
        return;
      }
      try {
        await _sink.writeFrom(bytes);
        pendingWriteBytes = max(0, pendingWriteBytes - bytes.length);
        writtenBytes += bytes.length;
        final metrics = _rateTracker.sampleCumulative(
          totalTransferredBytes: writtenBytes,
          totalSize: expectedSize,
          minWindowMs: 250,
        );
        speedBytesPerSec = metrics.speed;
        _lastEta = metrics.eta;
        onWritten?.call();
      } catch (e) {
        pendingWriteBytes = max(0, pendingWriteBytes - bytes.length);
        writeError ??= e;
      }
    });
  }

  Future<void> flushWrites() async {
    await _writeQueue;
  }

  Future<void> write(Uint8List bytes) async {
    enqueueWrite(bytes);
    await flushWrites();
    if (writeError != null) {
      throw writeError!;
    }
  }

  Future<bool> verifySha() async {
    await flushWrites();
    _hashInput.close();
    actualSha = _hashSink.digest.toString();
    final expected = expectedSha?.trim().toLowerCase();
    if (expected == null || expected.isEmpty) {
      return !requireChecksum;
    }
    return actualSha == expected;
  }

  Future<void> close() async {
    try {
      await flushWrites();
    } catch (_) {}
    await _sink.close();
  }
}

/// Minimal `Sink<Digest>` for `Hash.startChunkedConversion` — not exported
/// by `package:crypto`, so implemented locally rather than reaching into its
/// internals.
class _IncrementalDigestSink implements Sink<Digest> {
  Digest? _digest;

  Digest get digest => _digest!;

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}

/// Gates how often a progress update fires, shared by the same constant
/// interval on both the sender and receiver so their emission cadence — not
/// just their byte source — is aligned.
/// Result of one attempt to send a single file.
enum _SendOutcome {
  /// Done with this file (sent or permanently failed).
  finished,

  /// A transient network/transport failure; try this file again.
  retry,

  /// Peer only supports protocol v2 or lower; retry immediately in legacy mode.
  retryLegacy,

  /// The receiver rejected the session; don't offer the remaining files or retry.
  rejected,

  /// Cancelled by sender or recipient; don't retry or offer remaining files.
  canceled,
}

/// Linear growable byte ring/compacting buffer so incoming TCP socket reads
/// run in amortized O(N) instead of copying accumulated bytes every packet.
class _ByteStreamBuffer {
  Uint8List _buf = Uint8List(64 * 1024);
  int _head = 0;
  int _tail = 0;

  int get length => _tail - _head;
  bool get isNotEmpty => _tail > _head;

  void append(List<int> data) {
    if (data.isEmpty) return;
    final needed = length + data.length;
    if (needed > _buf.length) {
      var nextCap = _buf.length;
      while (nextCap < needed) {
        nextCap *= 2;
      }
      final next = Uint8List(nextCap);
      if (isNotEmpty) {
        next.setRange(0, length, _buf, _head);
      }
      _buf = next;
      _tail = length;
      _head = 0;
    } else if (_tail + data.length > _buf.length) {
      final unread = length;
      if (unread > 0) {
        _buf.setRange(0, unread, _buf, _head);
      }
      _head = 0;
      _tail = unread;
    }
    _buf.setRange(_tail, _tail + data.length, data);
    _tail += data.length;
  }

  int indexOfByte(int value) {
    for (var i = _head; i < _tail; i++) {
      if (_buf[i] == value) {
        return i - _head;
      }
    }
    return -1;
  }

  int peekUint32BigEndian() {
    return ByteData.sublistView(_buf, _head, _head + 4).getUint32(0, Endian.big);
  }

  Uint8List consumeBytes(int count) {
    final out = Uint8List.fromList(Uint8List.sublistView(_buf, _head, _head + count));
    _head += count;
    if (_head == _tail) {
      _head = 0;
      _tail = 0;
    } else if (_head >= 64 * 1024 && _head * 2 >= _tail) {
      final unread = length;
      _buf.setRange(0, unread, _buf, _head);
      _head = 0;
      _tail = unread;
    }
    return out;
  }
}

class _ProgressThrottle {
  DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);

  bool due() {
    final now = DateTime.now();
    if (now.difference(_last).inMilliseconds >= TcpTransferService._progressEmitIntervalMs) {
      _last = now;
      return true;
    }
    return false;
  }
}

class _TransferRateTracker {
  _TransferRateTracker({DateTime? startedAt})
    : _sampleTime = startedAt ?? DateTime.now(),
      _lastProgressTime = startedAt ?? DateTime.now();

  DateTime _sampleTime;
  DateTime _lastProgressTime;
  int _lastBytes = 0;
  double _smoothedBytesPerSec = 0.0;

  ({double speed, Duration? eta}) sampleCumulative({
    required int totalTransferredBytes,
    required int totalSize,
    DateTime? now,
    int minWindowMs = 150,
    double smoothingFactor = 0.35,
  }) {
    final ts = now ?? DateTime.now();
    final elapsedMs = ts.difference(_sampleTime).inMilliseconds;
    final deltaBytes = totalTransferredBytes - _lastBytes;

    if (deltaBytes > 0 && elapsedMs >= minWindowMs) {
      final instant = deltaBytes / (elapsedMs / 1000.0);
      _smoothedBytesPerSec = _smoothedBytesPerSec <= 0
          ? instant
          : (_smoothedBytesPerSec * (1.0 - smoothingFactor)) +
                (instant * smoothingFactor);
      _lastBytes = totalTransferredBytes;
      _sampleTime = ts;
      _lastProgressTime = ts;
    } else if (deltaBytes > 0) {
      _lastProgressTime = ts;
    } else if (ts.difference(_lastProgressTime).inMilliseconds >= 2500) {
      _smoothedBytesPerSec = 0.0;
    }

    final remaining = (totalSize - totalTransferredBytes).clamp(0, totalSize);
    final eta = _smoothedBytesPerSec > 1.0
        ? Duration(seconds: (remaining / _smoothedBytesPerSec).round())
        : null;
    return (speed: _smoothedBytesPerSec, eta: eta);
  }
}
