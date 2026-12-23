import 'package:durable_ops/src/durable/frozen_value.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

/// What is known about one write after [DurableWriter.put] has finished.
enum WriteOutcome {
  /// The call returned (and the flush, if asked for, returned), or the value
  /// was found on disk after a failure and a reopen of the box.
  applied,

  /// Evidence shows the write did NOT happen: the call was refused before it
  /// reached the box, or the box was reopened and still holds what it held
  /// before.
  notApplied,

  /// Nobody can tell. The physical box stays quarantined.
  unknown,
}

class DurableWriteResult {
  const DurableWriteResult({
    required this.outcome,
    required this.evidence,
    this.error,
    this.verifiedAfterQuarantine = false,
  });

  final WriteOutcome outcome;

  /// A sentence for logs and the recovery report. Never parsed by code.
  final String evidence;

  /// The exception that started the classification, if there was one.
  final Object? error;

  /// True when the outcome comes from reopening the box and reading it.
  final bool verifiedAfterQuarantine;

  bool get isApplied => outcome == WriteOutcome.applied;

  /// Returns normally only when the write is known to have happened. A
  /// confirmed non-effect throws [WriteNotApplied]; an unknown outcome throws
  /// [UnknownWriteOutcome]. Neither is ever safe to treat as "retry blindly".
  void requireApplied(String boxName, Object key) {
    switch (outcome) {
      case WriteOutcome.applied:
        return;
      case WriteOutcome.notApplied:
        throw WriteNotApplied(boxName, key, evidence, error);
      case WriteOutcome.unknown:
        throw UnknownWriteOutcome(boxName, key, evidence, error);
    }
  }
}

/// A write is confirmed NOT to have happened. The caller may report failure
/// and, if the business rules allow, try again.
class WriteNotApplied implements Exception {
  const WriteNotApplied(this.boxName, this.key, this.evidence, [this.cause]);
  final String boxName;
  final Object key;
  final String evidence;
  final Object? cause;
  @override
  String toString() => 'WriteNotApplied($boxName/$key): $evidence';
}

/// Whether a write happened cannot be established. The physical box is
/// quarantined. Do not retry and do not compensate: let recovery decide from
/// durable evidence.
class UnknownWriteOutcome implements Exception {
  const UnknownWriteOutcome(this.boxName, this.key, this.evidence,
      [this.cause]);
  final String boxName;
  final Object key;
  final String evidence;
  final Object? cause;
  @override
  String toString() => 'UnknownWriteOutcome($boxName/$key): $evidence';
}

class _Persisted<E> {
  const _Persisted(this.present, this.value);
  final bool present;
  final E? value;
}

/// Writes one value and classifies what is known about it afterwards.
///
/// CLASSIFICATION
///  * A [StorageAccessException] (stale handle, maintenance, quarantine) is
///    thrown by the managed box BEFORE the call reaches Hive. That is a
///    confirmed non-effect.
///  * Any other exception from `put` or `flush` proves nothing: Hive can
///    throw after the data was committed (for example during the compaction
///    that follows a put). The physical box is quarantined, closed, opened
///    again and read. The value found there decides, but only if the evidence
///    can be attributed to THIS write:
///      - the value equals the one we wrote  -> applied
///      - it equals what was there before (or the key is absent, if it was
///        absent before)                      -> not applied
///      - anything else                      -> unknown
///    It is UNKNOWN as well when
///      - another writer wrote to the same key meanwhile (write stamps of
///        the coordinator differ from our own single write), or
///      - the old and the new value are equal, so a write that ran and one
///        that did not cannot be told apart (unless the caller says the
///        write is [idempotent]).
///  * A normal return is a confirmed success, with the limits of the guarantee
///    model: evidence is for process termination only. No claim is made about
///    power loss, file-system corruption or hardware failure.
///
/// OWNERSHIP OF A KEY (enforced, not assumed)
///  * Durable writers of the same box and key are serialised by the
///    coordinator (`runKeyedWrite`), whichever [DurableWriter] instance they
///    use. Each write runs inside a storage operation first, so the order is
///    gate, then the key mutex, then the box call.
///  * A plain `ManagedBox.put` on the same key cannot be made to wait (box
///    calls never wait), but it is DETECTED: it moves the key's write stamp,
///    and a failed durable write that sees a foreign stamp answers unknown
///    instead of crediting someone else's value to itself.
///  * Writers in another process are out of scope (one process per data
///    folder, as everywhere in this layer).
class DurableWriter {
  DurableWriter(this._storage,
      {this.settleTimeout = const Duration(seconds: 10)});

