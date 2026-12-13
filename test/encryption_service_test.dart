import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:oryvex_drive/services/encryption_service.dart';

void main() {
  group('EncryptionService', () {
    test('creates, unlocks, and re-wraps an AES-256-GCM + Scrypt key vault', () {
      final created = EncryptionService.createVault('strong-pass-2026');
      expect(created.masterKey.length, 32);
      expect(created.vault.keyId.length, 16);

      final unlocked = EncryptionService.unlockVault(
        created.vault,
        'strong-pass-2026',
      );
      expect(unlocked, equals(created.masterKey));

      expect(
        () => EncryptionService.unlockVault(created.vault, 'wrong-password'),
        throwsA(isA<InvalidVaultPasswordException>()),
      );

      final rewrapped = EncryptionService.wrapMasterKey(
        created.masterKey,
        'new-vault-pass-99',
      );
      expect(rewrapped.keyId, equals(created.vault.keyId));
      expect(
        EncryptionService.unlockVault(rewrapped, 'new-vault-pass-99'),
        equals(created.masterKey),
      );
    });

    test('rejects passwords shorter than 6 characters', () {
      expect(
        () => EncryptionService.createVault('12345'),
        throwsArgumentError,
      );
    });

    test('AES-256-CTR streaming encryption supports random-access range decryption', () {
      final key = EncryptionService.randomBytes(32);
      final plaintext = Uint8List.fromList(
        utf8.encode(
          'OryvexDrive random-access AES-256-CTR test payload spanning multiple 16-byte AES blocks!',
        ),
      );

      final streamCipher = EncryptionService.createStreamCipher(key);
      final part1 = streamCipher.process(plaintext.sublist(0, 23));
      final part2 = streamCipher.process(plaintext.sublist(23));
      final ciphertext = Uint8List(plaintext.length)
        ..setAll(0, part1)
        ..setAll(23, part2);

      expect(ciphertext, isNot(equals(plaintext)));

      // Full decryption at offset 0
      final fullDecrypted = EncryptionService.applyCtr(
        key,
        streamCipher.ivBase64,
        0,
        ciphertext,
      );
      expect(fullDecrypted, equals(plaintext));

      // Non-block-aligned random-access decryption (offset 19..57)
      const start = 19;
      const end = 57;
      final sliceCipher = ciphertext.sublist(start, end);
      final slicePlain = EncryptionService.applyCtr(
        key,
        streamCipher.ivBase64,
        start,
        sliceCipher,
      );
      expect(slicePlain, equals(plaintext.sublist(start, end)));
    });
  });
}
