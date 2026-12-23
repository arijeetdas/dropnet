import '../../core/utils/file_utils.dart';
import '../../models/transfer_model.dart';

enum TransferSessionMode { sending, receiving, parallelSending, mixed }

class TransferItemTelemetry {
  const TransferItemTelemetry({
    required this.item,
    required this.statusLabel,
    required this.speedText,
    required this.etaText,
    required this.progressFraction,
    required this.isTerminal,
    required this.isSuccess,
    required this.isFailure,
  });

  final TransferModel item;
  final String statusLabel;
  final String speedText;
  final String etaText;
  final double progressFraction;
  final bool isTerminal;
  final bool isSuccess;
  final bool isFailure;
}

class TransferDeviceGroupViewData {
  const TransferDeviceGroupViewData({
    required this.deviceName,
    required this.direction,
    required this.items,
    required this.completedCount,
    required this.totalCount,
    required this.totalBytes,
    required this.doneBytes,
    required this.progress,
    required this.speedBytesPerSec,
    required this.eta,
    required this.status,
  });

  final String deviceName;
  final TransferDirection direction;
  final List<TransferItemTelemetry> items;
  final int completedCount;
  final int totalCount;
  final int totalBytes;
  final double doneBytes;
  final double progress;
  final double speedBytesPerSec;
  final Duration? eta;
  final TransferStatus status;

  String get speedText => speedBytesPerSec > 0
      ? FileUtils.formatSpeed(speedBytesPerSec)
      : '--';

  String get etaText =>
      eta != null ? TransferSessionPresenter.formatDuration(eta!) : '--';

  String get statusLabel => TransferSessionPresenter.statusLabel(status);

  bool get isTerminal => TransferSessionPresenter.isTerminal(status);
  bool get isSuccess => status == TransferStatus.completed;
  bool get isFailure =>
      status == TransferStatus.failed || status == TransferStatus.canceled;
}

class TransferSessionViewData {
  const TransferSessionViewData({
    required this.mode,
    required this.items,
    required this.telemetryItems,
    required this.deviceGroups,
    required this.sessionIds,
    required this.totalBytes,
    required this.doneBytes,
    required this.overallProgress,
    required this.completedCount,
    required this.expectedCount,
    required this.currentSpeed,
    required this.estimatedRemaining,
    required this.elapsed,
    required this.allDone,
    required this.isCanceled,
    required this.hasErrors,
  });

  final TransferSessionMode mode;
  final List<TransferModel> items;
  final List<TransferItemTelemetry> telemetryItems;
  final List<TransferDeviceGroupViewData> deviceGroups;
  final List<String> sessionIds;
  final int totalBytes;
  final double doneBytes;
  final double overallProgress;
  final int completedCount;
  final int expectedCount;
  final double currentSpeed;
  final Duration? estimatedRemaining;
  final Duration elapsed;
  final bool allDone;
  final bool isCanceled;
  final bool hasErrors;

  bool get isEmpty => items.isEmpty;
  bool get isParallel => mode == TransferSessionMode.parallelSending;

  String get modeBadge {
    if (allDone && !isCanceled && !hasErrors) {
      return switch (mode) {
        TransferSessionMode.sending => 'Sent',
        TransferSessionMode.receiving => 'Received',
        TransferSessionMode.parallelSending =>
          'Sent (${deviceGroups.length} devices)',
        TransferSessionMode.mixed => 'Completed',
      };
    }
    return switch (mode) {
      TransferSessionMode.sending => 'Sending',
      TransferSessionMode.receiving => 'Receiving',
      TransferSessionMode.parallelSending =>
        'Parallel Send (${deviceGroups.length} devices)',
      TransferSessionMode.mixed => 'Active Session',
    };
  }

  String get headerTitle {
    if (allDone) {
      if (isCanceled) return 'Transfer Cancelled';
      if (hasErrors) return 'Completed with Issues';
      return mode == TransferSessionMode.receiving
          ? 'Files Received'
          : 'Transfer Complete';
    }
    return switch (mode) {
      TransferSessionMode.sending => 'Sending Files',
      TransferSessionMode.receiving => 'Receiving Files',
      TransferSessionMode.parallelSending => 'Parallel Transfer',
      TransferSessionMode.mixed => 'Transfer Session',
    };
  }

