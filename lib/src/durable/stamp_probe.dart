import 'package:durable_ops/src/durable/op_stamp.dart';
import 'package:durable_ops/src/durable/operation_journal.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/recovery_engine.dart';

// EXACT EFFECT EVIDENCE
// ---------------------
// Was this effect of this operation applied? The answer comes from
//  * what is stored (a [RecordObservation]: the image hash, the stamps, the
//    creator, a logical deletion), and
//  * the journal (the sequence, state and targets of the other operations
//    that are named by stamps),
// and from nothing else. Quantities, timestamps and "looks about right" are
// never used.
//
// The probe is deliberately stingy. Only these verdicts exist:
//   applied       the stamp of THIS operation, at the journal's sequence, is on
//                 the record, and the record's image is exactly the frozen
//                 after-image (or the logical deletion names this operation).
//   missing       there is positive evidence that the effect never happened
//                 AND that nothing could have undone it (see _missingProof).
//   superseded    a LATER operation, validated in the journal (same tenant,
//                 stamp sequence equal to the journal's, state accepted,
//                 applied or closed, and it targets this very record), owns
//                 the record. This effect must not be applied now.
//   unverifiable  everything else. The operation stays unresolved.
// An absent record is NOT evidence that an effect is missing: it may be a
// later deletion, damage, an incomplete restore, or a superseding operation.
// A record equal to the before-image is NOT evidence that the operation never
// ran: it may have run and been reversed.
//
// Physical deletion is not verifiable by this probe. A write-ahead "deletion
// intent" shows what an operation meant to do; it never shows that a record
// was removed. Only a logical deletion (the record stays, marked, in one
// value) can show it.

enum StampVerdict { applied, missing, superseded, unverifiable }

class StampAssessment {
  const StampAssessment(this.verdict, this.reason, [this.evidence]);
  final StampVerdict verdict;

  /// Why. For logs and the recovery report. Never parsed by code.
  final String reason;

  /// The facts an applied verdict rests on. Required for applied.
  final String? evidence;
}

enum ObservationKind { absent, unreadable, present, logicallyDeleted }

/// What the probe saw in storage for one record, supplied by the
/// application adapter.
class RecordObservation {
  const RecordObservation._(this.kind, this.imageHash, this.stamps,
      this.createdByOpId, this.deletion, this.problem);

  factory RecordObservation.absent() => RecordObservation._(
      ObservationKind.absent, null, OpStamps.empty, null, null, null);

  factory RecordObservation.unreadable(String problem) => RecordObservation._(
      ObservationKind.unreadable, null, OpStamps.empty, null, null, problem);

  factory RecordObservation.present({
    required String imageHash,
    required OpStamps stamps,
    String? createdByOpId,
  }) =>
      RecordObservation._(ObservationKind.present, imageHash, stamps,
          createdByOpId, null, null);

  factory RecordObservation.logicallyDeleted({
    required LogicalDeletion deletion,
    required OpStamps stamps,
  }) =>
      RecordObservation._(
          ObservationKind.logicallyDeleted, null, stamps, null, deletion, null);

  final ObservationKind kind;

  /// [effectImageHash] of the stored image. Present records only.
  final String? imageHash;
  final OpStamps stamps;
  final String? createdByOpId;
  final LogicalDeletion? deletion;
  final String? problem;
}

/// Facts about the storage that the record alone cannot give.
class ProbeContext {
  const ProbeContext._(this.writersAccountedFor, this.boxVerified);

  /// The safe default unless the application has authoritative evidence:
  /// nothing is asserted, so "missing" is impossible.
  const ProbeContext.unverified() : this._(false, false);

  /// A CALLER ASSERTION. Nothing here checks it. Only an authoritative
  /// evidence builder that has established the facts may use it.
  /// Prerequisites before any production use: the observation
  /// and this assessment happen under the record's keyed lock and the
  /// journal operation lock, the dataset's writers are registered and all
  /// stamp, and the box was verified in that same critical section.
  const ProbeContext.attested(
      {required bool writersAccountedFor, required bool boxVerified})
      : this._(writersAccountedFor, boxVerified);

