import 'package:durable_ops/src/durable/durable_counters.dart';
import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/operation_registry.dart';
import 'package:durable_ops/src/durable/reversal_contract.dart';
import 'package:durable_ops/src/durable/sync_boundary.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

class AcceptResult {
  const AcceptResult({
    required this.entry,
    required this.registry,
    required this.duplicate,
    this.resolvedAmbiguousWrite = false,
  });

  /// The journal entry. Null only for a duplicate whose journal body no
  /// longer exists (the registry tombstone alone proves it ran or was
  /// accepted before).
  final JournalEntry? entry;
  final RegistryRecord registry;

  /// True when the same id and the same payload were seen before. The caller
  /// must NOT run the operation again; look at [entry]'s state instead.
  final bool duplicate;

  /// The intent write threw, the box was quarantined and reopened, and the
  /// intent was found on disk.
  final bool resolvedAmbiguousWrite;
}

class JournalScan {
  const JournalScan(this.entries, this.problems);

  /// Readable entries, ordered by sequence (then id).
  final List<JournalEntry> entries;

  /// Records that cannot be used. They stay on disk untouched.
  final List<RecordProblem> problems;
}

class RegistryRepairReport {
  const RegistryRepairReport(this.created, this.updated, this.conflicts,
      [this.details = const {}]);
  final List<String> created;
  final List<String> updated;

  /// Keys where journal and registry disagree in a way that is not a simple
  /// lag (different hash, unreadable registry, two claims, a registry record
  /// whose journal entry is missing, a claim nobody made). Left untouched,
  /// and the operations concerned are blocked.
  final List<String> conflicts;

  /// Why each conflict is one.
  final Map<String, String> details;
}

/// The durable operation journal and registry.
///
/// THE ACCEPTANCE RULE (one authority)
///  The JOURNAL is authoritative; the registry is a derived tombstone.
///   1. A journal entry exists: the operation was accepted. Same hash is a
///      duplicate (the registry record is rebuilt if it is missing). A
///      different hash, type or an unreadable entry is refused, and nothing is
///      overwritten. A registry record that disagrees with the entry on
///      identity blocks the operation (evidence is kept).
///   2. Only a registry record exists: the operation was accepted before and
///      its intent is lost. It is a duplicate with no entry and must never be
///      executed again; recovery reports it as unresolved.
///   3. Neither exists: accept. The intent is written and flushed first, the
///      registry second. A crash between them is rule 1 afterwards.
///  Before any operation of a tenant is accepted or moved, the tenant's
///  registry is reconciled with its journal automatically (once per journal
///  instance, and again after any failure): missing tombstones are created,
///  lagging states and reversal claims are caught up, disagreements are
///  recorded as conflicts that block exactly the operations they concern.
///
/// WHAT IT GUARANTEES
///  * An accepted operation's complete intent (type, tenant, frozen inputs,
///    effect manifest, cloud obligations, payload hash, sequence) is written
///    and flushed to the journal box BEFORE the caller is told "accepted".
///    The caller applies business effects only after that.
///  * The intent is immutable. Only the state, its version, the reason and
///    the reversal link change, and only along [operationTransitions].
///  * The same id with the same payload is a duplicate (never re-run); the
///    same id with a different payload is refused.
///  * Nothing here deletes or prunes a journal entry or registry record.
///    Unreadable records are reported and left on disk.
///
/// WHAT IT DOES NOT GUARANTEE
///  * It does not make a multi-box change atomic. Hive has no cross-box
///    transaction; atomicity of effects is approximated by stamps and
///    roll-forward recovery with application-supplied handlers.
///  * Evidence is for process termination only. No claim about power loss,
///    file-system corruption or hardware failure.
///
/// ORDER OF WRITES for accept: counter reservation, journal entry (flushed),
/// registry record. A crash after the journal write leaves an accepted entry
/// without a registry record: [accept] and [repairRegistry] repair that, and
/// the next recovery rolls the operation forward.
///
/// LOCKS: every public method runs as one storage operation (shared gate
/// section) and takes a per-key mutex inside it. Callers must not hold a
/// dataset lock across calls that could wait for network or a person.
class OperationJournal {
  OperationJournal(
    this._storage,
    this._counters, {
    DurableWriter? writer,
    DateTime Function()? clock,
    Map<String, ReversalPolicy> reversalPolicies = const {},
  })  : _writer = writer ?? DurableWriter(_storage),
        _clock = clock ?? DateTime.now,
        _policies = Map<String, ReversalPolicy>.unmodifiable(reversalPolicies);

