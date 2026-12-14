import 'package:material_ui/material_ui.dart';

import '../../core/networking/web_server_service.dart';
import '../../core/state/app_state.dart';
import '../../core/utils/file_utils.dart';
import '../../core/utils/transfer_visuals.dart';
import '../../models/transfer_model.dart';

enum IncomingTransferChannel { appToApp, webToApp }

class IncomingTransferDetailItem {
  const IncomingTransferDetailItem({
    required this.icon,
    required this.label,
    required this.value,
    this.isMonospace = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool isMonospace;
}

/// Pure presentation model unifying App-to-App ([IncomingTransferRequest]) and
/// Web-to-App ([WebIncomingUploadRequest]) approval prompts so UI components
/// render identical structure and detail parity across both transports.
class IncomingTransferRequestViewData {
  const IncomingTransferRequestViewData({
    required this.keyId,
    required this.rawId,
    required this.channel,
    required this.channelLabel,
    required this.transportBadge,
    required this.headline,
    required this.subtitle,
    required this.fileName,
    required this.size,
    required this.payloadTitle,
    required this.payloadSubtitle,
    required this.senderName,
    required this.senderAddress,
    required this.requestedAt,
    required this.details,
    required this.acceptLabel,
    required this.rejectLabel,
    this.batchFileCount,
    this.batchIndex,
    this.batchTotalBytes,
    this.batchBannerText,
    this.requiresVerification = false,
    this.supportsCountdownTimeout = false,
  });

  final String keyId;
  final String rawId;
  final IncomingTransferChannel channel;
  final String channelLabel;
  final String transportBadge;
  final String headline;
  final String subtitle;
  final String fileName;
  final int size;
  final String payloadTitle;
  final String payloadSubtitle;
  final String senderName;
  final String senderAddress;
  final DateTime requestedAt;
  final List<IncomingTransferDetailItem> details;
  final String acceptLabel;
  final String rejectLabel;
  final int? batchFileCount;
  final int? batchIndex;
  final int? batchTotalBytes;
  final String? batchBannerText;
  final bool requiresVerification;
  final bool supportsCountdownTimeout;

  bool get isBatch => (batchFileCount ?? 0) > 1;

  factory IncomingTransferRequestViewData.fromAppRequest(
    IncomingTransferRequest request, {
    String? destinationDirectory,
    bool requirePairingCode = false,
    bool isTrustedDevice = false,
  }) {
    final isBatch = (request.batchFileCount ?? 0) > 1;
    final requiresCode = requirePairingCode && request.pairingCode != null;
    final totalBytes = (request.batchTotalBytes ?? 0) > 0
        ? request.batchTotalBytes!
        : request.size;
    final kind = TransferVisuals.kindLabel(request.fileName);

    final securityText = requiresCode
        ? '6-digit verification required'
        : (isTrustedDevice ? 'Trusted paired device' : 'Manual approval');

    final details = _buildCommonDetails(
      senderName: request.fromDeviceName,
      senderAddress: request.fromAddress,
      transportLabel: 'Direct LAN (TLS 1.3)',
      fileSize: request.size,
      batchFileCount: request.batchFileCount,
      batchOneBasedIndex: isBatch ? (request.batchIndex ?? 0) + 1 : null,
      batchTotalBytes: request.batchTotalBytes,
      destinationDirectory: destinationDirectory,
      securityText: securityText,
    );

    return IncomingTransferRequestViewData(
      keyId: 'app:${request.id}',
      rawId: request.id,
      channel: IncomingTransferChannel.appToApp,
      channelLabel: 'App to App',
      transportBadge: 'Direct TLS',
      headline: isBatch
          ? 'Accept ${request.batchFileCount} files?'
          : 'Accept incoming file?',
      subtitle: 'Review sender details before saving to this device.',
      fileName: request.fileName,
      size: request.size,
      payloadTitle: isBatch
          ? '${request.batchFileCount} files (${request.fileName})'
          : request.fileName,
      payloadSubtitle: isBatch
          ? '${FileUtils.formatBytes(totalBytes)} total  •  Starting with $kind'
          : '$kind  •  ${FileUtils.formatBytes(request.size)}',
      senderName: request.fromDeviceName,
      senderAddress: request.fromAddress,
      requestedAt: request.requestedAt,
      details: details,
      acceptLabel: 'Accept',
      rejectLabel: 'Reject',
      batchFileCount: request.batchFileCount,
      batchIndex: isBatch ? (request.batchIndex ?? 0) + 1 : null,
      batchTotalBytes: request.batchTotalBytes,
      batchBannerText: isBatch
          ? 'Batch of ${request.batchFileCount} files (${FileUtils.formatBytes(totalBytes)}). Accepting receives all files in this batch.'
          : null,
      requiresVerification: requiresCode,
      supportsCountdownTimeout: true,
    );
  }

  factory IncomingTransferRequestViewData.fromWebRequest(
    WebIncomingUploadRequest request, {
    String? destinationDirectory,
    bool hasWebPin = false,
  }) {
    final isBatch = (request.batchFileCount ?? 0) > 1;
    final totalBytes = (request.batchTotalBytes ?? 0) > 0
        ? request.batchTotalBytes!
        : request.size;
    final kind = TransferVisuals.kindLabel(request.fileName);
    final securityText = hasWebPin
        ? 'PIN-verified HTTPS session'
        : 'Browser HTTPS upload';

    final details = _buildCommonDetails(
      senderName: request.peerName,
      senderAddress: request.ip,
      transportLabel: 'Web Portal (HTTPS)',
      fileSize: request.size,
      batchFileCount: request.batchFileCount,
      batchOneBasedIndex: isBatch ? (request.batchFileIndex ?? 1) : null,
      batchTotalBytes: request.batchTotalBytes,
      destinationDirectory: destinationDirectory,
      securityText: securityText,
    );

    return IncomingTransferRequestViewData(
      keyId: 'web:${request.id}',
      rawId: request.id,
      channel: IncomingTransferChannel.webToApp,
      channelLabel: 'Web to App',
      transportBadge: 'Web HTTPS',
      headline: isBatch
          ? 'Accept ${request.batchFileCount} files?'
          : 'Accept incoming file?',
      subtitle: 'Review sender details before saving to this device.',
      fileName: request.fileName,
      size: request.size,
      payloadTitle: isBatch
          ? '${request.batchFileCount} files (${request.fileName})'
          : request.fileName,
      payloadSubtitle: isBatch
          ? '${FileUtils.formatBytes(totalBytes)} total  •  Starting with $kind'
          : '$kind  •  ${FileUtils.formatBytes(request.size)}',
      senderName: request.peerName,
      senderAddress: request.ip,
      requestedAt: request.requestedAt,
      details: details,
      acceptLabel: 'Accept',
      rejectLabel: 'Reject',
      batchFileCount: request.batchFileCount,
      batchIndex: isBatch ? (request.batchFileIndex ?? 1) : null,
      batchTotalBytes: request.batchTotalBytes,
      batchBannerText: isBatch
          ? 'Batch of ${request.batchFileCount} files (${FileUtils.formatBytes(totalBytes)}). Accepting receives all files in this batch.'
          : null,
      requiresVerification: false,
      supportsCountdownTimeout: false,
    );
  }

  static List<IncomingTransferDetailItem> _buildCommonDetails({
    required String senderName,
    required String senderAddress,
    required String transportLabel,
    required int fileSize,
    required String securityText,
    int? batchFileCount,
    int? batchOneBasedIndex,
    int? batchTotalBytes,
    String? destinationDirectory,
  }) {
    final isBatch = (batchFileCount ?? 0) > 1;
    final cleanDest = (destinationDirectory ?? '').trim();
    final destinationLabel =
        cleanDest.isEmpty ? 'DropNet download folder' : cleanDest;

    final list = <IncomingTransferDetailItem>[
      IncomingTransferDetailItem(
        icon: Icons.devices_other_rounded,
        label: 'Sender',
        value: senderName,
      ),
      IncomingTransferDetailItem(
        icon: Icons.lan_outlined,
        label: 'IP address',
        value: senderAddress,
        isMonospace: true,
      ),
      IncomingTransferDetailItem(
        icon: Icons.swap_horiz_rounded,
        label: 'Transfer mode',
        value: transportLabel,
      ),
      IncomingTransferDetailItem(
        icon: Icons.data_usage_rounded,
        label: isBatch ? 'Current file size' : 'File size',
        value: FileUtils.formatBytes(fileSize),
      ),
      if (isBatch)
        IncomingTransferDetailItem(
          icon: Icons.layers_outlined,
          label: 'Batch progress',
          value: (batchTotalBytes ?? 0) > 0
              ? 'File ${batchOneBasedIndex ?? 1} of $batchFileCount (${FileUtils.formatBytes(batchTotalBytes!)})'
              : 'File ${batchOneBasedIndex ?? 1} of $batchFileCount',
        ),
      IncomingTransferDetailItem(
        icon: Icons.folder_outlined,
        label: 'Save to',
        value: destinationLabel,
      ),
      IncomingTransferDetailItem(
        icon: Icons.verified_user_outlined,
        label: 'Verification',
        value: securityText,
      ),
    ];
    return List<IncomingTransferDetailItem>.unmodifiable(list);
  }
}

class IncomingRequestQueueEntry {
  const IncomingRequestQueueEntry({
    required this.viewData,
    this.appRequest,
    this.webRequest,
  });

  final IncomingTransferRequestViewData viewData;
  final IncomingTransferRequest? appRequest;
  final WebIncomingUploadRequest? webRequest;
}

/// Pure coordination & mapping logic separated cleanly from Flutter widgets.
class IncomingTransferRequestLogic {
  const IncomingTransferRequestLogic._();

  static bool isTrustedAppPeer(
    AppState state,
    IncomingTransferRequest request,
  ) {
    final fromId = (request.fromDeviceId ?? '').trim();
    final fp = (request.fromTlsCertificateSha256 ?? '').trim().toLowerCase();
    return state.trustedPeers.any((peer) {
      if (fromId.isNotEmpty && peer.deviceId.trim() == fromId) {
        return true;
      }
      return fp.isNotEmpty &&
          peer.tlsCertificateSha256.trim().toLowerCase() == fp;
    });
  }

  static bool shouldAutoApproveAppRequest(
    AppState state,
    IncomingTransferRequest request,
  ) {
    if (state.requirePairingCodeForDirectTransfers) {
      return false;
    }
    if (state.quickSaveMode == QuickSaveMode.on) {
      return true;
    }
    if (state.quickSaveMode == QuickSaveMode.favorites) {
      final incomingId = (request.fromDeviceId ?? '').trim().toLowerCase();
      final incomingAddress = request.fromAddress.trim();
      return state.favoritePeers.any((peer) {
        final favoriteId = peer.deviceId.trim().toLowerCase();
        if (incomingId.isNotEmpty && favoriteId == incomingId) {
          return true;
        }
        return incomingId.isEmpty &&
            peer.lastKnownIp.trim().isNotEmpty &&
            peer.lastKnownIp.trim() == incomingAddress;
      });
    }
    return false;
  }

  static Duration? remainingTime(
    IncomingTransferRequestViewData viewData,
    int timeoutSeconds, {
    DateTime? now,
  }) {
    if (!viewData.supportsCountdownTimeout) return null;
    final current = now ?? DateTime.now();
    final elapsed = current.difference(viewData.requestedAt);
    return Duration(seconds: timeoutSeconds) - elapsed;
  }

  /// Combines pending App-to-App requests and Web-to-App uploads into one
  /// chronological queue with uniform view data.
  static List<IncomingRequestQueueEntry> buildUnifiedQueue(AppState state) {
    final destination = state.downloadDirectory;
    final hasWebPin = state.webState.pin.trim().isNotEmpty;
    final entries = <IncomingRequestQueueEntry>[
      for (final req in state.pendingIncomingRequests)
        IncomingRequestQueueEntry(
          viewData: IncomingTransferRequestViewData.fromAppRequest(
            req,
            destinationDirectory: destination,
            requirePairingCode: state.requirePairingCodeForDirectTransfers,
            isTrustedDevice: isTrustedAppPeer(state, req),
          ),
          appRequest: req,
        ),
      for (final req in state.pendingWebIncomingUploads)
        IncomingRequestQueueEntry(
          viewData: IncomingTransferRequestViewData.fromWebRequest(
            req,
            destinationDirectory: destination,
            hasWebPin: hasWebPin,
          ),
          webRequest: req,
        ),
    ];
    entries.sort(
      (a, b) => a.viewData.requestedAt.compareTo(b.viewData.requestedAt),
    );
    return List<IncomingRequestQueueEntry>.unmodifiable(entries);
  }
}
