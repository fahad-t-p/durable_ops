import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/durable/keyed_mutex.dart';
import 'package:durable_ops/src/durable/operation_journal.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

/// What durable evidence says about ONE effect of an operation.
enum EffectStatus {
  /// The effect is there, proven by the operation's own identity (its stamp
  /// or the id of the record it created), never by comparing quantities.
  present,

  /// The effect is not there and nothing later has touched the record.
  missing,

  /// The effect is not there, and a LATER operation has changed the record
  /// (newest-stamp mismatch). Rolling forward could destroy that change.
  missingSuperseded,

  /// The evidence is insufficient or unreadable.
  unknown,
}

class EffectProbe {
  const EffectProbe(this.effectId, this.status, [this.detail]);
  final String effectId;
  final EffectStatus status;

  /// For [EffectStatus.present] this is REQUIRED: the durable evidence the
  /// handler found (the stamp or record identity). A handler cannot claim an
  /// effect is present without naming it; the engine treats a bare "present"
  /// as a broken contract.
  final String? detail;
}

/// Whether an obligation has been durably handed to the downstream mechanism.
enum HandoverStatus {
  /// The downstream mechanism durably holds the obligation, e.g. an
  /// outbox entry with the operation's identity. Only this lets the
  /// operation close.
  handedOver,

  /// Not (or not yet) handed over. Safe to ask for it again.
  pending,

  /// The evidence cannot tell.
  unknown,
}

class HandoverProbe {
  const HandoverProbe(this.obligationKey, this.status, [this.evidence]);
  final String obligationKey;
  final HandoverStatus status;

  /// Required for [HandoverStatus.handedOver].
  final String? evidence;
}

/// Application-supplied, per-operation-type part of recovery. Implementations
/// must enforce the durable evidence and shared locking contracts.
abstract class OperationHandler {
  String get opType;

  /// Schema versions of the payload and manifest this handler understands.
  Set<int> get supportedSchemaVersions;

  /// One probe per manifest effect, from durable evidence about the
  /// operation's identity. Must not compare quantities, balances or any
  /// other business value to guess whether the effect happened.
  Future<List<EffectProbe>> probe(OperationIntent intent);

  /// Applies ONE missing effect from the frozen inputs, with its stamp in the
  /// same stored value, through the managed storage and [DurableWriter].
  /// Takes its own dataset locks (LocalWriteLocks.shared). Must be safe to
  /// call again for an effect that is already present.
  Future<void> applyEffect(OperationIntent intent, String effectId);

  /// Flushes every box that received an effect. Called once all effects are
  /// present, before the journal "applied" marker.
  Future<void> sealEffects(OperationIntent intent);

  /// HANDOVER CONTRACT. The journal stays the authority for the operation's
  /// cloud obligations until each one is durably held downstream. This asks
  /// the downstream mechanism for the durable state of each obligation of the
  /// intent: exactly one probe per obligation key. Not called for an
  /// operation without obligations.
  Future<List<HandoverProbe>> verifyHandover(OperationIntent intent);

  /// Hands the obligations to the downstream mechanism (such as an application outbox).
  /// MUST be idempotent per obligation key: calling it again after a partial
  /// or interrupted handover must not duplicate anything downstream. Its
  /// return proves nothing: the engine closes the operation only after
  /// [verifyHandover] reports every obligation handed over.
  Future<void> materialise(OperationIntent intent);
}

enum RecoveryDecision {
  /// closed or reversed: not probed, not touched.
  skippedFinal,

  /// Every effect is present and the operation is now closed.
  completed,

  /// Storage refused or an attempt was confirmed not applied. State
  /// unchanged; a later run tries again.
  deferred,

  /// Moved to needs_review (evidence insufficient, superseded, or an
  /// unexpected failure). Never leaves that state automatically.
  needsReview,

  /// Moved to storage_blocked after an unknown write outcome.
  storageBlocked,

  /// No handler, or a schema version this build does not know. Untouched.
  unsupported,

  /// Already needs_review or storage_blocked. Untouched.
  unresolvedUnchanged,

  /// A journal record that cannot be read. Left on disk, reported.
  corrupt,

  /// The probe itself failed. State unchanged.
  probeFailed,

  /// Every effect is present and the operation is `applied`, but its
  /// obligations are not yet durably handed over (or the handover could not be
  /// verified). It stays applied, NOT closed; the journal keeps the
  /// obligations and a later run retries the handover.
  handoverPending,

  /// Registry and journal disagree (or a record is lost) in a way recovery
  /// must not repair by guessing. The operation is not touched.
  blockedConflict,

