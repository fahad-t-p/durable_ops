// ==================================================
// FILE: lib/src/storage/storage_coordinator.dart
// ==================================================
import 'dart:async';

import 'package:meta/meta.dart' show visibleForTesting;
import 'package:hive_ce/hive_ce.dart';
import 'package:durable_ops/src/storage/storage_gate.dart';

/// Local storage cannot be used right now. Always an error, never an empty
/// result: code that catches it must not treat it as "no data".
abstract class StorageAccessException implements Exception {
  const StorageAccessException(this.boxName);
  final String boxName;
}

/// A managed handle was used after the coordinator closed every box.
class StaleStorageHandle extends StorageAccessException {
  const StaleStorageHandle(super.boxName);

  @override
  String toString() => 'The local storage "$boxName" was closed and opened '
      'again. Ask the storage coordinator for a fresh handle.';
}

/// A read was attempted while maintenance that closes or rewrites boxes is
/// running. Try again when it has finished.
class StorageUnavailable extends StorageAccessException {
  const StorageUnavailable(super.boxName);

  @override
  String toString() => 'The local storage "$boxName" is being maintained and '
      'cannot be read right now.';
}

/// The physical box is quarantined: an earlier write on it ended with an
/// unknown outcome and the box has not been verified yet. EVERY reader and
/// writer of that box, whichever tenant or code path, is refused until the
/// quarantine is released. A refusal that happens before a call reaches the
/// box is a confirmed non-effect.
class BoxQuarantined extends StorageAccessException {
  const BoxQuarantined(super.boxName);

  @override
  String toString() => 'The local storage "$boxName" is quarantined after a '
      'write with an unknown outcome and cannot be used until it has been '
      'verified.';
}

/// A call that started before a quarantine did not finish in time. The box
/// stays quarantined: a call is never cancelled and a box is never closed
/// while an earlier call may still be running on it.
class QuarantineSettleTimeout extends StorageAccessException {
  const QuarantineSettleTimeout(super.boxName);

  @override
  String toString() => 'Calls already running on the local storage "$boxName" '
      'did not finish. It stays quarantined; restart the app.';
}

/// What a quarantine ended with.
class QuarantineOutcome {
  const QuarantineOutcome({required this.released, this.error});

  /// True when verification passed and the box is usable again (with fresh
  /// handles). False means it is still quarantined.
  final bool released;

  /// Why the box stayed quarantined, when something threw.
  final Object? error;
}

/// A read-only look at a quarantined box that was closed and opened again.
/// Only handed to the verification callback of
/// [StorageCoordinator.quarantineVerifyRelease].
class QuarantinedBoxView<E> {
  QuarantinedBoxView._(this._raw);
  final Box<E> _raw;

  String get name => _raw.name;
  E? get(dynamic key) => _raw.get(key);
  bool containsKey(dynamic key) => _raw.containsKey(key);
  Iterable<dynamic> get keys => List<dynamic>.of(_raw.keys);
  int get length => _raw.length;
}

/// A read-only look at a quarantined LAZY box that was closed and opened
/// again. Reads are async, like the lazy box itself.
class QuarantinedLazyBoxView<E> {
  QuarantinedLazyBoxView._(this._raw);
  final LazyBox<E> _raw;

  String get name => _raw.name;
  Future<E?> get(dynamic key) => _raw.get(key);
  bool containsKey(dynamic key) => _raw.containsKey(key);
  Iterable<dynamic> get keys => List<dynamic>.of(_raw.keys);
  int get length => _raw.length;
}

/// Runs actions that share a key one after another. Private twin of the
/// durable layer's KeyedMutex, here so the storage layer needs nothing from it.
class _ChainMutex {
  final Map<String, Future<void>> _tails = <String, Future<void>>{};

  Future<T> run<T>(String key, Future<T> Function() action) async {
    final previous = _tails[key] ?? Future<void>.value();
    final done = Completer<void>();
    final mine = done.future;
    _tails[key] = mine;
    await previous;
    try {
      return await action();
    } finally {
      done.complete();
      if (identical(_tails[key], mine)) _tails.remove(key);
    }
  }
}

/// State that belongs to the PHYSICAL boxes of one Hive instance and is
/// therefore shared by every coordinator and every handle on that Hive:
/// quarantine marks, handle generations, running calls, write stamps. A
/// second coordinator over the same Hive cannot bypass a quarantine.
class _PhysicalState {
  /// Physical boxes (lower-case names) that are quarantined.
  final Set<String> quarantined = <String>{};

