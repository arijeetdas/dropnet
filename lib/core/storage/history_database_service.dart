import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../models/transfer_model.dart';

/// Persistent local SQLite store for Sent and Received transfer history.
///
/// Uses standard `sqflite` on Android/iOS/macOS and `sqflite_common_ffi` on
/// Windows/Linux (or when an explicit [databaseFactory] is provided for tests).
class HistoryDatabaseService {
  HistoryDatabaseService({
    DatabaseFactory? databaseFactory,
    Future<String> Function()? databasePathResolver,
  }) : _injectedFactory = databaseFactory,
       _customPathResolver = databasePathResolver;

  static const String tableName = 'transfer_history';
  static const String databaseFileName = 'dropnet_history.db';
  static const int _schemaVersion = 1;

  static bool _ffiInitialized = false;

  final DatabaseFactory? _injectedFactory;
  final Future<String> Function()? _customPathResolver;

  Database? _db;
  Future<Database?>? _opening;
  bool _unavailable = false;

  bool get isAvailable => !_unavailable;

  /// Deterministic unique key matching [TransferHistoryEntry] deduplication
  /// semantics (millisecond timestamp precision).
  static String dedupeKeyFor(TransferHistoryEntry entry) {
    final payload =
        '${entry.direction.name}\u0000'
        '${entry.fileName}\u0000'
        '${entry.size}\u0000'
        '${entry.date.millisecondsSinceEpoch}\u0000'
        '${entry.deviceName}\u0000'
        '${entry.status.name}\u0000'
        '${entry.duration.inMilliseconds}';
    return sha256.convert(utf8.encode(payload)).toString();
  }

  Future<Database?> _open() async {
    if (_unavailable || kIsWeb) return null;
    if (_db != null && _db!.isOpen) return _db;
    if (_opening != null) return _opening;

    _opening = _openInternal();
    try {
      return await _opening;
    } finally {
      _opening = null;
    }
  }

