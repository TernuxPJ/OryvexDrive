import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

/// Exception thrown when an encryption vault password is incorrect.
class InvalidVaultPasswordException implements Exception {
  final String message;
  const InvalidVaultPasswordException([
    this.message = 'Wrong encryption password.',
  ]);

  @override
  String toString() => message;
}

/// Encrypted master-key vault persisted inside the index metadata.
class EncryptionVault {
  final int version;
  final String keyId;
  final String saltBase64;
  final String ivBase64;
  final String wrappedKeyBase64;
  final String authTagBase64;
  final int updatedAtMs;

  const EncryptionVault({
    this.version = 1,
    required this.keyId,
    required this.saltBase64,
    required this.ivBase64,
    required this.wrappedKeyBase64,
    required this.authTagBase64,
    required this.updatedAtMs,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'v': version,
        'id': keyId,
        'salt': saltBase64,
        'iv': ivBase64,
        'key': wrappedKeyBase64,
        'tag': authTagBase64,
        'at': updatedAtMs,
      };

  factory EncryptionVault.fromJson(Map<String, dynamic> json) => EncryptionVault(
        version: (json['v'] as num?)?.toInt() ?? 1,
        keyId: (json['id'] as String?) ?? '',
        saltBase64: (json['salt'] as String?) ?? (json['sal'] as String?) ?? '',
        ivBase64: (json['iv'] as String?) ?? '',
        wrappedKeyBase64:
            (json['key'] as String?) ?? (json['chave'] as String?) ?? '',
        authTagBase64: (json['tag'] as String?) ?? '',
        updatedAtMs: (json['at'] as num?)?.toInt() ?? 0,
      );
}

/// Result of creating a new master key and its password-wrapped vault.
class VaultCreationResult {
  final Uint8List masterKey;
  final EncryptionVault vault;

  const VaultCreationResult({
    required this.masterKey,
    required this.vault,
  });
}

/// Streaming AES-256-CTR cipher for encrypting a newly uploaded file part.
class StreamFileCipher {
  final String ivBase64;
  final CTRStreamCipher _cipher;

  StreamFileCipher._(this.ivBase64, this._cipher);

  /// Encrypts the next sequential chunk of bytes.
  Uint8List process(Uint8List chunk) {
    if (chunk.isEmpty) return Uint8List(0);
    return _cipher.process(chunk);
  }
}

/// Optional client-side AES-256-CTR file encryption and Scrypt + AES-256-GCM key vault.
///
/// - Each uploaded file gets a random 16-byte IV and is encrypted with AES-256-CTR
///   before leaving the machine, supporting random-access byte-range decryption
///   for video seeking and Windows thumbnail generation.
/// - The random 32-byte master key is wrapped with Scrypt (`N=32768, r=8, p=1`) +
///   AES-256-GCM using the user's password and stored in the channel index.
class EncryptionService {
  static const int scryptN = 1 << 15; // 32768
  static const int scryptR = 8;
  static const int scryptP = 1;
  static const int keyLengthBytes = 32;
  static const int minPasswordLength = 6;

  static final Random _secureRandom = Random.secure();