  static const String journalBoxName = 'op_journal_v1';
  static const String registryBoxName = 'op_registry_v1';
  static const String sequenceCounterName = 'opSeq';

  final StorageCoordinator _storage;
  final DurableCounters _counters;
  final DurableWriter _writer;
  final DateTime Function() _clock;
  final Map<String, ReversalPolicy> _policies;

  /// Reconciliation results, blocked keys and the highest accepted sequence
  /// belong to the PHYSICAL storage, not to this instance: every
  /// OperationJournal over the same storage shares them, so one instance
  /// never acts on a result another instance has already invalidated.
  late final _JournalShared _shared = _storage.sharedState<_JournalShared>(
      'operation_journal', _JournalShared.new);

  /// Tenants whose registry has been reconciled (shared).
  Set<String> get _reconciled => _shared.reconciled;

  /// Keys blocked by a reconciliation conflict, with the reason (shared).
  Map<String, String> get _blocked => _shared.blocked;

  /// Highest sequence known to be accepted. A counter that hands out a number
  /// at or below it is refused.
  int get _maxSeq => _shared.maxSeq;
  set _maxSeq(int v) {
    if (v > _shared.maxSeq) _shared.maxSeq = v;
  }

  bool get _counterVerified => _shared.counterVerified;
  set _counterVerified(bool v) => _shared.counterVerified = v;

  /// The per-operation lock. It lives in the coordinator, so it is shared by
  /// every journal instance over this storage. Always taken inside
  /// runOperation. Several keys are taken in sorted order, so two callers can
  /// never wait for each other.
  Future<T> _lock<T>(Iterable<String> keys, Future<T> Function() action) {
    final sorted = keys.toSet().toList()..sort();
    Future<T> go(int i) => i == sorted.length
        ? action()
        : _storage.runKeyedWrite(
            journalBoxName, 'lock:op/${sorted[i]}', () => go(i + 1));
    return go(0);
  }

  /// Keys blocked by unresolved conflicts found by reconciliation.
  Map<String, String> get blockedKeys =>
      Map<String, String>.unmodifiable(_blocked);

  int _nowMs() => _clock().millisecondsSinceEpoch;

  // Handles are fetched for every operation: a quarantine or a restore makes
  // old handles stale on purpose.
  Future<ManagedBox<String>> _journalBox() =>
      _storage.openManaged<String>(journalBoxName);
  Future<ManagedBox<String>> _registryBox() =>
      _storage.openManaged<String>(registryBoxName);

  Future<void> _put(ManagedBox<String> box, String key, String value) async {
    final r = await _writer.put<String>(box, key, value);
    r.requireApplied(box.name, key);
  }

  // ------------------------------------------------------------------ reads

  /// The journal read for one operation, or null if there is no record.
  Future<JournalRead?> read(String tenantId, String opId) async {
    final box = await _journalBox();
    final key = operationKey(tenantId, opId);
    final raw = box.get(key);
    if (raw == null) return null;
    return JournalCodec.decode(key, raw);
  }

  Future<RegistryRead?> readRegistry(String tenantId, String opId) async {
    final box = await _registryBox();
    final key = operationKey(tenantId, opId);
    final raw = box.get(key);
    if (raw == null) return null;
    return RegistryCodec.decode(key, raw);
  }

