import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

import 'package:crypto/crypto.dart';

import 'cache_entry.dart';
import 'cache_eviction.dart';
import 'cache_record.dart';
import 'cache_storage.dart';

/// A [CacheStorage] that survives process restarts by writing one JSON file
/// per entry.
///
/// The caller supplies the directory, so apix pulls in **no new dependency**:
/// pass whatever your app already resolves, typically
/// `await getTemporaryDirectory()` from `path_provider`.
///
/// ```dart
/// final dir = await getTemporaryDirectory();
/// final client = ApiClientFactory.create(
///   baseUrl: 'https://api.example.com',
///   cacheConfig: CacheConfig(
///     storage: FileCacheStorage(Directory('${dir.path}/apix_cache')),
///     strategy: CacheStrategy.cacheFirst,
///   ),
/// );
/// ```
///
/// ## Not for sensitive data
///
/// Entries are stored **in clear text**, readable by anything that can reach
/// the directory. Never point this at responses carrying credentials, tokens,
/// or personal data you would not write to a log. Those either belong
/// in `flutter_secure_storage` — which is sized for small secrets, not HTTP
/// bodies — or should not be cached at all. Prefer a cache directory the OS is
/// allowed to purge over a documents directory that gets backed up.
///
/// ## Behaviour
///
/// - Reads never throw: an unreadable or corrupted file is treated as a cache
///   miss, and the file is deleted so it stops being read.
/// - Writes are atomic (write to a temporary file, then rename), so a reader
///   never observes a half-written entry.
/// - Like every [CacheStorage], this one does **not** filter on expiry — the
///   interceptor owns the TTL. See [CacheStorage.get]. [keys] does not filter
///   either, and does not sweep: reading must not delete.
/// - [maxEntries] caps how many entries are kept. **It defaults to a bound**,
///   unlike [InMemoryCacheStorage]: a process cache disappears when the app
///   closes, a disk cache does not. Left unbounded, this one would grow for
///   the lifetime of the install.
/// - [maxBytes] caps what they weigh, and is off by default.
/// - [remove] and [clear] do not wait for a write in progress: an entry whose
///   [set] was not awaited may still be stored after them.
class FileCacheStorage implements CacheStorage {
  /// Directory holding the cache files. Created on first write if missing.
  final Directory directory;

  /// Maximum number of entries kept on disk. `null` disables the cap.
  ///
  /// Defaults to 200. When the limit is passed, expired entries are deleted
  /// first, then the least recently written ones.
  ///
  /// Disabling it is a deliberate choice, not a default: an unbounded cache on
  /// disk keeps every response the app has ever made until something else
  /// clears it. Bounding by **count** is a coarse proxy for size — one entry
  /// holds one response body, so a few large payloads still add up: see
  /// [maxBytes].
  final int? maxEntries;

  /// Maximum total size of the entries on disk, in bytes. `null`, the default,
  /// sets no limit.
  ///
  /// Applied along with [maxEntries], after each write: a directory already
  /// over the limit is brought back under it by the first one. Same order,
  /// expired entries first, then the least recently written. An entry larger
  /// than the limit on its own is not stored.
  ///
  /// Counts the files as they are: the key, body and headers as JSON, or the
  /// encrypted text under `EncryptedCacheStorage`. A write cut short (app
  /// killed, disk full) can leave a temporary file: neither limit counts it,
  /// and only [clear] removes it.
  ///
  /// With this limit, writes go to the disk one at a time: each [set] waits for
  /// those called before it. One storage per directory: what a second one
  /// writes is not counted until the next scan.
  final int? maxBytes;

  /// Called for each entry a limit evicts or refuses — see [EvictionReason],
  /// and [CacheEvictionCallback] for what it may do.
  final CacheEvictionCallback? onEviction;

  /// Creates a [FileCacheStorage] writing into [directory].
  FileCacheStorage(
    this.directory, {
    this.maxEntries = 200,
    this.maxBytes,
    this.onEviction,
  })  : assert(maxEntries == null || maxEntries > 0,
            'maxEntries must be positive, or null to disable the cap'),
        assert(maxBytes == null || maxBytes > 0,
            'maxBytes must be positive, or null to disable the limit');