  static Uint8List randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _secureRandom.nextInt(256);
    }
    return out;
  }

  /// Derives a 256-bit wrapping key from [password] and [salt] using Scrypt.
  static Uint8List deriveKey(String password, Uint8List salt) {
    final derivator = Scrypt()
      ..init(ScryptParameters(scryptN, scryptR, scryptP, keyLengthBytes, salt));
    return derivator.process(Uint8List.fromList(utf8.encode(password)));
  }

  /// Short non-reversible fingerprint of a 32-byte master key.
  static String keyFingerprint(Uint8List masterKey) {
    final prefix = utf8.encode('oryvexdrive-key-id');
    final combined = Uint8List(prefix.length + masterKey.length)
      ..setAll(0, prefix)
      ..setAll(prefix.length, masterKey);
    return sha256.convert(combined).toString().substring(0, 16);
  }

  /// Generates a fresh random 256-bit master key and wraps it with [password].
  static VaultCreationResult createVault(String password) {
    final masterKey = randomBytes(keyLengthBytes);
    final vault = wrapMasterKey(masterKey, password);
    return VaultCreationResult(masterKey: masterKey, vault: vault);
  }

  /// Wraps an existing 256-bit [masterKey] with [password] using Scrypt + AES-256-GCM.
  static EncryptionVault wrapMasterKey(Uint8List masterKey, String password) {
    if (masterKey.length != keyLengthBytes) {
      throw ArgumentError('Master key must be 32 bytes.');
    }
    if (password.length < minPasswordLength) {
      throw ArgumentError(
        'The password must be at least $minPasswordLength characters.',
      );
    }

    final salt = randomBytes(16);
    final iv = randomBytes(12);
    final wrappingKey = deriveKey(password, salt);

    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        true,
        AEADParameters(KeyParameter(wrappingKey), 128, iv, Uint8List(0)),
      );

    final output = cipher.process(masterKey);
    final ciphertext = output.sublist(0, output.length - 16);
    final authTag = output.sublist(output.length - 16);

    return EncryptionVault(
      version: 1,
      keyId: keyFingerprint(masterKey),
      saltBase64: base64Encode(salt),
      ivBase64: base64Encode(iv),
      wrappedKeyBase64: base64Encode(ciphertext),
      authTagBase64: base64Encode(authTag),
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Unwraps and returns the 256-bit master key from [vault] using [password].
  /// Throws [InvalidVaultPasswordException] if the password is wrong or tag fails.
  static Uint8List unlockVault(EncryptionVault vault, String password) {
    try {
      final salt = Uint8List.fromList(base64Decode(vault.saltBase64));
      final iv = Uint8List.fromList(base64Decode(vault.ivBase64));
      final ciphertext = Uint8List.fromList(base64Decode(vault.wrappedKeyBase64));
      final authTag = Uint8List.fromList(base64Decode(vault.authTagBase64));
      final wrappingKey = deriveKey(password, salt);

      final combined = Uint8List(ciphertext.length + authTag.length)
        ..setAll(0, ciphertext)
        ..setAll(ciphertext.length, authTag);

      final cipher = GCMBlockCipher(AESEngine())
        ..init(
          false,
          AEADParameters(KeyParameter(wrappingKey), 128, iv, Uint8List(0)),
        );

      return cipher.process(combined);
    } catch (_) {
      throw const InvalidVaultPasswordException();
    }
  }

  /// Computes the 128-bit big-endian CTR counter block for a given byte [offset].
  static Uint8List counterForOffset(Uint8List iv, int offset) {
    if (iv.length != 16) {
      throw ArgumentError('AES-CTR IV must be 16 bytes.');
    }
    final hexIv = iv.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final blockIndex = BigInt.from(offset ~/ 16);
    final modulus = BigInt.one << 128;
    final value = (BigInt.parse(hexIv, radix: 16) + blockIndex) % modulus;
    final hexCounter = value.toRadixString(16).padLeft(32, '0');
    final out = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      out[i] = int.parse(hexCounter.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  /// Encrypts or decrypts [data] starting at byte [offset] using AES-256-CTR.
  static Uint8List applyCtr(
    Uint8List masterKey,
    String ivBase64,
    int offset,
    Uint8List data,
  ) {
    if (data.isEmpty) return Uint8List(0);
    final iv = Uint8List.fromList(base64Decode(ivBase64));
    final counter = counterForOffset(iv, offset);
    final cipher = CTRStreamCipher(AESEngine())
      ..init(true, ParametersWithIV(KeyParameter(masterKey), counter));

    final skip = offset % 16;
    if (skip > 0) {
      cipher.process(Uint8List(skip));
    }
    return cipher.process(data);
  }

  /// Creates a stateful streaming AES-256-CTR cipher with a fresh random 16-byte IV.
  static StreamFileCipher createStreamCipher(Uint8List masterKey) {
    final iv = randomBytes(16);
    final cipher = CTRStreamCipher(AESEngine())
      ..init(true, ParametersWithIV(KeyParameter(masterKey), iv));
    return StreamFileCipher._(base64Encode(iv), cipher);
  }
}