  /// True only when EVERY writer to this dataset stamps or journals its
  /// changes (so a change cannot have happened without leaving evidence).
  /// False until every application writer follows the evidence contract.
  final bool writersAccountedFor;

  /// The box is open, not quarantined, and its content was read successfully.
  final bool boxVerified;
}

/// What the journal knows about one operation, as far as the probe needs.
class OperationFacts {
  OperationFacts({
    required this.opId,
    required this.seq,
    required this.state,
    required Map<String, EffectKind> targets,
    Map<String, String?> afterImageHashes = const {},
    Set<String> ambiguousTargets = const {},
  })  : targets = Map<String, EffectKind>.unmodifiable(targets),
        afterImageHashes = Map<String, String?>.unmodifiable(afterImageHashes),
        ambiguousTargets = Set<String>.unmodifiable(ambiguousTargets);

  final String opId;
  final int seq;
  final OperationState state;

  /// `box/recordKey` -> the kind of effect on it.
  final Map<String, EffectKind> targets;

  /// `box/recordKey` -> manifestImageHash of the after-image, or null
  /// when there is none or it cannot be hashed (reserved-name collision).
  final Map<String, String?> afterImageHashes;

  /// Targets that the manifest names more than once: never usable as
  /// superseding evidence.
  final Set<String> ambiguousTargets;

  static String targetKey(String box, String recordKey) => '$box/$recordKey';
}

/// The directory could not give a complete answer (unreadable journal
/// records exist). The probe then returns unverifiable.
class DirectoryIncomplete implements Exception {
  const DirectoryIncomplete(this.message);
  final String message;
  @override
  String toString() => 'DirectoryIncomplete: $message';
}

abstract class OperationDirectory {
  /// Null when the operation is not (readably) in the journal.
  Future<OperationFacts?> facts(String tenantId, String opId);

  /// Every OTHER operation of the tenant that targets the record. Throws
  /// [DirectoryIncomplete] when some journal record cannot be read.
  Future<List<OperationFacts>> targeting(
      String tenantId, String box, String recordKey);
}

/// The directory over the real journal. Tenant-scoped: it never reads another
/// tenant's records.
class JournalOperationDirectory implements OperationDirectory {
  JournalOperationDirectory(this._journal);
  final OperationJournal _journal;

  OperationFacts _factsOf(JournalEntry e) {
    final targets = <String, EffectKind>{};
    final hashes = <String, String?>{};
    final ambiguous = <String>{};
    for (final m in e.intent.manifest) {
      final key = OperationFacts.targetKey(m.box, m.recordKey);
      if (targets.containsKey(key)) ambiguous.add(key);
      targets[key] = m.kind;
      final after = m.afterImage;
      String? hash;
      if (after != null) {
        try {
          hash = manifestImageHash(after);
        } on ReservedFieldCollision {
          hash = null;
        }
      }
      hashes[key] = hash;
    }
    return OperationFacts(
        opId: e.opId,
        seq: e.intent.seq,
        state: e.state,
        targets: targets,
        afterImageHashes: hashes,
        ambiguousTargets: ambiguous);
  }

  @override
  Future<OperationFacts?> facts(String tenantId, String opId) async {
    final read = await _journal.read(tenantId, opId);
    final entry = read?.entry;
    if (entry == null) return null;
    if (entry.tenantId != tenantId) return null;
    return _factsOf(entry);
  }

  @override
  Future<List<OperationFacts>> targeting(
      String tenantId, String box, String recordKey) async {
    final scan = await _journal.scan(tenantId);
    if (scan.problems.isNotEmpty) {
      throw DirectoryIncomplete(
          '${scan.problems.length} journal record(s) cannot be read');
    }
    final key = OperationFacts.targetKey(box, recordKey);
    return [
      for (final e in scan.entries)
        if (e.tenantId == tenantId && _factsOf(e).targets.containsKey(key))
          _factsOf(e),
    ];
  }
}

