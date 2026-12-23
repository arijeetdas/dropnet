import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// Native C-ABI bindings to `rust/dropnet_core` compiled automatically via
/// Dart Native Assets (`hook/build.dart` + `native_toolchain_rust`).
@Native<Pointer<Utf8> Function()>(symbol: 'dropnet_core_version')
external Pointer<Utf8> dropnetCoreVersion();

@Native<Void Function(Pointer<Utf8>)>(symbol: 'dropnet_free_string')
external void dropnetFreeString(Pointer<Utf8> ptr);

@Native<Void Function(Pointer<NativeFunction<Void Function(Pointer<Utf8>)>>)>(
  symbol: 'dropnet_set_event_callback',
)
external void dropnetSetEventCallback(
  Pointer<NativeFunction<Void Function(Pointer<Utf8>)>> callback,
);

@Native<Pointer<Utf8> Function(Pointer<Utf8>)>(symbol: 'dropnet_dispatch')
external Pointer<Utf8> dropnetDispatch(Pointer<Utf8> commandJson);
