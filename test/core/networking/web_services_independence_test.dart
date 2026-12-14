import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dropnet/core/networking/discovery_service.dart';
import 'package:dropnet/core/state/app_state.dart';

class _FakeDiscoveryService extends DiscoveryService {
  _FakeDiscoveryService();

  @override
  Future<String> getLocalIp({String? preferredPeerIp}) async {
    return '127.0.0.1';
  }
}

void main() {
  group('Web services mutual exclusion', () {
    late Directory rootDir;
    late File sample;
    late ProviderContainer container;
    late AppController controller;

    setUp(() async {
      rootDir = await Directory.systemTemp.createTemp('dropnet-web-test-');
      sample = File('${rootDir.path}${Platform.pathSeparator}sample.txt');
      await sample.writeAsString('hello dropnet');

      container = ProviderContainer(
        overrides: [
          discoveryServiceProvider.overrideWithValue(_FakeDiscoveryService()),
        ],
      );
      controller = container.read(appControllerProvider.notifier);
    });

    tearDown(() async {
      await controller.stopTemporaryLinkShare();
      await controller.stopWebShare();
      container.dispose();
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    test(
      'starting temporary share is blocked when web server is running',
      () async {
        await controller.startWebShare();
        expect(container.read(appControllerProvider).webState.running, isTrue);

        await expectLater(
          () => controller.startTemporaryLinkShare(
            filePaths: <String>[sample.path],
          ),
          throwsA(isA<StateError>()),
        );

        expect(container.read(appControllerProvider).webState.running, isTrue);
        expect(
          container.read(appControllerProvider).tempLinkShare.running,
          isFalse,
        );
      },
    );

    test(
      'starting web server is blocked when temporary share is running',
      () async {
        await controller.startTemporaryLinkShare(
          filePaths: <String>[sample.path],
        );
        expect(
          container.read(appControllerProvider).tempLinkShare.running,
          isTrue,
        );

        await expectLater(
          () => controller.startWebShare(),
          throwsA(isA<StateError>()),
        );

        expect(
          container.read(appControllerProvider).tempLinkShare.running,
          isTrue,
        );
        expect(container.read(appControllerProvider).webState.running, isFalse);
      },
    );

    test(
      'startTemporaryLinkShare can replace running web server when requested',
      () async {
        await controller.startWebShare();
        expect(container.read(appControllerProvider).webState.running, isTrue);

        await controller.startTemporaryLinkShare(
          filePaths: <String>[sample.path],
          stopWebShareIfRunning: true,
        );

        expect(container.read(appControllerProvider).webState.running, isFalse);
        expect(
          container.read(appControllerProvider).tempLinkShare.running,
          isTrue,
        );
      },
    );

    test(
      'startWebShare can replace running temporary share when requested',
      () async {
        await controller.startTemporaryLinkShare(
          filePaths: <String>[sample.path],
        );
        expect(
          container.read(appControllerProvider).tempLinkShare.running,
          isTrue,
        );

        await controller.startWebShare(stopTemporaryShareIfRunning: true);

        expect(
          container.read(appControllerProvider).tempLinkShare.running,
          isFalse,
        );
        expect(container.read(appControllerProvider).webState.running, isTrue);
      },
    );
  });
}