  /// All readable entries of ONE tenant, in sequence order, plus the
  /// unreadable records under that tenant's keys. Other tenants' records are
  /// not even decoded.
  Future<JournalScan> scan(String tenantId) async {
    requireValidId('tenant id', tenantId);
    return _scan((k) => k.startsWith('$tenantId/'));
  }

  /// Every record of every tenant, including records whose key names no
  /// tenant at all.
  Future<JournalScan> scanEverything() => _scan((_) => true);

  Future<JournalScan> _scan(bool Function(String key) wanted) async {
    final box = await _journalBox();
    final entries = <JournalEntry>[];
    final problems = <RecordProblem>[];
    for (final k in box.keys) {
      if (k is! String) {
        problems
            .add(RecordProblem(ProblemKind.malformed, '$k', 'key is not text'));
        continue;
      }
      if (!wanted(k)) continue;
      final read = JournalCodec.decode(k, box.get(k));
      final entry = read.entry;
      if (entry != null) {
        entries.add(entry);
      } else {
        problems.add(read.problem!);
      }
    }
    entries.sort((a, b) {
      final c = a.intent.seq.compareTo(b.intent.seq);
      return c != 0 ? c : a.opId.compareTo(b.opId);
    });
    return JournalScan(entries, problems);
  }

  // ------------------------------------------------------- reconciliation

  /// Reconciles one tenant's registry with its journal, once per instance.
  /// Called at the start of every accept, transition and recovery, so no
  /// caller has to remember it. A failure makes the next call try again.
  Future<void> ensureConsistent(String tenantId) async {
    if (_reconciled.contains(tenantId)) return;
    await reconcile(tenantId);
  }

  /// Runs the repair now and rebuilds the set of blocked keys of the tenant
  /// from its result (a conflict that is gone unblocks, a new one blocks).
  Future<RegistryRepairReport> reconcile(String tenantId) async {
    final report = await repairRegistry(tenantId);
    _blocked.removeWhere((k, _) => k.startsWith('$tenantId/'));
    for (final key in report.conflicts) {
      _blocked[key] = report.details[key] ?? 'registry and journal disagree';
    }
    _reconciled.add(tenantId);
    return report;
  }

  /// Every tenant that has any journal or registry record, readable or not.
  Future<Set<String>> knownTenants() async {
    final tenants = <String>{};
    for (final box in [await _journalBox(), await _registryBox()]) {
      for (final k in box.keys) {
        final slash = '$k'.indexOf('/');
        if (slash > 0) tenants.add('$k'.substring(0, slash));
      }
    }
    return tenants;
  }

  void _requireNotBlocked(String key) {
    final why = _blocked[key];
    if (why != null) {
      throw JournalCorruption('$key is blocked until the conflict is '
          'resolved: $why');
    }
  }

  void _invalidate(String tenantId) => _reconciled.remove(tenantId);

  // ----------------------------------------------------------------- accept

  /// Accepts an operation by the acceptance rule in the class comment.
  Future<AcceptResult> accept(OperationRequest request) async {
    // Enforced synchronisation boundary (see sync_boundary.dart). With a
    // boundary installed on this storage, the dataset locks the operation
    // touches are PINNED, synchronously, before anything else happens, and
    // stay pinned until the durable acceptance has finished or failed, even
    // if the caller's own lock section ends first (an unawaited call). The
    // same check binds every journal instance over the storage.
    final pin = AcceptBoundary.of(_storage)
        ?.pin(request.tenantId, request.manifest, request.obligations);
    try {
      return await _accept0(request);
    } finally {
      pin?.release();
    }
  }

  /// True when an [AcceptBoundary] is installed on this journal's storage.
  bool get acceptBoundaryInstalled => AcceptBoundary.of(_storage) != null;

  /// The lock domain of the installed boundary, or null.
  Object? get acceptBoundaryDomain => AcceptBoundary.of(_storage)?.domain;