  /// Quarantine requests that have started and not finished, per box. A box is
  /// only released when the last of them has verified it.
  final Map<String, int> holds = <String, int>{};

  /// Raised every time ONE box is closed and opened again by a quarantine.
  final Map<String, int> gens = <String, int>{};

  /// Calls that are executing on a box right now (inside a gate section).
  final Map<String, int> inFlight = <String, int>{};
  final Map<String, List<Completer<void>>> settleWaiters =
      <String, List<Completer<void>>>{};

  /// Counts every write to a key, and every bulk write to a box. A durable
  /// write that fails compares these before and after to tell whether anybody
  /// else wrote to its key.
  final Map<String, Map<Object?, int>> keyWrites =
      <String, Map<Object?, int>>{};
  final Map<String, int> bulkWrites = <String, int>{};

  /// State that belongs to ONE physical storage but is owned by a layer above
  /// (see [StorageCoordinator.sharedState]).
  final Map<String, Object> shared = <String, Object>{};

  final _ChainMutex quarantineMutex = _ChainMutex();
  final _ChainMutex keyMutex = _ChainMutex();
}

/// The one door to local storage.
///
/// WHAT IT DOES
///  * Owns every physical box handle. Code outside `lib/src/storage` never
///    sees a raw Hive `Box`: it gets a [ManagedBox] or [ManagedLazyBox],
///    which have no way to reach the box underneath.
///  * Every write, and every open, runs as a SHARED section of the [gate].
///    Ordinary calls do not wait for each other.
///  * [closeAll] and [compact] run as EXCLUSIVE sections: they wait for
///    running calls, keep new ones waiting, and then run alone.
///  * Hive compacts a box by itself inside `put` and `delete`. Those run as
///    shared sections, so an exclusive section can never overlap a compaction.
///
/// WHAT IT DOES NOT DO (yet)
///  It adds no journal, no crash recovery and no new backup behaviour. Reads
///  of an open box stay synchronous, as they were, because several services
///  read settings without awaiting.
///
/// ONE COORDINATOR PER STORAGE
///  [forHive] hands out ONE coordinator for each Hive instance, so two parts
///  of the app can never hold separate gates for the same files.
class StorageCoordinator {
  StorageCoordinator._(this._hive, this.gate);

  static final Expando<StorageCoordinator> _perHive =
      Expando<StorageCoordinator>('StorageCoordinator');

  /// The coordinator for [hive]. The same instance every time.
  static StorageCoordinator forHive(HiveInterface hive) =>
      _perHive[hive] ??= StorageCoordinator._(hive, StorageGate());

  /// The coordinator of the app's own storage (the global Hive).
  static StorageCoordinator get instance => forHive(Hive);

  /// A separate coordinator with its own gate. For tests only: production
  /// code must use [forHive] or [instance].
  @visibleForTesting
  factory StorageCoordinator.isolatedForTesting(HiveInterface hive,
          {StorageGate? gate}) =>
      StorageCoordinator._(hive, gate ?? StorageGate());

  final HiveInterface _hive;

  /// The storage-wide gate.
  final StorageGate gate;

  /// Raised every time all boxes are closed. Handles remember the number they
  /// were made under.
  int _epoch = 0;
  int get epoch => _epoch;

  /// Above zero while an exclusive section that closes or rewrites boxes is
  /// running. Synchronous reads from outside that section are refused then.
  int _readBlocks = 0;
  bool get isReadBlocked => _readBlocks > 0;

  /// One handle per physical box name.
  final Map<String, Object> _handles = {};

  late final _PhysicalState _ph = _physicalFor(_hive);

  static final Expando<_PhysicalState> _physical =
      Expando<_PhysicalState>('PhysicalStorageState');

  static _PhysicalState _physicalFor(HiveInterface hive) =>
      _physical[hive] ??= _PhysicalState();

  /// For tests: a restarted process has no quarantine marks, running calls or
  /// stamps. Call it together with closing Hive, before building a new
  /// coordinator.
  @visibleForTesting
  static void resetPhysicalStateForTesting(HiveInterface hive) =>
      _physical[hive] = null;

  int _gen(String key) => _ph.gens[key] ?? 0;

  void _begin(String key) => _ph.inFlight[key] = (_ph.inFlight[key] ?? 0) + 1;

  void _end(String key) {
    final left = (_ph.inFlight[key] ?? 1) - 1;
    if (left <= 0) {
      _ph.inFlight.remove(key);
      final waiters = _ph.settleWaiters.remove(key);
      if (waiters != null) {
        for (final w in waiters) {
          if (!w.isCompleted) w.complete();
        }
      }
    } else {
      _ph.inFlight[key] = left;
    }
  }

