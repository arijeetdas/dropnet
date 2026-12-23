import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Best-effort, non-fatal cleanup of temporary/junk files DropNet creates but
/// never needs again — never the user's actual received files.
///
/// Two sweeps, matched to when it's actually safe to run them:
/// - [sweepColdStart]: a full wipe of the OS temp/cache directory. Only safe
///   right after app launch, before any screen (e.g. Send) could be holding
///   a reference to a temp file it just created (its selection state lives
///   in local widget state, invisible to this service).
/// - [sweepOnResumeIfDue]: a narrower, age-gated sweep of specific
///   self-cleaning locations (web-share staging folders), safe to run at any
///   time since anything old enough to still be there is a crash/kill
///   orphan, not something in active use. Rate-limited so it doesn't rescan
///   the filesystem on every single foreground return.
class CacheCleanupService {
  CacheCleanupService._();

  static const _lastResumeSweepKey = 'cache_cleanup.last_resume_sweep_ms';

  /// Android's native share handler copies shared content that has no
  /// directly readable path (WhatsApp, Telegram, Google Photos cloud items,
  /// most apps' own FileProviders) into `<cache>/shared_imports/`. That copy
  /// can still be running, or be sitting in the pending list, while the cold
  /// start sweep runs — deleting it is exactly what made those shares vanish.
  /// The native side prunes this folder itself (entries older than a day).
  static const _preservedTopLevelNames = <String>{'shared_imports'};
  static const Duration _resumeSweepMinInterval = Duration(hours: 6);
  static const Duration _webPendingMaxAge = Duration(minutes: 30);
  static const Duration _webSessionsMaxAge = Duration(minutes: 30);

  /// On Windows and Linux, `path_provider.getTemporaryDirectory()` returns the
  /// shared OS temp folder (`%TEMP%` / `/tmp`), NOT a private app sandbox.
  /// Never wipe unrelated applications' temp files when [tempDir] points to
  /// [Directory.systemTemp] — only DropNet-owned entries (`dropnet_*`).
  static bool _isSharedOsTempDir(Directory tempDir) {
    if (!Platform.isWindows && !Platform.isLinux) return false;
    return p.normalize(tempDir.path).toLowerCase() ==
        p.normalize(Directory.systemTemp.path).toLowerCase();
  }

  static Future<void> _sweepTempDirectory({
    List<String> excludePaths = const [],
    Set<String> preserveNames = const <String>{},
  }) async {
    final tempDir = await getTemporaryDirectory();
    if (_isSharedOsTempDir(tempDir)) {
      if (!await tempDir.exists()) return;
      final normalizedExcludes = excludePaths
          .map((path) => p.normalize(path))
          .where((value) => value.isNotEmpty)
          .toSet();
      await for (final entity in tempDir.list(followLinks: false)) {
        final name = p.basename(entity.path).toLowerCase();
        if (!name.startsWith('dropnet_')) continue;
        if (preserveNames.contains(name)) continue;
        final normalized = p.normalize(entity.path);
        if (normalizedExcludes.contains(normalized) ||
            normalizedExcludes.any((path) => p.isWithin(normalized, path))) {
          continue;
        }
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
      return;
    }
    await _clearDirectoryContents(
      tempDir,
      excludePaths: excludePaths,
      preserveNames: preserveNames,
    );
  }

  /// Wipes the app's OS temp/cache directory. Safe only at cold start, before
  /// any screen could be holding a path into it as a pending selection.
  /// [excludePaths] protects files a share-intent cold launch just staged
  /// into this same directory (consumed moments later by the app).
  static Future<void> sweepColdStart({
    List<String> excludePaths = const [],
    String? shareExtensionInboxPath,
  }) async {
    try {
      await _sweepTempDirectory(
        excludePaths: excludePaths,
        preserveNames: _preservedTopLevelNames,
      );
    } catch (_) {}
    // iOS only: the Share Extension's App Group staging directory lives
    // outside the standard temp/cache tree above, so it needs its own sweep —
    // otherwise every share leaves a permanent copy behind.
    if (shareExtensionInboxPath != null && shareExtensionInboxPath.isNotEmpty) {
      try {
        await _clearDirectoryContents(
          Directory(shareExtensionInboxPath),
          excludePaths: excludePaths,
        );
      } catch (_) {}
    }
  }

  /// Age-gated sweep of self-cleaning staging locations, safe to run any
  /// time. Rate-limited to at most once per [_resumeSweepMinInterval].
  static Future<void> sweepOnResumeIfDue({String? dropNetRootDirectory}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastRunMs = prefs.getInt(_lastResumeSweepKey) ?? 0;
      final lastRun = DateTime.fromMillisecondsSinceEpoch(lastRunMs);
      if (DateTime.now().difference(lastRun) < _resumeSweepMinInterval) {
        return;
      }
      await _sweepStaleWebPending();
      if (dropNetRootDirectory != null && dropNetRootDirectory.isNotEmpty) {
        await _sweepStaleWebSessions(dropNetRootDirectory);
      }
      await prefs.setInt(_lastResumeSweepKey, DateTime.now().millisecondsSinceEpoch);
    } catch (_) {}
  }