  Future<AcceptResult> _accept0(OperationRequest request) {
    final key = operationKey(request.tenantId, request.opId);
    return _storage.runOperation(() async {
      try {
        await ensureConsistent(request.tenantId);
        final reverses = request.reversesOpId;
        // A reversal also locks the original.
        return await _lock([
          key,
          if (reverses != null) operationKey(request.tenantId, reverses),
        ], () => _accept(request, key));
      } catch (e) {
        if (e is! DurableOperationError) _invalidate(request.tenantId);
        rethrow;
      }
    });
  }

  /// Marks an acceptance as in progress from BEFORE its sequence is reserved
  /// until it is persisted or has failed, so a reader can tell "no lower
  /// sequence is still on its way to the journal" (see
  /// [hasUnsettledAcceptance]).
  Future<AcceptResult> _accept(OperationRequest r, String key) async {
    final shared = _shared;
    final token = shared.nextAcceptanceToken++;
    (shared.acceptances[r.tenantId] ??= <int, int?>{})[token] = null;
    try {
      return await _acceptInner(r, key, token);
    } finally {
      final m = shared.acceptances[r.tenantId];
      m?.remove(token);
      if (m != null && m.isEmpty) shared.acceptances.remove(r.tenantId);
    }
  }

  /// True while an acceptance of [tenantId] might still make an operation with
  /// a sequence BELOW [belowSeq] visible: it has started and either has no
  /// sequence yet or holds a lower one. A reader that finds this false and
  /// THEN scans the journal sees every operation below [belowSeq] that will
  /// ever be accepted in this process (an abandoned reservation leaves only a
  /// permanent gap).
  bool hasUnsettledAcceptance(String tenantId, int belowSeq) {
    final m = _shared.acceptances[tenantId];
    if (m == null) return false;
    for (final s in m.values) {
      if (s == null || s < belowSeq) return true;
    }
    return false;
  }

  /// Keys of [tenantId] the journal refuses to act on (a registry/journal
  /// conflict found by reconciliation).
  List<String> blockedKeysOf(String tenantId) => [
        for (final k in _blocked.keys)
          if (k.startsWith('$tenantId/')) k
      ];

  /// Operations of the tenant that the registry knows but whose journal
  /// record is gone. Their obligations are unknown, so nothing may be
  /// ordered against them.
  Future<List<String>> operationsWithoutIntent(String tenantId) =>
      _storage.runOperation(() async {
        final j = await _journalBox();
        final r = await _registryBox();
        final prefix = '$tenantId/';
        return [
          for (final k in r.keys)
            if (k is String && k.startsWith(prefix) && j.get(k) == null) k
        ];
      });

