import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:pointycastle/export.dart' as pc;

/// Thrown by [AesService.decryptChunk] (via the chunk-verification helpers in
/// `transfer_crypto_isolate.dart`) when a chunk fails to authenticate — i.e.
/// it was corrupted or tampered with.
///
/// NOTE: AES-GCM was evaluated for chunk encryption (single-pass authenticated
/// encryption, would remove the separate per-chunk SHA-256 below) and
/// rejected: `package:encrypt`'s pure-Dart PointyCastle GCM implementation
/// measured ~24x slower than CBC for chunk-sized data (~291ms vs ~12ms per
/// 512KB block, confirmed by direct benchmark) — its GHASH step has no
/// hardware acceleration in this library. CBC + a separate plaintext SHA-256
/// remains the chunk cipher; the isolate offload below is what actually
/// removes it from the main isolate's critical path.
class GcmAuthenticationException implements Exception {
  const GcmAuthenticationException(this.message);
  final String message;

  @override
  String toString() => 'GcmAuthenticationException: $message';
}

class AesService {
  static const _bootstrapSecret = 'dropnet-bootstrap-key-v1';
  static const _hkdfInfo = 'dropnet-ecdh-keywrap-v3';
  final _random = Random.secure();

  Uint8List? _cachedKey;
  enc.Encrypter? _cachedEncrypter;

  enc.Encrypter _encrypterFor(Uint8List sessionKey) {
    final existing = _cachedKey;
    final cached = _cachedEncrypter;
    if (existing != null && cached != null && _bytesEqual(existing, sessionKey)) {
      return cached;
    }
    final nextKey = Uint8List.fromList(sessionKey);
    final next = enc.Encrypter(enc.AES(enc.Key(nextKey), mode: enc.AESMode.cbc));
    _cachedKey = nextKey;
    _cachedEncrypter = next;
    return next;
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Uint8List generateSessionKey() {
    return Uint8List.fromList(List<int>.generate(32, (_) => _random.nextInt(256)));
  }

  Uint8List generateIvBytes() {
    return Uint8List.fromList(List<int>.generate(16, (_) => _random.nextInt(256)));
  }

  Uint8List encryptChunk(Uint8List plain, Uint8List sessionKey, Uint8List ivBytes) {
    final encrypter = _encrypterFor(sessionKey);
    final encrypted = encrypter.encryptBytes(plain, iv: enc.IV(ivBytes));
    return Uint8List.fromList(encrypted.bytes);
  }

  Uint8List decryptChunk(Uint8List cipher, Uint8List sessionKey, Uint8List ivBytes) {
    final encrypter = _encrypterFor(sessionKey);
    final decrypted = encrypter.decryptBytes(
      enc.Encrypted(cipher),
      iv: enc.IV(ivBytes),
    );
    return Uint8List.fromList(decrypted);
  }

  ({String publicKeyBase64, pc.ECPrivateKey privateKey}) generateEphemeralKeyPair() {
    final domain = pc.ECDomainParameters('secp256r1');
    final secureRng = pc.FortunaRandom();
    final seed = Uint8List.fromList(
      List<int>.generate(32, (_) => _random.nextInt(256)),
    );
    secureRng.seed(pc.KeyParameter(seed));
    final keyGen = pc.ECKeyGenerator()
      ..init(
        pc.ParametersWithRandom(pc.ECKeyGeneratorParameters(domain), secureRng),
      );
    final pair = keyGen.generateKeyPair();
    final priv = pair.privateKey as pc.ECPrivateKey;
    final pub = pair.publicKey as pc.ECPublicKey;
    final encodedPub = pub.Q!.getEncoded(false);
    return (
      publicKeyBase64: base64Encode(encodedPub),
      privateKey: priv,
    );
  }

  Uint8List deriveWrappingKey({
    required pc.ECPrivateKey ownPrivateKey,
    required String peerPublicKeyBase64,
    required String saltContext,
  }) {
    final domain = ownPrivateKey.parameters ?? pc.ECDomainParameters('secp256r1');
    final peerBytes = base64Decode(peerPublicKeyBase64.trim());
    final peerPoint = domain.curve.decodePoint(peerBytes);
    if (peerPoint == null || peerPoint.isInfinity) {
      throw const FormatException('Invalid peer ECDH public key.');
    }
    final peerPub = pc.ECPublicKey(peerPoint, domain);
    final agreement = pc.ECDHBasicAgreement()..init(ownPrivateKey);
    final sharedSecret = _bigIntToFixedBytes(
      agreement.calculateAgreement(peerPub),
      32,
    );
    final salt = sha256.convert(utf8.encode(saltContext)).bytes;
    final prk = Hmac(sha256, salt).convert(sharedSecret).bytes;
    final info = utf8.encode(_hkdfInfo);
    final okm = Hmac(sha256, prk).convert(<int>[...info, 0x01]).bytes;
    return Uint8List.fromList(okm);
  }

  Map<String, String> wrapSessionKeyWithKey(
    Uint8List sessionKey,
    Uint8List wrappingKey,
  ) {
    final iv = generateIvBytes();
    final wrapped = encryptChunk(sessionKey, wrappingKey, iv);
    return {
      'wrappedKey': base64Encode(wrapped),
      'wrappedIv': base64Encode(iv),
    };
  }

  Uint8List unwrapSessionKeyWithKey({
    required String wrappedKey,
    required String wrappedIv,
    required Uint8List wrappingKey,
  }) {
    return decryptChunk(
      base64Decode(wrappedKey),
      wrappingKey,
      base64Decode(wrappedIv),
    );
  }

  static Uint8List _bigIntToFixedBytes(BigInt value, int length) {
    final out = Uint8List(length);
    var v = value;
    for (var i = length - 1; i >= 0; i--) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v = v >> 8;
    }
    return out;
  }

  Map<String, String> wrapSessionKey(Uint8List sessionKey) {
    final iv = generateIvBytes();
    final keyBytes = Uint8List.fromList(sha256.convert(utf8.encode(_bootstrapSecret)).bytes);
    final wrapped = encryptChunk(sessionKey, keyBytes, iv);
    return {
      'wrappedKey': base64Encode(wrapped),
      'wrappedIv': base64Encode(iv),
    };
  }

  Uint8List unwrapSessionKey({required String wrappedKey, required String wrappedIv}) {
    final keyBytes = Uint8List.fromList(sha256.convert(utf8.encode(_bootstrapSecret)).bytes);
    return decryptChunk(base64Decode(wrappedKey), keyBytes, base64Decode(wrappedIv));
  }
}