  /// Files written by this storage: a sha256 hex digest plus `.json`.
  ///
  /// Matching on the shape means [clear] and the sweeps below never touch a
  /// neighbouring file, which matters when the caller points several caches —
  /// or something else entirely — at the same directory.
  static final RegExp _ownedFile = RegExp(r'^[0-9a-f]{64}\.json$');

  /// Half-written files left behind by an interrupted [set].
  static final RegExp _ownedTemp = RegExp(r'^[0-9a-f]{64}\.[\d-]+\.tmp$');

  /// Distinguishes the temporary file of one in-flight write from another's.
  ///
  /// Both used to be `<digest>.tmp`, so two concurrent writes to the same key
  /// raced: the second overwrote the first's temporary file, one `rename` then
  /// failed on a file that was no longer there, and the exception was swallowed
  /// by the interceptor's storage guard — a write that reported nothing and
  /// stored nothing.
  int _writeCounter = 0;

  /// Tells this storage's temporary files from those of another one on the same
  /// directory: two clients, or two isolates, each counting from zero, met on
  /// the same name and the second write failed.
  final int _writerId = Random().nextInt(1 << 32);

  /// Number of entries seen at the last full scan, or null when unknown.
  ///
  /// Lets [set] skip the directory listing on most writes: eviction only has to
  /// look when the count could plausibly have passed [maxEntries]. The listing
  /// plus one read per file used to run on **every** cached response.
  int? _knownCount;

  /// Total size of the files as far as this storage knows: never less than what
  /// it wrote, or null before the first scan.
  ///
  /// Nothing that deletes lowers it. The next scan does, and one entry too many
  /// in the total only brings that scan forward.
  int? _knownBytes;

  /// The write in progress, when [maxBytes] has them wait for each other.
  Future<void> _lastWrite = Future<void>.value();

  /// Deletions an eviction has started, by path. See [_evictFile].
  final Map<String, Future<bool>> _evicting = {};

  File _fileFor(String key) {
    final digest = sha256.convert(utf8.encode(key)).toString();
    return File('${directory.path}${Platform.pathSeparator}$digest.json');
  }

