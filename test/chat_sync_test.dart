import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oryvex_drive/models/drive_node.dart';
import 'package:oryvex_drive/models/sync_config.dart';
import 'package:oryvex_drive/services/chat_sync_service.dart';
import 'package:oryvex_drive/services/index_store_service.dart';
import 'package:path/path.dart' as p;

class _FakeScanner implements TelegramMediaScanner {
  final List<ScannedMediaItem> items;

  _FakeScanner(this.items);

  @override
  Stream<ScannedMediaItem> scanChatMedia(ChatRef chat, int minMessageId) async* {
    for (final item in items) {
      if (item.messageId > minMessageId) yield item;
    }
  }

  @override
  Future<List<bool>> messagesExist(ChatRef? chat, List<int> messageIds) async {
    return List<bool>.filled(messageIds.length, true);
  }
}

void main() {
  group('ChatSyncService', () {
    test('categorizes files by extension and MIME type accurately', () {
      expect(ChatSyncService.categorizeFile('vacation.JPG'), 'Photos');
      expect(ChatSyncService.categorizeFile('movie.mkv'), 'Videos');
      expect(ChatSyncService.categorizeFile('track.flac'), 'Music');
      expect(ChatSyncService.categorizeFile('report.pdf'), 'Documents');
      expect(ChatSyncService.categorizeFile('setup.msi'), 'Programs');
      expect(ChatSyncService.categorizeFile('backup.7z'), 'Archives');
      expect(ChatSyncService.categorizeFile('unknown.bin', 'image/png'), 'Photos');
      expect(ChatSyncService.categorizeFile('mystery.xyz'), 'Other');
    });

    test('sanitizes Windows-illegal characters and reserved device names', () {
      expect(
        ChatSyncService.safeWindowsName('My:Chat*Name?<>|'),
        'My_Chat_Name____',
      );
      expect(ChatSyncService.safeWindowsName('CON.txt'), '_CON.txt');
      expect(ChatSyncService.safeWindowsName('   ...  '), 'unnamed');
    });

    test('imports chat media into categorized folders without duplicates', () async {
      final tempDir = Directory.systemTemp.createTempSync('oryvex_sync_test_');
      final index = IndexStoreService(p.join(tempDir.path, 'index.json'));
      try {
        final chat = SyncChatItem(
          key: 'self',
          title: 'Saved Messages',
          kind: 'saved',
          ref: const ChatRef(type: 'self', id: '1'),
          enabled: true,
        );
        final scanner = _FakeScanner(const <ScannedMediaItem>[
          ScannedMediaItem(
            messageId: 10,
            dateSeconds: 1700000000,
            fileName: 'photo.jpg',
            mimeType: 'image/jpeg',
            size: 1024,
          ),
          ScannedMediaItem(
            messageId: 11,
            dateSeconds: 1700000010,
            fileName: 'installer.exe',
            mimeType: 'application/octet-stream',
            size: 2048,
          ),
        ]);

        final imported = await ChatSyncService.importChats(
          scanner: scanner,
          index: index,
          chats: <SyncChatItem>[chat],
        );

        expect(imported, 2);
        expect(chat.lastId, 11);
        expect(
          index.get('/Telegram/Saved Messages/Photos/photo.jpg')?.size,
          1024,
        );
        expect(
          index.get('/Telegram/Saved Messages/Programs/installer.exe')?.size,
          2048,
        );

        // Second run with same messages imports 0 new files
        final secondRun = await ChatSyncService.importChats(
          scanner: scanner,
          index: index,
          chats: <SyncChatItem>[chat],
        );
        expect(secondRun, 0);
      } finally {
        index.dispose();
        tempDir.deleteSync(recursive: true);
      }
    });
  });
}
