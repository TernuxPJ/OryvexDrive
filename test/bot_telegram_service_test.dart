import 'package:flutter_test/flutter_test.dart';
import 'package:oryvex_drive/models/drive_node.dart';
import 'package:oryvex_drive/services/bot_telegram_service.dart';

void main() {
  group('TelegramBotService validation', () {
    test('normalizes valid @BotFather token and rejects invalid tokens', () {
      expect(
        TelegramBotService.normalizeToken(
          '  123456789:AAH_abcdefghijklmnopqrstuvwxyz1234  ',
        ),
        '123456789:AAH_abcdefghijklmnopqrstuvwxyz1234',
      );
      expect(
        () => TelegramBotService.normalizeToken('not-a-token'),
        throwsArgumentError,
      );
      expect(
        () => TelegramBotService.normalizeToken(''),
        throwsArgumentError,
      );
    });

    test('normalizes numeric channel IDs, @usernames, and t.me links', () {
      expect(
        TelegramBotService.normalizeChannelId(' -1001234567890 '),
        '-1001234567890',
      );
      expect(
        TelegramBotService.normalizeChannelId('@oryvex_storage'),
        '@oryvex_storage',
      );
      expect(
        TelegramBotService.normalizeChannelId('https://t.me/oryvex_storage'),
        '@oryvex_storage',
      );
      expect(
        () => TelegramBotService.normalizeChannelId(''),
        throwsArgumentError,
      );
      expect(
        () => TelegramBotService.normalizeChannelId('bad channel'),
        throwsArgumentError,
      );
    });

    test('normalizes custom Bot API base URLs', () {
      expect(
        TelegramBotService.normalizeApiBaseUrl(''),
        TelegramBotService.defaultApiBaseUrl,
      );
      expect(
        TelegramBotService.normalizeApiBaseUrl(
          'https://tg-proxy.oryvex.workers.dev///',
        ),
        'https://tg-proxy.oryvex.workers.dev',
      );
      expect(
        () => TelegramBotService.normalizeApiBaseUrl('ftp://invalid.example'),
        throwsArgumentError,
      );
    });
  });

  group('FilePart Bot Mode serialization', () {
    test('preserves optional fileId (fid) in JSON round-trip', () {
      const part = FilePart(
        msgId: 42,
        size: 1048576,
        owned: true,
        fileId: 'BQACAgQAAxkBAAIB',
      );
      final json = part.toJson();
      expect(json['fid'], 'BQACAgQAAxkBAAIB');

      final restored = FilePart.fromJson(json);
      expect(restored.msgId, 42);
      expect(restored.size, 1048576);
      expect(restored.owned, true);
      expect(restored.fileId, 'BQACAgQAAxkBAAIB');
    });

    test('remains backward-compatible when fid is absent', () {
      final restored = FilePart.fromJson(const <String, dynamic>{
        'msgId': 7,
        'size': 512,
      });
      expect(restored.msgId, 7);
      expect(restored.fileId, isNull);
    });
  });
}
