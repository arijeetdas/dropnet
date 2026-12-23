import 'dart:async';
import 'dart:io';

import 'package:dropnet/app.dart';
import 'package:dropnet/core/engine/dart_fallback_network_engine.dart';
import 'package:dropnet/core/engine/dropnet_engine_provider.dart';
import 'package:dropnet/core/networking/discovery_service.dart';
import 'package:dropnet/core/networking/tcp_transfer_service.dart';
import 'package:dropnet/core/networking/web_server_service.dart';
import 'package:dropnet/core/state/app_state.dart';
import 'package:dropnet/core/storage/history_database_service.dart';
import 'package:dropnet/features/receive/incoming_requests_screen.dart';
import 'package:dropnet/features/receive/incoming_transfer_request_presenter.dart';
import 'package:dropnet/features/receive/widgets/incoming_transfer_request_view.dart';
import 'package:dropnet/models/device_model.dart';
import 'package:dropnet/models/transfer_model.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  group('IncomingTransferRequest presenter & shared UI', () {
    test('appToApp and webToApp produce consistent detail structure and parity', () {
      final now = DateTime(2026, 12, 14, 20, 30);
      final appReq = IncomingTransferRequest(
        id: 'app-1',
        fileName: 'project-specs.pdf',
        size: 4 * 1024 * 1024,
        fromAddress: '192.168.1.42',
        fromDeviceName: 'Pixel 9 Pro',
        requestedAt: now,
        batchId: 'b1',
        batchFileCount: 3,
        batchIndex: 0,
        batchTotalBytes: 12 * 1024 * 1024,
      );
      final webReq = WebIncomingUploadRequest(
        id: 'web-1',
        peerId: 'peer-1',
        peerName: 'Chrome macOS',
        ip: '192.168.1.88',
        fileName: 'project-specs.pdf',
        size: 4 * 1024 * 1024,
        requestedAt: now.add(const Duration(seconds: 1)),
        batchId: 'b2',
        batchFileCount: 3,
        batchFileIndex: 1,
        batchTotalBytes: 12 * 1024 * 1024,
      );

      final appData = IncomingTransferRequestViewData.fromAppRequest(
        appReq,
        destinationDirectory: '/storage/emulated/0/Download/DropNet',
      );
      final webData = IncomingTransferRequestViewData.fromWebRequest(
        webReq,
        destinationDirectory: '/storage/emulated/0/Download/DropNet',
        hasWebPin: true,
      );

      expect(appData.channelLabel, 'App to App');
      expect(webData.channelLabel, 'Web to App');
      expect(appData.details.map((d) => d.label).toList(),
          webData.details.map((d) => d.label).toList());
      expect(appData.headline, webData.headline);
      expect(appData.payloadTitle, webData.payloadTitle);
      expect(appData.payloadSubtitle, webData.payloadSubtitle);
      expect(appData.batchBannerText, webData.batchBannerText);
    });

    test('buildUnifiedQueue merges and orders app and web requests chronologically', () {
      final t1 = DateTime(2026, 12, 14, 20, 0, 1);
      final t2 = DateTime(2026, 12, 14, 20, 0, 2);
      final state = AppState.initial().copyWith(
        pendingIncomingRequests: [
          IncomingTransferRequest(
            id: 'a2',
            fileName: 'second.zip',
            size: 512,
            fromAddress: '192.168.1.10',
            fromDeviceName: 'Laptop',
            requestedAt: t2,
          ),
        ],
        pendingWebIncomingUploads: [
          WebIncomingUploadRequest(
            id: 'w1',
            peerId: 'p1',
            peerName: 'Edge Windows',
            ip: '192.168.1.11',
            fileName: 'first.png',
            size: 1024,
            requestedAt: t1,
          ),
        ],
      );

      final queue = IncomingTransferRequestLogic.buildUnifiedQueue(state);
      expect(queue.length, 2);
      expect(queue[0].viewData.channel, IncomingTransferChannel.webToApp);
      expect(queue[1].viewData.channel, IncomingTransferChannel.appToApp);
    });

    testWidgets('shared view renders App-to-App and Web-to-App without overflow on mobile and desktop', (tester) async {
      final appData = IncomingTransferRequestViewData.fromAppRequest(
        IncomingTransferRequest(
          id: 'app-1',
          fileName: 'vacation-album.zip',
          size: 48 * 1024 * 1024,
          fromAddress: '192.168.1.42',
          fromDeviceName: 'Pixel 9 Pro',
          requestedAt: DateTime(2026, 12, 14, 20, 0),
          batchFileCount: 4,
          batchIndex: 0,
          batchTotalBytes: 120 * 1024 * 1024,
        ),
        destinationDirectory: '/storage/emulated/0/Download/DropNet',
      );
      final webData = IncomingTransferRequestViewData.fromWebRequest(
        WebIncomingUploadRequest(
          id: 'web-1',
          peerId: 'p1',
          peerName: 'Safari macOS',
          ip: '192.168.1.77',
          fileName: 'design-review.pdf',
          size: 18 * 1024 * 1024,
          requestedAt: DateTime(2026, 12, 14, 20, 1),
        ),
        destinationDirectory: 'C:\\Users\\Demo\\Downloads\\DropNet',
        hasWebPin: true,
      );

      for (final size in const [Size(412, 892), Size(1120, 740)]) {
        await tester.binding.setSurfaceSize(size);
        for (final data in [appData, webData]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.teal),
              home: Scaffold(
                body: IncomingTransferRequestView(
                  data: data,
                  remainingSeconds: data.supportsCountdownTimeout ? 45 : null,
                  totalTimeoutSeconds: data.supportsCountdownTimeout ? 60 : null,
                  onAccept: () {},
                  onReject: () {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text(data.channelLabel), findsOneWidget);
          expect(find.text(data.senderName), findsOneWidget);
          expect(find.text(data.acceptLabel), findsOneWidget);
          expect(find.text(data.rejectLabel), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      }
      await tester.binding.setSurfaceSize(null);
    });

    testWidgets('IncomingRequestsScreen renders unified queue of app and web requests', (tester) async {
      final state = AppState.initial().copyWith(
        downloadDirectory: '/downloads/DropNet',
        pendingIncomingRequests: [
          IncomingTransferRequest(
            id: 'r1',
            fileName: 'report.pdf',
            size: 1024,
            fromAddress: '192.168.1.10',
            fromDeviceName: 'Galaxy S25',
            requestedAt: DateTime.now(),
          ),
        ],
        pendingWebIncomingUploads: [
          WebIncomingUploadRequest(
            id: 'w1',
            peerId: 'p1',
            peerName: 'Firefox Linux',
            ip: '192.168.1.15',
            fileName: 'archive.zip',
            size: 4096,
            requestedAt: DateTime.now(),
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appControllerProvider.overrideWith(() => _FixedStateController(state)),
          ],
          child: const MaterialApp(home: IncomingRequestsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('App to App'), findsOneWidget);
      expect(find.text('Web to App'), findsOneWidget);
      expect(find.text('Galaxy S25'), findsOneWidget);
      expect(find.text('Firefox Linux'), findsOneWidget);
    });

    testWidgets(
      'DropNetApp retries and shows IncomingTransferRequestView when a request arrives before startup routing completes',
      (tester) async {
        await tester.runAsync(() async {
          sqfliteFfiInit();
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
          final tempRoot = Directory.systemTemp.createTempSync(
            'dropnet_incoming_boot_test_',
          );
          final cacheDir = Directory(
            '${tempRoot.path}${Platform.pathSeparator}cache',
          )..createSync(recursive: true);
          final supportDir = Directory(
            '${tempRoot.path}${Platform.pathSeparator}support',
          )..createSync(recursive: true);
          final docsDir = Directory(
            '${tempRoot.path}${Platform.pathSeparator}docs',
          )..createSync(recursive: true);
          final dlDir = Directory(
            '${tempRoot.path}${Platform.pathSeparator}downloads',
          )..createSync(recursive: true);

          final originalPathProvider = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _TestPathProviderPlatform(
            tempPath: cacheDir.path,
            supportPath: supportDir.path,
            docsPath: docsDir.path,
            downloadsPath: dlDir.path,
          );

          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, (MethodCall call) async {
            if (call.method == 'getTemporaryDirectory') {
              return cacheDir.path;
            }
            if (call.method == 'getApplicationSupportDirectory') {
              return supportDir.path;
            }
            if (call.method == 'getApplicationDocumentsDirectory') {
              return docsDir.path;
            }
            if (call.method == 'getDownloadsDirectory') {
              return dlDir.path;
            }
            return null;
          });

          final historyDb = HistoryDatabaseService(
            databaseFactory: databaseFactoryFfi,
            databasePathResolver: () async => inMemoryDatabasePath,
          );

          try {
            SharedPreferences.setMockInitialValues({
              'onboarding.completed': true,
              'settings.downloadDirectory': dlDir.path,
              'receive.categorizeReceivedFiles': false,
            });

            final mockDiscovery = _MockDiscoveryService();
            final mockTcp = _MockTcpTransferService();
            await tester.pumpWidget(
              ProviderScope(
                overrides: [
                  discoveryServiceProvider.overrideWithValue(mockDiscovery),
                  tcpTransferServiceProvider.overrideWithValue(mockTcp),
                  networkEngineProvider.overrideWithValue(
                    DartFallbackNetworkEngine(
                      discovery: mockDiscovery,
                      transfer: mockTcp,
                    ),
                  ),
                  historyDatabaseServiceProvider.overrideWithValue(historyDb),
                ],
                child: const DropNetApp(),
              ),
            );

            // Wait for bootstrap() -> _setupStreamSubscribers() -> onListen to emit
            // the incoming request and for DropNetApp's modal coordinator to present it.
            bool dialogShown = false;
            for (int i = 0; i < 100; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 100));
              await tester.pump();
              if (find.byType(IncomingTransferRequestView).evaluate().isNotEmpty) {
                dialogShown = true;
                break;
              }
            }

            expect(
              dialogShown,
              isTrue,
              reason:
                  'Early incoming request should be retried and presented after startup completes.',
            );
            expect(find.text('early-startup.pdf'), findsOneWidget);
            expect(find.text('Pixel 9 Pro'), findsOneWidget);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            await Future<void>.delayed(const Duration(milliseconds: 250));
            debugDefaultTargetPlatformOverride = null;
            PathProviderPlatform.instance = originalPathProvider;
            await historyDb.close();
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(pathChannel, null);
            addTearDown(() async {
              if (tempRoot.existsSync()) {
                try {
                  tempRoot.deleteSync(recursive: true);
                } catch (_) {}
              }
            });
          }
        });
      },
    );
  });
}

