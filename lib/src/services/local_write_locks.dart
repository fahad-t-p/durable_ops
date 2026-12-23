// ==================================================
// FILE: lib/src/services/local_write_locks.dart
// ==================================================
import 'dart:async';

import 'package:durable_ops/src/storage/storage_coordinator.dart';
import 'package:durable_ops/src/storage/storage_gate.dart';

/// A lock could not be obtained in time. The operation did not run.
class LocalWriteLockTimeout implements Exception {
  const LocalWriteLockTimeout(this.key, this.waited);
  final String key;
  final Duration waited;

  @override
  String toString() => 'Could not get the local data lock "$key" within '
      '${waited.inSeconds} seconds. Nothing was changed.';
}

/// Locks were requested in an order that could deadlock. A programming error.
class LockOrderViolation extends StateError {
  LockOrderViolation(String wanted, String held)
      : super('Lock "$wanted" was requested while holding "$held". Locks must '
            'be taken in sorted order; use runAll to take several at once.');
}

/// One in-memory lock per (business, dataset).
///
/// WHAT IT IS FOR. Local data is stored as a whole list per business. Changing
/// one record means: read the list, change it, write it back. Two such
/// sequences that overlap lose one of the changes. A repository save, a full
/// cloud pull and a live (realtime) change are all such sequences, so they all
/// run inside the same lock for the same dataset. The sync ledger of a dataset
/// is changed only inside that dataset's lock too.
///
/// WHAT IT IS NOT. It lives in memory. It stops two things in the running app
/// from overlapping, nothing more. It does not make a write survive a crash or
/// a power cut: if the app dies half way, the lock is gone and so is any hope
/// of finishing the sequence. Crash recovery is a separate, later piece of work.
///
/// RULES FOR CALLERS
///  * Hold a lock only for local reads and writes. Never wait for the network
///    inside it; do the request first or after.
///  * Waiters are served in the order they asked (first come, first served).
///  * Taking a lock you already hold (in the same chain of awaited calls) is
///    allowed and does nothing, so a method may call another method that locks.
///  * Take several locks at once only with [runAll]; it sorts them. Asking for
///    a lock that sorts BEFORE one you already hold throws [LockOrderViolation]
///    instead of risking a deadlock.
///  * Ownership is an ACTIVE TOKEN, not a permanent mark. Work started inside
///    [run] inherits the token, but the token is switched off the moment that
///    [run] ends (normally, by exception, or when the caller gave up). Work
///    that is delayed or left unawaited and asks for the lock after that gets
///    no free pass: it queues like anybody else. (Unawaited work that asks
///    while the owner is STILL running counts as part of the owner; do not rely
///    on that, always await what you start.)
///  * An exception inside the action releases the lock. A caller that gives up
///    waiting (for example with Future.timeout) cannot stop the action, so the
///    lock is released when the action ends, never earlier and never lost.
class LocalWriteLocks {
  /// [gate]: the storage gate these locks sit inside. When given, taking any
  /// lock first enters a shared section of the gate for the whole operation
  /// (outermost level of the hierarchy, see `StorageGate`), and
  /// [runExclusive] is an exclusive section of the gate. Only [shared] has
  /// one; tests create plain instances to test the locking on its own.
  LocalWriteLocks({
    this.acquireTimeout = const Duration(seconds: 30),
    StorageGate? gate,
  }) : _gate = gate;

  /// The one used by the app. It sits inside the app's storage gate.
  static final LocalWriteLocks shared =
      LocalWriteLocks(gate: StorageCoordinator.instance.gate);

  final StorageGate? _gate;

  /// The storage gate these locks sit inside, if any.
  StorageGate? get gate => _gate;

  /// How long to wait for a lock before giving up with [LocalWriteLockTimeout].
  /// Null waits forever.
  final Duration? acquireTimeout;

  /// For each lock that is held or waited for: when everyone ahead is done.
  final Map<String, Future<void>> _tails = {};

  static String keyOf(String tenantId, String dataset) => '$tenantId|$dataset';

  /// True while somebody holds, or waits for, this lock.
  bool isLocked(String tenantId, String dataset) =>
      _tails.containsKey(keyOf(tenantId, dataset));