class StampProbe {
  StampProbe(this._directory);
  final OperationDirectory _directory;

  /// Assesses ONE effect of ONE operation. Never throws for evidence
  /// problems: it returns [StampVerdict.unverifiable] with the reason.
  Future<StampAssessment> assess({
    required JournalEntry entry,
    required EffectManifestEntry effect,
    required RecordObservation observed,
    required ProbeContext context,
  }) async {
    try {
      return await _assess(entry, effect, observed, context);
    } on DirectoryIncomplete catch (e) {
      return StampAssessment(StampVerdict.unverifiable, e.message);
    } catch (e) {
      return StampAssessment(
          StampVerdict.unverifiable, 'evidence could not be read: $e');
    }
  }

  Future<StampAssessment> _assess(JournalEntry entry,
      EffectManifestEntry effect, RecordObservation o, ProbeContext c) async {
    if (entry.state == OperationState.reversed) {
      return _no('the operation was reversed');
    }
    switch (effect.kind) {
      case EffectKind.createRecord:
      case EffectKind.editRecord:
      case EffectKind.deleteRecord:
        break;
      case EffectKind.consumeNumber:
      case EffectKind.other:
        return _no('${effect.kind.wire} effects have no record stamp contract');
    }
    switch (o.kind) {
      case ObservationKind.unreadable:
        return _no('record unreadable: ${o.problem}');
      case ObservationKind.absent:
        return _absent(entry, effect, c);
      case ObservationKind.logicallyDeleted:
        return _logicallyDeleted(entry, effect, o);
      case ObservationKind.present:
        return _present(entry, effect, o, c);
    }
  }

  StampAssessment _no(String reason) =>
      StampAssessment(StampVerdict.unverifiable, reason);

  // ------------------------------------------------------------- present

  Future<StampAssessment> _present(JournalEntry entry,
      EffectManifestEntry effect, RecordObservation o, ProbeContext c) async {
    final intent = entry.intent;
    final opId = intent.opId;
    final seq = intent.seq;
    final imageHash = o.imageHash;
    if (imageHash == null) return _no('present record without an image hash');

    if (effect.kind == EffectKind.deleteRecord) {
      // A record that still exists. Never applied on the strength of a stamp:
      // only a logical deletion proves a deletion.
      final before = effect.beforeImage;
      if (before == null) return _no('a delete needs its before-image');
      if (o.stamps.seqOf(opId) != null) {
        return _no('a record that was not deleted carries the delete '
            "operation's stamp");
      }
      if (imageHash != manifestImageHash(before)) {
        return _no('the record differs from the before-image of the delete');
      }
      return _missingProof(
          entry, effect, c, 'the record is still exactly the before-image');
    }

    final after = effect.afterImage;
    if (after == null) return _no('the effect has no after-image');
    final afterHash = manifestImageHash(after);
    final own = o.stamps.seqOf(opId);

    if (own != null) {
      if (own != seq) {
        return _no('the stamp sequence $own contradicts the journal ($seq)');
      }
      if (effect.kind == EffectKind.createRecord && o.createdByOpId != opId) {
        return _no('the record carries this operation\'s stamp but was not '
            'created by it');
      }
      final laterExists = _foreign(o.stamps, opId, seq, null).isNotEmpty;
      if (imageHash == afterHash && !laterExists) {
        return StampAssessment(
            StampVerdict.applied,
            'own stamp at the journal sequence and the exact after-image',
            'stamp:$opId@$seq image:${afterHash.substring(0, 12)}');
      }
      return _superseded(entry, effect, o, 'a later operation owns the record');
    }

    // Our stamp is absent.
    if (_foreign(o.stamps, opId, seq, null).isNotEmpty) {
      return _superseded(entry, effect, o, 'a later operation owns the record');
    }
    if (effect.kind == EffectKind.createRecord) {
      return _no('a record with this key exists but was not created by this '
          'operation');
    }
    if (imageHash == afterHash) {
      return _no('the image equals the after-image but there is no stamp: an '
          'erased stamp cannot be told from a writer that left none');
    }
    final before = effect.beforeImage;
    if (before == null) return _no('an edit needs its before-image');
    if (imageHash != manifestImageHash(before)) {
      return _no('the record matches neither the before-image nor the '
          'after-image');
    }
    return _missingProof(
        entry,
        effect,
        c,
        'the record is exactly the before-image and carries no stamp of this '
        'operation');
  }