  void _noteWrite(String key, dynamic k) {
    final perKey = _ph.keyWrites[key] ??= <Object?, int>{};
    perKey[k] = (perKey[k] ?? 0) + 1;
  }

  void _noteBulk(String key) =>
      _ph.bulkWrites[key] = (_ph.bulkWrites[key] ?? 0) + 1;

  /// How many writes have touched [key] of box [name] (plus bulk writes to
  /// the box) since the process started. Two readings that differ by more
  /// than the caller's own writes mean somebody else wrote to the key.
  int writeStamp(String name, dynamic key) {
    final box = name.toLowerCase();
    return (_ph.keyWrites[box]?[key] ?? 0) + (_ph.bulkWrites[box] ?? 0);
  }

  /// Runs [action] alone among actions for the same box and key. Used by
  /// durable writes. Take it INSIDE [runOperation] (hierarchy: gate, dataset
  /// locks, then this, then single box calls) and never wait for network or
  /// a person while holding it.
  Future<T> runKeyedWrite<T>(
          String boxName, dynamic key, Future<T> Function() action) =>
      _ph.keyMutex.run('${boxName.toLowerCase()}\u0000$key', action);

  /// One object per [id] for the whole physical storage (every coordinator
  /// and every instance of a higher layer over the same Hive sees the same
  /// object). Lets a layer keep in-memory state that must not differ between
  /// its own instances, such as the journal's reconciliation results.
  T sharedState<T extends Object>(String id, T Function() create) =>
      (_ph.shared[id] ??= create()) as T;

  bool isQuarantined(String name) =>
      _ph.quarantined.contains(name.toLowerCase());

  /// Marks a physical box quarantined RIGHT NOW (synchronously). Every new
  /// read or write on it, from any tenant or code path, fails with
  /// [BoxQuarantined] until a quarantine request verifies it.
  void markQuarantined(String name) => _ph.quarantined.add(name.toLowerCase());

  /// Opens (or returns the already open) box. Hive itself decides what a
  /// repeated open with another type means, exactly as before.
  Future<ManagedBox<E>> openManaged<E>(String name) async {
    if (isQuarantined(name)) throw BoxQuarantined(name);
    final raw = await gate.runShared(() => _hive.openBox<E>(name));
    return _wrapBox<E>(raw);
  }

  /// Opens (or returns the already open) lazy box.
  Future<ManagedLazyBox<E>> openManagedLazy<E>(String name) async {
    if (isQuarantined(name)) throw BoxQuarantined(name);
    final raw = await gate.runShared(() => _hive.openLazyBox<E>(name));
    return _wrapLazy<E>(raw);
  }

  /// Takes over a box that something else opened. Only for tests that
  /// create a box themselves and hand it to a service.
  ManagedBox<E> adoptBox<E>(Box<E> raw) => _wrapBox<E>(raw);

  /// Lazy-box counterpart of [adoptBox], for tests.
  ManagedLazyBox<E> adoptLazyBox<E>(LazyBox<E> raw) => _wrapLazy<E>(raw);

  bool isBoxOpen(String name) => _hive.isBoxOpen(name);

  /// Runs one LOGICAL storage operation (all of its reads, writes and locks)
  /// as one shared section of the gate, so a backup or maintenance section
  /// cannot start between its steps. Outermost level of the lock hierarchy
  /// (see [StorageGate]): take `LocalWriteLocks` inside it, not around it.
  /// `LocalWriteLocks.shared` already does this for every locked operation.
  Future<T> runOperation<T>(Future<T> Function() action) =>
      gate.runShared(action);

  /// Same as [runOperation]. Kept for single calls.
  Future<T> runShared<T>(Future<T> Function() action) => gate.runShared(action);

  /// Runs [action] alone, after every running section has finished. See
  /// [StorageGate.runExclusive].
  ///
  /// [blocksReads]: while [action] runs, synchronous reads from OUTSIDE it
  /// fail with [StorageUnavailable]. Use it when [action] closes, replaces or
  /// compacts boxes. A snapshot that only copies files can leave it off, so
  /// the screens keep working during the copy.
  Future<T> runExclusive<T>(
    Future<T> Function() action, {
    Duration? timeout,
    bool blocksReads = false,
  }) =>
      gate.runExclusive(() async {
        if (blocksReads) _readBlocks++;
        try {
          return await action();
        } finally {
          if (blocksReads) _readBlocks--;
        }
      }, timeout: timeout);

