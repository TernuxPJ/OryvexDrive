import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oryvex_drive/models/drive_node.dart';
import 'package:oryvex_drive/services/index_store_service.dart';
import 'package:path/path.dart' as p;

void main() {
  group('IndexStoreService', () {
    late Directory tempDir;
    late IndexStoreService store;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('oryvex_idx_test_');
      store = IndexStoreService(p.join(tempDir.path, 'index.json'));
    });

    tearDown(() {
      store.dispose();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('supports case-insensitive lookup, move, copy, and persistence', () {
      store.mkdir('/Projects');
      store.putFile(
        '/Projects/Specs.pdf',
        size: 4096,
        parts: const <FilePart>[FilePart(msgId: 101, size: 4096)],
      );

      expect(store.get('/projects/specs.pdf')?.size, 4096);
      expect(store.stats().files, 1);
      expect(store.stats().dirs, 1);

      // Copy shares Telegram message parts
      store.copy('/Projects/Specs.pdf', '/Projects/Specs-Copy.pdf');
      expect(store.stats().files, 2);
      expect(store.usedPartTags(), contains('odc:101'));

      // Move renames path without altering parts
      store.move('/Projects/Specs-Copy.pdf', '/Projects/Archive.pdf');
      expect(store.get('/Projects/Specs-Copy.pdf'), isNull);
      expect(store.get('/Projects/Archive.pdf')?.parts.first.msgId, 101);

      // Persist & reload
      store.saveNow();
      final reloaded = IndexStoreService(store.filePath);
      expect(reloaded.load(), isTrue);
      expect(reloaded.stats().files, 2);
      reloaded.dispose();
    });

    test('performs 3-way multi-PC merge honoring deletions and 30-day tombstones', () {
      final now = DateTime.now().millisecondsSinceEpoch;
      final base = <String, dynamic>{
        'rev': 1,
        'nodes': <Map<String, dynamic>>[
          <String, dynamic>{
            'path': '/keep.txt',
            'type': 'file',
            'size': 10,
            'parts': <Map<String, dynamic>>[
              <String, dynamic>{'msgId': 1, 'size': 10},
            ],
            'mtime': now - 5000,
            'ctime': now - 5000,
          },
          <String, dynamic>{
            'path': '/deleted_on_remote.txt',
            'type': 'file',
            'size': 20,
            'parts': <Map<String, dynamic>>[
              <String, dynamic>{'msgId': 2, 'size': 20},
            ],
            'mtime': now - 5000,
            'ctime': now - 5000,
          },
        ],
        'meta': <String, dynamic>{},
      };

      // Local adds /local_new.txt
      final local = <String, dynamic>{
        'rev': 2,
        'nodes': <Map<String, dynamic>>[
          ...(base['nodes'] as List<Map<String, dynamic>>),
          <String, dynamic>{
            'path': '/local_new.txt',
            'type': 'file',
            'size': 30,
            'parts': <Map<String, dynamic>>[
              <String, dynamic>{'msgId': 3, 'size': 30},
            ],
            'mtime': now - 1000,
            'ctime': now - 1000,
          },
        ],
        'meta': <String, dynamic>{},
      };

      // Remote deletes /deleted_on_remote.txt (with tombstone) and adds /remote_new.txt
      final remote = <String, dynamic>{
        'rev': 2,
        'nodes': <Map<String, dynamic>>[
          (base['nodes'] as List<Map<String, dynamic>>).first,
          <String, dynamic>{
            'path': '/remote_new.txt',
            'type': 'file',
            'size': 40,
            'parts': <Map<String, dynamic>>[
              <String, dynamic>{'msgId': 4, 'size': 40},
            ],
            'mtime': now - 1000,
            'ctime': now - 1000,
          },
        ],
        'meta': <String, dynamic>{
          'tombstones': <String, int>{'/deleted_on_remote.txt': now},
        },
      };

      final merged = IndexStoreService.mergeIndices(base, local, remote, nowMs: now);
      final paths = (merged.mergedJson['nodes'] as List)
          .map((e) => (e as Map)['path'])
          .toSet();

      expect(paths, containsAll(<String>['/keep.txt', '/local_new.txt', '/remote_new.txt']));
      expect(paths, isNot(contains('/deleted_on_remote.txt')));
      expect(merged.identicalToRemote, isFalse);
    });
  });
}
