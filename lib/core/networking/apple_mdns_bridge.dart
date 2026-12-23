import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';

import '../../models/device_model.dart';
import '../engine/network_engine_contract.dart';

/// Apple-only (iOS / macOS) Bonjour mDNS bridge that feeds `_dropnet._tcp`
/// peers into [DropNetNetworkEngine.injectMdnsPeer] and [removeMdnsPeer].
///
/// Sideloaded iOS IPAs signed with free Apple IDs cannot hold the
/// `com.apple.developer.networking.multicast` entitlement, so Bonjour via
/// `NSBonjourServices` (`bonsoir`) remains the sanctioned iOS discovery path
/// while Rust owns the unified self-filtered peer table, UDP, TCP, and TLS 1.3
/// transfers.
class AppleMdnsBridge {
  AppleMdnsBridge(this._engine);

  final DropNetNetworkEngine _engine;
  BonsoirBroadcast? _broadcast;
  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _sub;
  final Set<String> _resolving = <String>{};
  bool _running = false;
  String _localDeviceId = '';

  static bool get isSupported =>
      !kIsWeb && (Platform.isIOS || Platform.isMacOS);

  Future<void> start({
    required NetworkEngineConfig config,
    required String tlsSha256,
  }) async {
    if (!isSupported) return;
    await stop();
    if (!config.broadcastingEnabled || config.fullPrivateMode) return;
    if (tlsSha256.trim().isEmpty) return;

    _running = true;
    _localDeviceId = config.deviceId;

    try {
      final service = BonsoirService(
        name: '${config.deviceBaseName} #${config.deviceNumber}',
        type: '_dropnet._tcp',
        port: config.listeningPort,
        attributes: {
          'deviceId': config.deviceId,
          'deviceType': config.deviceType,
          'manufacturer': config.manufacturerTag,
          'platform': config.platformTag,
          'tlsCertificateSha256': tlsSha256,
          'pairingModeEnabled': config.pairingModeEnabled ? '1' : '0',
          'fullPrivateModeEnabled': config.fullPrivateMode ? '1' : '0',
          'discoveryPort': config.discoveryPort.toString(),
        },
      );
      _broadcast = BonsoirBroadcast(service: service);
      await _broadcast!.initialize().timeout(const Duration(seconds: 3));
      await _broadcast!.start().timeout(const Duration(seconds: 3));

      _discovery = BonsoirDiscovery(type: '_dropnet._tcp');
      await _discovery!.initialize().timeout(const Duration(seconds: 3));
      _sub = _discovery!.eventStream?.listen(
        (event) => _onEvent(event, config),
        onError: (_) {},
      );
      await _discovery!.start().timeout(const Duration(seconds: 3));
    } catch (e) {
      if (kDebugMode) {
        print('[AppleMdnsBridge] mDNS startup error: $e');
      }
    }
  }

  void _onEvent(BonsoirDiscoveryEvent event, NetworkEngineConfig config) {
    if (!_running) return;
    if (event is BonsoirDiscoveryServiceFoundEvent) {
      final resolver = _discovery?.serviceResolver;
      if (resolver == null) return;
      final name = event.service.name;
      if (!_resolving.add(name)) return;
      unawaited(
        Future<void>.delayed(const Duration(seconds: 10), () {
          _resolving.remove(name);
        }),
      );
      event.service.resolve(resolver);
      return;
    }
    if (event is BonsoirDiscoveryServiceResolvedEvent ||
        event is BonsoirDiscoveryServiceUpdatedEvent) {
      final service = event.service;
      if (service == null) return;
      _resolving.remove(service.name);
      final rawId = (service.attributes['deviceId']?.toString() ?? '').trim();
      if (rawId == _localDeviceId) return;
      final pairing =
          (service.attributes['pairingModeEnabled']?.toString() ?? '0') == '1';
      final priv =
          (service.attributes['fullPrivateModeEnabled']?.toString() ?? '0') ==
              '1';
      if (pairing != config.pairingModeEnabled ||
          priv != config.fullPrivateMode) {
        return;
      }
      final fp = (service.attributes['tlsCertificateSha256']?.toString() ?? '')
          .trim()
          .toLowerCase();
      if (fp.isEmpty) return;

      final ipv4 = service.hostAddresses
          .map((a) => a.trim())
          .where((a) => a.isNotEmpty && !a.contains(':'))
          .firstOrNull;
      final host = ipv4 ?? (service.hostAddress ?? '').trim();
      if (host.isEmpty) return;

      final typeStr =
          service.attributes['deviceType']?.toString() ?? DeviceType.other.name;
      final devType = DeviceType.values.firstWhere(
        (e) => e.name == typeStr,
        orElse: () => DeviceType.other,
      );
      unawaited(
        _engine.injectMdnsPeer(
          DeviceModel(
            deviceId: rawId.isNotEmpty ? rawId : host,
            deviceName: service.name,
            manufacturer:
                (service.attributes['manufacturer']?.toString() ?? '').trim(),
            platform: (service.attributes['platform']?.toString() ?? '').trim(),
            ipAddress: host,
            deviceType: devType,
            isOnline: true,
            lastSeen: DateTime.now(),
            tlsCertificateSha256: fp,
            port: service.port,
          ),
        ),
      );
      return;
    }
    if (event is BonsoirDiscoveryServiceLostEvent) {
      final service = event.service;
      _resolving.remove(service.name);
      final rawId = (service.attributes['deviceId']?.toString() ?? '').trim();
      if (rawId.isNotEmpty) {
        unawaited(_engine.removeMdnsPeer(rawId));
      }
    }
  }

  Future<void> stop() async {
    _running = false;
    _resolving.clear();
    try {
      await _sub?.cancel();
    } catch (_) {}
    _sub = null;
    try {
      await _discovery?.stop().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _discovery = null;
    try {
      await _broadcast?.stop().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _broadcast = null;
  }
}
