import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:apix/apix.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// `maxBytes` and `onEviction`, on both built-in storages.
///
/// The dates are fixed: `toIso8601String` drops the microseconds when they are
/// zero, so an entry stamped "now" does not weigh the same twice.
CacheEntry fresh(String body) => CacheEntry(
      data: body,
      statusCode: 200,
      createdAt: DateTime.utc(2026),
      expiresAt: DateTime.utc(2100),
    );

CacheEntry expired(String body) => CacheEntry(
      data: body,
      statusCode: 200,
      createdAt: DateTime.utc(2026),
      expiresAt: DateTime.utc(2001),
    );

/// What an entry weighs, spelled out here rather than asked of the storage.
int weigh(String key, CacheEntry entry) =>
    utf8.encode(jsonEncode({'key': key, 'entry': entry.toJson()})).length;

typedef Eviction = (String, EvictionReason);

typedef StorageBuilder = CacheStorage Function({
  int? maxEntries,
  int? maxBytes,
  CacheEvictionCallback? onEviction,
});

/// A directory whose files behave as on APFS (macOS, iOS): of two deletions
/// that meet on one file, both succeed. The real thing is a matter of luck.
class _LenientDirectory extends Fake implements Directory {
  _LenientDirectory(this._inner);

  final Directory _inner;

  @override
  String get path => _inner.path;

  @override
  bool existsSync() => _inner.existsSync();

  @override
  Stream<FileSystemEntity> list(
          {bool recursive = false, bool followLinks = true}) =>
      _inner.list().map((e) => e is File ? _LenientFile(e) : e);
}

class _LenientFile extends Fake implements File {
  _LenientFile(this._inner);

  final File _inner;

  @override
  String get path => _inner.path;

  @override
  Uri get uri => _inner.uri;

  @override
  bool existsSync() => _inner.existsSync();

  @override
  int lengthSync() => _inner.lengthSync();