  // -------------------------------------------------------------- absent

  Future<StampAssessment> _absent(
      JournalEntry entry, EffectManifestEntry effect, ProbeContext c) async {
    switch (effect.kind) {
      case EffectKind.createRecord:
        return _missingProof(entry, effect, c,
            'the record does not exist and no operation could have removed it');
      case EffectKind.editRecord:
        return _no('the record to edit is absent: it may have been deleted or '
            'lost');
      case EffectKind.deleteRecord:
        return _no('an absent record does not show that THIS operation '
            'deleted it');
      case EffectKind.consumeNumber:
      case EffectKind.other:
        return _no('not verifiable');
    }
  }

  // ---------------------------------------------------- logical deletion

  Future<StampAssessment> _logicallyDeleted(JournalEntry entry,
      EffectManifestEntry effect, RecordObservation o) async {
    final intent = entry.intent;
    final del = o.deletion!;
    if (effect.kind == EffectKind.deleteRecord &&
        del.opId == intent.opId &&
        del.seq == intent.seq) {
      final before = effect.beforeImage;
      if (before == null) return _no('a delete needs its before-image');
      if (o.stamps.seqOf(intent.opId) != intent.seq) {
        return _no('the logical deletion has no matching stamp');
      }
      if (del.beforeImageHash != manifestImageHash(before)) {
        return _no('the logical deletion names a different before-image');
      }
      return StampAssessment(
          StampVerdict.applied,
          'logical deletion names this operation and its before-image',
          'deleted-by:${intent.opId}@${intent.seq}');
    }
    return _superseded(entry, effect, o,
        'the record was logically deleted by another operation');
  }

  // --------------------------------------------------------- supporting

  /// Stamps (and the deleting operation) that belong to OTHER operations with
  /// a sequence above ours.
  List<MapEntry<String, int>> _foreign(
      OpStamps stamps, String opId, int seq, LogicalDeletion? del) {
    final out = <String, int>{};
    for (final e in stamps.entries) {
      if (e.key != opId && e.value > seq) out[e.key] = e.value;
    }
    if (del != null && del.opId != opId && del.seq > seq) {
      out[del.opId] = del.seq;
    }
    return out.entries.toList();
  }