  /// A prerequisite is unresolved (a reversal whose original is not closed).
  /// The operation is not touched.
  blockedByPrerequisite,
}

class RecoveryItem {
  const RecoveryItem({
    required this.decision,
    required this.detail,
    this.tenantId,
    this.opId,
    this.key,
    this.from,
    this.to,
    this.appliedEffects = const [],
  });

  final RecoveryDecision decision;
  final String detail;
  final String? tenantId;
  final String? opId;
  final String? key;
  final OperationState? from;
  final OperationState? to;

  /// Effects this run applied (roll-forward).
  final List<String> appliedEffects;
}

class RecoveryReport {
  const RecoveryReport(this.items);
  final List<RecoveryItem> items;

  int count(RecoveryDecision d) => items.where((i) => i.decision == d).length;

  /// True while anything still needs attention. Used as a gate by later
  /// phases: unresolved operations isolate their records.
  bool get hasUnresolved => items.any((i) =>
      i.decision != RecoveryDecision.skippedFinal &&
      i.decision != RecoveryDecision.completed);
}

/// Evidence-driven roll-forward recovery engine.
/// Applications invoke recovery at startup and supply operation handlers.
///
/// RULES
///  * Closed and reversed operations are not touched and not probed.
///  * needs_review and storage_blocked stay as they are (storage_blocked is
///    released only when the caller says storage was verified).
///  * Every other entry is probed effect by effect from durable evidence.
///    Any unknown effect, or a missing effect that a later operation
///    superseded, sends the operation to needs_review: never a guess.
///  * Missing effects with no conflict are applied from the frozen inputs
///    (roll forward), then probed again. Only if every effect is then
///    present are the boxes flushed, the applied marker written, the
///    obligations materialised and the operation closed.
///  * An unknown write outcome moves the operation to storage_blocked. A
///    storage refusal or a confirmed non-effect changes nothing and is
///    retried by the next run.
///  * Running recovery twice gives the same state: a closed operation is
///    skipped and an interrupted one resumes at its probes.
///  * Tenants are isolated: [recoverTenant] reads only that tenant's keys.
///  * Recovery calls over the same storage are serialised. Applications
///    must exclude concurrent application mutations to the affected records.
///
/// No claim is made about power loss. See DurableWriter and the guarantee
/// model.
class RecoveryEngine {
  RecoveryEngine(
    this._storage,
    this._journal,
    Iterable<OperationHandler> handlers,
  ) : _handlers = {for (final h in handlers) h.opType: h};

  final StorageCoordinator _storage;
  final OperationJournal _journal;
  final Map<String, OperationHandler> _handlers;
  late final KeyedMutex _runs = _storage.sharedState<KeyedMutex>(
      'durable_ops.recovery_runs', KeyedMutex.new);

  /// Recovers one tenant's non-final operations in sequence order. The
  /// registry is reconciled with the journal first, automatically.
  Future<RecoveryReport> recoverTenant(String tenantId,
      {bool storageVerified = false}) {
    requireValidId('tenant id', tenantId);
    return _runs.run('recovery', () async {
      final items = <RecoveryItem>[];
      final scan = await _reconcileAndScan(tenantId, items);
      await _recover(scan, storageVerified, items);
      return RecoveryReport(List<RecoveryItem>.unmodifiable(items));
    });
  }

  /// Recovers every tenant's operations (still one at a time, in sequence
  /// order) and reports unreadable records, including ones that name no
  /// tenant.
  Future<RecoveryReport> recoverAll({bool storageVerified = false}) {
    return _runs.run('recovery', () async {
      final items = <RecoveryItem>[];
      for (final tenant in (await _journal.knownTenants()).toList()..sort()) {
        await _reconcileAndScan(tenant, items);
      }
      final scan = await _journal.scanEverything();
      await _recover(scan, storageVerified, items);
      return RecoveryReport(List<RecoveryItem>.unmodifiable(items));
    });
  }

  Future<JournalScan> _reconcileAndScan(
      String tenantId, List<RecoveryItem> items) async {
    final report = await _journal.reconcile(tenantId);
    for (final key in report.conflicts) {
      items.add(RecoveryItem(
        decision: RecoveryDecision.blockedConflict,
        detail: report.details[key] ?? 'registry and journal disagree',
        tenantId: tenantId,
        key: key,
      ));
    }
    final scan = await _journal.scan(tenantId);
    // An unreadable or tampered journal record is reported once, as corrupt.
    final corruptKeys = {for (final p in scan.problems) p.key};
    items.removeWhere((i) =>
        i.decision == RecoveryDecision.blockedConflict &&
        i.key != null &&
        corruptKeys.contains(i.key));
    return scan;
  }