  /// User-triggered "Clear App Cache" action: unconditional, no age gating,
  /// since the user explicitly confirmed it.
  static Future<void> clearAllNow({String? dropNetRootDirectory}) async {
    try {
      await _sweepTempDirectory();
    } catch (_) {}
    try {
      final pending = Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}dropnet_web_pending',
      );
      if (await pending.exists()) {
        await pending.delete(recursive: true);
      }
    } catch (_) {}
    if (dropNetRootDirectory != null && dropNetRootDirectory.isNotEmpty) {
      try {
        final sessions = Directory(
          p.join(dropNetRootDirectory, 'web_sessions'),
        );
        if (await sessions.exists()) {
          await sessions.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  static Future<void> _sweepStaleWebPending() async {
    final pending = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}dropnet_web_pending',
    );
    if (!await pending.exists()) {
      return;
    }
    await for (final entity in pending.list(followLinks: false)) {
      try {
        final stat = await entity.stat();
        if (DateTime.now().difference(stat.modified) > _webPendingMaxAge) {
          await entity.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  static Future<void> _sweepStaleWebSessions(String rootDirectory) async {
    final sessionsRoot = Directory(p.join(rootDirectory, 'web_sessions'));
    if (!await sessionsRoot.exists()) {
      return;
    }
    // Layout is web_sessions/<peerId>/<sessionId>; only the leaf session
    // directories carry a meaningful modification time to age-check.
    await for (final peerEntity in sessionsRoot.list(followLinks: false)) {
      if (peerEntity is! Directory) continue;
      try {
        await for (final sessionEntity in peerEntity.list(followLinks: false)) {
          try {
            final stat = await sessionEntity.stat();
            if (DateTime.now().difference(stat.modified) > _webSessionsMaxAge) {
              await sessionEntity.delete(recursive: true);
            }
          } catch (_) {}
        }
      } catch (_) {}
    }
  }

  static Future<void> _clearDirectoryContents(
    Directory dir, {
    List<String> excludePaths = const [],
    Set<String> preserveNames = const <String>{},
  }) async {
    if (!await dir.exists()) {
      return;
    }
    final excluded = excludePaths.map((path) => p.normalize(path)).toSet();
    await for (final entity in dir.list(followLinks: false)) {
      final entityPath = p.normalize(entity.path);
      if (preserveNames.contains(p.basename(entityPath))) {
        continue;
      }
      // Protect both the excluded paths themselves and any directory that
      // contains one — excluded files usually live in a subfolder, and
      // deleting that folder recursively deletes them anyway.
      if (excluded.contains(entityPath) ||
          excluded.any((path) => p.isWithin(entityPath, path))) {
        continue;
      }
      try {
        if (entity is Directory) {
          await entity.delete(recursive: true);
        } else {
          await entity.delete();
        }
      } catch (_) {}
    }
  }
}