  Future<Database?> _openInternal() async {
    try {
      final factory = _resolveFactory();
      if (factory == null) {
        _unavailable = true;
        return null;
      }

      final dbPath = await _resolveDatabasePath();
      if (dbPath == null) {
        _unavailable = true;
        return null;
      }

      if (dbPath != inMemoryDatabasePath) {
        await File(dbPath).parent.create(recursive: true);
      }

      _db = await factory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: _schemaVersion,
          onCreate: (db, version) async {
            await db.execute('''
              CREATE TABLE IF NOT EXISTS $tableName (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                dedupe_key TEXT NOT NULL UNIQUE,
                file_name TEXT NOT NULL,
                size INTEGER NOT NULL,
                date_ms INTEGER NOT NULL,
                device_name TEXT NOT NULL,
                status TEXT NOT NULL,
                duration_ms INTEGER NOT NULL,
                direction TEXT NOT NULL,
                local_path TEXT
              )
            ''');
            await db.execute('''
              CREATE INDEX IF NOT EXISTS idx_history_direction_date
              ON $tableName(direction, date_ms DESC)
            ''');
            await db.execute('''
              CREATE INDEX IF NOT EXISTS idx_history_date
              ON $tableName(date_ms DESC)
            ''');
          },
        ),
      );
      return _db;
    } catch (_) {
      _unavailable = true;
      return null;
    }
  }

  DatabaseFactory? _resolveFactory() {
    if (_injectedFactory != null) return _injectedFactory;
    if (kIsWeb) return null;
    if (Platform.isWindows || Platform.isLinux) {
      if (!_ffiInitialized) {
        sqfliteFfiInit();
        _ffiInitialized = true;
      }
      return databaseFactoryFfi;
    }
    return sqflite.databaseFactory;
  }

  Future<String?> _resolveDatabasePath() async {
    if (_customPathResolver != null) {
      return _customPathResolver();
    }
    try {
      final supportDir = await getApplicationSupportDirectory();
      return p.join(supportDir.path, databaseFileName);
    } catch (_) {
      return null;
    }
  }

  /// Loads all history entries newest-first. Returns `null` if SQLite is
  /// unavailable on the current platform/environment so callers can fall back.
  Future<List<TransferHistoryEntry>?> loadAll() async {
    final db = await _open();
    if (db == null) return null;
    final rows = await db.query(
      tableName,
      orderBy: 'date_ms DESC, id DESC',
    );
    return rows.map(_entryFromRow).whereType<TransferHistoryEntry>().toList(growable: false);
  }

  /// Loads entries filtered by [direction], ordered newest-first.
  Future<List<TransferHistoryEntry>?> loadByDirection(
    TransferDirection direction,
  ) async {
    final db = await _open();
    if (db == null) return null;
    final rows = await db.query(
      tableName,
      where: 'direction = ?',
      whereArgs: <Object?>[direction.name],
      orderBy: 'date_ms DESC, id DESC',
    );
    return rows.map(_entryFromRow).whereType<TransferHistoryEntry>().toList(growable: false);
  }

  /// Inserts or ignores entries transactionally based on [dedupeKeyFor].
  Future<bool> upsertEntries(Iterable<TransferHistoryEntry> entries) async {
    final list = entries.toList(growable: false);
    final db = await _open();
    if (db == null) return false;
    if (list.isEmpty) return true;

    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final entry in list) {
        batch.insert(
          tableName,
          _rowFromEntry(entry),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      await batch.commit(noResult: true);
    });
    return true;
  }

  /// Atomically replaces all stored history with [entries].
  Future<bool> replaceAll(Iterable<TransferHistoryEntry> entries) async {
    final list = entries.toList(growable: false);
    final db = await _open();
    if (db == null) return false;

    await db.transaction((txn) async {
      await txn.delete(tableName);
      if (list.isNotEmpty) {
        final batch = txn.batch();
        for (final entry in list) {
          batch.insert(
            tableName,
            _rowFromEntry(entry),
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
        await batch.commit(noResult: true);
      }
    });
    return true;
  }

  Future<bool> clearAll() async {
    final db = await _open();
    if (db == null) return false;
    await db.delete(tableName);
    return true;
  }

  Future<bool> clearByDirection(TransferDirection direction) async {
    final db = await _open();
    if (db == null) return false;
    await db.delete(
      tableName,
      where: 'direction = ?',
      whereArgs: <Object?>[direction.name],
    );
    return true;
  }

  Future<bool> removeEntry(TransferHistoryEntry entry) async {
    final db = await _open();
    if (db == null) return false;
    await db.delete(
      tableName,
      where: 'dedupe_key = ?',
      whereArgs: <Object?>[dedupeKeyFor(entry)],
    );
    return true;
  }

  Future<void> close() async {
    final current = _db;
    _db = null;
    if (current != null && current.isOpen) {
      await current.close();
    }
  }

  Map<String, Object?> _rowFromEntry(TransferHistoryEntry entry) {
    final trimmedPath = entry.localPath?.trim() ?? '';
    return <String, Object?>{
      'dedupe_key': dedupeKeyFor(entry),
      'file_name': entry.fileName,
      'size': entry.size,
      'date_ms': entry.date.millisecondsSinceEpoch,
      'device_name': entry.deviceName,
      'status': entry.status.name,
      'duration_ms': entry.duration.inMilliseconds.clamp(0, 1 << 30),
      'direction': entry.direction.name,
      'local_path': trimmedPath.isEmpty ? null : trimmedPath,
    };
  }

  TransferHistoryEntry? _entryFromRow(Map<String, Object?> row) {
    final fileName = row['file_name']?.toString() ?? '';
    final size = (row['size'] as num?)?.toInt() ?? 0;
    final dateMs = (row['date_ms'] as num?)?.toInt();
    final deviceName = row['device_name']?.toString() ?? '';
    final statusName = row['status']?.toString() ?? '';
    final durationMs = (row['duration_ms'] as num?)?.toInt() ?? 0;
    final directionName = row['direction']?.toString() ?? '';
    final localPath = row['local_path']?.toString().trim() ?? '';

    if (fileName.isEmpty || dateMs == null || deviceName.isEmpty) {
      return null;
    }

    final status = TransferStatus.values.firstWhere(
      (value) => value.name == statusName,
      orElse: () => TransferStatus.failed,
    );
    final direction = TransferDirection.values.firstWhere(
      (value) => value.name == directionName,
      orElse: () => TransferDirection.received,
    );

    return TransferHistoryEntry(
      fileName: fileName,
      size: size,
      date: DateTime.fromMillisecondsSinceEpoch(dateMs),
      deviceName: deviceName,
      status: status,
      duration: Duration(milliseconds: durationMs.clamp(0, 1 << 30)),
      direction: direction,
      localPath: localPath.isEmpty ? null : localPath,
    );
  }
}
