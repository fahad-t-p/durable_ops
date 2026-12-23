import 'dart:async';

/// Runs actions for the SAME key one after another, in the order asked.
/// Different keys never wait for each other. Not re-entrant: never call
/// [run] for a key from inside an action running for that same key.
///
/// Lock hierarchy: this sits BELOW the storage gate and the dataset locks,
/// at the level of the future outbox mutexes. Only take it inside
/// `StorageCoordinator.runOperation`, and never wait for the network or for
/// a person while holding it.
class KeyedMutex {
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

  /// Number of keys with running or waiting actions (for tests).
  int get busyKeys => _tails.length;
}