  final StorageCoordinator _storage;
  final Duration settleTimeout;

  /// Write verification compares the value read before and after a write. A
  /// mutable value (a list or map that Hive hands out and that code can
  /// change in place) could be changed behind the verification's back, so it
  /// is refused by this scalar API. Only
  /// immutable scalars (and null) are accepted.
  static Future<DurableWriteResult>? _refuseMutable(Object? value) {
    if (value == null || value is String || value is num || value is bool) {
      return null;
    }
    return Future<DurableWriteResult>.error(ArgumentError.value(
        value.runtimeType,
        'value',
        'durable writes accept only String, num and bool values; store a '
            'structured value with putFrozen (a FrozenValue is persisted as '
            'its canonical text)'));
  }

  Future<DurableWriteResult> put<E>(
    ManagedBox<E> box,
    dynamic key,
    E value, {
    bool flush = true,
    bool Function(E? a, E? b)? same,
    bool idempotent = false,
  }) {
    final refused = _refuseMutable(value);
    if (refused != null) return refused;
    final name = box.name;
    return _execute<E>(
      name: name,
      key: key,
      value: value,
      eq: same ?? (a, b) => a == b,
      idempotent: idempotent,
      flush: flush,
      readNow: () async => _Persisted<E>(
          box.containsKey(key), box.containsKey(key) ? box.get(key) : null),
      doPut: () => box.put(key, value),
      doFlush: box.flush,
      quarantine: (verify) => _storage.quarantineVerifyRelease<E>(
        name,
        (view) => verify(() async => _Persisted<E>(view.containsKey(key),
            view.containsKey(key) ? view.get(key) : null)),
        settleTimeout: settleTimeout,
      ),
    );
  }

  /// Writes a [FrozenValue] to a box of text. What is stored is the value's
  /// canonical text, so (1) nothing mutable is ever stored or handed back, and
  /// (2) the verification compares the exact persisted characters, which are
  /// the ones [FrozenValue.hash] is the hash of.
  ///
  /// Same guarantees and outcomes as [put]. Read it back with
  /// [FrozenRead.of] (box.get(key)).
  Future<DurableWriteResult> putFrozen(
    ManagedBox<String> box,
    dynamic key,
    FrozenValue value, {
    bool flush = true,
    bool idempotent = false,
  }) =>
      put<String>(box, key, value.canonical,
          flush: flush, idempotent: idempotent);

  /// [putFrozen] for a lazy box.
  Future<DurableWriteResult> putFrozenLazy(
    ManagedLazyBox<String> box,
    dynamic key,
    FrozenValue value, {
    bool flush = true,
    bool idempotent = false,
  }) =>
      putLazy<String>(box, key, value.canonical,
          flush: flush, idempotent: idempotent);

  /// [put] for a lazy box. The same rules and the same verification, with the
  /// reads done asynchronously.
  Future<DurableWriteResult> putLazy<E>(
    ManagedLazyBox<E> box,
    dynamic key,
    E value, {
    bool flush = true,
    bool Function(E? a, E? b)? same,
    bool idempotent = false,
  }) {
    final refused = _refuseMutable(value);
    if (refused != null) return refused;
    final name = box.name;
    return _execute<E>(
      name: name,
      key: key,
      value: value,
      eq: same ?? (a, b) => a == b,
      idempotent: idempotent,
      flush: flush,
      readNow: () async {
        final present = box.containsKey(key);
        return _Persisted<E>(present, present ? await box.get(key) : null);
      },
      doPut: () => box.put(key, value),
      doFlush: box.flush,
      quarantine: (verify) => _storage.quarantineVerifyReleaseLazy<E>(
        name,
        (view) => verify(() async {
          final present = view.containsKey(key);
          return _Persisted<E>(present, present ? await view.get(key) : null);
        }),
        settleTimeout: settleTimeout,
      ),
    );
  }