  /// True when the code running RIGHT NOW (this chain of awaited calls) owns
  /// the lock of [dataset] for [tenantId], that is, it is inside the matching
  /// [run]/[runAll]. Unlike [isLocked] it says nothing about other callers.
  /// Used to ENFORCE, not just document, that something happens inside a lock
  /// (see lib/src/durable/sync_boundary.dart).
  bool holdsHere(String tenantId, String dataset) =>
      _heldHere.contains(keyOf(tenantId, dataset));

  /// An opaque identity of the ACTIVE lock section that the code running
  /// RIGHT NOW owns for [dataset] of [tenantId], or null when it owns none.
  /// Every acquisition creates a new identity, so the same code asking again
  /// after the lock was released and taken anew gets a DIFFERENT object. The
  /// object is held weakly by callers (an Expando); it says nothing else.
  /// Binds read bases and capabilities to ONE section.
  Object? sectionOf(String tenantId, String dataset) {
    final key = keyOf(tenantId, dataset);
    var node = Zone.current[this] as _Ownership?;
    while (node != null) {
      if (node.active && node.key == key) return node;
      node = node.parent;
    }
    return null;
  }

  /// If the code running RIGHT NOW owns the locks of every dataset in
  /// [datasets] for [tenantId], pins them and returns the pin; otherwise
  /// returns null and pins nothing. Synchronous: nothing can happen between
  /// the ownership check and the pin. A pinned lock is not released when its
  /// owner's section ends, only when the pin is released, so work that was
  /// started inside the section and outlives it still runs under the lock.
  LockPin? pin(String tenantId, Iterable<String> datasets) {
    final wanted = {for (final d in datasets) keyOf(tenantId, d)};
    final nodes = <_Ownership>[];
    final found = <String>{};
    var node = Zone.current[this] as _Ownership?;
    while (node != null) {
      if (node.active && wanted.contains(node.key) && found.add(node.key)) {
        nodes.add(node);
      }
      node = node.parent;
    }
    if (wanted.isEmpty || found.length != wanted.length) return null;
    for (final n in nodes) {
      n.pins++;
    }
    return LockPin._(nodes);
  }

  /// How many locks are held or waited for right now.
  int get activeLockCount => _tails.length;

  /// Runs [action] while holding the lock of one dataset of one business.
  Future<T> run<T>(
          String tenantId, String dataset, Future<T> Function() action) =>
      runAll(tenantId, [dataset], action);

  /// Runs [action] while holding the locks of several datasets of one
  /// business. They are taken in sorted order, whatever order is given here,
  /// so two callers can never wait for each other.
  Future<T> runAll<T>(
    String tenantId,
    Iterable<String> datasets,
    Future<T> Function() action,
  ) {
    final keys = <String>{for (final d in datasets) keyOf(tenantId, d)}.toList()
      ..sort();
    final gate = _gate;
    if (gate == null) return _hold<T>(keys, 0, action);
    // Hierarchy: the storage gate first, the dataset locks inside it.
    return gate.runShared(() => _hold<T>(keys, 0, action));
  }

  /// The locks the running code owns RIGHT NOW: every token in this zone's
  /// chain that is still active. A token from a [run] that has ended is
  /// skipped, whatever zone the code happens to be running in.
  /// Set while [runExclusive] is draining or running. Every new acquisition
  /// waits for it to end.
  Completer<void>? _exclusive;

  /// True while an exclusive section is waiting for the locks to drain or is
  /// running.
  bool get isExclusive => _exclusive != null;

  /// Runs [action] when NOTHING else is holding or waiting for any lock, and
  /// keeps every new [run]/[runAll] waiting until [action] is finished.
  ///
  /// For operations that replace local data wholesale (restoring a backup),
  /// where no repository, pull or live change may be mid-way through its
  /// read-change-write. Work that already holds or waits for a lock is served
  /// first (it was ahead in line); work that asks after this call waits.
  ///
  /// Not allowed from inside a lock (it would wait for itself), and [action]
  /// must not take locks (it would wait for itself too). Gives up with
  /// [LocalWriteLockTimeout] when the locks do not drain within
  /// [acquireTimeout]; nothing has run then and the gate is lifted.
  ///
  /// This covers code that uses these locks. Storage that is written outside
  /// them (settings, the login record, audit log) is not stopped by it.
  Future<T> runExclusive<T>(Future<T> Function() action) async {
    final gate = _gate;
    if (gate != null && !gate.isExclusiveHeldHere) {
      // Hierarchy: the exclusive storage section first, then the locks.
      return gate.runExclusive(() => _runExclusiveLocked(action));
    }
    return _runExclusiveLocked(action);
  }

