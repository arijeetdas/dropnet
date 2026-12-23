import 'package:hooks/hooks.dart';
import 'package:native_toolchain_rust/native_toolchain_rust.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    await const RustBuilder(
      assetName: 'core/rust/dropnet_ffi.dart',
      cratePath: 'rust',
    ).run(input: input, output: output);
  });
}