  /// Writes an OWNED value: a value that was prepared by the controlled
  /// storage boundary (see [OwnedWriteIssuer]) and is bound to this very
  /// coordinator, box and key, to a tenant and dataset, to the synchronisation
  /// ownership it was issued under, and to the persisted representation it
  /// expects to produce.
  ///
  /// This is ADDITIVE. The scalar-only safeguard of [put] is unchanged: a
  /// mutable list still cannot be passed to [put]. The capability is the only
  /// way to hand a structured value to a durable write, and it cannot be
  /// built outside this library (see [OwnedWrite]).
  ///
  /// VERIFICATION is of the COMPLETE physical value, not of one record: after
  /// an unknown outcome the box is reopened and the whole value found under
  /// the key is fingerprinted (every record, its evidence and the order) and
  /// compared with the value that was expected and with the value that was
  /// there before. Same outcomes as [put]: applied, notApplied (also when the
  /// capability is refused before the write), unknown (the box stays
  /// quarantined). A matching in-memory object is never evidence of
  /// persistence.
  ///
  /// Refusals that throw [OwnedWriteRefused] (nothing was written): the
  /// capability belongs to another coordinator, or to another box or key, or
  /// is not a capability of this storage at all. Refusals that return
  /// notApplied: the capability was already used, its synchronisation
  /// ownership has ended, the stored value changed since it was issued, or
  /// the owned value no longer matches the fingerprint it was issued with.
  Future<DurableWriteResult> putOwned<E>(
    ManagedBox<E> box,
    OwnedWrite<E> owned, {
    bool flush = true,
    bool idempotent = false,
  }) {
    final bound = owned._checkBinding(_storage, box.name);
    if (bound != null) return Future<DurableWriteResult>.error(bound);
    final used = owned._markUsed();
    if (used != null) return Future<DurableWriteResult>.value(used);
    final name = box.name;
    final key = owned.key;
    return _execute<E>(
      name: name,
      key: key,
      value: owned._value,
      eq: owned._same,
      idempotent: idempotent,
      flush: flush,
      readNow: () async => _Persisted<E>(
          box.containsKey(key), box.containsKey(key) ? box.get(key) : null),
      precondition: (before) =>
          owned._refusal(before.present ? before.value : null),
      doPut: () => box.put(key, owned._value),
      doFlush: box.flush,
      quarantine: (verify) => _storage.quarantineVerifyRelease<E>(
        name,
        (view) => verify(() async => _Persisted<E>(view.containsKey(key),
            view.containsKey(key) ? view.get(key) : null)),
        settleTimeout: settleTimeout,
      ),
    );
  }

  /// [putOwned] for a lazy box (one record per key).
  Future<DurableWriteResult> putOwnedLazy<E>(
    ManagedLazyBox<E> box,
    OwnedWrite<E> owned, {
    bool flush = true,
    bool idempotent = false,
  }) {
    final bound = owned._checkBinding(_storage, box.name);
    if (bound != null) return Future<DurableWriteResult>.error(bound);
    final used = owned._markUsed();
    if (used != null) return Future<DurableWriteResult>.value(used);
    final name = box.name;
    final key = owned.key;
    return _execute<E>(
      name: name,
      key: key,
      value: owned._value,
      eq: owned._same,
      idempotent: idempotent,
      flush: flush,
      readNow: () async {
        final present = box.containsKey(key);
        return _Persisted<E>(present, present ? await box.get(key) : null);
      },
      precondition: (before) =>
          owned._refusal(before.present ? before.value : null),
      doPut: () => box.put(key, owned._value),
      doFlush: box.flush,
      quarantine: (verify) => _storage.quarantineVerifyReleaseLazy<E>(
        name,
        (view) => verify(() async {
          final present = view.containsKey(key);
          return _Persisted<E>(present, present ? await view.get(key) : null);
        }),
        settleTimeout: settleTimeout,
      ),
    );
  }