  /// Closes every box once running sections have finished. Handles made
  /// before this throw [StaleStorageHandle]. Not allowed from inside a
  /// section (it would wait for itself): inside an exclusive section use
  /// [closeAllWhileExclusive].
  Future<void> closeAll() =>
      runExclusive(closeAllWhileExclusive, blocksReads: true);

  /// The closing step of [closeAll], for code that is already inside an
  /// exclusive section (the restore path takes the exclusive section first,
  /// then the dataset locks, then closes).
  Future<void> closeAllWhileExclusive() async {
    _requireExclusive('closeAllWhileExclusive');
    _readBlocks++;
    try {
      await _hive.close();
      _epoch++;
      _handles.clear();
    } finally {
      _readBlocks--;
    }
  }

  /// Compacts one box on request, alone. Not needed for normal use: Hive
  /// compacts by itself when a box has many dead entries.
  Future<void> compact(String name) => runExclusive(() async {
        final handle = _handles[name.toLowerCase()];
        if (handle is ManagedBox) {
          await handle._raw.compact();
        } else if (handle is ManagedLazyBox) {
          await handle._raw.compact();
        } else {
          throw StateError('"$name" was not opened through the storage '
              'coordinator, so it cannot be compacted here.');
        }
      }, blocksReads: true);

  /// Quarantines one PHYSICAL box after a write with an unknown outcome,
  /// closes it, opens it again and lets [verify] look at what is really on
  /// disk. Steps:
  ///  1. mark the box quarantined (synchronously, before anything is awaited):
  ///     every reader and writer of that box, of any tenant, through any
  ///     handle or coordinator on this Hive, now fails with [BoxQuarantined];
  ///  2. enter a shared gate section (so exclusive maintenance can never
  ///     interleave with the close and reopen) and then take the box's
  ///     quarantine mutex (requests for one box are served one at a time);
  ///  3. wait for calls already EXECUTING on that box. A timeout never cancels
  ///     them: the box stays quarantined;
  ///  4. bump the handle generation (old handles throw
  ///     [StaleStorageHandle]), close the box and open it again;
  ///  5. run [verify] on a read-only view. Release only if it returns true
  ///     AND no other quarantine request for the box is still waiting.
  ///
  /// Lock order: gate section, then the quarantine mutex. It never takes the
  /// exclusive section, so it may run inside an operation. Calls that are only
  /// WAITING at the gate are not waited for: they fail with [BoxQuarantined]
  /// when they get in. Any failure leaves the box quarantined.
  Future<QuarantineOutcome> quarantineVerifyRelease<E>(
    String name,
    FutureOr<bool> Function(QuarantinedBoxView<E> view) verify, {
    Duration settleTimeout = const Duration(seconds: 10),
  }) =>
      _quarantine(
        name,
        settleTimeout,
        (stale) async {
          if (stale is ManagedBox<E>) {
            await stale._raw.close();
          } else if (_hive.isBoxOpen(name)) {
            await _hive.box<E>(name).close();
          }
        },
        () => _hive.openBox<E>(name),
        (reopened) => verify(QuarantinedBoxView<E>._(reopened as Box<E>)),
      );

  /// [quarantineVerifyRelease] for a lazy box.
  Future<QuarantineOutcome> quarantineVerifyReleaseLazy<E>(
    String name,
    FutureOr<bool> Function(QuarantinedLazyBoxView<E> view) verify, {
    Duration settleTimeout = const Duration(seconds: 10),
  }) =>
      _quarantine(
        name,
        settleTimeout,
        (stale) async {
          if (stale is ManagedLazyBox<E>) {
            await stale._raw.close();
          } else if (_hive.isBoxOpen(name)) {
            await _hive.lazyBox<E>(name).close();
          }
        },
        () => _hive.openLazyBox<E>(name),
        (reopened) =>
            verify(QuarantinedLazyBoxView<E>._(reopened as LazyBox<E>)),
      );

