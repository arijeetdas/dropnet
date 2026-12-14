import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dropnet/core/networking/temporary_link_share_service.dart';
import 'package:dropnet/core/networking/web_server_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Portal instant close & expiry notifications', () {
    test('TemporaryLinkShareService pushes closed on manual stop and expired on TTL', () async {
      final tempDir = await Directory.systemTemp.createTemp('dropnet-sse-share-');
      final sample = File('${tempDir.path}${Platform.pathSeparator}doc.txt');
      await sample.writeAsString('hello');

      final service = TemporaryLinkShareService();

      try {
        await service.start(
          filePaths: [sample.path],
          host: '127.0.0.1',
          deviceName: 'TestHost',
          platformLabel: 'Windows',
          idSuffix: '1234',
        );

        final client = HttpClient()
          ..badCertificateCallback = (_, _, _) => true;
        try {
          final req = await client.getUrl(
            Uri.parse('https://127.0.0.1:${service.currentState.port}/_dropnet/events'),
          );
          final resp = await req.close();
          expect(resp.statusCode, 200);

          final buffer = StringBuffer();
          final gotOpen = Completer<void>();
          final done = Completer<void>();
          resp.transform(utf8.decoder).listen(
            (chunk) {
              buffer.write(chunk);
              if (!gotOpen.isCompleted && buffer.toString().contains('event: open')) {
                gotOpen.complete();
              }
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );

          await gotOpen.future.timeout(const Duration(seconds: 2));
          await service.stop();
          await done.future.timeout(const Duration(seconds: 2));

          final events = buffer.toString();
          expect(events, contains('event: closed'));
          expect(events, contains('"reason":"closed"'));
        } finally {
          client.close(force: true);
        }

        await service.start(
          filePaths: [sample.path],
          host: '127.0.0.1',
          deviceName: 'TestHost',
          platformLabel: 'Windows',
          idSuffix: '1234',
          ttl: const Duration(milliseconds: 120),
          expiryCloseGrace: const Duration(milliseconds: 250),
        );

        final ttlClient = HttpClient()
          ..badCertificateCallback = (_, _, _) => true;
        try {
          final req = await ttlClient.getUrl(
            Uri.parse('https://127.0.0.1:${service.currentState.port}/_dropnet/events'),
          );
          final resp = await req.close();
          final body = await resp.transform(utf8.decoder).join().timeout(
                const Duration(seconds: 3),
              );
          expect(body, contains('event: closed'));
          expect(body, contains('"reason":"expired"'));

          // After expiryCloseGrace (5s in production, 250ms in test), the
          // temporary server closes itself automatically.
          await Future<void>.delayed(const Duration(milliseconds: 400));
          expect(service.currentState.running, isFalse);
        } finally {
          ttlClient.close(force: true);
        }
      } finally {
        await service.dispose();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('WebServerService pushes closed on manual stop', () async {
      final tempDir = await Directory.systemTemp.createTemp('dropnet-sse-portal-');
      final web = WebServerService();

      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();

      try {
        await web.start(
          rootDirectory: tempDir.path,
          hostDeviceName: 'TestPortal',
          port: port,
        );

        final client = HttpClient()
          ..badCertificateCallback = (_, _, _) => true;
        try {
          final req = await client.getUrl(
            Uri.parse('https://127.0.0.1:$port/_dropnet/events'),
          );
          final resp = await req.close();
          expect(resp.statusCode, 200);

          final buffer = StringBuffer();
          final gotOpen = Completer<void>();
          final done = Completer<void>();
          resp.transform(utf8.decoder).listen(
            (chunk) {
              buffer.write(chunk);
              if (!gotOpen.isCompleted && buffer.toString().contains('event: open')) {
                gotOpen.complete();
              }
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );

          await gotOpen.future.timeout(const Duration(seconds: 2));
          await web.stop();
          await done.future.timeout(const Duration(seconds: 2));

          final events = buffer.toString();
          expect(events, contains('event: closed'));
          expect(events, contains('"reason":"closed"'));
        } finally {
          client.close(force: true);
        }
      } finally {
        await web.dispose();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });
}
