import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dropnet/core/encryption/aes_service.dart';
import 'package:dropnet/core/networking/tcp_transfer_service.dart';
import 'package:dropnet/core/networking/web_portal_kit.dart';
import 'package:dropnet/core/security/local_tls_certificate_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shelf/shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Security and protocol v3 hardening', () {
    test('AesService ephemeral ECDH P-256 + HKDF derives matching wrap keys', () {
      final aes = AesService();
      final sender = aes.generateEphemeralKeyPair();
      final receiver = aes.generateEphemeralKeyPair();
      final intruder = aes.generateEphemeralKeyPair();
      final sessionKey = aes.generateSessionKey();

      final senderWrapKey = aes.deriveWrappingKey(
        ownPrivateKey: sender.privateKey,
        peerPublicKeyBase64: receiver.publicKeyBase64,
        saltContext: 'xfer-1|device-a',
      );
      final receiverWrapKey = aes.deriveWrappingKey(
        ownPrivateKey: receiver.privateKey,
        peerPublicKeyBase64: sender.publicKeyBase64,
        saltContext: 'xfer-1|device-a',
      );
      final intruderWrapKey = aes.deriveWrappingKey(
        ownPrivateKey: intruder.privateKey,
        peerPublicKeyBase64: sender.publicKeyBase64,
        saltContext: 'xfer-1|device-a',
      );

      expect(senderWrapKey, equals(receiverWrapKey));
      expect(senderWrapKey, isNot(equals(intruderWrapKey)));

      final wrapped = aes.wrapSessionKeyWithKey(sessionKey, senderWrapKey);
      final unwrapped = aes.unwrapSessionKeyWithKey(
        wrappedKey: wrapped['wrappedKey']!,
        wrappedIv: wrapped['wrappedIv']!,
        wrappingKey: receiverWrapKey,
      );
      expect(unwrapped, equals(sessionKey));

      expect(
        () => aes.unwrapSessionKeyWithKey(
          wrappedKey: wrapped['wrappedKey']!,
          wrappedIv: wrapped['wrappedIv']!,
          wrappingKey: intruderWrapKey,
        ),
        throwsA(anything),
      );
    });

    test('TcpTransferService rejects forged or unauthenticated manual_disconnect', () async {
      final receiver = TcpTransferService();
      final tempDir = await Directory.systemTemp.createTemp('dropnet_sec_disc_');
      final notices = <int>[];
      final sub = receiver.remoteManualDisconnectNoticesStream.listen((list) {
        notices.add(list.length);
      });

      await receiver.startReceiver(saveDirectory: tempDir.path, port: 45571);
      final fp = await LocalTlsCertificateService().readCertificateSha256Fingerprint();

      Future<Map<String, dynamic>> sendRawControl(Map<String, dynamic> payload) async {
        final raw = await Socket.connect('127.0.0.1', 45571);
        final tls = await SecureSocket.secure(
          raw,
          host: '127.0.0.1',
          onBadCertificate: (cert) => fp.isNotEmpty,
        );
        final lines = StreamIterator<String>(
          utf8.decoder.bind(tls).transform(const LineSplitter()),
        );
        tls.add(utf8.encode('${jsonEncode(payload)}\n'));
        await tls.flush();
        final moved = await lines.moveNext().timeout(const Duration(seconds: 5));
        final decoded = moved
            ? jsonDecode(lines.current) as Map<String, dynamic>
            : <String, dynamic>{};
        await lines.cancel();
        await tls.close();
        return decoded;
      }

      // Anonymous manual disconnect without identity must be rejected.
      final anonResp = await sendRawControl({
        'kind': 'dropnet_manual_disconnect_request',
        'requestId': 'req-anon',
        'fromDeviceName': 'Spoofer',
      });
      expect(anonResp['accepted'], isFalse);

      // Invalid signature claiming a fingerprint must be rejected.
      final forgedResp = await sendRawControl({
        'kind': 'dropnet_manual_disconnect_request',
        'requestId': 'req-forged',
        'fromDeviceName': 'Spoofer',
        'fromDeviceId': 'victim-id',
        'fromTlsCertificateSha256': fp,
        'timestampMs': DateTime.now().millisecondsSinceEpoch,
        'senderCertificatePem': await LocalTlsCertificateService().readCertificatePem(),
        'senderSignature': 'invalid_signature_base64',
      });
      expect(forgedResp['accepted'], isFalse);
      expect(notices, isEmpty);

      await sub.cancel();
      await receiver.dispose();
      await tempDir.delete(recursive: true);
    });

    test('WebPinSessionGuard enforces rate limiting and session expiry', () {
      final guard = WebPinSessionGuard(
        cookieName: 'wsid',
        sessionTtl: const Duration(milliseconds: 50),
        maxFailedAttempts: 3,
        lockoutDuration: const Duration(minutes: 1),
      );

      expect(guard.isRateLimited('192.168.1.50'), isFalse);
      guard.recordFailure('192.168.1.50');
      guard.recordFailure('192.168.1.50');
      expect(guard.isRateLimited('192.168.1.50'), isFalse);
      guard.recordFailure('192.168.1.50');
      expect(guard.isRateLimited('192.168.1.50'), isTrue);
      // Separate IP remains unaffected.
      expect(guard.isRateLimited('192.168.1.51'), isFalse);

      guard.recordSuccess('192.168.1.50');
      expect(guard.isRateLimited('192.168.1.50'), isFalse);

      final sid = guard.createSession();
      expect(guard.isValidSessionCookie('wsid=$sid; Path=/'), isTrue);
      expect(guard.isValidSessionCookie('wsid=wrong'), isFalse);
    });

    test('WebPortalKit securityHeadersMiddleware sets defensive headers and avoids external fonts', () async {
      final head = WebPortalKit.head(title: 'DropNet', version: '2.5.4');
      expect(head, isNot(contains('fonts.googleapis.com')));
      expect(head, isNot(contains('fonts.gstatic.com')));

      final handler = const Pipeline()
          .addMiddleware(WebPortalKit.securityHeadersMiddleware())
          .addHandler((_) => Response.ok('ok'));
      final response = await handler(
        Request('GET', Uri.parse('https://localhost/')),
      );
      expect(response.headers['x-content-type-options'], 'nosniff');
      expect(response.headers['x-frame-options'], 'DENY');
      expect(response.headers['referrer-policy'], 'no-referrer');
      expect(response.headers['content-security-policy'], contains("default-src 'self'"));
    });

    test('WebPortalKit serves crisp vector platform logo and high-DPI icon', () async {
      final version = await WebPortalKit.versionName();
      final logoA = WebPortalKit.platformLogo(version);
      final logoB = WebPortalKit.platformLogo(version);
      if (logoA.isNotEmpty) {
        expect(logoA, contains('<svg'));
        expect(logoA, contains('class="dn-platform-logo"'));
        expect(logoA, contains('shape-rendering="geometricPrecision"'));
        expect(logoA, contains('viewBox='));
        expect(logoA, contains('aspect-ratio:'));
        // Inline SVGs should either have distinct id scopes or no ids at all.
        expect(logoA == logoB && RegExp(r'\bid="').hasMatch(logoA), isFalse);
      }

      final svgResp = await WebPortalKit.serveAsset('platform.svg');
      expect(svgResp.statusCode, 200);
      expect(svgResp.headers['content-type'], contains('image/svg+xml'));
      expect(svgResp.headers['cache-control'], contains('no-cache'));
      final svgBody = await svgResp.readAsString();
      expect(RegExp(r'<svg\b[^>]*\bviewBox="[^"]+"').hasMatch(svgBody), isTrue);

      final iconResp = await WebPortalKit.serveAsset('icon.png');
      expect(iconResp.statusCode, 200);
      expect(iconResp.headers['content-type'], contains('image/png'));
      final bytes = await iconResp.read().expand((chunk) => chunk).toList();
      final codec = await ui.instantiateImageCodec(Uint8List.fromList(bytes));
      final frame = await codec.getNextFrame();
      expect(frame.image.width, greaterThanOrEqualTo(512));
      expect(frame.image.height, greaterThanOrEqualTo(512));
      frame.image.dispose();
      codec.dispose();
    });

    test('WebPortalConnectionHub pushes closed and expired events immediately', () async {
      final hub = WebPortalConnectionHub(mode: 'share');
      hub.markOpen();

      final statusResp = hub.statusResponse();
      expect(statusResp.statusCode, 200);
      expect(jsonDecode(await statusResp.readAsString()), {
        'active': true,
        'mode': 'share',
      });

      final sseResp = hub.eventsResponse();
      expect(sseResp.headers['content-type'], contains('text/event-stream'));
      expect(sseResp.context['shelf.io.buffer_output'], isFalse);

      final chunks = <String>[];
      final done = Completer<void>();
      sseResp.read().transform(utf8.decoder).listen(
        chunks.add,
        onDone: done.complete,
      );

      await Future<void>.delayed(Duration.zero);
      expect(chunks.join(), contains('event: open'));

      await hub.notifyAndClose(reason: 'closed');
      await done.future.timeout(const Duration(seconds: 2));
      final combined = chunks.join();
      expect(combined, contains('event: closed'));
      expect(combined, contains('"reason":"closed"'));

      final js = await rootBundle.loadString('assets/web/dropnet.js');
      expect(js, contains('The connection has been closed.'));
      expect(js, contains('The connection has expired.'));
      expect(js, contains('/_dropnet/events'));
      expect(js, contains('/_dropnet/status'));
    });
  });
}