  Future<DurableWriteResult> _execute<E>({
    required String name,
    required dynamic key,
    required E value,
    required bool Function(E? a, E? b) eq,
    required bool idempotent,
    required bool flush,
    required Future<_Persisted<E>> Function() readNow,
    String? Function(_Persisted<E> before)? precondition,
    required Future<void> Function() doPut,
    required Future<void> Function() doFlush,
    required Future<QuarantineOutcome> Function(
            Future<bool> Function(Future<_Persisted<E>> Function() read) verify)
        quarantine,
  }) {
    // Gate first, key mutex second (the hierarchy), then the box calls.
    return _storage.runOperation(() =>
        _storage.runKeyedWrite(name, key, () async {
          final stampBefore = _storage.writeStamp(name, key);

          _Persisted<E> before;
          try {
            before = await readNow();
          } on StorageAccessException catch (e) {
            return DurableWriteResult(
              outcome: WriteOutcome.notApplied,
              evidence: 'refused before the write started: ${e.runtimeType}',
              error: e,
            );
          }

          // A capability-checked write may still be refused here, after the key
          // mutex was obtained and the value was read, and before the box is
          // touched. That is a confirmed non-effect.
          final refusal = precondition?.call(before);
          if (refusal != null) {
            return DurableWriteResult(
              outcome: WriteOutcome.notApplied,
              evidence: 'refused before the write started: $refusal',
            );
          }

          Object? failure;
          try {
            await doPut();
          } on StorageAccessException catch (e) {
            return DurableWriteResult(
              outcome: WriteOutcome.notApplied,
              evidence: 'refused before reaching the box: ${e.runtimeType}',
              error: e,
            );
          } catch (e) {
            failure = e;
          }

          if (failure == null && flush) {
            try {
              await doFlush();
            } catch (e) {
              // Even a refusal here is not "unapplied": the put already
              // returned.
              failure = e;
            }
          }

          if (failure == null) {
            return const DurableWriteResult(
              outcome: WriteOutcome.applied,
              evidence: 'the box confirmed the write',
            );
          }

          // Unknown outcome: quarantine the physical box and read it back.
          WriteOutcome? verdict;
          var detail = 'not examined';
          final q = await quarantine((read) async {
            final persisted = await read();
            // Our own write moved the key's stamp exactly once. Anything else
            // is somebody else's write.
            if (_storage.writeStamp(name, key) != stampBefore + 1) {
              verdict = WriteOutcome.unknown;
              detail = 'another writer wrote to this key meanwhile, so the '
                  'stored value cannot be credited to this write';
            } else if (persisted.present && eq(persisted.value, value)) {
              if (before.present && eq(before.value, value) && !idempotent) {
                verdict = WriteOutcome.unknown;
                detail = 'the old and the new value are equal: a write that '
                    'ran and one that did not cannot be told apart';
              } else {
                verdict = WriteOutcome.applied;
                detail = 'the new value was found after reopening the box';
              }
            } else if (!persisted.present && !before.present) {
              verdict = WriteOutcome.notApplied;
              detail = 'the key is absent after reopening and was absent '
                  'before';
            } else if (persisted.present &&
                before.present &&
                eq(persisted.value, before.value)) {
              verdict = WriteOutcome.notApplied;
              detail = 'the previous value was found after reopening the box';
            } else {
              verdict = WriteOutcome.unknown;
              detail = 'the stored value is neither the old nor the new value';
            }
            // Only a decided outcome releases the box.
            return verdict != WriteOutcome.unknown;
          });

          if (q.error != null) {
            return DurableWriteResult(
              outcome: WriteOutcome.unknown,
              evidence: 'could not verify after ${failure.runtimeType}: '
                  '${q.error.runtimeType}; the box stays quarantined',
              error: failure,
            );
          }
          final decided = verdict;
          if (decided == null || decided == WriteOutcome.unknown) {
            return DurableWriteResult(
              outcome: WriteOutcome.unknown,
              evidence: '$detail; the box stays quarantined',
              error: failure,
              verifiedAfterQuarantine: true,
            );
          }
          return DurableWriteResult(
            outcome: decided,
            evidence: 'after ${failure.runtimeType}: $detail',
            error: failure,
            verifiedAfterQuarantine: true,
          );
        }));
  }
}

/// A capability was presented to a writer it does not belong to, or is not a
/// capability of this storage. Nothing was written.
class OwnedWriteRefused implements Exception {
  const OwnedWriteRefused(this.message);
  final String message;
  @override
  String toString() => 'OwnedWriteRefused: $message';
}

/// Fingerprint of an absent value (no key). Fingerprints are opaque text; only
/// equality matters.
const String absentFingerprint = 'absent';

/// A capability to write ONE structured value durably.
///
/// UNFORGEABLE, within what Dart can enforce:
///  * the class is `final` and its only constructor is library-private, so no
///    other library can construct, extend or implement it;
///  * instances are made only by [OwnedWriteIssuer.issue], and an issuer for a
///    storage can be CLAIMED ONCE ([OwnedWriteIssuer.claim]); a second claim
///    throws, so a second party cannot mint capabilities for that storage;
///  * [DurableWriter.putOwned] accepts only a capability whose issuer is the
///    one claimed for ITS storage;
///  * an architecture test allows only the controlled storage boundary to
///    mention the issuer.
/// Dart has no friend visibility and reflection is not blocked: this is a
/// defence against accidental and ordinary misuse, not against code that sets
/// out to subvert the process.
///
/// The owned value is private to this library: holders of the capability
/// cannot read it, so cannot mutate the objects inside it.
final class OwnedWrite<E> {
  OwnedWrite._({
    required OwnedWriteIssuer issuer,
    required this.boxName,
    required this.key,
    required this.tenantId,
    required this.dataset,
    required E value,
    required String expectedFingerprint,
    required String baseFingerprint,
    required String? Function(E? persisted) fingerprintOf,
    required bool Function() stillOwned,
  })  : _issuer = issuer,
        _value = value,
        _expected = expectedFingerprint,
        _base = baseFingerprint,
        _fp = fingerprintOf,
        _stillOwned = stillOwned;

