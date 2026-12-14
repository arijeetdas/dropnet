import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../../models/transfer_model.dart';
import '../security/local_tls_certificate_service.dart';
import '../utils/file_utils.dart';
import 'web_portal_kit.dart';

class WebPeer {
  const WebPeer({
    required this.id,
    required this.name,
    required this.ip,
    required this.connectedAt,
  });

  final String id;
  final String name;
  final String ip;
  final DateTime connectedAt;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'ip': ip,
        'connectedAt': connectedAt.toIso8601String(),
      };
}

class WebPeerConnectRequest {
  const WebPeerConnectRequest({
    required this.id,
    required this.name,
    required this.ip,
    required this.requestedAt,
  });

  final String id;
  final String name;
  final String ip;
  final DateTime requestedAt;
}

class WebIncomingUploadRequest {
  const WebIncomingUploadRequest({
    required this.id,
    required this.peerId,
    required this.peerName,
    required this.ip,
    required this.fileName,
    required this.size,
    required this.requestedAt,
    this.batchId,
    this.batchFileCount,
    this.batchFileIndex,
    this.batchTotalBytes,
  });

  final String id;
  final String peerId;
  final String peerName;
  final String ip;
  final String fileName;
  final int size;
  final DateTime requestedAt;
  final String? batchId;
  final int? batchFileCount;
  final int? batchFileIndex;
  final int? batchTotalBytes;
}

class WebShareState {
  const WebShareState({
    required this.running,
    required this.host,
    required this.hosts,
    required this.port,
    required this.token,
    required this.pin,
  });

  final bool running;
  /// Primary display host (first eligible adapter).
  final String host;
  /// All adapter IPs on which the server is reachable.
  final List<String> hosts;
  final int port;
  final String token;
  final String pin; // empty = no pin

  String get url => running && host.isNotEmpty ? 'https://$host:$port/' : '';
  List<String> get urls =>
      running ? hosts.map((h) => 'https://$h:$port/').toList(growable: false) : const [];

  WebShareState copyWith({
    bool? running,
    String? host,
    List<String>? hosts,
    int? port,
    String? token,
    String? pin,
  }) {
    return WebShareState(
      running: running ?? this.running,
      host: host ?? this.host,
      hosts: hosts ?? this.hosts,
      port: port ?? this.port,
      token: token ?? this.token,
      pin: pin ?? this.pin,
    );
  }

  static WebShareState initial() => const WebShareState(
        running: false,
        host: '',
        hosts: [],
        port: 8080,
        token: '',
        pin: '',
      );
}

class _WebOutgoingSession {
  const _WebOutgoingSession({
    required this.id,
    required this.filePathsByName,
    required this.files,
    required this.pendingDecision,
    required this.active,
  });

  final String id;
  final Map<String, String> filePathsByName;
  final List<String> files;
  final bool pendingDecision;
  final bool active;

  _WebOutgoingSession copyWith({
    String? id,
    Map<String, String>? filePathsByName,
    List<String>? files,
    bool? pendingDecision,
    bool? active,
  }) {
    return _WebOutgoingSession(
      id: id ?? this.id,
      filePathsByName: filePathsByName ?? this.filePathsByName,
      files: files ?? this.files,
      pendingDecision: pendingDecision ?? this.pendingDecision,
      active: active ?? this.active,
    );
  }
}

class _PendingUploadPayload {
  const _PendingUploadPayload({
    required this.request,
    required this.tempPath,
    required this.decision,
  });

  final WebIncomingUploadRequest request;
  final String tempPath;
  final Completer<bool> decision;
}

class WebServerService {
  WebServerService({LocalTlsCertificateService? tlsCertificateService})
    : _tlsCertificates =
          tlsCertificateService ?? LocalTlsCertificateService();

  final LocalTlsCertificateService _tlsCertificates;
  final _controller = StreamController<WebShareState>.broadcast();
  final _pendingPeerRequestsController = StreamController<List<WebPeerConnectRequest>>.broadcast();
  final _connectedPeersController = StreamController<List<WebPeer>>.broadcast();
  final _incomingUploadRequestsController = StreamController<List<WebIncomingUploadRequest>>.broadcast();
  final _historyController = StreamController<List<TransferHistoryEntry>>.broadcast();
  final _completedWebTransferController = StreamController<TransferModel>.broadcast();

  WebShareState _state = WebShareState.initial();
  HttpServer? _server;
  String _rootDirectory = '';
  bool _categorizeFiles = true;
  String _hostDeviceName = 'DropNet Device';
  String _webPin = '';
  final WebPinSessionGuard _pinGuard = WebPinSessionGuard(cookieName: 'wsid');
  final WebPortalConnectionHub _connectionHub = WebPortalConnectionHub(mode: 'portal');

