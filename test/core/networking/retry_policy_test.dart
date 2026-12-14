import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dropnet/core/networking/tcp_transfer_service.dart';
import 'package:dropnet/core/security/local_tls_certificate_service.dart';
import 'package:dropnet/models/device_model.dart';
import 'package:dropnet/models/transfer_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TcpTransferService cancel/reject retry prevention', () {
    test(
      'receiver reject stops multi-file transfer immediately without retries',
      () async {
        final sender = TcpTransferService();
        final receiver = TcpTransferService();
        final tempRoot = await Directory.systemTemp.createTemp(
          'dropnet_reject_test_',
        );
        final srcDir = Directory('${tempRoot.path}${Platform.pathSeparator}src')
          ..createSync(recursive: true);
        final dstDir = Directory('${tempRoot.path}${Platform.pathSeparator}dst')
          ..createSync(recursive: true);

        final file1 = await _createRandomFile(srcDir, 'a.bin', 64 * 1024);
        final file2 = await _createRandomFile(srcDir, 'b.bin', 64 * 1024);

        var promptCount = 0;
        final seen = <String>{};
        final incomingSub = receiver.incomingRequestsStream.listen((requests) {
          for (final r in requests) {
            if (seen.add(r.id)) {
              promptCount++;
              receiver.rejectIncomingRequest(r.id);
            }
          }
        });

        final completed = <TransferModel>[];
        final completedSub = sender.completedTransfersStream.listen(
          completed.add,
        );

        await receiver.startReceiver(saveDirectory: dstDir.path, port: 45611);
        final target = _device(
          '127.0.0.1',
          'recv-reject',
          tlsCertificateSha256: await _localFingerprint(),
        );

        await sender.sendFiles(
          target: target,
          filePaths: [file1.path, file2.path],
          senderDeviceName: 'sender-reject',
          port: 45611,
        );

        expect(promptCount, 1);
        expect(completed.length, 1);
        expect(completed.first.status, TransferStatus.canceled);

        await incomingSub.cancel();
        await completedSub.cancel();
        await sender.dispose();
        await receiver.dispose();
        await tempRoot.delete(recursive: true);
      },
    );

    test(
      'sender cancel while awaiting approval aborts immediately with 0 retries',
      () async {
        final sender = TcpTransferService();
        final receiver = TcpTransferService();
        final tempRoot = await Directory.systemTemp.createTemp(
          'dropnet_sender_wait_cancel_',
        );
        final srcDir = Directory('${tempRoot.path}${Platform.pathSeparator}src')
          ..createSync(recursive: true);
        final dstDir = Directory('${tempRoot.path}${Platform.pathSeparator}dst')
          ..createSync(recursive: true);

        final file1 = await _createRandomFile(srcDir, 'wait.bin', 64 * 1024);
        final file2 = await _createRandomFile(srcDir, 'next.bin', 64 * 1024);

        var promptCount = 0;
        final promptSeen = Completer<void>();
        final incomingSub = receiver.incomingRequestsStream.listen((requests) {
          for (final _ in requests) {
            promptCount++;
            if (!promptSeen.isCompleted) {
              promptSeen.complete();
            }
          }
        });

        final completed = <TransferModel>[];
        final completedSub = sender.completedTransfersStream.listen(
          completed.add,
        );

        String? activeTransferId;
        final activeSub = sender.activeTransfersStream.listen((active) {
          if (active.isNotEmpty) {
            activeTransferId = active.first.id;
          }
        });

        await receiver.startReceiver(saveDirectory: dstDir.path, port: 45612);
        final target = _device(
          '127.0.0.1',
          'recv-wait',
          tlsCertificateSha256: await _localFingerprint(),
        );

        final sendFuture = sender.sendFiles(
          target: target,
          filePaths: [file1.path, file2.path],
          senderDeviceName: 'sender-wait',
          port: 45612,
        );

        await promptSeen.future;
        while (activeTransferId == null) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        sender.cancelTransfer(activeTransferId!);

        await sendFuture.timeout(const Duration(seconds: 5));
        expect(promptCount, 1);
        expect(completed.length, 1);
        expect(completed.first.status, TransferStatus.canceled);

        await activeSub.cancel();
        await incomingSub.cancel();
        await completedSub.cancel();
        await sender.dispose();
        await receiver.dispose();
        await tempRoot.delete(recursive: true);
      },
    );

    test(
      'sender cancel mid-transfer aborts session cleanly with 0 retries',
      () async {
        final sender = TcpTransferService();
        final receiver = TcpTransferService();
        final tempRoot = await Directory.systemTemp.createTemp(
          'dropnet_sender_mid_cancel_',
        );
        final srcDir = Directory('${tempRoot.path}${Platform.pathSeparator}src')
          ..createSync(recursive: true);
        final dstDir = Directory('${tempRoot.path}${Platform.pathSeparator}dst')
          ..createSync(recursive: true);

        final file1 = await _createRandomFile(
          srcDir,
          'big1.bin',
          12 * 1024 * 1024,
        );
        final file2 = await _createRandomFile(srcDir, 'next2.bin', 64 * 1024);

        var promptCount = 0;
        final seen = <String>{};
        final incomingSub = receiver.incomingRequestsStream.listen((requests) {
          for (final r in requests) {
            if (seen.add(r.id)) {
              promptCount++;
              receiver.approveIncomingRequest(r.id);
            }
          }
        });

        final completed = <TransferModel>[];
        final completedSub = sender.completedTransfersStream.listen(
          completed.add,
        );

        final transferringStarted = Completer<TransferModel>();
        final activeSub = sender.activeTransfersStream.listen((active) {
          for (final item in active) {
            if (item.status == TransferStatus.transferring &&
                item.progress > 0 &&
                !transferringStarted.isCompleted) {
              transferringStarted.complete(item);
            }
          }
        });

        sender.configure(speedLimitBytesPerSec: 2 * 1024 * 1024);
        await receiver.startReceiver(saveDirectory: dstDir.path, port: 45613);
        final target = _device(
          '127.0.0.1',
          'recv-mid',
          tlsCertificateSha256: await _localFingerprint(),
        );

        final sendFuture = sender.sendFiles(
          target: target,
          filePaths: [file1.path, file2.path],
          senderDeviceName: 'sender-mid',
          port: 45613,
        );

        final startedItem = await transferringStarted.future.timeout(
          const Duration(seconds: 8),
        );
        if (startedItem.sessionId != null) {
          sender.cancelTransferSession(startedItem.sessionId!);
        } else {
          sender.cancelTransfer(startedItem.id);
        }

        await sendFuture.timeout(const Duration(seconds: 8));
        expect(promptCount, 1);
        expect(completed.length, 1);
        expect(completed.first.status, TransferStatus.canceled);

        await activeSub.cancel();
        await incomingSub.cancel();
        await completedSub.cancel();
        await sender.dispose();
        await receiver.dispose();
        await tempRoot.delete(recursive: true);
      },
    );

    test(
      'receiver cancel mid-transfer aborts sender session cleanly with 0 retries',
      () async {
        final sender = TcpTransferService();
        final receiver = TcpTransferService();
        final tempRoot = await Directory.systemTemp.createTemp(
          'dropnet_recv_mid_cancel_',
        );
        final srcDir = Directory('${tempRoot.path}${Platform.pathSeparator}src')
          ..createSync(recursive: true);
        final dstDir = Directory('${tempRoot.path}${Platform.pathSeparator}dst')
          ..createSync(recursive: true);

        final file1 = await _createRandomFile(
          srcDir,
          'big1.bin',
          12 * 1024 * 1024,
        );
        final file2 = await _createRandomFile(srcDir, 'next2.bin', 64 * 1024);

        var promptCount = 0;
        final seen = <String>{};
        final incomingSub = receiver.incomingRequestsStream.listen((requests) {
          for (final r in requests) {
            if (seen.add(r.id)) {
              promptCount++;
              receiver.approveIncomingRequest(r.id);
            }
          }
        });

        final completed = <TransferModel>[];
        final completedSub = sender.completedTransfersStream.listen(
          completed.add,
        );

        final recvStarted = Completer<String>();
        final recvActiveSub = receiver.activeTransfersStream.listen((active) {
          for (final item in active) {
            if (item.status == TransferStatus.transferring &&
                !recvStarted.isCompleted) {
              recvStarted.complete(item.id);
            }
          }
        });

        sender.configure(speedLimitBytesPerSec: 2 * 1024 * 1024);
        await receiver.startReceiver(saveDirectory: dstDir.path, port: 45614);
        final target = _device(
          '127.0.0.1',
          'recv-cancel-mid',
          tlsCertificateSha256: await _localFingerprint(),
        );

        final sendFuture = sender.sendFiles(
          target: target,
          filePaths: [file1.path, file2.path],
          senderDeviceName: 'sender-recv-cancel',
          port: 45614,
        );

        final recvId = await recvStarted.future.timeout(
          const Duration(seconds: 8),
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await receiver.cancelTransferByReceiver(recvId);

        await sendFuture.timeout(const Duration(seconds: 8));
        expect(promptCount, 1);
        expect(completed.length, 1);
        expect(completed.first.status, TransferStatus.canceled);
        expect(completed.first.errorMessage, 'Cancelled by recipient.');

        await recvActiveSub.cancel();
        await incomingSub.cancel();
        await completedSub.cancel();
        await sender.dispose();
        await receiver.dispose();
        await tempRoot.delete(recursive: true);
      },
    );
  });
}

Future<File> _createRandomFile(Directory dir, String name, int bytes) async {
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  final rng = Random(42);
  final data = List<int>.generate(bytes, (_) => rng.nextInt(256));
  await file.writeAsBytes(data, flush: true);
  return file;
}

Future<String> _localFingerprint() {
  return LocalTlsCertificateService().readCertificateSha256Fingerprint(
    commonName: 'DropNet Local',
    subjectAlternativeNames: const ['localhost', '127.0.0.1'],
  );
}

DeviceModel _device(
  String ip,
  String id, {
  required String tlsCertificateSha256,
}) {
  return DeviceModel(
    deviceId: id,
    deviceName: id,
    manufacturer: 'test',
    platform: 'Windows',
    ipAddress: ip,
    deviceType: DeviceType.desktop,
    isOnline: true,
    port: TcpTransferService.defaultPort,
    lastSeen: DateTime.now(),
    tlsCertificateSha256: tlsCertificateSha256,
  );
}