  Future<AcceptResult> _acceptInner(
      OperationRequest r, String key, int token) async {
    _requireNotBlocked(key);
    final hash = r.payloadHash;
    final jbox = await _journalBox();
    final rbox = await _registryBox();
    final rawJ = jbox.get(key);
    final rawR = rbox.get(key);

    RegistryRecord? reg;
    if (rawR != null) {
      final rr = RegistryCodec.decode(key, rawR);
      reg = rr.record;
      if (reg == null) {
        throw JournalCorruption('registry record unusable: ${rr.problem}');
      }
    }

    if (rawJ != null) {
      final jr = JournalCodec.decode(key, rawJ);
      final e = jr.entry;
      if (e == null) {
        throw JournalCorruption('journal record unusable: ${jr.problem}');
      }
      if (e.intent.payloadHash != hash || e.intent.opType != r.opType) {
        throw ConflictingOperationId(
            'operation ${r.opId} was accepted before with different content');
      }
      if (reg != null && reg.payloadHash != e.intent.payloadHash) {
        _blocked[key] = 'registry and journal disagree on the identity';
        throw JournalCorruption('$key: ${_blocked[key]}');
      }
      reg ??= await _writeRegistry(_registryFromEntry(e));
      return AcceptResult(entry: e, registry: reg, duplicate: true);
    }

    if (reg != null) {
      if (reg.payloadHash != hash || reg.opType != r.opType) {
        throw ConflictingOperationId(
            'operation ${r.opId} was registered before with different content');
      }
      // Accepted before, intent lost: never execute it again.
      return AcceptResult(entry: null, registry: reg, duplicate: true);
    }

    final reverses = r.reversesOpId;
    RegistryRecord? original;
    if (reverses != null) original = await _checkReversalTarget(r, reverses);

    await _verifyCounter();
    final seq = await _counters.next(sequenceCounterName, allowFresh: true);
    final tracked = _shared.acceptances[r.tenantId];
    if (tracked != null && tracked.containsKey(token)) tracked[token] = seq;
    if (seq <= _maxSeq) {
      throw CounterUnverifiable(sequenceCounterName,
          'handed out $seq but sequence $_maxSeq was already accepted');
    }
    final now = _nowMs();
    final intent = buildIntent(r, seq: seq, createdAtMs: now);
    final entry = JournalEntry(
      intent: intent,
      state: OperationState.accepted,
      stateVersion: 1,
      updatedAtMs: now,
    );

    // 1. The intent. Flushed before anything else happens.
    final written =
        await _writer.put<String>(jbox, key, JournalCodec.encode(entry));
    written.requireApplied(jbox.name, key);
    _maxSeq = seq;

    // 2. The tombstone. (A failure here leaves an accepted entry; the rule
    //    above rebuilds the tombstone on the next touch.)
    final record = _registryFromEntry(entry);
    await _writeRegistry(record);

    // 3. For a reversal: claim the original so only one reversal exists. (A
    //    failure here is closed by the journal scan in _checkReversalTarget
    //    and by repairRegistry, which read the reversal entry itself.)
    if (original != null) {
      await _writeRegistry(original.copyWith(reversalClaimOpId: r.opId));
    }
    return AcceptResult(
      entry: entry,
      registry: record,
      duplicate: false,
      resolvedAmbiguousWrite: written.verifiedAfterQuarantine,
    );
  }

  /// Before the first sequence of this instance is handed out: the counter
  /// must be consistent with the accepted operations. Never resets a counter.
  ///  * counter missing and nothing was ever accepted (no journal entry, no
  ///    unreadable record, no registry record): a fresh start;
  ///  * counter missing but evidence exists: seeded from the highest accepted
  ///    sequence, but only if every journal record is readable, otherwise
  ///    blocked ([CounterUnverifiable]);
  ///  * counter below the highest accepted sequence: raised to it.
  ///  * a damaged counter record blocks ([CounterCorrupt]).
  Future<void> _verifyCounter() {
    if (_counterVerified) return Future<void>.value();
    return _storage.runKeyedWrite(
        journalBoxName, 'lock:verify-counter', _verifyCounterLocked);
  }

  Future<void> _verifyCounterLocked() async {
    if (_counterVerified) return;
    final stored = await _counters.reservedLimitOrNull(sequenceCounterName);
    final scan = await scanEverything();
    var maxSeq = 0;
    for (final e in scan.entries) {
      if (e.intent.seq > maxSeq) maxSeq = e.intent.seq;
    }
    final registryCount = (await _registryBox()).length;
    if (stored == null) {
      final fresh =
          scan.entries.isEmpty && scan.problems.isEmpty && registryCount == 0;
      if (!fresh) {
        if (scan.problems.isNotEmpty || scan.entries.isEmpty) {
          throw const CounterUnverifiable(
              sequenceCounterName,
              'the counter record is missing and the accepted sequences '
              'cannot all be read');
        }
        await _counters.raiseTo(sequenceCounterName, maxSeq);
      }
    } else if (stored < maxSeq) {
      await _counters.raiseTo(sequenceCounterName, maxSeq);
    }
    _maxSeq = maxSeq;
    _counterVerified = true;
  }