  Future<void> _recover(
      JournalScan scan, bool verified, List<RecoveryItem> items) async {
    for (final p in scan.problems) {
      final slash = p.key.indexOf('/');
      items.add(RecoveryItem(
        decision: RecoveryDecision.corrupt,
        detail: '${p.kind.name}: ${p.detail}',
        tenantId: slash > 0 ? p.key.substring(0, slash) : null,
        key: p.key,
      ));
    }
    final blocked = _journal.blockedKeys;
    for (final e in scan.entries) {
      final key = operationKey(e.tenantId, e.opId);
      if (blocked.containsKey(key)) {
        // Already reported as a conflict (once) by the reconciliation.
        if (!items.any((i) =>
            i.key == key && i.decision == RecoveryDecision.blockedConflict)) {
          items.add(RecoveryItem(
            decision: RecoveryDecision.blockedConflict,
            detail: blocked[key]!,
            tenantId: e.tenantId,
            opId: e.opId,
            key: key,
          ));
        }
        continue;
      }
      items.add(await _recoverOne(e.tenantId, e.opId, verified));
    }
  }

  Future<RecoveryItem> _recoverOne(
          String tenantId, String opId, bool verified) =>
      _storage.runOperation(() async {
        try {
          return await _recoverLocked(tenantId, opId, verified);
        } on StorageAccessException catch (e) {
          return RecoveryItem(
            decision: RecoveryDecision.deferred,
            detail: 'storage refused: ${e.runtimeType}',
            tenantId: tenantId,
            opId: opId,
          );
        } on JournalCorruption catch (e) {
          return RecoveryItem(
            decision: RecoveryDecision.corrupt,
            detail: e.message,
            tenantId: tenantId,
            opId: opId,
          );
        } on DurableOperationError catch (e) {
          // Another caller moved the operation first, or similar.
          return RecoveryItem(
            decision: RecoveryDecision.deferred,
            detail: e.toString(),
            tenantId: tenantId,
            opId: opId,
          );
        }
      });