  Future<T> _runExclusiveLocked<T>(Future<T> Function() action) async {
    if (_heldHere.isNotEmpty) {
      throw StateError('runExclusive was called while holding a local data '
          'lock; it would wait for itself.');
    }
    // One exclusive section at a time, in the order asked.
    while (_exclusive != null) {
      await _exclusive!.future;
    }
    final gate = Completer<void>();
    _exclusive = gate;
    try {
      final limit = acquireTimeout;
      final started = DateTime.now();
      while (_tails.isNotEmpty) {
        final drain = Future.wait(List<Future<void>>.of(_tails.values));
        if (limit == null) {
          await drain;
        } else {
          final left = limit - DateTime.now().difference(started);
          if (left <= Duration.zero) {
            throw LocalWriteLockTimeout('exclusive', limit);
          }
          try {
            await drain.timeout(left);
          } on TimeoutException {
            throw LocalWriteLockTimeout('exclusive', limit);
          }
        }
      }
      return await action();
    } finally {
      _exclusive = null;
      gate.complete();
    }
  }

  Set<String> get _heldHere {
    var node = Zone.current[this] as _Ownership?;
    if (node == null) return const <String>{};
    final keys = <String>{};
    while (node != null) {
      if (node.active) keys.add(node.key);
      node = node.parent;
    }
    return keys;
  }

  Future<T> _hold<T>(
      List<String> keys, int index, Future<T> Function() action) async {
    if (index == keys.length) return action();

    final key = keys[index];
    final held = _heldHere;
    if (held.contains(key)) {
      return _hold<T>(keys, index + 1, action); // already ours
    }
    // Wait outside an exclusive section (see runExclusive). Checked right
    // before joining the queue, with nothing awaited in between, so no new
    // request can slip in after the section started draining. A chain that
    // ALREADY holds a lock (runAll taking its second lock, or nested work) is
    // let through: the section is waiting for that chain to finish, so making
    // it wait would deadlock both.
    while (held.isEmpty && _exclusive != null) {
      await _exclusive!.future;
    }
    for (final other in held) {
      if (other.compareTo(key) > 0) throw LockOrderViolation(key, other);
    }

    // Join the queue for this key. Whoever is last in the queue is the one we
    // wait for; we become the last.
    final release = Completer<void>();
    final previous = _tails[key];
    _tails[key] = release.future;

    if (previous != null) {
      final limit = acquireTimeout;
      try {
        if (limit == null) {
          await previous;
        } else {
          await previous.timeout(limit);
        }
      } on TimeoutException {
        // Give up, but keep the queue intact: our place is handed on as soon
        // as the one ahead of us finishes.
        unawaited(previous.whenComplete(() => _finish(key, release)));
        throw LocalWriteLockTimeout(key, limit!);
      }
    }

    final ownership = _Ownership(key, Zone.current[this] as _Ownership?);
    try {
      final zone = Zone.current.fork(zoneValues: {this: ownership});
      return await zone.run(() => _hold<T>(keys, index + 1, action));
    } finally {
      ownership.active = false; // from now on, nothing inherits this lock
      if (ownership.pins > 0) {
        // Work that pinned this lock is still running: keep it held until the
        // last pin is released.
        ownership.onDrained = () => _finish(key, release);
      } else {
        _finish(key, release);
      }
    }
  }

  void _finish(String key, Completer<void> release) {
    if (!release.isCompleted) release.complete();
    if (identical(_tails[key], release.future)) _tails.remove(key);
  }
}

/// Proof that the code running in a zone owns [key]. Switched off when the
/// acquisition ends, so a zone that outlives it proves nothing.
class _Ownership {
  _Ownership(this.key, this.parent);
  final String key;
  final _Ownership? parent;
  bool active = true;

  /// Pins keep the lock held after the owner's section ended.
  int pins = 0;
  void Function()? onDrained;

  void unpin() {
    pins--;
    if (pins == 0 && !active) {
      final f = onDrained;
      onDrained = null;
      f?.call();
    }
  }
}

/// Keeps dataset locks held until [release] (see [LocalWriteLocks.pin]).
class LockPin {
  LockPin._(this._nodes);
  final List<_Ownership> _nodes;
  bool _released = false;

  /// Idempotent.
  void release() {
    if (_released) return;
    _released = true;
    for (final n in _nodes) {
      n.unpin();
    }
  }
}