class _MockDiscoveryService extends DiscoveryService {
  @override
  Future<void> start() async {}
  @override
  Future<void> updateDeviceNumber(int newNumber) async {}
  @override
  Future<String> ensureLocalTlsCertificateSha256() async => 'test-fingerprint';
  @override
  Future<void> updatePairingModeEnabled(bool enabled) async {}
  @override
  Future<void> updateCustomDeviceType(dynamic type) async {}
  @override
  Stream<List<DeviceModel>> get devicesStream => const Stream.empty();
  @override
  String get deviceName => 'TestHost';
  @override
  String get manufacturerTag => '';
  @override
  String get platformTag => 'Windows';
  @override
  String get deviceId => 'test-host-id';
  @override
  String get localTlsCertificateSha256 => 'test-fingerprint';
  @override
  Future<String> getLocalIp({String? preferredPeerIp}) async => '127.0.0.1';
  @override
  Future<List<String>> getAllLocalIps() async => ['127.0.0.1'];
}

class _MockTcpTransferService extends TcpTransferService {
  late final StreamController<List<IncomingTransferRequest>> _controller =
      StreamController<List<IncomingTransferRequest>>.broadcast(
        onListen: () {
          scheduleMicrotask(() {
            if (!_controller.isClosed) {
              _controller.add([
                IncomingTransferRequest(
                  id: 'early-1',
                  fileName: 'early-startup.pdf',
                  size: 2048 * 1024,
                  fromAddress: '192.168.1.42',
                  fromDeviceName: 'Pixel 9 Pro',
                  requestedAt: DateTime.now(),
                ),
              ]);
            }
          });
        },
      );