  String get headerSubtitle {
    if (items.isEmpty) {
      return 'Waiting for transfer activity…';
    }
    if (allDone) {
      if (isCanceled) {
        return '$completedCount of $expectedCount files completed before cancellation.';
      }
      if (hasErrors) {
        return '$completedCount of $expectedCount files succeeded; review failed items below.';
      }
      if (mode == TransferSessionMode.parallelSending) {
        return 'Delivered $completedCount files across ${deviceGroups.length} devices.';
      }
      return mode == TransferSessionMode.receiving
          ? 'All $completedCount files saved cleanly to this device.'
          : 'All $completedCount files delivered cleanly.';
    }
    final activePeers = deviceGroups.length;
    return switch (mode) {
      TransferSessionMode.parallelSending =>
        '$completedCount of $expectedCount files • $activePeers targets in parallel',
      TransferSessionMode.receiving =>
        '$completedCount of $expectedCount files from ${_primaryPeerName()}',
      TransferSessionMode.sending =>
        '$completedCount of $expectedCount files to ${_primaryPeerName()}',
      TransferSessionMode.mixed => '$completedCount of $expectedCount files',
    };
  }

  /// Fixed-slot Speed label (never swaps into percentage or time).
  String get speedLabel {
    if (allDone) {
      if (elapsed.inMilliseconds >= 500 && doneBytes > 0) {
        final avg = doneBytes / (elapsed.inMilliseconds / 1000.0);
        return FileUtils.formatSpeed(avg);
      }
      return '--';
    }
    if (currentSpeed > 0) {
      return FileUtils.formatSpeed(currentSpeed);
    }
    return '--';
  }

  String get speedCaption => allDone ? 'Average speed' : 'Live speed';

  /// Fixed-slot Time label (never swaps into speed or percentage).
  String get timeLabel {
    if (allDone) {
      return TransferSessionPresenter.formatDuration(elapsed);
    }
    if (estimatedRemaining != null) {
      return TransferSessionPresenter.formatDuration(estimatedRemaining!);
    }
    return '--';
  }

  String get timeCaption => allDone ? 'Total time' : 'Time left';

  String get elapsedLabel => TransferSessionPresenter.formatDuration(elapsed);

  String _primaryPeerName() {
    if (deviceGroups.isEmpty) return 'peer';
    return deviceGroups.first.deviceName;
  }
}

/// Pure presentation logic for active & completed transfer sessions across
/// Sending, Receiving, and Parallel Multi-Device Sending modes.
class TransferSessionPresenter {
  const TransferSessionPresenter._();