  Future<QuarantineOutcome> _quarantine(
    String name,
    Duration settleTimeout,
    Future<void> Function(Object? staleHandle) closeRaw,
    Future<Object> Function() reopen,
    FutureOr<bool> Function(Object reopened) verify,
  ) async {
    final key = name.toLowerCase();
    // Synchronous, before the first await: nothing can slip in after the
    // failure that asked for this.
    _ph.quarantined.add(key);
    _ph.holds[key] = (_ph.holds[key] ?? 0) + 1;
    QuarantineOutcome outcome;
    try {
      outcome =
          await gate.runShared(() => _ph.quarantineMutex.run(key, () async {
                try {
                  await _awaitSettled(key, name, settleTimeout);
                  _ph.gens[key] = _gen(key) + 1;
                  final stale = _handles.remove(key);
                  await closeRaw(stale);
                  final reopened = await reopen();
                  final ok = await verify(reopened);
                  return QuarantineOutcome(released: ok);
                } catch (e) {
                  // Still quarantined. The caller decides what to tell the person.
                  return QuarantineOutcome(released: false, error: e);
                }
              }));
    } catch (e) {
      outcome = QuarantineOutcome(released: false, error: e);
    }
    final left = (_ph.holds[key] ?? 1) - 1;
    if (left <= 0) {
      _ph.holds.remove(key);
      if (outcome.released) _ph.quarantined.remove(key);
    } else {
      _ph.holds[key] = left;
    }
    return outcome;
  }

  Future<void> _awaitSettled(String key, String name, Duration timeout) async {
    if ((_ph.inFlight[key] ?? 0) == 0) return;
    final waiter = Completer<void>();
    (_ph.settleWaiters[key] ??= <Completer<void>>[]).add(waiter);
    try {
      await waiter.future.timeout(timeout);
    } on TimeoutException {
      throw QuarantineSettleTimeout(name);
    }
  }

  void _requireExclusive(String caller) {
    if (!gate.isExclusiveHeldHere) {
      throw StateError('$caller must run inside an exclusive storage '
          'section (StorageCoordinator.runExclusive).');
    }
  }

  ManagedBox<E> _wrapBox<E>(Box<E> raw) {
    final key = raw.name.toLowerCase();
    final known = _handles[key];
    if (known is ManagedBox<E> &&
        identical(known._raw, raw) &&
        known._epoch == _epoch &&
        known._gen == _gen(key)) {
      return known;
    }
    final fresh = ManagedBox<E>._(this, raw, _epoch, _gen(key));
    _handles[key] = fresh;
    return fresh;
  }

  ManagedLazyBox<E> _wrapLazy<E>(LazyBox<E> raw) {
    final key = raw.name.toLowerCase();
    final known = _handles[key];
    if (known is ManagedLazyBox<E> &&
        identical(known._raw, raw) &&
        known._epoch == _epoch &&
        known._gen == _gen(key)) {
      return known;
    }
    final fresh = ManagedLazyBox<E>._(this, raw, _epoch, _gen(key));
    _handles[key] = fresh;
    return fresh;
  }
}

/// A box whose writes go through the storage gate. It deliberately offers no
/// way to get the Hive box inside it.
class ManagedBox<E> {
  ManagedBox._(this._coordinator, this._raw, this._epoch, this._gen);

  final StorageCoordinator _coordinator;
  final Box<E> _raw;
  final int _epoch;
  final int _gen;

  String get name => _raw.name;
  String get _key => _raw.name.toLowerCase();
  bool get isOpen =>
      _raw.isOpen &&
      _coordinator._epoch == _epoch &&
      _coordinator._gen(_key) == _gen &&
      !_coordinator._ph.quarantined.contains(_key);

  /// Refuses use of a stale handle, and reads while maintenance is closing or
  /// rewriting boxes (except for that maintenance itself). A refusal is an
  /// exception, never an empty result.
  void _check() {
    _checkHandle();
    if (_coordinator._readBlocks > 0 &&
        !_coordinator.gate.isExclusiveHeldHere) {
      throw StorageUnavailable(name);
    }
  }

  /// Only the stale-handle part. Writes and async reads use this: they WAIT
  /// for maintenance through the gate instead of failing.
  void _checkHandle() {
    if (_coordinator._ph.quarantined.contains(_key)) throw BoxQuarantined(name);
    if (_coordinator._epoch != _epoch || _coordinator._gen(_key) != _gen) {
      throw StaleStorageHandle(name);
    }
  }

  // Reads stay synchronous: they never change a file.
  E? get(dynamic key, {E? defaultValue}) {
    _check();
    return _raw.get(key, defaultValue: defaultValue);
  }

  bool containsKey(dynamic key) {
    _check();
    return _raw.containsKey(key);
  }

  /// A copy. Hive hands out a lazy view of the live box, which could be read
  /// after the box was closed or changed; a copy cannot.
  Iterable<dynamic> get keys {
    _check();
    return List<dynamic>.of(_raw.keys);
  }