  /// The checks that must hold before a reversal is accepted. The journal
  /// (not the registry) is the authority, so a reversal claim whose registry
  /// write was lost still blocks a second reversal.
  Future<RegistryRecord> _checkReversalTarget(
      OperationRequest r, String originalId) async {
    final jr = await read(r.tenantId, originalId);
    final originalEntry = jr?.entry;
    if (originalEntry == null) {
      throw ReversalRefused('the operation to reverse ($originalId) is '
          'unknown in this tenant or its record is unreadable');
    }
    if (originalEntry.intent.reversesOpId != null) {
      throw const ReversalRefused('a reversal cannot be reversed');
    }
    final rr = await readRegistry(r.tenantId, originalId);
    final original = rr?.record ?? _registryFromEntry(originalEntry);
    final claim = original.reversalClaimOpId;
    if (claim != null && claim != r.opId) {
      throw ReversalRefused(
          '$originalId is already claimed by reversal $claim');
    }
    final tenantScan = await scan(r.tenantId);
    for (final e in tenantScan.entries) {
      if (e.intent.reversesOpId == originalId && e.opId != r.opId) {
        throw ReversalRefused('$originalId is already claimed by reversal '
            '${e.opId} (journal)');
      }
    }
    final policy = _policies[originalEntry.intent.opType];
    if (policy == null) {
      throw ReversalRefused('no entity-specific reversal evidence policy is '
          'registered for operation type ${originalEntry.intent.opType}');
    }
    final verdict = evaluateReversal(originalEntry,
        registry: null, isImageComplete: policy.isImageComplete);
    if (!verdict.eligible) {
      throw ReversalRefused('$originalId cannot be reversed exactly: '
          '${verdict.reasons.join('; ')}');
    }
    return original;
  }

  // ------------------------------------------------------------- transition

  /// Moves an operation along a legal transition.
  ///
  /// * Moving to the state it is already in is a no-op that returns the
  ///   entry (so repeated recovery is harmless).
  /// * [expectedFrom], when given, makes the move a compare-and-set.
  /// * [reason] is required for storage_blocked and needs_review.
  /// * [evidence] is required for applied (every effect of the manifest) and
  ///   closed (every effect AND every obligation handed over).
  /// * [reversalOpId] is required for reversed, and that reversal must have
  ///   closed and must reverse exactly this operation.
  Future<JournalEntry> transition(
    String tenantId,
    String opId,
    OperationState to, {
    OperationState? expectedFrom,
    String? reason,
    String? reversalOpId,
    TransitionEvidence? evidence,
  }) {
    requireValidId('tenant id', tenantId);
    requireValidId('operation id', opId);
    final key = operationKey(tenantId, opId);
    return _storage.runOperation(() async {
      try {
        await ensureConsistent(tenantId);
        return await _lock([key], () async {
          _requireNotBlocked(key);
          final jbox = await _journalBox();
          final raw = jbox.get(key);
          if (raw == null) throw OperationNotFound('no journal entry $key');
          final read = JournalCodec.decode(key, raw);
          final entry = read.entry;
          if (entry == null) {
            throw JournalCorruption('journal record unusable: ${read.problem}');
          }
          if (entry.state == to) return entry;
          if (expectedFrom != null && entry.state != expectedFrom) {
            throw StaleTransition('$key is ${entry.state.wire}, expected '
                '${expectedFrom.wire}');
          }
          if (!isLegalTransition(entry.state, to)) {
            throw InvalidTransition(
                '$key cannot go from ${entry.state.wire} to ${to.wire}');
          }
          if (to.isUnresolved && (reason == null || reason.trim().isEmpty)) {
            throw InvalidTransition('a reason is required for ${to.wire}');
          }
          _requireEvidence(entry, to, evidence);
          if (to == OperationState.reversed) {
            await _requireClosedReversal(tenantId, opId, reversalOpId);
          }
          final moved = entry.moved(
            to,
            nowMs: _nowMs(),
            reason: to.isUnresolved ? reason : null,
            reversedBy: to == OperationState.reversed ? reversalOpId : null,
          );
          await _put(jbox, key, JournalCodec.encode(moved));
          await _syncRegistry(moved);
          return moved;
        });
      } catch (e) {
        if (e is! DurableOperationError) _invalidate(tenantId);
        rethrow;
      }
    });
  }