  /// SUPERSEDED needs authoritative evidence, all of it:
  ///  1. every later operation named on the record (by stamp or by the
  ///     logical deletion) is in the journal of THIS tenant, with the same
  ///     sequence as its stamp, later than ours, in state accepted, applied
  ///     or closed, and targets exactly this record (once);
  ///  2. the NEWEST of them explains what is stored: for a create/edit its
  ///     frozen after-image hash equals the stored image; for a delete the
  ///     record is logically deleted by that very operation.
  /// A later operation's existence, sequence and target never suffice: the
  /// stored image must be what that operation was frozen to produce.
  Future<StampAssessment> _superseded(JournalEntry entry,
      EffectManifestEntry effect, RecordObservation o, String what) async {
    final intent = entry.intent;
    final later = _foreign(o.stamps, intent.opId, intent.seq, o.deletion);
    if (later.isEmpty) {
      return _no('$what, but no later operation is named by a stamp');
    }
    final target = OperationFacts.targetKey(effect.box, effect.recordKey);
    final validated = <OperationFacts>[];
    for (final l in later) {
      final facts = await _directory.facts(intent.tenantId, l.key);
      if (facts == null) {
        return _no('${l.key} is named by a stamp but is not in the journal');
      }
      if (facts.seq != l.value) {
        return _no('${l.key} is stamped at ${l.value} but the journal says '
            '${facts.seq}');
      }
      if (facts.seq <= intent.seq) {
        return _no('${l.key} is not later than this operation');
      }
      final okState = facts.state == OperationState.accepted ||
          facts.state == OperationState.applied ||
          facts.state == OperationState.closed;
      if (!okState) {
        return _no('${l.key} is ${facts.state.wire}, not an accepted, applied '
            'or closed operation');
      }
      if (!facts.targets.containsKey(target)) {
        return _no('${l.key} does not target this record');
      }
      if (facts.ambiguousTargets.contains(target)) {
        return _no('${l.key} names this record more than once');
      }
      validated.add(facts);
    }
    validated.sort((a, b) => a.seq.compareTo(b.seq));
    final newest = validated.last;
    final kind = newest.targets[target]!;
    switch (kind) {
      case EffectKind.createRecord:
      case EffectKind.editRecord:
        final expected = newest.afterImageHashes[target];
        if (o.kind != ObservationKind.present) {
          return _no('${newest.opId} wrote an image but the record is not '
              'present');
        }
        if (expected == null) {
          return _no('${newest.opId} has no usable after-image to compare');
        }
        if (o.imageHash != expected) {
          return _no('the stored image is not the after-image of the newest '
              'later operation ${newest.opId}');
        }
      case EffectKind.deleteRecord:
        final del = o.deletion;
        if (o.kind != ObservationKind.logicallyDeleted ||
            del == null ||
            del.opId != newest.opId ||
            del.seq != newest.seq) {
          return _no('${newest.opId} is a delete but the record is not '
              'logically deleted by it');
        }
      case EffectKind.consumeNumber:
      case EffectKind.other:
        return _no('${newest.opId} has no record effect contract');
    }
    return StampAssessment(
        StampVerdict.superseded,
        '$what; validated later operation(s): '
        '${validated.map((f) => '${f.opId}@${f.seq}').join(', ')}; the stored '
        'image is the one ${newest.opId} was frozen to produce');
  }

  /// "Missing" needs positive evidence that nothing could have applied and
  /// then undone the effect, and that nobody changed the record without
  /// leaving evidence.
  Future<StampAssessment> _missingProof(JournalEntry entry,
      EffectManifestEntry effect, ProbeContext c, String observed) async {
    final intent = entry.intent;
    if (entry.state == OperationState.closed) {
      return _no('the operation is closed: its effects were already '
          'confirmed present');
    }
    if (!c.boxVerified) return _no('the box was not verified');
    if (!c.writersAccountedFor) {
      return _no('$observed, but writers to this dataset are not all '
          'stamped, so a change could have left no evidence');
    }
    final others = await _directory.targeting(
        intent.tenantId, effect.box, effect.recordKey);
    for (final o in others) {
      if (o.opId == intent.opId) continue;
      if (o.seq > intent.seq) {
        return _no('${o.opId} (later) targets this record and could have '
            'changed and restored it');
      }
      if (o.state != OperationState.closed) {
        return _no('${o.opId} (earlier) is ${o.state.wire} and still '
            'targets this record');
      }
    }
    return StampAssessment(StampVerdict.missing, observed);
  }

  /// The engine's probe for [effect], from an assessment.
  static EffectProbe toEffectProbe(String effectId, StampAssessment a) {
    switch (a.verdict) {
      case StampVerdict.applied:
        return EffectProbe(
            effectId, EffectStatus.present, a.evidence ?? a.reason);
      case StampVerdict.missing:
        return EffectProbe(effectId, EffectStatus.missing, a.reason);
      case StampVerdict.superseded:
        return EffectProbe(effectId, EffectStatus.missingSuperseded, a.reason);
      case StampVerdict.unverifiable:
        return EffectProbe(effectId, EffectStatus.unknown, a.reason);
    }
  }
}
