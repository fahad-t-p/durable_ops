// ==================================================
// FILE: lib/src/storage/storage_gate.dart
// ==================================================
import 'dart:async';

/// The gate could not be taken in time. Nothing ran and nothing was changed.
class StorageGateTimeout implements Exception {
  const StorageGateTimeout(this.waited);
  final Duration waited;

  @override
  String toString() => 'Could not get exclusive access to local storage '
      'within ${waited.inSeconds} seconds. Nothing was changed.';
}

/// One process-wide gate in front of all local storage.
///
/// TWO KINDS OF ACCESS
///  * SHARED: one logical piece of storage work. It may be a single call (a
///    write, an open) or a whole business operation made of many calls and
///    many locks. Any number run at the same time.
///  * EXCLUSIVE: waits until every shared section has finished, keeps new ones
///    waiting while it runs, then runs its action alone. Used for work that
///    needs a still database: closing every box, a backup snapshot.
///
/// THE LOCK HIERARCHY (outermost first). One order, for everything:
///   1. this gate: a shared section for the whole operation, or an exclusive
///      section for maintenance;
///   2. `LocalWriteLocks` (sorted datasets); taking any of them enters a
///      shared section of this gate first, so rule 1 holds automatically;
///   3. outbox mutexes (a later phase);
///   4. single storage calls ([ManagedBox] and friends), which nest inside the
///      section they were called from and never wait;
///   5. Hive's own per-box synchronisation.
/// Code holding a lower level never asks for a higher one. In particular
/// [runExclusive] is refused (StateError) while the caller is inside any
/// section, so nothing can wait for itself, and an operation that holds a
/// dataset lock is inside a section, so it can never be the one an exclusive
/// request waits behind while holding what that request needs.
///
/// OWNERSHIP IS AN ACTIVE TOKEN (the same idea as `LocalWriteLocks`)
///  * Work started inside a section inherits the token. A nested request
///    does not wait, but it IS counted: the section stays open until the
///    nested call and the section's own action have both finished, so a call
///    left unawaited by its parent can never run after an exclusive section
///    started.
///  * The token switches off when nothing in the section is running any more.
///    Work that was delayed or left unawaited and asks for the gate after that
///    gets no free pass: it queues like anybody else.
///
/// WHAT A TIMEOUT MEANS
///  The only timeout is for WAITING to become exclusive. It never cancels
///  anything already running. Running work keeps the section open until it
///  really finishes, even if its caller stopped waiting.
///
/// NO STARVATION
///  While an exclusive request waits, new top-level shared sections wait too
///  (writer preference), so the exclusive request only has to outlast the work
///  that was already running.
///
/// A work item that never finishes keeps its section open for ever. Sections
/// must only contain local storage work, never a wait for the network or the
/// user.
class StorageGate {
  StorageGate({this.acquireTimeout = const Duration(seconds: 30)});

  /// How long an exclusive request waits for running sections to finish. Null
  /// waits for ever.
  final Duration? acquireTimeout;

  int _inFlight = 0;
  Completer<void>? _idle;
  Completer<void>? _exclusive;

  /// Shared sections that are open right now (top-level ones; nested calls
  /// are counted inside their section).
  int get inFlightCount => _inFlight;

  /// True from the moment an exclusive request starts waiting until its
  /// section has ended.
  bool get isExclusivePending => _exclusive != null;

  /// True when the calling code is inside an ACTIVE section of this gate.
  bool get isHeldHere => _heldHere != null;

  /// True when the calling code is inside an ACTIVE exclusive section.
  bool get isExclusiveHeldHere => _heldHere?.exclusive ?? false;

  _Section? get _heldHere {
    final section = Zone.current[this];
    if (section is _Section && section.active) return section;
    return null;
  }

  /// Runs one piece of storage work as a shared section. A request made from
  /// inside an active section runs at once, as part of that section.
  Future<T> runShared<T>(Future<T> Function() action) async {
    final held = _heldHere;
    if (held != null) {
      held.enter(); // counted: the section stays open until this finishes
      try {
        return await action();
      } finally {
        held.leave();
      }
    }
    // Checked right before counting ourselves, with nothing awaited in
    // between, so nothing can slip in after an exclusive section started
    // draining.
    while (_exclusive != null) {
      await _exclusive!.future;
    }
    _inFlight++;
    final section = _Section(exclusive: false, onClosed: _sharedSectionClosed);
    try {
      final zone = Zone.current.fork(zoneValues: {this: section});
      return await zone.run(action);
    } finally {
      section.leave();
    }
  }

  void _sharedSectionClosed() {
    _inFlight--;
    if (_inFlight == 0) {
      final idle = _idle;
      _idle = null;
      if (idle != null && !idle.isCompleted) idle.complete();
    }
  }

  /// Waits for running sections to finish, keeps new ones waiting, then runs
  /// [action] alone. Throws [StorageGateTimeout] (and runs nothing) if the
  /// running sections do not finish within [timeout] (default
  /// [acquireTimeout]). The running work is NOT cancelled by that.
  ///
  /// The section is released only after [action] AND everything it left
  /// running has finished.
  Future<T> runExclusive<T>(
    Future<T> Function() action, {
    Duration? timeout,
  }) async {
    if (_heldHere != null) {
      throw StateError('runExclusive was called while inside a storage '
          'section; it would wait for itself.');
    }
    // One exclusive section at a time, in the order asked.
    while (_exclusive != null) {
      await _exclusive!.future;
    }
    final mine = Completer<void>();
    _exclusive = mine;
    final drained = Completer<void>();
    final section = _Section(
      exclusive: true,
      onClosed: () => drained.complete(),
    );
    try {
      await _waitUntilIdle(timeout ?? acquireTimeout);
      final zone = Zone.current.fork(zoneValues: {this: section});
      return await zone.run(action);
    } finally {
      section.leave();
      if (!drained.isCompleted) await drained.future;
      _exclusive = null;
      mine.complete();
    }
  }

  Future<void> _waitUntilIdle(Duration? limit) async {
    final started = DateTime.now();
    while (_inFlight > 0) {
      final idle = _idle ??= Completer<void>();
      if (limit == null) {
        await idle.future;
        continue;
      }
      final left = limit - DateTime.now().difference(started);
      if (left <= Duration.zero) throw StorageGateTimeout(limit);
      try {
        await idle.future.timeout(left);
      } on TimeoutException {
        throw StorageGateTimeout(limit);
      }
    }
  }
}

/// Proof that the code running in a zone is inside a gate section. It counts
/// what is still running in the section: the section's own action plus every
/// nested call. It is active while that count is above zero.
class _Section {
  _Section({required this.exclusive, required this.onClosed});

  final bool exclusive;
  final void Function() onClosed;
  int _open = 1; // the section's own action

  bool get active => _open > 0;

  void enter() => _open++;

  void leave() {
    _open--;
    if (_open == 0) onClosed();
  }
}