  @override
  Future<CacheEntry?> get(String key) async {
    final file = _fileFor(key);
    try {
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) {
        await _discard(file);
        return null;
      }
      final raw = decoded['entry'];
      if (raw is! Map<String, dynamic>) {
        await _discard(file);
        return null;
      }
      final entry = CacheEntry.tryFromJson(raw);
      if (entry == null) await _discard(file);
      return entry;
    } catch (_) {
      // Unreadable file, bad JSON, permission error: a cache miss is always a
      // recoverable outcome, an exception out of a read is not.
      await _discard(file);
      return null;
    }
  }

  @override
  Future<void> set(String key, CacheEntry entry) {
    if (maxBytes == null) return _write(key, entry);

    // One write at a time under a byte limit: two evictions side by side would
    // each work from a total the other is changing.
    final write = _lastWrite.then((_) => _write(key, entry));
    _lastWrite = write.then((_) {}, onError: (Object _) {});
    return write;
  }

  Future<void> _write(String key, CacheEntry entry) async {
    final file = _fileFor(key);
    // The original key is stored alongside the entry: the filename is a
    // digest, so it cannot be reversed, and [keys] would have nothing to
    // return without it.
    final payload = encodeCacheRecord(key, entry);

    final limit = maxBytes;
    final size = limit == null ? 0 : cacheRecordSize(payload);
    if (limit != null && size > limit) {
      await _discard(file);
      notifyEviction(onEviction, key, EvictionReason.oversized);
      return;
    }

    if (!directory.existsSync()) {
      await directory.create(recursive: true);
    }

    // Write then rename, so a concurrent reader sees either the old entry or
    // the new one — never a truncated file. The counter keeps two concurrent
    // writes to the same key off each other's temporary file.
    final digest = file.uri.pathSegments.last.replaceAll('.json', '');
    final temp = File(
      '${directory.path}${Platform.pathSeparator}'
      '$digest.$_writerId-${_writeCounter++}.tmp',
    );
    await temp.writeAsString(payload, flush: true);
    await temp.rename(file.path);

    // Counted optimistically: overwriting an existing key inflates both, which
    // only costs an extra scan. Under-counting would be the dangerous
    // direction, since it would skip an eviction that was due.
    if (_knownCount != null) _knownCount = _knownCount! + 1;
    if (_knownBytes != null) _knownBytes = _knownBytes! + size;
    await _evictIfNeeded(file);
  }

  /// Whether [count] entries weighing [bytes] respect both limits.
  bool _fits(int count, int bytes) =>
      (maxEntries == null || count <= maxEntries!) &&
      (maxBytes == null || bytes <= maxBytes!);

  /// Deletes entries once the directory is past [maxEntries] or [maxBytes].
  ///
  /// Expired ones go first — they are the least likely to be served again —
  /// then the oldest written, [written] last of all. Runs after each write,
  /// which is the only moment the directory can grow.
  Future<void> _evictIfNeeded(File written) async {
    // Skip the scan while the running totals say there is nothing to do. Only
    // an unknown one (first write of the process) or one past its limit is
    // worth walking the directory for.
    final mayExceedCount = maxEntries != null &&
        (_knownCount == null || _knownCount! > maxEntries!);
    final mayExceedBytes =
        maxBytes != null && (_knownBytes == null || _knownBytes! > maxBytes!);
    if (!mayExceedCount && !mayExceedBytes) return;

    final writtenName = written.uri.pathSegments.last;
    final files = <_StoredFile>[];
    _StoredFile? last;
    var bytes = 0;
    await for (final file in _ownedFiles()) {
      final size = maxBytes == null ? 0 : _sizeOf(file);
      if (size == null) continue;
      bytes += size;
      final stored = _StoredFile(file, size);
      if (file.uri.pathSegments.last == writtenName) {
        last = stored;
      } else {
        files.add(stored);
      }
    }
    if (last != null) files.add(last);

    var count = files.length;
    _knownCount = count;
    _knownBytes = bytes;
    if (_fits(count, bytes)) return;

    final evicted = <(String, EvictionReason)>[];

    Future<void> evict(_StoredFile stored, EvictionReason reason) async {
      final deleted = await _evictFile(stored.file);
      // A file we cannot delete still takes its place.
      if (!deleted && stored.file.existsSync()) return;
      count--;
      bytes -= stored.size;
      // Not deleted by us means someone else did, and it is not our eviction.
      // An unreadable file never was an entry: it has no key to report.
      final key = stored.key;
      if (deleted && key != null) evicted.add((key, reason));
    }

    // Expired first.
    final valid = <_StoredFile>[];
    for (final stored in files) {
      if (_fits(count, bytes)) break;
      final record = await _readRecord(stored.file);
      stored.key = record?.key;
      if (record == null || record.entry.isExpired) {
        await evict(stored, EvictionReason.expired);
      } else {
        valid.add(stored);
      }
    }

    // Then the oldest written. `lastModified` is what the filesystem knows;
    // the entry's own createdAt would order them no better, since both move
    // together on every write.
    if (!_fits(count, bytes)) {
      final byAge = <MapEntry<_StoredFile, DateTime>>[];
      for (final stored in valid) {
        try {
          byAge.add(MapEntry(stored, stored.file.lastModifiedSync()));
        } catch (_) {
          // Vanished under us: nothing left to evict.
          count--;
          bytes -= stored.size;
        }
      }
      byAge.sort((a, b) {
        if (identical(a.key, last)) return 1;
        if (identical(b.key, last)) return -1;
        return a.value.compareTo(b.value);
      });

      for (final entry in byAge) {
        if (_fits(count, bytes)) break;
        final overBytes = maxBytes != null && bytes > maxBytes!;
        await evict(
          entry.key,
          overBytes
              ? EvictionReason.maxBytesExceeded
              : EvictionReason.maxEntriesExceeded,
        );
      }
    }

    _knownCount = count;
    _knownBytes = bytes;

    // Once everything is settled: the callback may use the storage.
    for (final (key, reason) in evicted) {
      notifyEviction(onEviction, key, reason);
    }
  }

  /// Deletes a file for an eviction. Returns whether this call deleted it.
  ///
  /// Without [maxBytes], two evictions may run at once and meet on one file. On
  /// APFS (macOS, iOS) both deletions then succeed, and the entry would be
  /// reported twice: the second waits for the first instead.
  Future<bool> _evictFile(File file) async {
    final underWay = _evicting[file.path];
    if (underWay != null) {
      await underWay;
      return false;
    }
    final deletion = _evicting[file.path] = _discard(file);
    final deleted = await deletion;
    _evicting.remove(file.path);
    return deleted;
  }

  /// The size of a file, or null if it vanished since it was listed.
  int? _sizeOf(File file) {
    try {
      return file.lengthSync();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> remove(String key) async {
    await _discard(_fileFor(key));
    _knownCount = null;
  }

  @override
  Future<void> clear() async {
    await for (final file in _ownedFiles()) {
      await _discard(file);
    }
    // Temporary files from writes interrupted by a crash or a kill: nothing
    // else ever removes them, and they are ours by name.
    await for (final file in _ownedFiles(pattern: _ownedTemp)) {
      await _discard(file);
    }
    _knownCount = 0;
  }

  @override
  Future<bool> has(String key) async {
    final entry = await get(key);
    // Filters on expiry, unlike [get] — see [CacheStorage.has].
    return entry != null && entry.isValid;
  }

  @override
  Future<List<String>> keys() async {
    final result = <String>[];
    await for (final file in _ownedFiles()) {
      final record = await _readRecord(file);
      // An unreadable file is not an entry and has no key to report; it is
      // discarded because it can never become one, not because it is stale.
      if (record == null) {
        await _discard(file);
        continue;
      }
      result.add(record.key);
    }
    _knownCount = result.length;
    return result;
  }

  @override
  Future<int> removeWhere(bool Function(String key) predicate) async {
    var removed = 0;
    await for (final file in _ownedFiles()) {
      final record = await _readRecord(file);
      if (record == null) continue;
      if (predicate(record.key)) {
        await _discard(file);
        removed++;
      }
    }
    if (_knownCount != null) _knownCount = _knownCount! - removed;
    return removed;
  }

  @override
  Future<int> removeByPrefix(String prefix) {
    return removeWhere((key) => key.startsWith(prefix));
  }

  /// Lists the files this storage owns, tolerating a missing directory.
  Stream<File> _ownedFiles({RegExp? pattern}) async* {
    if (!directory.existsSync()) return;
    final match = pattern ?? _ownedFile;
    await for (final entity in directory.list()) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (match.hasMatch(name)) yield entity;
    }
  }

  /// Reads a file back into its key and entry, or null if unusable.
  Future<_Record?> _readRecord(File file) async {
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      final key = decoded['key'];
      final raw = decoded['entry'];
      if (key is! String || raw is! Map<String, dynamic>) return null;
      final entry = CacheEntry.tryFromJson(raw);
      return entry == null ? null : _Record(key, entry);
    } catch (_) {
      return null;
    }
  }

  /// Deletes a file, ignoring the case where it is already gone.
  ///
  /// Returns whether this call deleted it.
  Future<bool> _discard(File file) async {
    try {
      if (!file.existsSync()) return false;
      await file.delete();
      return true;
    } catch (_) {
      // A file we cannot delete is a file we will re-read and discard again;
      // failing the caller's request over it would be worse.
      return false;
    }
  }
}

/// A file met by the scan, its size read once.
class _StoredFile {
  _StoredFile(this.file, this.size);

  final File file;
  final int size;

  /// The entry's key, once the file has been read. Null if it cannot be.
  String? key;
}

class _Record {
  const _Record(this.key, this.entry);

  final String key;
  final CacheEntry entry;
}