  void _requireEvidence(
      JournalEntry entry, OperationState to, TransitionEvidence? evidence) {
    if (to != OperationState.applied && to != OperationState.closed) return;
    if (evidence == null) {
      throw InvalidTransition('${to.wire} needs evidence of the effects'
          '${to == OperationState.closed ? ' and of the handover' : ''}');
    }
    final effects = {for (final m in entry.intent.manifest) m.effectId};
    if (evidence.effectsPresent.length != effects.length ||
        !evidence.effectsPresent.containsAll(effects)) {
      throw InvalidTransition('the evidence does not name exactly the '
          'effects of ${entry.opId}');
    }
    if (to == OperationState.closed) {
      final obligations = {for (final o in entry.intent.obligations) o.key};
      if (evidence.obligationsHandedOver.length != obligations.length ||
          !evidence.obligationsHandedOver.containsAll(obligations)) {
        throw InvalidTransition('the evidence does not show every obligation '
            'of ${entry.opId} as handed over');
      }
    }
  }

  Future<void> _requireClosedReversal(
      String tenantId, String originalId, String? reversalOpId) async {
    if (reversalOpId == null) {
      throw const InvalidTransition('reversed needs the reversal operation id');
    }
    // The journal entry of the reversal is the authority.
    final jr = await read(tenantId, reversalOpId);
    final rev = jr?.entry;
    if (rev == null ||
        rev.intent.reversesOpId != originalId ||
        rev.state != OperationState.closed) {
      throw InvalidTransition('$reversalOpId is not a closed reversal of '
          '$originalId');
    }
  }

  // ---------------------------------------------------------------- registry

  RegistryRecord _registryFromEntry(JournalEntry e) => RegistryRecord(
        tenantId: e.tenantId,
        opId: e.opId,
        opType: e.intent.opType,
        payloadHash: e.intent.payloadHash,
        state: e.state,
        closedAtMs: e.state == OperationState.closed ? e.updatedAtMs : null,
        reversesOpId: e.intent.reversesOpId,
        reversedByOpId: e.reversedByOpId,
      );

  Future<RegistryRecord> _writeRegistry(RegistryRecord r) async {
    final rbox = await _registryBox();
    await _put(rbox, r.key, RegistryCodec.encode(r));
    return r;
  }

  Future<void> _syncRegistry(JournalEntry e) async {
    final rbox = await _registryBox();
    final key = operationKey(e.tenantId, e.opId);
    final raw = rbox.get(key);
    if (raw == null) {
      await _writeRegistry(_registryFromEntry(e));
      return;
    }
    final rr = RegistryCodec.decode(key, raw);
    final rec = rr.record;
    if (rec == null) {
      throw JournalCorruption('registry record unusable: ${rr.problem}');
    }
    if (rec.payloadHash != e.intent.payloadHash) {
      throw ConflictingOperationId('registry and journal disagree on $key');
    }
    await _writeRegistry(rec.copyWith(
      state: e.state,
      closedAtMs: e.state == OperationState.closed ? e.updatedAtMs : null,
      reversedByOpId: e.reversedByOpId,
    ));
  }

