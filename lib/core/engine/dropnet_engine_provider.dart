import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../rust/rust_network_engine.dart';
import '../state/app_state.dart';
import 'dart_fallback_network_engine.dart';
import 'network_engine_contract.dart';

/// Selects the active [DropNetNetworkEngine] implementation.
///
/// On native platforms where `rust/dropnet_core` is bundled via Dart Native
/// Assets (`hook/build.dart`), this returns [RustNetworkEngine]. On Web or in
/// unit/widget tests without native binaries, it falls back cleanly to
/// [DartFallbackNetworkEngine].
final networkEngineProvider = Provider<DropNetNetworkEngine>((ref) {
  if (!kIsWeb && RustNetworkEngine.isAvailable) {
    final engine = RustNetworkEngine();
    ref.onDispose(() {
      unawaited(engine.dispose());
    });
    return engine;
  }

  final fallback = DartFallbackNetworkEngine(
    discovery: ref.read(discoveryServiceProvider),
    transfer: ref.read(tcpTransferServiceProvider),
  );
  ref.onDispose(() {
    unawaited(fallback.dispose());
  });
  return fallback;
});