  @override
  DateTime lastModifiedSync() => _inner.lastModifiedSync();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _inner.readAsString(encoding: encoding);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (!_inner.existsSync()) {
      throw PathNotFoundException(path, const OSError());
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
    if (_inner.existsSync()) _inner.deleteSync();
    return this;
  }
}

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('apix_cache_limits_test');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  File fileOf(String key) =>
      File('${dir.path}/${sha256.convert(utf8.encode(key))}.json');

  int bytesOnDisk() => dir
      .listSync()
      .whereType<File>()
      .fold(0, (total, file) => total + file.lengthSync());

  final builders = <String, StorageBuilder>{
    'InMemoryCacheStorage': ({maxEntries, maxBytes, onEviction}) =>
        InMemoryCacheStorage(
          maxEntries: maxEntries,
          maxBytes: maxBytes,
          onEviction: onEviction,
        ),
    'FileCacheStorage': ({maxEntries, maxBytes, onEviction}) =>
        FileCacheStorage(
          dir,
          maxEntries: maxEntries,
          maxBytes: maxBytes,
          onEviction: onEviction,
        ),
  };

  builders.forEach((name, build) {
    // Four entries of the same weight: the limits below count in them.
    final body = 'x' * 100;
    final one = weigh('a', fresh(body));

    late List<Eviction> evictions;
    void record(String key, EvictionReason reason) =>
        evictions.add((key, reason));

    setUp(() => evictions = []);

    /// Writes [entries] in order, a minute apart as the disk sees it.
    Future<void> fill(CacheStorage storage, Map<String, CacheEntry> entries,
        {int minutesAgo = 60}) async {
      var age = minutesAgo;
      for (final MapEntry(:key, :value) in entries.entries) {
        await storage.set(key, value);
        if (storage is FileCacheStorage) {
          fileOf(key).setLastModifiedSync(
              DateTime.now().subtract(Duration(minutes: age--)));
        }
      }
    }

    Future<Set<String>> keysOf(CacheStorage storage) async =>
        (await storage.keys()).toSet();

    /// What is stored at the very moment of the call. On disk, `keys()` would
    /// read the directory while an eviction still under way goes on, and could
    /// show it finished: the files are read here without yielding.
    FutureOr<Set<String>> storedNow(CacheStorage storage) {
      if (storage is! FileCacheStorage) return keysOf(storage);
      return {
        for (final file in dir.listSync().whereType<File>())
          (jsonDecode(file.readAsStringSync()) as Map<String, dynamic>)['key']
              as String,
      };
    }

    group(name, () {
      test('keeps everything at exactly maxBytes', () async {
        final storage = build(maxBytes: one * 3, onEviction: record);

        await fill(
            storage, {'a': fresh(body), 'b': fresh(body), 'c': fresh(body)});

        expect(await keysOf(storage), {'a', 'b', 'c'});
        expect(evictions, isEmpty);
      });

      test('one byte past maxBytes evicts the oldest, and only it', () async {
        final storage = build(maxBytes: one * 3 - 1, onEviction: record);

        await fill(
            storage, {'a': fresh(body), 'b': fresh(body), 'c': fresh(body)});

        expect(await keysOf(storage), {'b', 'c'});
        expect(evictions, [('a', EvictionReason.maxBytesExceeded)]);
      });

      test('evicts as many as the new entry needs', () async {
        final big = fresh('x' * (100 + one));
        final storage = build(maxBytes: one * 3, onEviction: record);

        await fill(storage,
            {'a': fresh(body), 'b': fresh(body), 'c': fresh(body), 'd': big});

        expect(await keysOf(storage), {'c', 'd'});
        expect(evictions, [
          ('a', EvictionReason.maxBytesExceeded),
          ('b', EvictionReason.maxBytesExceeded),
        ]);
      });

      test('an expired entry goes before an older one still fresh', () async {
        final storage = build(maxBytes: one * 2, onEviction: record);

        await fill(
            storage, {'a': fresh(body), 'b': expired(body), 'c': fresh(body)});

        expect(await keysOf(storage), {'a', 'c'});
        expect(evictions, [('b', EvictionReason.expired)]);
      });

      test('among expired ones, the one just written goes last', () async {
        final storage = build(maxBytes: one * 2, onEviction: record);

        await fill(storage,
            {'a': expired(body), 'b': expired(body), 'c': expired(body)});

        expect(await keysOf(storage), contains('c'));
        expect(evictions, hasLength(1));
      });

      test('weighs bytes, not characters', () async {
        final accented = 'é' * 100;
        expect(accented.length, body.length);
        final storage = build(maxBytes: one * 2, onEviction: record);

        await fill(storage, {'a': fresh(body), 'b': fresh(accented)});

        expect(await keysOf(storage), {'b'});
        expect(evictions, [('a', EvictionReason.maxBytesExceeded)]);
      });

      test('weighs the headers too', () async {
        final heavy = fresh(body).copyWith(headers: {'x-note': 'y'});
        final storage = build(maxBytes: one * 2, onEviction: record);

        await fill(storage, {'a': fresh(body), 'b': heavy});

        expect(await keysOf(storage), {'b'});
      });

      group('both limits', () {
        test('the count alone', () async {
          final storage =
              build(maxEntries: 2, maxBytes: one * 10, onEviction: record);

          await fill(
              storage, {'a': fresh(body), 'b': fresh(body), 'c': fresh(body)});

          expect(await keysOf(storage), {'b', 'c'});
          expect(evictions, [('a', EvictionReason.maxEntriesExceeded)]);
        });

        test('the size alone', () async {
          final storage =
              build(maxEntries: 10, maxBytes: one * 2, onEviction: record);

          await fill(
              storage, {'a': fresh(body), 'b': fresh(body), 'c': fresh(body)});

          expect(await keysOf(storage), {'b', 'c'});
          expect(evictions, [('a', EvictionReason.maxBytesExceeded)]);
        });

        test('at once: evicts until both hold, and names the size', () async {
          final storage =
              build(maxEntries: 2, maxBytes: one * 2, onEviction: record);

          await fill(storage, {
            'a': fresh(body),
            'b': fresh(body),
            // Too many by one, too heavy by two.
            'c': fresh('x' * (100 + one)),
          });

          expect(await keysOf(storage), {'c'});
          expect(evictions, [
            ('a', EvictionReason.maxBytesExceeded),
            ('b', EvictionReason.maxBytesExceeded),
          ]);
        });
      });

      group('writing a key again', () {
        test('replaces its weight and evicts nobody', () async {
          final storage = build(maxBytes: one * 2, onEviction: record);
          await fill(storage, {'a': fresh(body), 'b': fresh(body)});

          for (var i = 0; i < 5; i++) {
            await storage.set('a', fresh('y' * 100));
          }

          expect(await keysOf(storage), {'a', 'b'});
          expect((await storage.get('a'))!.data, 'y' * 100);
          expect(evictions, isEmpty);
        });

        test('a body that grew pushes the others out, not itself', () async {
          // `a` is the oldest: strict order would drop what was just written.
          final storage = build(maxBytes: one * 2, onEviction: record);
          await fill(storage, {'a': fresh(body), 'b': fresh(body)});

          await storage.set('a', fresh('y' * 101));

          expect(await keysOf(storage), {'a'});
          expect(evictions, [('b', EvictionReason.maxBytesExceeded)]);
        });

        test('a body that shrank leaves room', () async {
          final long = fresh('x' * 1000);
          final limit = weigh('a', long) + one;
          final storage = build(maxBytes: limit, onEviction: record);
          await fill(storage, {'a': long, 'b': fresh(body)});

          await storage.set('a', fresh(''));
          // Exactly what is left.
          final left = limit - weigh('a', fresh('')) - one;
          await storage.set('c', fresh('x' * (left - weigh('c', fresh('')))));

          expect(await keysOf(storage), {'a', 'b', 'c'});
          expect(evictions, isEmpty);
        });
      });

      group('an entry larger than maxBytes on its own', () {
        test('is refused without an exception, and evicts nobody', () async {
          final storage = build(maxBytes: one, onEviction: record);
          await storage.set('a', fresh(body));

          await storage.set('b', fresh('x' * 101));

          expect(await keysOf(storage), {'a'});
          expect(evictions, [('b', EvictionReason.oversized)]);
        });

        test('takes away the one stored before it', () async {
          final storage = build(maxBytes: one, onEviction: record);
          await storage.set('a', fresh(body));

          await storage.set('a', fresh('x' * 101));

          expect(await storage.get('a'), isNull);
          expect(evictions, [('a', EvictionReason.oversized)]);
          // And its weight went with it.
          evictions.clear();
          await storage.set('b', fresh(body));
          expect(evictions, isEmpty);
        });
      });

      group('onEviction', () {
        test('is silent on what the app removes, and the room is given back',
            () async {
          final storage = build(maxBytes: one * 2, onEviction: record);
          await fill(storage, {'a': fresh(body), 'b': fresh(body)});

          await storage.remove('a');
          await storage.set('c', fresh(body));
          await storage.removeWhere((key) => key == 'b');
          await storage.set('d', fresh(body));
          await storage.removeByPrefix('c');
          await storage.clear();
          await fill(storage, {'e': fresh(body), 'f': fresh(body)});

          expect(evictions, isEmpty);
          expect(await keysOf(storage), {'e', 'f'});
        });

        test('works without maxBytes', () async {
          final storage = build(maxEntries: 1, onEviction: record);

          await fill(storage, {'a': fresh(body), 'b': fresh(body)});

          expect(evictions, [('a', EvictionReason.maxEntriesExceeded)]);
        });

        test('that throws changes nothing', () async {
          final storage = build(
            maxBytes: one * 2,
            onEviction: (key, reason) => throw StateError('observer is down'),
          );

          await fill(storage, {
            for (final key in ['a', 'b', 'c', 'd']) key: fresh(body),
          });

          expect(await keysOf(storage), {'c', 'd'});
        });

        test('that fails later reaches nobody', () async {
          // An unhandled asynchronous error would fail this test by itself.
          var called = 0;
          final storage = build(
            maxBytes: one,
            onEviction: (key, reason) async {
              called++;
              await Future<void>.delayed(Duration.zero);
              throw StateError('observer is down');
            },
          );

          await fill(storage, {'a': fresh(body), 'b': fresh(body)});
          await Future<void>.delayed(const Duration(milliseconds: 20));

          expect(called, 1);
          expect(await keysOf(storage), {'b'});
        });

        test('is called once the storage is back within its limits', () async {
          final seen = <FutureOr<Set<String>>>[];
          late final CacheStorage storage;
          storage = build(
            maxBytes: one * 4,
            onEviction: (key, reason) {
              record(key, reason);
              seen.add(storedNow(storage));
            },
          );

          await fill(storage, {
            'a': fresh(body),
            'b': expired(body),
            'c': fresh(body),
            'd': fresh(body),
            // Three times the weight: one expired entry and two fresh ones go.
            'e': fresh('x' * (100 + one * 2)),
          });

          expect(evictions, [
            ('b', EvictionReason.expired),
            ('a', EvictionReason.maxBytesExceeded),
            ('c', EvictionReason.maxBytesExceeded),
          ]);
          expect([
            for (final stored in seen) await stored
          ], [
            {'d', 'e'},
            {'d', 'e'},
            {'d', 'e'},
          ]);
        });

        test('may write to and remove from the storage', () async {
          late final CacheStorage storage;
          final pending = <Future<void>>[];
          storage = build(
            maxBytes: one * 3,
            onEviction: (key, reason) {
              record(key, reason);
              if (key != 'a') return;
              pending.add(storage
                  .remove('b')
                  .then((_) => storage.set('note', fresh(''))));
            },
          );

          await fill(storage, {
            for (final key in ['a', 'b', 'c', 'd']) key: fresh(body),
          });
          await Future.wait(pending);

          expect(await keysOf(storage), {'c', 'd', 'note'});
          expect(evictions, [('a', EvictionReason.maxBytesExceeded)]);
        });
      });

      test('without maxBytes, size does not count', () async {
        final storage = build(maxEntries: 3, onEviction: record);
        final huge = fresh('x' * 200000);

        await fill(storage, {'a': huge, 'b': huge, 'c': huge});

        expect(await keysOf(storage), {'a', 'b', 'c'});
        expect(evictions, isEmpty);
      });

      test('no limit is the default', () {
        expect(InMemoryCacheStorage().maxBytes, isNull);
        expect(FileCacheStorage(dir).maxBytes, isNull);
      });

      test('refuses a limit that would keep nothing', () {
        expect(() => build(maxBytes: 0), throwsAssertionError);
        expect(() => build(maxBytes: -1), throwsAssertionError);
      });
    });
  });

  group('FileCacheStorage, on disk', () {
    final body = 'x' * 100;
    final one = weigh('a', fresh(body));

    late List<Eviction> evictions;
    void record(String key, EvictionReason reason) =>
        evictions.add((key, reason));

    setUp(() => evictions = []);

    test('the limit is the size of the files', () async {
      final storage = FileCacheStorage(dir, maxBytes: one * 2);
      await storage.set('a', fresh(body));

      expect(bytesOnDisk(), one);
    });

    test('a directory already over the limit is cut back by the first write',
        () async {
      final before = FileCacheStorage(dir);
      for (var i = 0; i < 6; i++) {
        await before.set('$i', fresh(body));
        fileOf('$i').setLastModifiedSync(
            DateTime.now().subtract(Duration(minutes: 60 - i)));
      }

      final after =
          FileCacheStorage(dir, maxBytes: one * 3, onEviction: record);
      await after.set('6', fresh(body));

      expect((await after.keys()).toSet(), {'4', '5', '6'});
      expect(evictions.map((e) => e.$1), ['0', '1', '2', '3']);
    });

    test('the entry just written stays, even if the clock was set back',
        () async {
      final storage =
          FileCacheStorage(dir, maxBytes: one * 2, onEviction: record);
      for (final key in ['a', 'b']) {
        await storage.set(key, fresh(body));
        fileOf(key).setLastModifiedSync(
            DateTime.now().add(Duration(hours: key == 'a' ? 1 : 2)));
      }

      await storage.set('c', fresh(body));

      expect((await storage.keys()).toSet(), {'b', 'c'});
      expect(evictions, [('a', EvictionReason.maxBytesExceeded)]);
    });

    test('concurrent writes end within the limit, and stay there', () async {
      final storage =
          FileCacheStorage(dir, maxBytes: one * 5, onEviction: record);

      await Future.wait([
        for (var i = 10; i < 50; i++) storage.set('$i', fresh('x' * 99)),
      ]);
      expect(bytesOnDisk(), lessThanOrEqualTo(one * 5));

      final kept = (await storage.keys()).toSet();
      expect(kept, hasLength(5), reason: 'evicted more than it had to');
      expect(evictions, hasLength(35));
      expect(evictions.map((e) => e.$1).toSet().intersection(kept), isEmpty);

      await storage.set('a', fresh(body));
      expect(bytesOnDisk(), lessThanOrEqualTo(one * 5));
    });

    test('concurrent writes to one key keep the last, refused or not',
        () async {
      final storage = FileCacheStorage(dir, maxBytes: one);

      await Future.wait([
        storage.set('a', fresh(body)),
        storage.set('a', fresh('x' * 101)),
      ]);

      expect(await storage.get('a'), isNull);
    });

    test('a write that fails does not hold up the next one', () async {
      final storage = FileCacheStorage(
        Directory('${dir.path}/cache'),
        maxBytes: one,
      );
      // A file where the directory should be: the first write cannot succeed.
      final obstacle = File('${dir.path}/cache')..writeAsStringSync('');
      await expectLater(
          storage.set('a', fresh(body)), throwsA(isA<FileSystemException>()));

      obstacle.deleteSync();
      await storage.set('a', fresh(body));

      expect(await storage.get('a'), isNotNull);
    });

    test('a file that cannot be read makes room without being reported',
        () async {
      File('${dir.path}/${'a' * 64}.json').writeAsStringSync('{' * one);
      final storage = FileCacheStorage(dir, maxBytes: one, onEviction: record);

      await storage.set('a', fresh(body));

      expect(await storage.keys(), ['a']);
      expect(evictions, isEmpty);
    });

    test('files that are not ours do not count', () async {
      final foreign = File('${dir.path}/not-ours.txt')
        ..writeAsStringSync('x' * one * 10);
      final storage = FileCacheStorage(dir, maxBytes: one, onEviction: record);

      await storage.set('a', fresh(body));

      expect(await storage.keys(), ['a']);
      expect(evictions, isEmpty);
      expect(foreign.existsSync(), isTrue);
    });

    test('concurrent writes report each eviction once, without maxBytes too',
        () async {
      final storage = FileCacheStorage(dir, maxEntries: 3, onEviction: record);

      await Future.wait([
        for (var i = 0; i < 30; i++) storage.set('$i', fresh(body)),
      ]);

      final names = evictions.map((e) => e.$1).toList();
      expect(names, isNotEmpty);
      expect(names.toSet(), hasLength(names.length));
    });

    test('so do they where two deletions of one file both succeed', () async {
      final storage = FileCacheStorage(_LenientDirectory(dir),
          maxEntries: 3, onEviction: record);

      await Future.wait([
        for (var i = 0; i < 30; i++) storage.set('$i', fresh(body)),
      ]);

      final names = evictions.map((e) => e.$1).toList();
      expect(names, isNotEmpty);
      expect(names.toSet(), hasLength(names.length));
    });

    test('under EncryptedCacheStorage, the limit is on the encrypted text',
        () async {
      String seal(String text) => base64.encode(utf8.encode(text));
      final plain = weigh('a', fresh(body));
      final storage = EncryptedCacheStorage(
        delegate: FileCacheStorage(dir, maxBytes: plain, onEviction: record),
        encrypt: seal,
        decrypt: (text) => utf8.decode(base64.decode(text)),
      );

      await storage.set('a', fresh(body));

      expect(await storage.get('a'), isNull);
      expect(evictions, [('a', EvictionReason.oversized)]);
    });
  });

  test('cacheFirst stops serving a body the limit could not replace', () async {
    // Expired as soon as stored: each hit is served, then revalidated behind.
    final storage = InMemoryCacheStorage(maxBytes: 2000);
    final adapter = ScriptedAdapter((options, index) => index == 0
        ? jsonResponse({'v': 'old'}, 200)
        : jsonResponse({'v': 'new', 'pad': 'x' * 4000}, 200));
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: adapter,
      cacheConfig: CacheConfig(
        storage: storage,
        strategy: CacheStrategy.cacheFirst,
        defaultTtl: Duration.zero,
      ),
    );

    await client.get<Map<String, dynamic>>('/report');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final hit = await client.get<Map<String, dynamic>>('/report');
    expect(hit.data!['v'], 'old');
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final next = await client.get<Map<String, dynamic>>('/report');
    expect(next.data!['v'], 'new');
  });
}