  /// Brings registry records in line with the journal for one tenant:
  /// creates missing tombstones, catches up lagging states and reversal
  /// claims. Deterministic (entries in sequence order) and idempotent.
  ///
  /// NEVER overwrites or discards a record that disagrees on identity, and
  /// never invents a journal entry. These are returned as conflicts and left
  /// on disk, and the operations concerned are blocked:
  ///  * registry record with a different hash, or unreadable;
  ///  * a non-final registry record with no journal entry (an intent that was
  ///    lost: it must never run, and recovery reports it);
  ///  * a reversal claim made by an operation that has no journal entry, or
  ///    two reversals claiming one operation.
  Future<RegistryRepairReport> repairRegistry(String tenantId) {
    return _storage.runOperation(() async {
      final created = <String>[];
      final updated = <String>[];
      final conflicts = <String>[];
      final details = <String, String>{};
      void conflict(String key, String why) {
        if (!conflicts.contains(key)) conflicts.add(key);
        details[key] = why;
      }

      final scanned = await scan(tenantId);
      final journalKeys = <String>{};
      for (final e in scanned.entries) {
        final key = operationKey(e.tenantId, e.opId);
        journalKeys.add(key);
        await _lock([key], () async {
          final rbox = await _registryBox();
          final raw = rbox.get(key);
          if (raw == null) {
            await _writeRegistry(_registryFromEntry(e));
            created.add(key);
            return;
          }
          final rr = RegistryCodec.decode(key, raw);
          final rec = rr.record;
          if (rec == null) {
            conflict(key, 'registry record unusable: ${rr.problem}');
          } else if (rec.payloadHash != e.intent.payloadHash ||
              rec.opType != e.intent.opType) {
            conflict(key, 'registry and journal disagree on the identity');
          } else if (rec.state != e.state ||
              rec.reversedByOpId != e.reversedByOpId) {
            await _syncRegistry(e);
            updated.add(key);
          }
        });
      }

      // Claims, from the journal side: every reversal claims its original.
      final claimants = <String, List<String>>{};
      for (final e in scanned.entries) {
        final reverses = e.intent.reversesOpId;
        if (reverses != null) {
          (claimants[reverses] ??= <String>[]).add(e.opId);
        }
      }
      for (final entry in claimants.entries) {
        final originalKey = operationKey(tenantId, entry.key);
        if (entry.value.length > 1) {
          conflict(originalKey,
              'reversed by more than one operation: ${entry.value.join(', ')}');
          continue;
        }
        await _lock([originalKey], () async {
          final rbox = await _registryBox();
          final raw = rbox.get(originalKey);
          final rec = raw == null
              ? null
              : RegistryCodec.decode(originalKey, raw).record;
          if (rec == null) {
            conflict(
                originalKey,
                'a reversal names an original that has no '
                'readable registry record');
          } else if (rec.reversalClaimOpId == null) {
            await _writeRegistry(
                rec.copyWith(reversalClaimOpId: entry.value.single));
            updated.add(originalKey);
          } else if (rec.reversalClaimOpId != entry.value.single) {
            conflict(
                originalKey,
                'claimed by ${rec.reversalClaimOpId} but '
                'reversed by ${entry.value.single}');
          }
        });
      }

      // Registry side: records without a journal entry, and claims nobody made.
      final rbox = await _registryBox();
      final prefix = '$tenantId/';
      for (final k in rbox.keys) {
        if (k is! String || !k.startsWith(prefix)) continue;
        final rec = RegistryCodec.decode(k, rbox.get(k)).record;
        if (rec == null) {
          conflict(k, 'registry record unusable');
          continue;
        }
        if (!journalKeys.contains(k) && !rec.state.isFinal) {
          conflict(
              k,
              'registered as ${rec.state.wire} but its journal entry '
              'is missing: the intent is lost and must not run');
        }
        final claim = rec.reversalClaimOpId;
        if (claim != null &&
            !journalKeys.contains(operationKey(tenantId, claim))) {
          conflict(k, 'claimed by $claim, which has no journal entry');
        }
      }
      return RegistryRepairReport(created, updated, conflicts, details);
    });
  }
}

/// In-memory journal state shared by all instances over one storage.
class _JournalShared {
  /// Acceptances that have started but not yet persisted (or failed), per
  /// tenant: token -> the sequence once it is known (null before). Shared by
  /// every journal over this storage.
  final Map<String, Map<int, int?>> acceptances = <String, Map<int, int?>>{};
  int nextAcceptanceToken = 1;

  final Set<String> reconciled = <String>{};
  final Map<String, String> blocked = <String, String>{};
  int maxSeq = 0;
  bool counterVerified = false;
}
