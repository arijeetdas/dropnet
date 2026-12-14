import 'package:dropnet/core/storage/history_database_service.dart';
import 'package:dropnet/models/transfer_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  group('HistoryDatabaseService', () {
    late HistoryDatabaseService db;

    setUp(() {
      db = HistoryDatabaseService(
        databaseFactory: databaseFactoryFfi,
        databasePathResolver: () async => inMemoryDatabasePath,
      );
    });

    tearDown(() async {
      await db.close();
    });

    test('persists, deduplicates, and queries sent/received history newest-first', () async {
      final t1 = DateTime(2026, 12, 14, 10, 0, 0, 123);
      final t2 = DateTime(2026, 12, 14, 10, 5, 0, 456);
      final t3 = DateTime(2026, 12, 14, 10, 10, 0, 789);

      final sent = TransferHistoryEntry(
        fileName: 'report.pdf',
        size: 1024 * 512,
        date: t1,
        deviceName: 'Pixel 9 Pro',
        status: TransferStatus.completed,
        duration: const Duration(seconds: 2),
        direction: TransferDirection.sent,
        localPath: '/tmp/report.pdf',
      );
      final received = TransferHistoryEntry(
        fileName: 'photo.jpg',
        size: 2048 * 1024,
        date: t3,
        deviceName: 'Safari macOS',
        status: TransferStatus.completed,
        duration: const Duration(seconds: 3),
        direction: TransferDirection.received,
        localPath: '/downloads/photo.jpg',
      );
      final sentDuplicateWithDifferentMicros = TransferHistoryEntry(
        fileName: 'report.pdf',
        size: 1024 * 512,
        date: DateTime.fromMillisecondsSinceEpoch(t1.millisecondsSinceEpoch),
        deviceName: 'Pixel 9 Pro',
        status: TransferStatus.completed,
        duration: const Duration(seconds: 2),
        direction: TransferDirection.sent,
        localPath: '/tmp/report.pdf',
      );
      final middleFailed = TransferHistoryEntry(
        fileName: 'clip.mp4',
        size: 50000,
        date: t2,
        deviceName: 'Windows PC',
        status: TransferStatus.failed,
        duration: const Duration(seconds: 1),
        direction: TransferDirection.received,
      );

      expect(
        await db.upsertEntries([sent, received, middleFailed, sentDuplicateWithDifferentMicros]),
        isTrue,
      );

      final all = await db.loadAll();
      expect(all, isNotNull);
      expect(all!.length, 3);
      expect(all.map((e) => e.fileName).toList(), ['photo.jpg', 'clip.mp4', 'report.pdf']);
      expect(all.first.localPath, '/downloads/photo.jpg');

      final sentOnly = await db.loadByDirection(TransferDirection.sent);
      expect(sentOnly!.length, 1);
      expect(sentOnly.single.fileName, 'report.pdf');

      final receivedOnly = await db.loadByDirection(TransferDirection.received);
      expect(receivedOnly!.length, 2);

      // Remove a single entry.
      await db.removeEntry(middleFailed);
      final afterRemove = await db.loadAll();
      expect(afterRemove!.map((e) => e.fileName).toList(), ['photo.jpg', 'report.pdf']);

      // Clear by direction.
      await db.clearByDirection(TransferDirection.received);
      final afterClearReceived = await db.loadAll();
      expect(afterClearReceived!.map((e) => e.fileName).toList(), ['report.pdf']);

      // Clear all.
      await db.clearAll();
      final empty = await db.loadAll();
      expect(empty, isEmpty);
    });
  });
}