  Future<RecoveryItem> _recoverLocked(
      String tenantId, String opId, bool verified) async {
    RecoveryItem item(
      RecoveryDecision decision,
      String detail,
      OperationState from, {
      OperationState? to,
      List<String> applied = const [],
    }) =>
        RecoveryItem(
          decision: decision,
          detail: detail,
          tenantId: tenantId,
          opId: opId,
          from: from,
          to: to ?? from,
          appliedEffects: applied,
        );

    final read = await _journal.read(tenantId, opId);
    var entry = read?.entry;
    if (entry == null) {
      return RecoveryItem(
        decision: RecoveryDecision.corrupt,
        detail: read?.problem?.toString() ?? 'journal entry disappeared',
        tenantId: tenantId,
        opId: opId,
      );
    }
    final start = entry.state;

    if (start.isFinal) {
      return item(
          RecoveryDecision.skippedFinal, 'already ${start.wire}', start);
    }
    if (start == OperationState.needsReview) {
      return item(RecoveryDecision.unresolvedUnchanged,
          'needs review: ${entry.reason}', start);
    }
    if (start == OperationState.storageBlocked) {
      if (!verified) {
        return item(
            RecoveryDecision.unresolvedUnchanged,
            'storage blocked until storage is verified: ${entry.reason}',
            start);
      }
      entry = await _journal.transition(tenantId, opId, OperationState.accepted,
          expectedFrom: OperationState.storageBlocked);
    }

    final handler = _handlers[entry.intent.opType];
    if (handler == null) {
      return item(RecoveryDecision.unsupported,
          'no handler for ${entry.intent.opType}', start);
    }
    if (!handler.supportedSchemaVersions.contains(entry.intent.schemaVersion)) {
      return item(
          RecoveryDecision.unsupported,
          'schema version ${entry.intent.schemaVersion} of '
          '${entry.intent.opType} is not supported',
          start);
    }
    final intent = entry.intent;
    final original = intent.reversesOpId;
    if (original != null) {
      final o = await _journal.read(tenantId, original);
      if (o?.entry?.state != OperationState.closed) {
        return item(RecoveryDecision.blockedByPrerequisite,
            'original $original is not closed', start);
      }
    }
    if (intent.manifest.isEmpty) {
      return _toReview(tenantId, opId, start, 'no_effect_manifest');
    }

    // ---- probe
    List<EffectProbe> probes;
    try {
      probes = await handler.probe(intent);
    } on StorageAccessException catch (e) {
      return item(RecoveryDecision.deferred,
          'probe refused by storage: ${e.runtimeType}', start);
    } catch (e) {
      return item(RecoveryDecision.probeFailed,
          'probe failed: ${e.runtimeType}', start);
    }
    final bad = _validateProbes(intent, probes);
    if (bad != null) {
      return _toReview(tenantId, opId, start, 'probe_contract_violation: $bad');
    }
    final unknown = _ids(probes, EffectStatus.unknown);
    if (unknown.isNotEmpty) {
      return _toReview(
          tenantId, opId, start, 'insufficient_evidence: ${unknown.join(',')}');
    }
    final superseded = _ids(probes, EffectStatus.missingSuperseded);
    if (superseded.isNotEmpty) {
      return _toReview(tenantId, opId, start,
          'superseded_by_later_operation: ${superseded.join(',')}');
    }

    // ---- roll forward missing effects, in manifest order
    final missing = _ids(probes, EffectStatus.missing);
    final applied = <String>[];
    for (final id in missing) {
      try {
        await handler.applyEffect(intent, id);
        applied.add(id);
      } catch (e) {
        return _failure(tenantId, opId, start, 'apply $id', e, applied);
      }
    }
    if (applied.isNotEmpty) {
      List<EffectProbe> again;
      try {
        again = await handler.probe(intent);
      } catch (e) {
        return _failure(tenantId, opId, start, 'probe after apply', e, applied);
      }
      final problem = _validateProbes(intent, again);
      final notPresent = problem == null
          ? again.where((p) => p.status != EffectStatus.present).toList()
          : <EffectProbe>[];
      if (problem != null || notPresent.isNotEmpty) {
        return _toReview(
            tenantId, opId, start, 'effect_not_confirmed_after_apply',
            applied: applied);
      }
    }

    // ---- seal, mark applied (with evidence), hand over, close
    try {
      await handler.sealEffects(intent);
    } catch (e) {
      return _failure(tenantId, opId, start, 'seal', e, applied);
    }
    final effectIds = [for (final m in intent.manifest) m.effectId];
    if (entry.state == OperationState.accepted) {
      entry = await _journal.transition(tenantId, opId, OperationState.applied,
          expectedFrom: OperationState.accepted,
          evidence: TransitionEvidence(effectsPresent: effectIds));
    }

    final obligationKeys = [for (final o in intent.obligations) o.key];
    if (obligationKeys.isNotEmpty) {
      var handover = await _verifyHandover(handler, intent, obligationKeys);
      if (handover.error != null) {
        return _failure(
            tenantId, opId, start, 'verify handover', handover.error!, applied,
            toState: entry.state);
      }
      if (handover.pending.isNotEmpty) {
        try {
          await handler.materialise(intent);
        } catch (e) {
          return _failure(tenantId, opId, start, 'materialise', e, applied,
              toState: entry.state);
        }
        handover = await _verifyHandover(handler, intent, obligationKeys);
        if (handover.error != null) {
          return _failure(tenantId, opId, start, 'verify handover',
              handover.error!, applied,
              toState: entry.state);
        }
      }
      if (handover.pending.isNotEmpty) {
        // The journal stays the authority: the operation remains applied and
        // is retried by the next recovery pass. A callback return alone never
        // closes it.
        return RecoveryItem(
          decision: RecoveryDecision.handoverPending,
          detail: 'obligations not durably handed over: '
              '${handover.pending.join(',')}',
          tenantId: tenantId,
          opId: opId,
          from: start,
          to: entry.state,
          appliedEffects: applied,
        );
      }
    }
    entry = await _journal.transition(tenantId, opId, OperationState.closed,
        expectedFrom: OperationState.applied,
        evidence: TransitionEvidence(
            effectsPresent: effectIds, obligationsHandedOver: obligationKeys));
    return item(
        RecoveryDecision.completed,
        applied.isEmpty
            ? 'all effects were already present'
            : 'rolled forward ${applied.length} effect(s)',
        start,
        to: entry.state,
        applied: applied);
  }