  @override
  Future<void> startReceiver({
    required String saveDirectory,
    int port = 45455,
    bool categorizeFiles = true,
  }) async {}
  @override
  Future<void> stopReceiver() async {
    await _controller.close();
  }
  @override
  Stream<List<TransferModel>> get activeTransfersStream => const Stream.empty();
  @override
  Stream<TransferModel> get completedTransfersStream => const Stream.empty();
  @override
  Stream<List<IncomingTransferRequest>> get incomingRequestsStream =>
      _controller.stream;
  @override
  Stream<List<IncomingPairingRequest>> get incomingPairingRequestsStream =>
      const Stream.empty();
}

class _FixedStateController extends AppController {
  _FixedStateController(this._fixed);
  final AppState _fixed;

  @override
  AppState build() => _fixed;
}

class _TestPathProviderPlatform extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _TestPathProviderPlatform({
    required this.tempPath,
    required this.supportPath,
    required this.docsPath,
    required this.downloadsPath,
  });

  final String tempPath;
  final String supportPath;
  final String docsPath;
  final String downloadsPath;

  @override
  Future<String?> getTemporaryPath() async => tempPath;

  @override
  Future<String?> getApplicationSupportPath() async => supportPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => docsPath;

  @override
  Future<String?> getDownloadsPath() async => downloadsPath;
}