  static TransferSessionViewData build(
    List<TransferModel> items, {
    required bool parallelSendingEnabled,
    DateTime? now,
  }) {
    final currentTime = now ?? DateTime.now();
    if (items.isEmpty) {
      return TransferSessionViewData(
        mode: parallelSendingEnabled
            ? TransferSessionMode.parallelSending
            : TransferSessionMode.sending,
        items: const [],
        telemetryItems: const [],
        deviceGroups: const [],
        sessionIds: const [],
        totalBytes: 0,
        doneBytes: 0,
        overallProgress: 0,
        completedCount: 0,
        expectedCount: 0,
        currentSpeed: 0,
        estimatedRemaining: null,
        elapsed: Duration.zero,
        allDone: false,
        isCanceled: false,
        hasErrors: false,
      );
    }

    final telemetryItems = items.map(_buildItemTelemetry).toList(growable: false);

    // Group by device (preserving chronological appearance order).
    final groupedRaw = <String, List<TransferItemTelemetry>>{};
    for (final entry in telemetryItems) {
      final rawName = entry.item.deviceName.trim();
      final key = rawName.isEmpty ? 'Unknown Device' : rawName;
      groupedRaw.putIfAbsent(key, () => []).add(entry);
    }

    final deviceGroups = groupedRaw.entries
        .map((e) => _buildDeviceGroup(e.key, e.value))
        .toList(growable: false);

    final hasSent = items.any((i) => i.direction == TransferDirection.sent);
    final hasReceived = items.any(
      (i) => i.direction == TransferDirection.received,
    );

    final TransferSessionMode mode;
    if (hasSent && hasReceived) {
      mode = TransferSessionMode.mixed;
    } else if (hasReceived) {
      mode = TransferSessionMode.receiving;
    } else if (parallelSendingEnabled && deviceGroups.length > 1) {
      mode = TransferSessionMode.parallelSending;
    } else {
      mode = TransferSessionMode.sending;
    }

    // Aggregate expected totals per distinct transfer session so parallel
    // multi-device sends compute combined bytes & file counts accurately.
    final sessionBuckets = <String, List<TransferModel>>{};
    final distinctSessionIds = <String>[];
    for (final item in items) {
      final sid = (item.sessionId ?? '').trim();
      if (sid.isNotEmpty && !distinctSessionIds.contains(sid)) {
        distinctSessionIds.add(sid);
      }
      final bucketKey = sid.isNotEmpty
          ? 'sid:$sid'
          : 'peer:${item.direction.name}:${item.deviceName.trim()}';
      sessionBuckets.putIfAbsent(bucketKey, () => []).add(item);
    }

    var effectiveTotalBytes = 0;
    var expectedCount = 0;
    for (final bucket in sessionBuckets.values) {
      final bucketSumBytes = bucket.fold<int>(0, (sum, i) => sum + i.size);
      final declaredTotalBytes = bucket
          .map((i) => i.sessionTotalBytes ?? 0)
          .fold<int>(0, (prev, b) => b > prev ? b : prev);
      effectiveTotalBytes += declaredTotalBytes > bucketSumBytes
          ? declaredTotalBytes
          : bucketSumBytes;

      final declaredCount = bucket
          .map((i) => i.sessionFileCount ?? 0)
          .fold<int>(0, (prev, c) => c > prev ? c : prev);
      expectedCount += declaredCount > bucket.length
          ? declaredCount
          : bucket.length;
    }

    final doneBytes = items.fold<double>(0.0, (sum, item) {
      if (item.status == TransferStatus.completed) {
        return sum + item.size;
      }
      return sum + (item.size * item.progress.clamp(0.0, 1.0));
    });

    final overallProgress = effectiveTotalBytes <= 0
        ? 0.0
        : (doneBytes / effectiveTotalBytes).clamp(0.0, 1.0);

    final completedCount = items
        .where((item) => item.status == TransferStatus.completed)
        .length;
    final hasCanceled = items.any(
      (item) => item.status == TransferStatus.canceled,
    );
    final hasErrors = items.any(
      (item) =>
          item.status == TransferStatus.failed ||
          item.status == TransferStatus.canceled,
    );
    final hasInFlight = items.any((item) => !isTerminal(item.status));

    // Never mark parallel sessions done while another target still transfers.
    final allDone = !hasInFlight && (hasErrors || items.length >= expectedCount);

    final currentSpeed = items.fold<double>(0.0, (sum, item) {
      if (item.status == TransferStatus.transferring && item.speed > 0) {
        return sum + item.speed;
      }
      return sum;
    });

    Duration? estimatedRemaining;
    if (allDone) {
      estimatedRemaining = Duration.zero;
    } else if (currentSpeed > 1.0) {
      final remaining = (effectiveTotalBytes - doneBytes).clamp(
        0.0,
        effectiveTotalBytes.toDouble(),
      );
      estimatedRemaining = Duration(
        seconds: (remaining / currentSpeed).round(),
      );
    } else {
      for (final item in items) {
        if (item.status == TransferStatus.transferring && item.eta != null) {
          if (estimatedRemaining == null || item.eta! > estimatedRemaining) {
            estimatedRemaining = item.eta;
          }
        }
      }
    }

    // Measure elapsed time strictly from the actual transfer start (after
    // receiver approval), never from the initial `connecting` request wait,
    // and freeze deterministically when all items reach a terminal state.
    DateTime? earliestTransferStart;
    DateTime? latestCompletedAt;
    for (final item in items) {
      final actualStart = item.transferStartedAt ??
          ((item.status != TransferStatus.connecting &&
                  item.status != TransferStatus.pending)
              ? item.startedAt
              : null);
      if (actualStart != null &&
          (earliestTransferStart == null ||
              actualStart.isBefore(earliestTransferStart))) {
        earliestTransferStart = actualStart;
      }
      final doneAt = item.completedAt;
      if (doneAt != null &&
          (latestCompletedAt == null || doneAt.isAfter(latestCompletedAt))) {
        latestCompletedAt = doneAt;
      }
    }
    final Duration elapsed;
    if (earliestTransferStart == null) {
      elapsed = Duration.zero;
    } else {
      final endTime = allDone ? (latestCompletedAt ?? currentTime) : currentTime;
      final rawElapsed = endTime.difference(earliestTransferStart);
      elapsed = rawElapsed.isNegative ? Duration.zero : rawElapsed;
    }

    return TransferSessionViewData(
      mode: mode,
      items: List<TransferModel>.unmodifiable(items),
      telemetryItems: List<TransferItemTelemetry>.unmodifiable(telemetryItems),
      deviceGroups: List<TransferDeviceGroupViewData>.unmodifiable(deviceGroups),
      sessionIds: List<String>.unmodifiable(distinctSessionIds),
      totalBytes: effectiveTotalBytes,
      doneBytes: doneBytes,
      overallProgress: overallProgress,
      completedCount: completedCount,
      expectedCount: expectedCount,
      currentSpeed: currentSpeed,
      estimatedRemaining: estimatedRemaining,
      elapsed: elapsed,
      allDone: allDone,
      isCanceled: hasCanceled && !items.any((i) => i.status == TransferStatus.failed),
      hasErrors: hasErrors,
    );
  }