  /// Asks the handler for the durable handover state. Exactly one probe per
  /// obligation key; handedOver needs evidence; unknown counts as an error
  /// (the operation must not close and storage state is uncertain).
  Future<_Handover> _verifyHandover(OperationHandler handler,
      OperationIntent intent, List<String> keys) async {
    List<HandoverProbe> probes;
    try {
      probes = await handler.verifyHandover(intent);
    } catch (e) {
      return _Handover(error: e);
    }
    final expected = keys.toSet();
    final seen = <String>{};
    final pending = <String>[];
    for (final p in probes) {
      if (!expected.contains(p.obligationKey) || !seen.add(p.obligationKey)) {
        return _Handover(error: const _HandoverContract('bad probe set'));
      }
      switch (p.status) {
        case HandoverStatus.handedOver:
          if (p.evidence == null || p.evidence!.isEmpty) {
            return _Handover(
                error: const _HandoverContract('handedOver without evidence'));
          }
        case HandoverStatus.pending:
          pending.add(p.obligationKey);
        case HandoverStatus.unknown:
          return _Handover(
              error: const _HandoverContract('handover state unknown'));
      }
    }
    if (seen.length != expected.length) {
      return _Handover(error: const _HandoverContract('missing probe'));
    }
    return _Handover(pending: pending);
  }

  List<String> _ids(List<EffectProbe> probes, EffectStatus s) => [
        for (final p in probes)
          if (p.status == s) p.effectId
      ];

  /// Null when the probes are exactly one per manifest effect.
  String? _validateProbes(OperationIntent intent, List<EffectProbe> probes) {
    final expected = {for (final m in intent.manifest) m.effectId};
    final seen = <String>{};
    for (final p in probes) {
      if (!expected.contains(p.effectId)) return 'unexpected ${p.effectId}';
      if (!seen.add(p.effectId)) return 'duplicate ${p.effectId}';
      if (p.status == EffectStatus.present &&
          (p.detail == null || p.detail!.isEmpty)) {
        return 'present without evidence ${p.effectId}';
      }
    }
    if (seen.length != expected.length) {
      return 'missing ${expected.difference(seen).join(',')}';
    }
    return null;
  }

  Future<RecoveryItem> _toReview(
    String tenantId,
    String opId,
    OperationState from,
    String reason, {
    List<String> applied = const [],
  }) async {
    final moved = await _journal
        .transition(tenantId, opId, OperationState.needsReview, reason: reason);
    return RecoveryItem(
      decision: RecoveryDecision.needsReview,
      detail: reason,
      tenantId: tenantId,
      opId: opId,
      from: from,
      to: moved.state,
      appliedEffects: applied,
    );
  }

  /// Maps a failure of a handler call to a decision. A storage refusal or a
  /// confirmed non-effect leaves the state alone; an unknown write outcome
  /// blocks the operation; anything else isolates it for review, because a
  /// failure in the middle of roll-forward may have left a partial effect.
  Future<RecoveryItem> _failure(
    String tenantId,
    String opId,
    OperationState from,
    String stage,
    Object error,
    List<String> applied, {
    OperationState? toState,
  }) async {
    if (error is _HandoverContract && stage == 'verify handover') {
      return RecoveryItem(
        decision: RecoveryDecision.handoverPending,
        detail: error.message,
        tenantId: tenantId,
        opId: opId,
        from: from,
        to: toState ?? from,
        appliedEffects: applied,
      );
    }
    if (error is UnknownWriteOutcome) {
      final moved = await _journal.transition(
          tenantId, opId, OperationState.storageBlocked,
          reason: 'unknown_write_outcome:${error.boxName} during $stage');
      return RecoveryItem(
        decision: RecoveryDecision.storageBlocked,
        detail: error.toString(),
        tenantId: tenantId,
        opId: opId,
        from: from,
        to: moved.state,
        appliedEffects: applied,
      );
    }
    if (error is StorageAccessException || error is WriteNotApplied) {
      return RecoveryItem(
        decision: RecoveryDecision.deferred,
        detail: '$stage did not take effect: ${error.runtimeType}',
        tenantId: tenantId,
        opId: opId,
        from: from,
        to: toState ?? from,
        appliedEffects: applied,
      );
    }
    if (stage == 'materialise') {
      // The effects are present and the journal still owns the obligations:
      // nothing is lost by trying again on the next pass.
      return RecoveryItem(
        decision: RecoveryDecision.handoverPending,
        detail: 'materialise failed: ${error.runtimeType}',
        tenantId: tenantId,
        opId: opId,
        from: from,
        to: toState ?? from,
        appliedEffects: applied,
      );
    }
    return _toReview(
        tenantId, opId, from, '${stage}_failed:${error.runtimeType}',
        applied: applied);
  }
}

class _Handover {
  _Handover({this.pending = const [], this.error});
  final List<String> pending;
  final Object? error;
}

class _HandoverContract implements Exception {
  const _HandoverContract(this.message);
  final String message;
  @override
  String toString() => 'handover contract: $message';
}