  /// A copy of the list of values (the values themselves are the objects Hive
  /// holds: changing one in place does not save it, as before).
  Iterable<E> get values {
    _check();
    return List<E>.of(_raw.values);
  }

  int get length {
    _check();
    return _raw.length;
  }

  Map<dynamic, E> toMap() {
    _check();
    return _raw.toMap();
  }

  // Writes are shared sections of the gate. The handle is checked again once
  // the section is entered: a write that had to wait for an exclusive section
  // (such as closeAll) must not run on a box that section closed.
  Future<T> _write<T>(Future<T> Function() operation) async {
    _checkHandle();
    return _coordinator.gate.runShared(() async {
      _checkHandle();
      // Counted from here: a quarantine waits for calls that are executing on
      // the box, never for calls still waiting at the gate (those fail with
      // BoxQuarantined when they get in).
      _coordinator._begin(_key);
      try {
        return await operation();
      } finally {
        _coordinator._end(_key);
      }
    });
  }

  Future<void> put(dynamic key, E value) => _write(() {
        _coordinator._noteWrite(_key, key);
        return _raw.put(key, value);
      });

  Future<void> putAll(Map<dynamic, E> entries) => _write(() {
        _coordinator._noteBulk(_key);
        return _raw.putAll(entries);
      });

  Future<int> add(E value) => _write(() {
        _coordinator._noteBulk(_key);
        return _raw.add(value);
      });

  Future<void> delete(dynamic key) => _write(() {
        _coordinator._noteWrite(_key, key);
        return _raw.delete(key);
      });

  Future<void> deleteAll(Iterable<dynamic> keys) => _write(() {
        _coordinator._noteBulk(_key);
        return _raw.deleteAll(keys);
      });

  Future<int> clear() => _write(() {
        _coordinator._noteBulk(_key);
        return _raw.clear();
      });

  /// Asks Hive to push everything written so far to the file. Under process
  /// termination this narrows the window; no power-loss guarantee is claimed.
  Future<void> flush() => _write(() => _raw.flush());
}

/// The lazy-box counterpart of [ManagedBox]. Values are read from disk, so
/// reads are async and also run as shared sections.
class ManagedLazyBox<E> {
  ManagedLazyBox._(this._coordinator, this._raw, this._epoch, this._gen);

  final StorageCoordinator _coordinator;
  final LazyBox<E> _raw;
  final int _epoch;
  final int _gen;

  String get name => _raw.name;
  String get _key => _raw.name.toLowerCase();
  bool get isOpen =>
      _raw.isOpen &&
      _coordinator._epoch == _epoch &&
      _coordinator._gen(_key) == _gen &&
      !_coordinator._ph.quarantined.contains(_key);

  /// Refuses use of a stale handle, and reads while maintenance is closing or
  /// rewriting boxes (except for that maintenance itself). A refusal is an
  /// exception, never an empty result.
  void _check() {
    _checkHandle();
    if (_coordinator._readBlocks > 0 &&
        !_coordinator.gate.isExclusiveHeldHere) {
      throw StorageUnavailable(name);
    }
  }

  /// Only the stale-handle part. Writes and async reads use this: they WAIT
  /// for maintenance through the gate instead of failing.
  void _checkHandle() {
    if (_coordinator._ph.quarantined.contains(_key)) throw BoxQuarantined(name);
    if (_coordinator._epoch != _epoch || _coordinator._gen(_key) != _gen) {
      throw StaleStorageHandle(name);
    }
  }

  bool containsKey(dynamic key) {
    _check();
    return _raw.containsKey(key);
  }

  Iterable<dynamic> get keys {
    _check();
    return List<dynamic>.of(_raw.keys);
  }

  int get length {
    _check();
    return _raw.length;
  }

  Future<T> _run<T>(Future<T> Function() operation) async {
    _checkHandle();
    return _coordinator.gate.runShared(() async {
      _checkHandle();
      _coordinator._begin(_key);
      try {
        return await operation();
      } finally {
        _coordinator._end(_key);
      }
    });
  }

  Future<E?> get(dynamic key, {E? defaultValue}) =>
      _run(() => _raw.get(key, defaultValue: defaultValue));

  Future<void> put(dynamic key, E value) => _run(() {
        _coordinator._noteWrite(_key, key);
        return _raw.put(key, value);
      });

  Future<void> delete(dynamic key) => _run(() {
        _coordinator._noteWrite(_key, key);
        return _raw.delete(key);
      });

  Future<void> flush() => _run(() => _raw.flush());
}