  static TransferItemTelemetry _buildItemTelemetry(TransferModel item) {
    final terminal = isTerminal(item.status);
    final success = item.status == TransferStatus.completed;
    final failure =
        item.status == TransferStatus.failed ||
        item.status == TransferStatus.canceled;
    final progressFraction = success
        ? 1.0
        : item.progress.clamp(0.0, 1.0).toDouble();

    final speedText = item.status == TransferStatus.transferring
        ? (item.speed > 0 ? FileUtils.formatSpeed(item.speed) : '--')
        : statusLabel(item.status);

    final etaText = item.status == TransferStatus.transferring
        ? (item.eta != null ? formatDuration(item.eta!) : '--')
        : '--';

    return TransferItemTelemetry(
      item: item,
      statusLabel: statusLabel(item.status),
      speedText: speedText,
      etaText: etaText,
      progressFraction: progressFraction,
      isTerminal: terminal,
      isSuccess: success,
      isFailure: failure,
    );
  }

  static TransferDeviceGroupViewData _buildDeviceGroup(
    String deviceName,
    List<TransferItemTelemetry> items,
  ) {
    final direction = items.first.item.direction;
    final declaredTotalBytes = items
        .map((e) => e.item.sessionTotalBytes ?? 0)
        .fold<int>(0, (prev, b) => b > prev ? b : prev);
    final sumBytes = items.fold<int>(0, (sum, e) => sum + e.item.size);
    final totalBytes = declaredTotalBytes > sumBytes
        ? declaredTotalBytes
        : sumBytes;

    final declaredCount = items
        .map((e) => e.item.sessionFileCount ?? 0)
        .fold<int>(0, (prev, c) => c > prev ? c : prev);
    final totalCount = declaredCount > items.length
        ? declaredCount
        : items.length;

    final doneBytes = items.fold<double>(0.0, (sum, e) {
      if (e.item.status == TransferStatus.completed) {
        return sum + e.item.size;
      }
      return sum + (e.item.size * e.item.progress.clamp(0.0, 1.0));
    });
    final progress = totalBytes <= 0
        ? 0.0
        : (doneBytes / totalBytes).clamp(0.0, 1.0);

    final speed = items.fold<double>(
      0.0,
      (sum, e) =>
          e.item.status == TransferStatus.transferring && e.item.speed > 0
          ? sum + e.item.speed
          : sum,
    );
    final remainingBytes = (totalBytes - doneBytes).clamp(
      0.0,
      totalBytes.toDouble(),
    );
    final eta = speed > 1.0
        ? Duration(seconds: (remainingBytes / speed).round())
        : null;

    final completedCount = items
        .where((e) => e.item.status == TransferStatus.completed)
        .length;

    var status = TransferStatus.connecting;
    if (items.any((e) => e.item.status == TransferStatus.transferring)) {
      status = TransferStatus.transferring;
    } else if (items.any((e) => e.item.status == TransferStatus.connecting) ||
        items.any((e) => e.item.status == TransferStatus.pending)) {
      status = TransferStatus.connecting;
    } else if (items.any((e) => e.item.status == TransferStatus.failed)) {
      status = TransferStatus.failed;
    } else if (items.any((e) => e.item.status == TransferStatus.canceled)) {
      status = TransferStatus.canceled;
    } else if (items.every((e) => e.item.status == TransferStatus.completed) &&
        items.length >= totalCount) {
      status = TransferStatus.completed;
    }

    return TransferDeviceGroupViewData(
      deviceName: deviceName,
      direction: direction,
      items: List<TransferItemTelemetry>.unmodifiable(items),
      completedCount: completedCount,
      totalCount: totalCount,
      totalBytes: totalBytes,
      doneBytes: doneBytes,
      progress: progress,
      speedBytesPerSec: speed,
      eta: eta,
      status: status,
    );
  }

  static bool isTerminal(TransferStatus status) {
    return status == TransferStatus.completed ||
        status == TransferStatus.failed ||
        status == TransferStatus.canceled;
  }

  static String statusLabel(TransferStatus status) {
    return switch (status) {
      TransferStatus.pending => 'Pending',
      TransferStatus.connecting => 'Connecting',
      TransferStatus.transferring => 'Transferring',
      TransferStatus.paused => 'Paused',
      TransferStatus.completed => 'Completed',
      TransferStatus.canceled => 'Cancelled',
      TransferStatus.failed => 'Failed',
    };
  }

  static String formatDuration(Duration duration) {
    final safe = duration.isNegative ? Duration.zero : duration;
    final hours = safe.inHours;
    final minutes = safe.inMinutes % 60;
    final seconds = safe.inSeconds % 60;
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString()}:${seconds.toString().padLeft(2, '0')}';
  }
}
