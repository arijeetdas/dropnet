import '../../models/device_model.dart';
import '../../models/favorite_peer_model.dart';
import '../../models/transfer_model.dart';
import '../../models/trusted_peer_model.dart';

/// Result of filtering incoming transfer requests against pairing & queue
/// policies.
class IncomingRequestFilterResult {
  const IncomingRequestFilterResult({
    required this.acceptedRequests,
    required this.rejectedIds,
  });

  final List<IncomingTransferRequest> acceptedRequests;
  final List<String> rejectedIds;
}

/// Pure, UI-independent business logic for peer trust, pairing checks,
/// incoming request policy filtering, and favorite peer metadata sync.
class PeerTrustCoordinator {
  const PeerTrustCoordinator();

  String peerKey(String deviceId, String tlsCertificateSha256) {
    return '${deviceId.trim().toLowerCase()}|${tlsCertificateSha256.trim().toLowerCase()}';
  }

  bool isDeviceTrusted({
    required List<TrustedPeer> trustedPeers,
    required DeviceModel device,
  }) {
    final deviceId = device.deviceId.trim();
    final fingerprint = (device.tlsCertificateSha256 ?? '').trim().toLowerCase();
    if (deviceId.isEmpty || fingerprint.isEmpty) {
      return false;
    }
    final expected = peerKey(deviceId, fingerprint);
    return trustedPeers.any(
      (peer) => peerKey(peer.deviceId, peer.tlsCertificateSha256) == expected,
    );
  }

  bool isIncomingRequestTrusted({
    required List<TrustedPeer> trustedPeers,
    required IncomingTransferRequest request,
  }) {
    final fromDeviceId = (request.fromDeviceId ?? '').trim();
    final fingerprint = (request.fromTlsCertificateSha256 ?? '')
        .trim()
        .toLowerCase();
    if (fromDeviceId.isEmpty || fingerprint.isEmpty) {
      return false;
    }
    final expected = peerKey(fromDeviceId, fingerprint);
    return trustedPeers.any(
      (peer) => peerKey(peer.deviceId, peer.tlsCertificateSha256) == expected,
    );
  }

  IncomingRequestFilterResult filterIncomingRequests({
    required List<IncomingTransferRequest> requests,
    required List<TrustedPeer> trustedPeers,
    required bool requirePairingCode,
    required bool showIncomingRequestList,
    required int maxIncomingRequests,
  }) {
    var filtered = requests;
    final rejectedIds = <String>[];

    if (requirePairingCode) {
      final trusted = <IncomingTransferRequest>[];
      for (final req in filtered) {
        if (isIncomingRequestTrusted(trustedPeers: trustedPeers, request: req)) {
          trusted.add(req);
        } else {
          rejectedIds.add(req.id);
        }
      }
      filtered = trusted;
    }

    if (showIncomingRequestList) {
      final cap = maxIncomingRequests.clamp(1, 100);
      if (filtered.length > cap) {
        for (final overflow in filtered.skip(cap)) {
          rejectedIds.add(overflow.id);
        }
        filtered = filtered.take(cap).toList(growable: false);
      }
    }

    return IncomingRequestFilterResult(
      acceptedRequests: filtered,
      rejectedIds: rejectedIds,
    );
  }

  ({List<TrustedPeer> trustedPeers, List<String> systemMessages, bool changed})
  applyRemoteUnpair({
    required List<TrustedPeer> currentTrustedPeers,
    required RemoteUnpairNotice notice,
  }) {
    final targetKey = peerKey(
      notice.fromDeviceId,
      notice.fromTlsCertificateSha256,
    );
    final next = currentTrustedPeers
        .where(
          (peer) =>
              peerKey(peer.deviceId, peer.tlsCertificateSha256) != targetKey,
        )
        .toList(growable: false);
    if (next.length == currentTrustedPeers.length) {
      return (
        trustedPeers: currentTrustedPeers,
        systemMessages: const <String>[],
        changed: false,
      );
    }
    final fromName = notice.fromDeviceName.trim().isEmpty
        ? 'A paired device'
        : notice.fromDeviceName.trim();
    return (
      trustedPeers: next,
      systemMessages: <String>['$fromName unpaired this device.'],
      changed: true,
    );
  }

  List<FavoritePeer> syncFavoritesWithDevices(
    List<FavoritePeer> favorites,
    List<DeviceModel> devices,
  ) {
    if (favorites.isEmpty || devices.isEmpty) {
      return favorites;
    }
    final byId = <String, DeviceModel>{};
    for (final d in devices) {
      final id = d.deviceId.trim().toLowerCase();
      if (id.isNotEmpty) {
        byId[id] = d;
      }
    }
    if (byId.isEmpty) {
      return favorites;
    }
    var changed = false;
    final updated = favorites
        .map((fav) {
          final device = byId[fav.deviceId.trim().toLowerCase()];
          if (device == null) return fav;
          final next = fav.copyWith(
            deviceName: device.taggedName.trim().isEmpty
                ? device.deviceName.trim()
                : device.taggedName.trim(),
            manufacturer: device.manufacturer.trim(),
            platform: device.platform.trim(),
            lastKnownIp: device.ipAddress.trim(),
            lastSeenAt: device.lastSeen,
          );
          if (next.deviceName != fav.deviceName ||
              next.manufacturer != fav.manufacturer ||
              next.platform != fav.platform ||
              next.lastKnownIp != fav.lastKnownIp ||
              next.lastSeenAt != fav.lastSeenAt) {
            changed = true;
          }
          return next;
        })
        .toList(growable: false);
    return changed ? updated : favorites;
  }
}
