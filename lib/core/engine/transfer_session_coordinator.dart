import '../../models/transfer_model.dart';

/// Pure, UI-independent coordinator that maintains the active transfer session
/// map, builds sorted session snapshots, and produces history entries with
/// synchronized active-transfer durations.
class TransferSessionCoordinator {
  final Map<String, TransferModel> _sessionMap = <String, TransferModel>{};

  void clear() {
    _sessionMap.clear();
  }

  void clearIfTerminal() {
    if (_sessionMap.values.every((t) => isTerminalStatus(t.status))) {
      _sessionMap.clear();
    }
  }

  ({bool becameActive, List<TransferModel> items}) onActiveTransfers({
    required List<TransferModel> activeTransfers,
    required bool currentlyActive,
  }) {
    if (activeTransfers.isNotEmpty && !currentlyActive) {
      _sessionMap.clear();
      for (final t in activeTransfers) {
        _sessionMap[t.id] = t;
      }
      return (becameActive: true, items: sortedItems());
    }
    if (currentlyActive) {
      for (final t in activeTransfers) {
        _sessionMap[t.id] = t;
      }
    }
    return (
      becameActive: false,
      items: currentlyActive ? sortedItems() : const <TransferModel>[],
    );
  }

  ({bool becameActive, List<TransferModel> items}) onCompletedTransfer({
    required TransferModel completed,
    required bool currentlyActive,
    required bool activeTransfersEmpty,
  }) {
    var becameActive = false;
    if (!currentlyActive && activeTransfersEmpty) {
      _sessionMap.clear();
      becameActive = true;
    }
    _sessionMap[completed.id] = completed;
    return (becameActive: becameActive, items: sortedItems());
  }

  void markItemsCanceled(Iterable<TransferModel> items) {
    final now = DateTime.now();
    for (final item in items) {
      if (!isTerminalStatus(item.status)) {
        final current = _sessionMap[item.id];
        if (current != null) {
          _sessionMap[item.id] = current.copyWith(
            status: TransferStatus.canceled,
            completedAt: current.completedAt ?? now,
            errorMessage: item.direction == TransferDirection.received
                ? 'Cancelled by recipient.'
                : 'Cancelled by sender.',
          );
        }
      }
    }
  }

  List<TransferModel> sortedItems() {
    final items = _sessionMap.values.toList(growable: false)
      ..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return items;
  }

  TransferHistoryEntry buildHistoryEntry({
    required TransferModel transfer,
    required Duration duration,
  }) {
    return TransferHistoryEntry(
      fileName: transfer.fileName,
      size: transfer.size,
      date: transfer.completedAt ?? DateTime.now(),
      deviceName: transfer.deviceName,
      status: transfer.status,
      duration: duration,
      direction: transfer.direction,
      localPath: transfer.localPath,
    );
  }

  static bool isTerminalStatus(TransferStatus status) {
    return status == TransferStatus.completed ||
        status == TransferStatus.failed ||
        status == TransferStatus.canceled;
  }
}
