import 'package:dropnet/core/state/app_state.dart';
import 'package:dropnet/features/transfers/transfer_session_presenter.dart';
import 'package:dropnet/features/transfers/transfer_session_screen.dart';
import 'package:dropnet/features/transfers/widgets/cancel_transfer_dialog.dart';
import 'package:dropnet/features/transfers/widgets/transfer_session_view.dart';
import 'package:dropnet/models/transfer_model.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('TransferSessionPresenter & TransferSessionView', () {
    test('detects Sending, Receiving, and Parallel Sending accurately across multi-session targets', () {
      final now = DateTime(2026, 12, 14, 21, 0, 20);
      final started = DateTime(2026, 12, 14, 21, 0, 0);

      final sending = TransferSessionPresenter.build(
        [
          TransferModel(
            id: 's1',
            fileName: 'Q4-Deck.pdf',
            size: 100 * 1024 * 1024,
            progress: 0.5,
            speed: 25 * 1024 * 1024,
            status: TransferStatus.transferring,
            deviceName: 'Pixel 9 Pro',
            startedAt: started,
            direction: TransferDirection.sent,
            eta: const Duration(seconds: 2),
            sessionId: 'sess-a',
            sessionFileCount: 2,
            sessionTotalBytes: 200 * 1024 * 1024,
          ),
        ],
        parallelSendingEnabled: false,
        now: now,
      );
      expect(sending.mode, TransferSessionMode.sending);
      expect(sending.expectedCount, 2);
      expect(sending.totalBytes, 200 * 1024 * 1024);

      final receiving = TransferSessionPresenter.build(
        [
          TransferModel(
            id: 'r1',
            fileName: 'build.apk',
            size: 50 * 1024 * 1024,
            progress: 0.4,
            speed: 10 * 1024 * 1024,
            status: TransferStatus.transferring,
            deviceName: 'MacBook Pro',
            startedAt: started,
            direction: TransferDirection.received,
            eta: const Duration(seconds: 3),
            sessionId: 'sess-r',
            sessionFileCount: 1,
            sessionTotalBytes: 50 * 1024 * 1024,
          ),
        ],
        parallelSendingEnabled: false,
        now: now,
      );
      expect(receiving.mode, TransferSessionMode.receiving);

      // Parallel send to 2 targets where device 1 fails while device 2 still transfers.
      final parallel = TransferSessionPresenter.build(
        [
          TransferModel(
            id: 'p1',
            fileName: 'video.mp4',
            size: 100 * 1024 * 1024,
            progress: 0.2,
            speed: 0,
            status: TransferStatus.failed,
            deviceName: 'Pixel 9 Pro',
            startedAt: started,
            direction: TransferDirection.sent,
            sessionId: 'sess-p1',
            sessionFileCount: 2,
            sessionTotalBytes: 200 * 1024 * 1024,
          ),
          TransferModel(
            id: 'p2',
            fileName: 'video.mp4',
            size: 100 * 1024 * 1024,
            progress: 0.6,
            speed: 20 * 1024 * 1024,
            status: TransferStatus.transferring,
            deviceName: 'MacBook Pro',
            startedAt: started,
            direction: TransferDirection.sent,
            sessionId: 'sess-p2',
            sessionFileCount: 2,
            sessionTotalBytes: 200 * 1024 * 1024,
          ),
        ],
        parallelSendingEnabled: true,
        now: now,
      );

      expect(parallel.mode, TransferSessionMode.parallelSending);
      expect(parallel.deviceGroups.length, 2);
      expect(parallel.expectedCount, 4);
      expect(parallel.totalBytes, 400 * 1024 * 1024);
      expect(parallel.sessionIds, ['sess-p1', 'sess-p2']);
      expect(parallel.allDone, isFalse);
    });

    test('speed and time labels remain in fixed slots and never swap on 0 speed', () {
      final started = DateTime(2026, 12, 14, 21, 0, 0);
      final now = DateTime(2026, 12, 14, 21, 0, 12);

      final zeroSpeedActive = TransferSessionPresenter.build(
        [
          TransferModel(
            id: 'z1',
            fileName: 'archive.zip',
            size: 100 * 1024 * 1024,
            progress: 0.45,
            speed: 0.0,
            status: TransferStatus.transferring,
            deviceName: 'iPad Pro',
            startedAt: started,
            direction: TransferDirection.sent,
            eta: null,
            sessionId: 'sess-z',
            sessionFileCount: 1,
            sessionTotalBytes: 100 * 1024 * 1024,
          ),
        ],
        parallelSendingEnabled: false,
        now: now,
      );

      expect(zeroSpeedActive.speedCaption, 'Live speed');
      expect(zeroSpeedActive.speedLabel, '--');
      expect(zeroSpeedActive.speedLabel.contains('%'), isFalse);
      expect(zeroSpeedActive.timeCaption, 'Time left');
      expect(zeroSpeedActive.timeLabel, '--');
      expect(zeroSpeedActive.elapsedLabel, '0:12');
      expect(zeroSpeedActive.telemetryItems.first.speedText, '--');
      expect(zeroSpeedActive.telemetryItems.first.etaText, '--');
    });

    testWidgets('renders Sending, Receiving, and Parallel Sending cleanly on mobile and desktop', (tester) async {
      final now = DateTime.now().subtract(const Duration(seconds: 18));
      final scenarios = <TransferSessionViewData>[
        TransferSessionPresenter.build(
          [
            TransferModel(
              id: 's1',
              fileName: 'Release-Build-v3.ipa',
              size: 120 * 1024 * 1024,
              progress: 0.65,
              speed: 32.4 * 1024 * 1024,
              status: TransferStatus.transferring,
              deviceName: 'iPhone 16 Pro',
              startedAt: now,
              direction: TransferDirection.sent,
              eta: const Duration(seconds: 2),
              sessionId: 'sess-s',
              sessionFileCount: 2,
              sessionTotalBytes: 180 * 1024 * 1024,
            ),
            TransferModel(
              id: 's2',
              fileName: 'Notes.pdf',
              size: 60 * 1024 * 1024,
              progress: 1.0,
              speed: 0,
              status: TransferStatus.completed,
              deviceName: 'iPhone 16 Pro',
              startedAt: now,
              direction: TransferDirection.sent,
              sessionId: 'sess-s',
              sessionFileCount: 2,
              sessionTotalBytes: 180 * 1024 * 1024,
            ),
          ],
          parallelSendingEnabled: false,
        ),
        TransferSessionPresenter.build(
          [
            TransferModel(
              id: 'r1',
              fileName: 'Photos-Archive.zip',
              size: 240 * 1024 * 1024,
              progress: 0.55,
              speed: 44.2 * 1024 * 1024,
              status: TransferStatus.transferring,
              deviceName: 'Pixel 9 Pro',
              startedAt: now,
              direction: TransferDirection.received,
              eta: const Duration(seconds: 3),
              sessionId: 'sess-r',
              sessionFileCount: 1,
              sessionTotalBytes: 240 * 1024 * 1024,
            ),
          ],
          parallelSendingEnabled: false,
        ),
        TransferSessionPresenter.build(
          [
            TransferModel(
              id: 'p1',
              fileName: 'Keynote-Deck.key',
              size: 90 * 1024 * 1024,
              progress: 0.72,
              speed: 18.5 * 1024 * 1024,
              status: TransferStatus.transferring,
              deviceName: 'Pixel 9 Pro',
              startedAt: now,
              direction: TransferDirection.sent,
              eta: const Duration(seconds: 2),
              sessionId: 'sess-p1',
              sessionFileCount: 1,
              sessionTotalBytes: 90 * 1024 * 1024,
            ),
            TransferModel(
              id: 'p2',
              fileName: 'Keynote-Deck.key',
              size: 90 * 1024 * 1024,
              progress: 1.0,
              speed: 0,
              status: TransferStatus.completed,
              deviceName: 'MacBook Air M3',
              startedAt: now,
              direction: TransferDirection.sent,
              sessionId: 'sess-p2',
              sessionFileCount: 1,
              sessionTotalBytes: 90 * 1024 * 1024,
            ),
          ],
          parallelSendingEnabled: true,
        ),
      ];

      for (final size in const [Size(412, 892), Size(1120, 740)]) {
        await tester.binding.setSurfaceSize(size);
        for (final data in scenarios) {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.teal),
              home: TransferSessionView(
                data: data,
                onCancel: () {},
                onFinish: () {},
              ),
            ),
          );
          await tester.pump();
          expect(find.text(data.headerTitle), findsOneWidget);
          expect(find.text(data.speedLabel), findsWidgets);
          expect(find.text(data.timeLabel), findsWidgets);
          final err = tester.takeException();
          if (err != null) {
            final details = err is FlutterError
                ? err.diagnostics
                      .map((d) => d.toDescription())
                      .join('\n')
                : err.toString();
            fail('Overflow/error at $size (${data.mode}): $err\n$details');
          }
        }
      }
      await tester.binding.setSurfaceSize(null);
    });

    testWidgets('TransferSessionScreen connects cleanly to AppController state', (tester) async {
      final state = AppState.initial().copyWith(
        parallelSendingEnabled: true,
        transferSessionActive: true,
        transferSessionItems: [
          TransferModel(
            id: 't1',
            fileName: 'DesignSystem.fig',
            size: 40 * 1024 * 1024,
            progress: 1.0,
            speed: 0,
            status: TransferStatus.completed,
            deviceName: 'Studio Display Mac',
            startedAt: DateTime.now().subtract(const Duration(seconds: 10)),
            direction: TransferDirection.sent,
            sessionId: 'sess-t1',
            sessionFileCount: 1,
            sessionTotalBytes: 40 * 1024 * 1024,
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appControllerProvider.overrideWith(() => _FixedController(state)),
          ],
          child: const MaterialApp(home: TransferSessionScreen()),
        ),
      );
      await tester.pump();
      expect(find.text('Transfer Complete'), findsOneWidget);
      expect(find.text('Finish Session'), findsOneWidget);
    });

    testWidgets('CancelTransferDialog renders fixed-size buttons on mobile and desktop', (tester) async {
      var keptGoing = 0;
      var cancelled = 0;

      for (final size in const [Size(412, 892), Size(1280, 800)]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.indigo),
            home: Scaffold(
              body: CancelTransferDialog(
                isParallel: false,
                deviceCount: 1,
                onKeepGoing: () => keptGoing++,
                onCancelSession: () => cancelled++,
              ),
            ),
          ),
        );
        await tester.pump();

        final keepSize = tester.getSize(find.byType(OutlinedButton));
        final cancelSize = tester.getSize(find.byType(FilledButton));
        expect(keepSize, CancelTransferDialog.buttonSize);
        expect(cancelSize, CancelTransferDialog.buttonSize);
        expect(tester.takeException(), isNull);
      }

      await tester.tap(find.text('Keep Going'));
      expect(keptGoing, 1);
      await tester.tap(find.text('Cancel Session'));
      expect(cancelled, 1);

      await tester.binding.setSurfaceSize(null);
    });
  });
}

class _FixedController extends AppController {
  _FixedController(this._fixed);
  final AppState _fixed;

  @override
  AppState build() => _fixed;
}
