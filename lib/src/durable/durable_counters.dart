import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

/// A stored counter is not a whole number (or is negative). Allocation is
/// BLOCKED: the counter is never reset to a start value.
class CounterCorrupt implements Exception {
  const CounterCorrupt(this.name, this.found);
  final String name;
  final Object? found;
  @override
  String toString() => 'CounterCorrupt($name): stored value is $found';
}

/// The next safe number cannot be established from the evidence (for example
/// the counter record is missing but accepted operations exist, or records
/// that might carry higher numbers cannot be read). Allocation is BLOCKED.
class CounterUnverifiable implements Exception {
  const CounterUnverifiable(this.name, this.reason);
  final String name;
  final String reason;
  @override
  String toString() => 'CounterUnverifiable($name): $reason';
}

/// The counter cannot hand out another block without leaving the range of
/// whole numbers every platform represents exactly.
class CounterExhausted implements Exception {
  const CounterExhausted(this.name);
  final String name;
  @override
  String toString() => 'CounterExhausted($name)';
}

/// Persistent counters that never hand out a number twice, across restarts,
/// interrupted writes and several instances.
///
/// HOW: the box stores a RESERVED LIMIT L, meaning "numbers up to L may
/// already have been handed out". To hand out a number beyond the limit, a
/// block is reserved first: the limit is READ AGAIN from disk, raised by
/// [blockSize] and written and flushed, and only after that confirmed write
/// are numbers given from memory. A crash, a failed write or an ambiguous
/// write can therefore waste numbers (gaps) but never repeat one.
///
/// SEVERAL INSTANCES over one storage share one lock per counter (the
/// coordinator's keyed write mutex) and re-read the limit at every
/// reservation, so two instances can never reserve the same block. (Two
/// processes over one data folder are out of scope.)
///
/// If a reservation write has an unknown outcome the cache is dropped and
/// the box stays quarantined (see [DurableWriter]); the next call reads the
/// stored limit again, which can only be at or above anything handed out.
///
/// NEVER SILENTLY RESET: a damaged record blocks allocation
/// ([CounterCorrupt]). A MISSING record is only treated as "fresh" when the
/// caller says so; the operation journal says so only when no operation was
/// ever accepted (see `OperationJournal`), and otherwise seeds the counter
/// from the accepted sequences with [raiseTo], or blocks.
///
/// NOT this class's job: the final multi-device invoice numbering (Step 8).
/// A restore that replaces the box with older data would rewind the limit.
/// Applications restoring data must call [resetCache] and manage storage epochs.
class DurableCounters {
  DurableCounters(
    this._storage, {
    DurableWriter? writer,
    this.blockSize = 32,
  })  : _writer = writer ?? DurableWriter(_storage),
        assert(blockSize >= 1);

  /// Name of the physical box (shared with future persisted meta values).
  static const String metaBoxName = 'storage_meta_v1';

  /// The largest number a counter may reach: exact on every platform (web
  /// numbers are exact up to 2^53 - 1).
  static const int maxCounter = 9007199254740991;

  final StorageCoordinator _storage;
  final DurableWriter _writer;
  final int blockSize;

  final Map<String, int> _cursor = <String, int>{};
  final Map<String, int> _limit = <String, int>{};

  static final RegExp _namePattern =
      RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$');

  String _key(String name) {
    if (!_namePattern.hasMatch(name)) {
      throw ArgumentError.value(name, 'name', 'invalid counter name');
    }
    return 'counter/$name';
  }

  // Not the record's own key: the writer takes that one.
  Future<T> _locked<T>(String name, Future<T> Function() action) =>
      _storage.runOperation(() =>
          _storage.runKeyedWrite(metaBoxName, 'lock:${_key(name)}', action));

  int? _readStored(ManagedBox<int> box, String name, String key) {
    if (!box.containsKey(key)) return null;
    final dynamic raw;
    try {
      raw = box.get(key);
    } on StorageAccessException {
      rethrow;
    } catch (e) {
      // Hive refuses to read a value of the wrong type.
      throw CounterCorrupt(name, e.runtimeType);
    }
    if (raw is! int || raw < 0) throw CounterCorrupt(name, raw);
    return raw;
  }

  /// The next number of counter [name]: 1, 2, 3, ... never repeated.
  ///
  /// [allowFresh]: when the record is missing, start from zero. Pass false
  /// when a missing record would be suspicious; then it throws
  /// [CounterUnverifiable].
  Future<int> next(String name, {bool allowFresh = true}) async {
    final key = _key(name);
    return _locked(name, () async {
      final box = await _storage.openManaged<int>(metaBoxName);
      final cachedCursor = _cursor[name];
      final cachedLimit = _limit[name];
      if (cachedCursor != null &&
          cachedLimit != null &&
          cachedCursor < cachedLimit) {
        final handed = cachedCursor + 1;
        _cursor[name] = handed;
        return handed;
      }

      // Reserve the next block, starting from what is on DISK now.
      final stored = _readStored(box, name, key);
      if (stored == null && !allowFresh) {
        throw CounterUnverifiable(name, 'the counter record is missing');
      }
      final onDisk = stored ?? 0;
      final base = onDisk > (cachedLimit ?? 0) ? onDisk : (cachedLimit ?? 0);
      if (base > maxCounter - blockSize) throw CounterExhausted(name);
      final newLimit = base + blockSize;
      final result = await _writer.put<int>(box, key, newLimit);
      if (!result.isApplied) {
        _cursor.remove(name);
        _limit.remove(name);
      }
      result.requireApplied(box.name, key);
      _cursor[name] = base + 1;
      _limit[name] = newLimit;
      return base + 1;
    });
  }

  /// Makes sure the reserved limit is at least [floor] (the highest number
  /// known to have been used, from evidence such as accepted operations).
  /// Only ever RAISES the limit; never lowers it.
  Future<void> raiseTo(String name, int floor) async {
    final key = _key(name);
    if (floor < 0 || floor > maxCounter - blockSize) {
      throw CounterExhausted(name);
    }
    await _locked(name, () async {
      final box = await _storage.openManaged<int>(metaBoxName);
      final stored = _readStored(box, name, key);
      if (stored != null && stored >= floor) return;
      final result = await _writer.put<int>(box, key, floor);
      _cursor.remove(name);
      _limit.remove(name);
      result.requireApplied(box.name, key);
    });
  }

  /// The reserved limit on disk, or null when there is no record. Throws
  /// [CounterCorrupt] for a damaged record.
  Future<int?> reservedLimitOrNull(String name) async {
    final key = _key(name);
    final box = await _storage.openManaged<int>(metaBoxName);
    return _readStored(box, name, key);
  }

  /// The reserved limit on disk (a number at or above everything handed out),
  /// zero when there is no record.
  Future<int> reservedLimit(String name) async =>
      (await reservedLimitOrNull(name)) ?? 0;

  /// Forget the in-memory cursors. The next call reloads from disk.
  void resetCache() {
    _cursor.clear();
    _limit.clear();
  }
}