  final OwnedWriteIssuer _issuer;

  /// The physical box and key this capability writes, and the tenant and
  /// dataset it belongs to.
  final String boxName;
  final Object key;
  final String tenantId;
  final String dataset;

  final E _value;
  final String _expected;
  final String _base;
  final String? Function(E? persisted) _fp;
  final bool Function() _stillOwned;
  bool _used = false;

  /// What the persisted value must look like if the write took effect.
  String get expectedFingerprint => _expected;

  /// What the persisted value looked like when the capability was issued.
  String get baseFingerprint => _base;

  bool get isUsed => _used;

  OwnedWriteRefused? _checkBinding(StorageCoordinator storage, String box) {
    if (!identical(OwnedWriteIssuer._claimedFor(storage), _issuer)) {
      return const OwnedWriteRefused(
          'the capability was not issued for this storage');
    }
    if (box.toLowerCase() != boxName.toLowerCase()) {
      return OwnedWriteRefused('the capability is for box "$boxName", not '
          '"$box"');
    }
    return null;
  }

  DurableWriteResult? _markUsed() {
    if (_used) {
      return const DurableWriteResult(
        outcome: WriteOutcome.notApplied,
        evidence: 'refused before the write started: the capability was '
            'already used',
      );
    }
    _used = true;
    return null;
  }

  /// Why the write must not go ahead, given what is stored right now.
  String? _refusal(E? storedNow) {
    if (!_stillOwned()) {
      return 'the synchronisation ownership the capability was issued under '
          'has ended';
    }
    final value = _fp(_value);
    if (value == null || value != _expected) {
      return 'the owned value no longer matches the fingerprint it was '
          'issued with';
    }
    final now = storedNow == null ? absentFingerprint : _fp(storedNow);
    if (now == null || now != _base) {
      return 'the stored value changed since the capability was issued';
    }
    return null;
  }

  bool _same(E? a, E? b) {
    final fa = _fp(a);
    final fb = _fp(b);
    return fa != null && fb != null && fa == fb;
  }
}

/// Issues [OwnedWrite] capabilities for ONE storage. Claimed once.
final class OwnedWriteIssuer {
  OwnedWriteIssuer._();

  /// Claims the issuer of [storage]. Throws [StateError] if it was claimed
  /// already (by anybody), so there is never a second minting party.
  static OwnedWriteIssuer claim(StorageCoordinator storage) {
    final holder = storage.sharedState<_IssuerHolder>(
        'owned_write_issuer', _IssuerHolder.new);
    if (holder.issuer != null) {
      throw StateError('the owned-write issuer of this storage was already '
          'claimed');
    }
    return holder.issuer = OwnedWriteIssuer._();
  }

  static OwnedWriteIssuer? _claimedFor(StorageCoordinator storage) => storage
      .sharedState<_IssuerHolder>('owned_write_issuer', _IssuerHolder.new)
      .issuer;

  /// Issues a capability. [value] must be exclusively owned by the caller: it
  /// is held privately by the capability from now on. [expectedFingerprint]
  /// is the fingerprint the persisted value must have if the write took
  /// effect; [baseFingerprint] is what is stored now (absentFingerprint when
  /// the key is absent). [stillOwned] must say whether the synchronisation
  /// ownership the caller holds right now is still held.
  OwnedWrite<E> issue<E>({
    required String boxName,
    required Object key,
    required String tenantId,
    required String dataset,
    required E value,
    required String expectedFingerprint,
    required String baseFingerprint,
    required String? Function(E? persisted) fingerprintOf,
    required bool Function() stillOwned,
  }) =>
      OwnedWrite<E>._(
        issuer: this,
        boxName: boxName,
        key: key,
        tenantId: tenantId,
        dataset: dataset,
        value: value,
        expectedFingerprint: expectedFingerprint,
        baseFingerprint: baseFingerprint,
        fingerprintOf: fingerprintOf,
        stillOwned: stillOwned,
      );
}

class _IssuerHolder {
  OwnedWriteIssuer? issuer;
}
