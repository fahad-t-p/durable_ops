import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/operation_registry.dart';

/// What "complete" means for the records of ONE operation type. A reversal of
/// an operation type that has no registered policy is refused: the generic
/// check only sees that an image exists, never that it is the whole record.
/// Register entity-specific policies in the application.
class ReversalPolicy {
  const ReversalPolicy({required this.isImageComplete});

  /// True only when [image] carries every field needed to restore the record
  /// exactly.
  final bool Function(EffectManifestEntry effect, Map<String, Object?> image)
      isImageComplete;
}

/// The answer of [evaluateReversal]. NOTHING is executed or changed: this is
/// an eligibility contract, not an executor.
class ReversalEligibility {
  const ReversalEligibility(this.reasons);

  /// Empty when a reversal may be offered.
  final List<String> reasons;

  bool get eligible => reasons.isEmpty;

  /// Even an eligible operation may only be reversed while EVERY affected
  /// record still carries this operation's stamp as its newest stamp
  /// This check is deliberately NOT done here and must be done by the
  /// application's reversal executor.
  /// Without it, a reversal must be refused.
  bool get requiresNewestStampCheck => true;
}

/// Decides whether the information needed for an EXACT reversal is present.
///
/// Exact means: restore frozen before-images, void created records, never
/// "approximate" with a compensating amount and never restore an old
/// snapshot over newer data. Therefore:
///  * only a closed operation can be reversed (an accepted or applied one is
///    rolled forward first; a needs_review one only with proof that every
///    effect is present);
///  * a reversal cannot be reversed, and an operation can have at most one
///    reversal (a claim in the registry);
///  * created records need their record ids (already in the manifest);
///  * edited and deleted records need a COMPLETE before-image, edits also
///    the after-image (binding condition 5);
///  * a consumed document number is never returned and does not block;
///  * any other kind of effect needs a complete before-image.
/// If any effect fails these rules the operation is NOT reversible and stays
/// isolated. There is no partial reversal.
///
/// [isImageComplete] lets an operation type say what "complete" means for
/// its records (every required field present). The default only rejects a
/// missing or empty image.
ReversalEligibility evaluateReversal(
  JournalEntry entry, {
  RegistryRecord? registry,
  bool Function(EffectManifestEntry effect, Map<String, Object?> image)?
      isImageComplete,
  bool effectPresenceProven = false,
}) {
  final reasons = <String>[];
  bool complete(EffectManifestEntry e, Map<String, Object?>? image) {
    if (image == null || image.isEmpty) return false;
    return isImageComplete == null ? true : isImageComplete(e, image);
  }

  if (entry.intent.reversesOpId != null) {
    reasons.add('a reversal cannot be reversed');
  }
  if (entry.state == OperationState.needsReview) {
    // A needs_review operation may be PARTLY applied. Before-images say what
    // to restore, not which effects actually happened, so an exact reversal
    // also needs durable proof of presence for every effect. Until then it
    // is refused.
    if (!effectPresenceProven) {
      reasons.add('a needs_review operation may be partly applied; reversing '
          'it needs durable proof of which effects are present');
    }
  } else if (entry.state != OperationState.closed) {
    reasons.add('the operation is ${entry.state.wire}; only a closed '
        'operation can be reversed');
  }
  if (registry != null &&
      (registry.reversalClaimOpId != null || registry.reversedByOpId != null)) {
    reasons.add('the operation already has a reversal');
  }
  if (entry.intent.manifest.isEmpty) {
    reasons.add('the operation has no effect manifest');
  }
  for (final e in entry.intent.manifest) {
    final kind = e.kind;
    if (kind == EffectKind.createRecord) {
      if (e.recordKey.isEmpty) {
        reasons.add('effect ${e.effectId} (create) has no record id');
      }
    } else if (kind == EffectKind.editRecord) {
      if (!complete(e, e.beforeImage)) {
        reasons.add('effect ${e.effectId} (edit) has no complete '
            'before-image');
      }
      final after = e.afterImage;
      if (after == null || after.isEmpty) {
        reasons.add('effect ${e.effectId} (edit) has no after-image');
      }
    } else if (kind == EffectKind.deleteRecord) {
      if (!complete(e, e.beforeImage)) {
        reasons.add('effect ${e.effectId} (delete) has no complete '
            'record image');
      }
    } else if (kind == EffectKind.other) {
      if (!complete(e, e.beforeImage)) {
        reasons.add('effect ${e.effectId} (other) has no complete '
            'before-image');
      }
    }
    // consumeNumber: a consumed number is never returned and never blocks.
  }
  return ReversalEligibility(List<String>.unmodifiable(reasons));
}