  final Map<String, WebPeerConnectRequest> _pendingPeerRequests = {};
  final Map<String, Completer<bool>> _pendingPeerDecisions = {};
  final Map<String, WebPeer> _connectedPeers = {};
  final Map<String, _WebOutgoingSession> _outgoingSessionsByPeer = {};
  final Map<String, _PendingUploadPayload> _pendingIncomingUploads = {};
  final Map<String, bool> _batchDecisions = {};
  final List<Map<String, dynamic>> _requestLogs = [];
  final List<TransferHistoryEntry> _history = [];

  Stream<WebShareState> get stateStream => _controller.stream;
  Stream<List<WebPeerConnectRequest>> get pendingPeerRequestsStream => _pendingPeerRequestsController.stream;
  Stream<List<WebPeer>> get connectedPeersStream => _connectedPeersController.stream;
  Stream<List<WebIncomingUploadRequest>> get incomingUploadRequestsStream => _incomingUploadRequestsController.stream;
  Stream<List<TransferHistoryEntry>> get historyStream => _historyController.stream;
  Stream<TransferModel> get completedWebTransferStream => _completedWebTransferController.stream;

  WebShareState get currentState => _state;

  static String generatePin() {
    const chars =
        'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789!@#\$%&*';
    final rng = Random.secure();
    return List.generate(8, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  Future<void> start({
    required String rootDirectory,
    required String hostDeviceName,
    int port = 8080,
    String pin = '',
    bool categorizeFiles = true,
  }) async {
    await stop();
    _rootDirectory = rootDirectory;
    _categorizeFiles = categorizeFiles;
    _hostDeviceName = hostDeviceName.trim().isEmpty ? 'DropNet Device' : hostDeviceName.trim();
    _webPin = pin.trim();
    _pinGuard.clear();
    _connectionHub.markOpen();

    final host = await _resolveLocalIp();
    final allHosts = await _collectAllLocalIps(primary: host);
    final token = _generateToken();

    final router = Router()
      ..get('/', (Request request) async {
        final version = await WebPortalKit.versionName();
        if (_webPin.isNotEmpty) {
          final cookie = request.headers['cookie'] ?? '';
          if (!_isValidPinSession(cookie)) {
            return Response.ok(
              _renderWebPinGatePage(version),
              headers: {'content-type': 'text/html; charset=utf-8'},
            );
          }
        }
        final html = await rootBundle.loadString('assets/web/index.html');
        final hydrated = _hydratePortalPage(html, version).replaceFirst(
          '</head>',
          '<script>window.__DROPNET_TOKEN=${jsonEncode(token)};</script></head>',
        );
        return Response.ok(
          hydrated,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      })
      ..post('/verify-pin', (Request request) async {
        final remoteIp = _remoteIp(request);
        if (_pinGuard.isRateLimited(remoteIp)) {
          return Response(
            429,
            body: 'Too many PIN attempts. Please wait a minute and try again.',
          );
        }
        final body = await WebPortalKit.readBoundedBodyString(request);
        if (body == null) {
          return Response(413, body: 'Payload too large');
        }
        final submitted = Uri.splitQueryString(body)['pin'] ?? '';
        if (!_constantTimeEquals(submitted, _webPin)) {
          _pinGuard.recordFailure(remoteIp);
          return Response.ok(
            _renderWebPinGatePage(await WebPortalKit.versionName(), error: true),
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }
        _pinGuard.recordSuccess(remoteIp);
        final sid = _pinGuard.createSession();
        return Response(
          302,
          headers: {
            'location': '/',
            'set-cookie':
                'wsid=$sid; Path=/; HttpOnly; Secure; SameSite=Strict',
          },
        );
      })
      ..get('/api/available-devices', (Request request) async {
        if (!_isAuthorizedRequest(request)) {
          return Response.forbidden('Invalid token');
        }
        return Response.ok(
          jsonEncode({
            'devices': [
              {'id': 'host', 'name': _hostDeviceName, 'type': 'app'}
            ]
          }),
          headers: {'content-type': 'application/json'},
        );
      })
      ..post('/api/connect-request', (Request request) async {
        if (!_isAuthorizedRequest(request)) {
          return Response.forbidden('Invalid token');
        }

        final rawBody = await WebPortalKit.readBoundedBodyString(request);
        if (rawBody == null) {
          return Response(413, body: 'Payload too large');
        }
        final Map<String, dynamic> payload;
        try {
          final decoded = jsonDecode(rawBody);
          if (decoded is! Map) {
            return Response.badRequest(body: 'Invalid JSON payload');
          }
          payload = decoded.cast<String, dynamic>();
        } catch (_) {
          return Response.badRequest(body: 'Invalid JSON payload');
        }
        final targetDeviceId = payload['targetDeviceId']?.toString().trim() ?? '';
        if (targetDeviceId != 'host') {
          return Response.forbidden(jsonEncode({'connected': false, 'reason': 'invalid_target'}));
        }

        final requestedName = (payload['name']?.toString().trim().isNotEmpty ?? false) ? payload['name'].toString().trim() : 'Web Peer';
        final peerName = _normalizePeerName(requestedName);
        final ip = _remoteIp(request);

        final id = const Uuid().v4();
        final webRequest = WebPeerConnectRequest(
          id: id,
          name: peerName,
          ip: ip,
          requestedAt: DateTime.now(),
        );

        _pendingPeerRequests[id] = webRequest;
        final decision = Completer<bool>();
        _pendingPeerDecisions[id] = decision;
        _emitPendingPeerRequests();

        final accepted = await decision.future.timeout(const Duration(minutes: 2), onTimeout: () => false);
        _pendingPeerRequests.remove(id);
        _pendingPeerDecisions.remove(id);
        _emitPendingPeerRequests();

        if (!accepted) {
          return Response.forbidden(jsonEncode({'connected': false}));
        }

        final peer = WebPeer(id: id, name: peerName, ip: ip, connectedAt: DateTime.now());
        _connectedPeers[id] = peer;
        _emitConnectedPeers();
        return Response.ok(jsonEncode({'connected': true, 'peerId': id}), headers: {'content-type': 'application/json'});
      })
      ..get('/api/session', (Request request) async {
        if (_authorizedPeerId(request) == null) {
          return Response.forbidden('Not connected');
        }
        return Response.ok(jsonEncode({'connected': true}), headers: {'content-type': 'application/json'});
      })
      ..get('/api/incoming-offer', (Request request) async {
        final peerId = _authorizedPeerId(request);
        if (peerId == null) {
          return Response.forbidden('Invalid token');
        }
        final session = _outgoingSessionsByPeer[peerId];
        if (session == null) {
          return Response.ok(jsonEncode({'hasOffer': false}), headers: {'content-type': 'application/json'});
        }
        if (session.files.isEmpty) {
          await _clearOutgoingSession(peerId);
          return Response.ok(jsonEncode({'hasOffer': false}), headers: {'content-type': 'application/json'});
        }
        return Response.ok(
          jsonEncode({
            'hasOffer': true,
            'offerId': session.id,
            'pendingDecision': session.pendingDecision,
            'active': session.active,
            'files': session.files,
          }),
          headers: {'content-type': 'application/json'},
        );
      })
      ..post('/api/incoming-offer/decision', (Request request) async {
        final peerId = _authorizedPeerId(request);
        if (peerId == null) {
          return Response.forbidden('Invalid token');
        }
        final rawBody = await WebPortalKit.readBoundedBodyString(request);
        if (rawBody == null) {
          return Response(413, body: 'Payload too large');
        }
        final Map<String, dynamic> payload;
        try {
          final decoded = jsonDecode(rawBody);
          if (decoded is! Map) {
            return Response.badRequest(body: 'Invalid JSON payload');
          }
          payload = decoded.cast<String, dynamic>();
        } catch (_) {
          return Response.badRequest(body: 'Invalid JSON payload');
        }
        final offerId = payload['offerId']?.toString() ?? '';
        final accepted = payload['accepted'] == true;

        final session = _outgoingSessionsByPeer[peerId];
        if (session == null || session.id != offerId) {
          return Response.notFound('Offer not found');
        }

        if (!accepted) {
          await _clearOutgoingSession(peerId);
          return Response.ok(jsonEncode({'ok': true}), headers: {'content-type': 'application/json'});
        }

        _outgoingSessionsByPeer[peerId] = session.copyWith(pendingDecision: false, active: true);
        return Response.ok(jsonEncode({'ok': true}), headers: {'content-type': 'application/json'});
      })
      ..post('/api/end-session', (Request request) async {
        final peerId = _authorizedPeerId(request);
        if (peerId == null) {
          return Response.forbidden('Invalid token');
        }
        await _clearOutgoingSession(peerId);
        return Response.ok(jsonEncode({'ok': true}), headers: {'content-type': 'application/json'});
      })
      ..get('/api/files', (Request request) async {
        final peerId = _authorizedPeerId(request);
        if (peerId == null) {
          return Response.forbidden('Invalid token');
        }
        final session = _outgoingSessionsByPeer[peerId];
        if (session == null || !session.active || session.pendingDecision) {
          return Response.ok(jsonEncode({'files': <String>[]}), headers: {'content-type': 'application/json'});
        }
        return Response.ok(jsonEncode({'files': session.files}), headers: {'content-type': 'application/json'});
      })
      ..post('/api/upload', (Request request) async {
        final peerId = _authorizedPeerId(request);
        if (peerId == null) {
          return Response.forbidden('Invalid token');
        }
        final peer = _connectedPeers[peerId];
        if (peer == null) {
          return Response.forbidden('Not connected');
        }

        final fileName = request.url.queryParameters['name'];
        if (fileName == null || fileName.isEmpty) {
          return Response.badRequest(body: 'Missing name query parameter');
        }

        final batchId = request.url.queryParameters['batchId'];
        final batchFileCount = int.tryParse(request.url.queryParameters['batchFileCount'] ?? '');
        final batchFileIndex = int.tryParse(request.url.queryParameters['batchFileIndex'] ?? '');
        final batchTotalBytes = int.tryParse(request.url.queryParameters['batchTotalBytes'] ?? '');

        final uploadId = const Uuid().v4();
        final tempDir = Directory(
          '${Directory.systemTemp.path}${Platform.pathSeparator}dropnet_web_pending',
        );
        await tempDir.create(recursive: true);
        final safeBase = p.basename(
          fileName.trim().isEmpty
              ? 'file_${DateTime.now().millisecondsSinceEpoch}'
              : fileName,
        );
        final tempPath = FileUtils.safeJoin(tempDir.path, '${uploadId}_$safeBase');
        final tempFile = File(tempPath);
        final sink = tempFile.openWrite();
        final digestSink = _WebDigestSink();
        final hashInput = sha256.startChunkedConversion(digestSink);
        var byteCount = 0;
        try {
          await for (final chunk in request.read()) {
            sink.add(chunk);
            hashInput.add(chunk);
            byteCount += chunk.length;
          }
          await sink.flush();
          await sink.close();
          hashInput.close();
        } catch (_) {
          await sink.close();
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
          return Response.internalServerError(
            body: jsonEncode({'ok': false, 'reason': 'upload_stream_failed'}),
            headers: {'content-type': 'application/json'},
          );
        }

        bool accepted;
        try {
          accepted = await _queueIncomingUploadFile(
            id: uploadId,
            peer: peer,
            requestedName: safeBase,
            tempFile: tempFile,
            byteCount: byteCount,
            kind: 'upload',
            fromIp: _remoteIp(request),
            batchId: batchId,
            batchFileCount: batchFileCount,
            batchFileIndex: batchFileIndex,
            batchTotalBytes: batchTotalBytes,
          );
        } catch (_) {
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
          return Response.internalServerError(
            body: jsonEncode({'ok': false, 'reason': 'save_failed'}),
            headers: {'content-type': 'application/json'},
          );
        }

        if (!accepted) {
          return Response.forbidden(jsonEncode({'ok': false, 'reason': 'rejected'}));
        }

        final digest = digestSink.digest.toString();
        return Response.ok(jsonEncode({'ok': true, 'sha256': digest}), headers: {'content-type': 'application/json'});
      })
      ..post('/api/upload_text', (Request request) async {
        final peerId = _authorizedPeerId(request);
        if (peerId == null) {
          return Response.forbidden('Invalid token');
        }
        final peer = _connectedPeers[peerId];
        if (peer == null) {
          return Response.forbidden('Not connected');
        }

        final rawBody = await WebPortalKit.readBoundedBodyString(
          request,
          maxBytes: 10 * 1024 * 1024,
        );
        if (rawBody == null) {
          return Response(413, body: 'Text payload too large');
        }
        final Map<String, dynamic> body;
        try {
          final decoded = jsonDecode(rawBody);
          if (decoded is! Map) {
            return Response.badRequest(body: 'Invalid JSON payload');
          }
          body = decoded.cast<String, dynamic>();
        } catch (_) {
          return Response.badRequest(body: 'Invalid JSON payload');
        }
        final text = body['text']?.toString() ?? '';
        if (text.trim().isEmpty) {
          return Response.badRequest(body: 'Text is empty');
        }

        final name = body['name']?.toString().trim().isNotEmpty == true
            ? body['name'].toString().trim()
            : 'message_${DateTime.now().millisecondsSinceEpoch}.txt';
        final fileName = name.endsWith('.txt') ? name : '$name.txt';

        bool accepted;
        try {
          accepted = await _queueIncomingUpload(
            peer: peer,
            requestedName: fileName,
            bytes: utf8.encode(text.trim()),
            kind: 'upload_text',
            fromIp: _remoteIp(request),
          );
        } catch (_) {
          return Response.internalServerError(
            body: jsonEncode({'ok': false, 'reason': 'save_failed'}),
            headers: {'content-type': 'application/json'},
          );
        }

        if (!accepted) {
          return Response.forbidden(jsonEncode({'ok': false, 'reason': 'rejected'}));
        }

        return Response.ok(jsonEncode({'ok': true}), headers: {'content-type': 'application/json'});
      })
      ..get('/api/download', (Request request) async {
        final peerId = _authorizedPeerId(request);
        if (peerId == null) {
          return Response.forbidden('Invalid token');
        }
        final name = request.url.queryParameters['name'];
        if (name == null || name.isEmpty) {
          return Response.badRequest(body: 'Missing name query parameter');
        }

        final session = _outgoingSessionsByPeer[peerId];
        if (session == null || !session.active || !session.files.contains(name)) {
          return Response.notFound('Not found');
        }

        final peer = _connectedPeers[peerId];
        final peerName = peer?.name ?? 'Web Peer';

        final filePath = session.filePathsByName[name];
        if (filePath == null) {
          return Response.notFound('Not found');
        }
        final file = File(filePath);
        if (!await file.exists()) {
          return Response.notFound('Not found');
        }

        final size = await file.length();
        _appendRequestLog(
          kind: 'download',
          fileName: p.basename(filePath),
          size: size,
          from: _remoteIp(request),
          status: 'sent',
        );
        _appendHistory(
          fileName: p.basename(filePath),
          size: size,
          deviceName: peerName,
          direction: TransferDirection.sent,
          status: TransferStatus.completed,
          duration: const Duration(seconds: 1),
          localPath: filePath,
        );

        return Response.ok(
          file.openRead(),
          headers: {
            'content-type': 'application/octet-stream',
            'content-length': size.toString(),
            'content-disposition': WebPortalKit.contentDisposition(p.basename(filePath)),
          },
        );
      })
      ..get(
        '${WebPortalKit.assetBase}/events',
        (Request request) => _connectionHub.eventsResponse(),
      )
      ..get(
        '${WebPortalKit.assetBase}/status',
        (Request request) => _connectionHub.statusResponse(),
      )
      ..get(
        '${WebPortalKit.assetBase}/<file>',
        (Request request, String file) => WebPortalKit.serveAsset(file),
      );

    final handler = const Pipeline()
        .addMiddleware(logRequests())
        .addMiddleware(WebPortalKit.securityHeadersMiddleware())
        .addHandler(router.call);
    final tlsContext = await _tlsCertificates.createServerContext(
      commonName: 'DropNet Web Server',
      subjectAlternativeNames: <String>[
        ...allHosts,
        'localhost',
        '127.0.0.1',
      ],
      // Never the transfer identity: this certificate carries the current
      // LAN IP and is regenerated when it changes, which would otherwise
      // invalidate the fingerprint every peer has pinned for this device.
      purpose: TlsCertificatePurpose.webServer,
    );

    _server = await shelf_io.serve(
      handler,
      InternetAddress.anyIPv4,
      port,
      securityContext: tlsContext,
    );

    _update(
      _state.copyWith(
        running: true,
        host: allHosts.isNotEmpty ? allHosts.first : host,
        hosts: allHosts,
        port: port,
        token: token,
        pin: _webPin,
      ),
    );
  }

  Future<void> stop() async {
    for (final completer in _pendingPeerDecisions.values) {
      if (!completer.isCompleted) {
        completer.complete(false);
      }
    }

    for (final upload in _pendingIncomingUploads.values) {
      if (!upload.decision.isCompleted) {
        upload.decision.complete(false);
      }
      final tempFile = File(upload.tempPath);
      if (await tempFile.exists()) {
        await tempFile.delete();
      }
    }

    for (final peerId in _outgoingSessionsByPeer.keys.toList()) {
      await _clearOutgoingSession(peerId);
    }

    await _connectionHub.notifyAndClose(reason: 'closed');

    await _server?.close(force: true);
    _server = null;

    _pendingPeerRequests.clear();
    _pendingPeerDecisions.clear();
    _connectedPeers.clear();
    _pendingIncomingUploads.clear();
    _requestLogs.clear();
    _webPin = '';
    _pinGuard.clear();

    _emitPendingPeerRequests();
    _emitConnectedPeers();
    _emitIncomingUploadRequests();
    _update(_state.copyWith(running: false, token: '', pin: ''));
  }

  Future<int> offerFilesToPeers({required List<String> filePaths, required List<String> peerIds}) async {
    if (!_state.running) {
      return 0;
    }

    var offered = 0;
    final uniquePeers = peerIds.toSet();
    for (final peerId in uniquePeers) {
      if (!_connectedPeers.containsKey(peerId)) {
        continue;
      }

      await _clearOutgoingSession(peerId);

      final sessionId = const Uuid().v4();
      final names = <String>[];
      final filePathsByName = <String, String>{};
      for (final sourcePath in filePaths) {
        final source = File(sourcePath);
        if (!await source.exists()) {
          continue;
        }
        final base = FileUtils.sanitizeFileName(p.basename(sourcePath));
        var displayName = base;
        var suffix = 2;
        while (filePathsByName.containsKey(displayName)) {
          final ext = p.extension(base);
          final stem = ext.isEmpty
              ? base
              : base.substring(0, base.length - ext.length);
          displayName = '$stem ($suffix)$ext';
          suffix++;
        }
        filePathsByName[displayName] = sourcePath;
        names.add(displayName);
        offered++;
      }

      if (names.isEmpty) {
        continue;
      }

      _outgoingSessionsByPeer[peerId] = _WebOutgoingSession(
        id: sessionId,
        filePathsByName: filePathsByName,
        files: names,
        pendingDecision: true,
        active: false,
      );
    }

    return offered;
  }

  bool _isAuthorizedRequest(Request request) {
    return _isTokenValid(_extractBearerToken(request));
  }

  String? _authorizedPeerId(Request request) {
    if (!_isAuthorizedRequest(request)) {
      return null;
    }
    final peerId = request.url.queryParameters['peerId'];
    if (peerId == null || !_connectedPeers.containsKey(peerId)) {
      return null;
    }
    return peerId;
  }

  bool _isTokenValid(String? candidate) {
    if (!_state.running || _state.token.isEmpty) {
      return false;
    }
    if (candidate == null || candidate.isEmpty) {
      return false;
    }
    return _constantTimeEquals(candidate, _state.token);
  }

  String? _extractBearerToken(Request request) {
    final raw = request.headers['authorization'];
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }

    final trimmed = raw.trim();
    if (trimmed.length < 8) {
      return null;
    }

    if (!trimmed.toLowerCase().startsWith('bearer ')) {
      return null;
    }

    final token = trimmed.substring(7).trim();
    return token.isEmpty ? null : token;
  }

  bool _constantTimeEquals(String a, String b) {
    final aBytes = utf8.encode(a);
    final bBytes = utf8.encode(b);
    if (aBytes.length != bBytes.length) {
      return false;
    }

    var diff = 0;
    for (var index = 0; index < aBytes.length; index++) {
      diff |= aBytes[index] ^ bBytes[index];
    }
    return diff == 0;
  }

  bool _isValidPinSession(String cookieHeader) {
    return _pinGuard.isValidSessionCookie(cookieHeader);
  }

  String _renderWebPinGatePage(String version, {bool error = false}) {
    return WebPortalKit.renderPinGate(
      version: version,
      section: 'Web Portal',
      action: '/verify-pin',
      message: 'This web portal is PIN-protected. Enter the PIN to continue.',
      error: error,
    );
  }

  /// Fills the shared page chrome placeholders of assets/web/index.html.
  String _hydratePortalPage(String html, String version) {
    final host = jsonEncode({
      'platform': WebPortalKit.platformName,
      'platformLogo': WebPortalKit.platformLogo(version),
      'orb': WebPortalKit.orb(version),
      'icon': WebPortalKit.iconUrl(version),
    }).replaceAll('</', r'<\/');
    return html
        .replaceFirst('<!--DROPNET:HEAD-->', WebPortalKit.head(title: 'DropNet Web Portal', version: version))
        .replaceFirst('<!--DROPNET:BACKDROP-->', WebPortalKit.backdrop)
        .replaceFirst('<!--DROPNET:HEADER-->', WebPortalKit.header(version: version, section: 'Web Portal'))
        .replaceFirst('<!--DROPNET:FOOTER-->', WebPortalKit.footer(version: version))
        .replaceAll('<!--DROPNET:ORB-->', WebPortalKit.orb(version))
        .replaceAll('<!--DROPNET:PLATFORM_LOGO-->', WebPortalKit.platformLogo(version))
        .replaceAll('<!--DROPNET:PLATFORM-->', WebPortalKit.esc(WebPortalKit.platformName))
        .replaceFirst('<!--DROPNET:HOST-->', '<script>window.__DROPNET_HOST=$host;</script>');
  }

  void approvePeerRequest(String id) {
    final completer = _pendingPeerDecisions[id];
    if (completer != null && !completer.isCompleted) {
      completer.complete(true);
    }
  }

  void rejectPeerRequest(String id) {
    final completer = _pendingPeerDecisions[id];
    if (completer != null && !completer.isCompleted) {
      completer.complete(false);
    }
  }

  void approveIncomingUploadRequest(String id) {
    final payload = _pendingIncomingUploads[id];
    if (payload != null && !payload.decision.isCompleted) {
      payload.decision.complete(true);
    }
  }

  void rejectIncomingUploadRequest(String id) {
    final payload = _pendingIncomingUploads[id];
    if (payload != null && !payload.decision.isCompleted) {
      payload.decision.complete(false);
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
    final index = _history.indexWhere((entry) => _sameHistoryEntry(entry, target));
    if (index < 0) {
      return;
    }
    _history.removeAt(index);
    _historyController.add(List<TransferHistoryEntry>.unmodifiable(_history));
  }

  Future<void> _clearOutgoingSession(String peerId) async {
    _outgoingSessionsByPeer.remove(peerId);
  }

  Future<bool> _queueIncomingUpload({
    required WebPeer peer,
    required String requestedName,
    required List<int> bytes,
    required String kind,
    required String fromIp,
    String? batchId,
    int? batchFileCount,
    int? batchFileIndex,
    int? batchTotalBytes,
  }) async {
    final id = const Uuid().v4();
    final tempDir = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}dropnet_web_pending');
    await tempDir.create(recursive: true);

    final safeBase = p.basename(requestedName.trim().isEmpty ? 'file_${DateTime.now().millisecondsSinceEpoch}' : requestedName);
    final tempPath = FileUtils.safeJoin(tempDir.path, '${id}_$safeBase');
    final tempFile = File(tempPath);
    await tempFile.writeAsBytes(bytes);

    return _queueIncomingUploadFile(
      id: id,
      peer: peer,
      requestedName: safeBase,
      tempFile: tempFile,
      byteCount: bytes.length,
      kind: kind,
      fromIp: fromIp,
      batchId: batchId,
      batchFileCount: batchFileCount,
      batchFileIndex: batchFileIndex,
      batchTotalBytes: batchTotalBytes,
    );
  }

  Future<bool> _queueIncomingUploadFile({
    required String id,
    required WebPeer peer,
    required String requestedName,
    required File tempFile,
    required int byteCount,
    required String kind,
    required String fromIp,
    String? batchId,
    int? batchFileCount,
    int? batchFileIndex,
    int? batchTotalBytes,
  }) async {
    final safeBase = requestedName;
    final tempPath = tempFile.path;

    final request = WebIncomingUploadRequest(
      id: id,
      peerId: peer.id,
      peerName: peer.name,
      ip: peer.ip,
      fileName: safeBase,
      size: byteCount,
      requestedAt: DateTime.now(),
      batchId: batchId,
      batchFileCount: batchFileCount,
      batchFileIndex: batchFileIndex,
      batchTotalBytes: batchTotalBytes,
    );

    bool accepted;
    if (batchId != null && batchId.isNotEmpty && _batchDecisions.containsKey(batchId)) {
      accepted = _batchDecisions[batchId]!;
    } else {
      final decision = Completer<bool>();
      _pendingIncomingUploads[id] = _PendingUploadPayload(request: request, tempPath: tempPath, decision: decision);
      _emitIncomingUploadRequests();

      accepted = await decision.future.timeout(const Duration(minutes: 2), onTimeout: () => false);

      _pendingIncomingUploads.remove(id);
      _emitIncomingUploadRequests();

      if (batchId != null && batchId.isNotEmpty) {
        _batchDecisions[batchId] = accepted;
      }
    }

    if (batchId != null && batchId.isNotEmpty && batchFileIndex != null && batchFileCount != null) {
      if (batchFileIndex >= batchFileCount) {
        _batchDecisions.remove(batchId);
      }
    }

    if (!accepted) {
      if (await tempFile.exists()) {
        await tempFile.delete();
      }
      return false;
    }

    final targetDir = await _resolveWritableIncomingDirectory();
    final targetPath = FileUtils.resolveReceivedFileSavePath(
      saveDir: targetDir.path,
      fileName: safeBase,
      categorize: _categorizeFiles,
    );
    final targetFile = File(targetPath);
    await targetFile.parent.create(recursive: true);
    if (await targetFile.exists()) {
      await targetFile.delete();
    }
    await _moveFileWithFallback(tempFile, targetFile);

    _appendRequestLog(
      kind: kind,
      fileName: safeBase,
      size: byteCount,
      from: fromIp,
      status: 'received',
    );
    _appendHistory(
      fileName: safeBase,
      size: byteCount,
      deviceName: peer.name,
      direction: TransferDirection.received,
      status: TransferStatus.completed,
      duration: DateTime.now().difference(request.requestedAt),
      localPath: targetPath,
    );
    final completedTransfer = TransferModel(
      id: id,
      fileName: safeBase,
      size: byteCount,
      progress: 1.0,
      speed: 0.0,
      status: TransferStatus.completed,
      deviceName: peer.name,
      startedAt: request.requestedAt,
      direction: TransferDirection.received,
      localPath: targetPath,
      sessionId: batchId,
      sessionFileCount: batchFileCount,
      sessionFileIndex: batchFileIndex,
      sessionTotalBytes: batchTotalBytes,
    );
    _completedWebTransferController.add(completedTransfer);
    return true;
  }

  Future<void> _moveFileWithFallback(File source, File target) async {
    try {
      await source.rename(target.path);
      return;
    } on FileSystemException {
      // Some platforms/storage providers cannot rename across volumes.
    }

    await source.copy(target.path);
    if (await source.exists()) {
      await source.delete();
    }
  }

  Future<Directory> _resolveWritableIncomingDirectory() async {
    final normalizedRoot = _rootDirectory.trim();
    if (normalizedRoot.isNotEmpty) {
      final preferred = Directory(normalizedRoot);
      try {
        await preferred.create(recursive: true);
        return preferred;
      } catch (_) {}
    }

    Directory fallbackBase;
    try {
      fallbackBase = await getApplicationDocumentsDirectory();
    } catch (_) {
      fallbackBase = Directory.systemTemp;
    }

    final fallback = Directory(fallbackBase.path);
    await fallback.create(recursive: true);
    return fallback;
  }

  String _generateToken() {
    return base64Url.encode(utf8.encode(const Uuid().v4())).replaceAll('=', '').substring(0, 12);
  }

  Future<String> _resolveLocalIp() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    final candidates = <({String name, String ip})>[];
    for (final iface in interfaces) {
      for (final address in iface.addresses) {
        final ip = address.address.trim();
        if (address.isLoopback) continue;
        final octets = address.rawAddress;
        if (octets[0] == 169 && octets[1] == 254) continue; // link-local
        if (ip == '0.0.0.0') continue;
        candidates.add((name: iface.name.toLowerCase(), ip: ip));
      }
    }
    if (candidates.isEmpty) return '127.0.0.1';
    // Score: prefer Wi-Fi > Ethernet > other.
    int score(String name) {
      if (name.contains('wi-fi') ||
          name.contains('wifi') ||
          name.contains('wireless') ||
          name.contains('wlan')) {
        return 300;
      }
      if (name.contains('ethernet') || name.contains('eth')) return 200;
      return 0;
    }
    candidates.sort((a, b) => score(b.name).compareTo(score(a.name)));
    return candidates.first.ip;
  }

  Future<List<String>> _collectAllLocalIps({required String primary}) async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    final seen = <String>{};
    final result = <String>[];
    if (_isUsableIpv4(primary)) {
      seen.add(primary);
      result.add(primary);
    }
    for (final iface in interfaces) {
      for (final address in iface.addresses) {
        final ip = address.address.trim();
        if (address.isLoopback || !_isUsableIpv4(ip) || seen.contains(ip)) {
          continue;
        }
        seen.add(ip);
        result.add(ip);
      }
    }
    if (result.isEmpty && primary.isNotEmpty) {
      result.add(primary);
    }
    return result;
  }

  bool _isUsableIpv4(String value) {
    if (value.isEmpty || value == '0.0.0.0') return false;
    final address = InternetAddress.tryParse(value);
    if (address == null || address.type != InternetAddressType.IPv4) {
      return false;
    }
    final octets = address.rawAddress;
    if (octets[0] == 127) return false;
    if (octets[0] == 169 && octets[1] == 254) return false;
    return true;
  }

  void _update(WebShareState state) {
    _state = state;
    _controller.add(_state);
  }

  void _appendRequestLog({
    required String kind,
    required String fileName,
    required int size,
    required String from,
    required String status,
  }) {
    _requestLogs.insert(0, {
      'kind': kind,
      'fileName': fileName,
      'size': size,
      'from': from,
      'status': status,
      'at': DateTime.now().toIso8601String(),
    });
    if (_requestLogs.length > 100) {
      _requestLogs.removeLast();
    }
  }

  void _appendHistory({
    required String fileName,
    required int size,
    required String deviceName,
    required TransferDirection direction,
    required TransferStatus status,
    required Duration duration,
    String? localPath,
  }) {
    _history.insert(
      0,
      TransferHistoryEntry(
        fileName: fileName,
        size: size,
        date: DateTime.now(),
        deviceName: deviceName,
        status: status,
        duration: duration,
        direction: direction,
        localPath: localPath,
      ),
    );
    if (_history.length > 400) {
      _history.removeLast();
    }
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

  String _remoteIp(Request request) {
    final info = request.context['shelf.io.connection_info'];
    if (info is HttpConnectionInfo) {
      return info.remoteAddress.address;
    }
    return 'unknown';
  }

  void _emitPendingPeerRequests() {
    _pendingPeerRequestsController.add(List<WebPeerConnectRequest>.unmodifiable(_pendingPeerRequests.values.toList()));
  }

  void _emitConnectedPeers() {
    _connectedPeersController.add(List<WebPeer>.unmodifiable(_connectedPeers.values.toList()));
  }

  void _emitIncomingUploadRequests() {
    _incomingUploadRequestsController.add(
      List<WebIncomingUploadRequest>.unmodifiable(_pendingIncomingUploads.values.map((item) => item.request).toList()),
    );
  }

  String _normalizePeerName(String raw) {
    final value = raw.trim();
    if (value.isEmpty) {
      return 'Web Peer';
    }

    final buildPattern = RegExp(r'Android\s[\d.]+;\s*([^;\)]+?)\s+Build\/', caseSensitive: false);
    final buildMatch = buildPattern.firstMatch(value);
    if (buildMatch != null) {
      final modelPart = (buildMatch.group(1) ?? '').trim();
      final token = _extractDeviceToken(modelPart);
      if (token.isNotEmpty) {
        return token;
      }
      if (modelPart.isNotEmpty) {
        return modelPart;
      }
    }

    return value;
  }

  String _extractDeviceToken(String raw) {
    final segments = raw.split(RegExp(r'[\s,_-]+')).where((part) => part.isNotEmpty);
    for (final part in segments) {
      if (RegExp(r'^[A-Za-z]\d{2,}[A-Za-z0-9]*$').hasMatch(part)) {
        return part;
      }
    }
    return '';
  }

  Future<void> dispose() async {
    await stop();
    await _historyController.close();
    await _incomingUploadRequestsController.close();
    await _pendingPeerRequestsController.close();
    await _connectedPeersController.close();
    await _completedWebTransferController.close();
    await _controller.close();
  }
}

class _WebDigestSink implements Sink<Digest> {
  Digest? _digest;
  Digest get digest => _digest!;

  @override
  void add(Digest data) => _digest = data;

  @override
  void close() {}
}
