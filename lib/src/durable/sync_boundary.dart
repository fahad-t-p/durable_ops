import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

// THE ACCEPTANCE BOUNDARY
// =======================
// The PendingIndex is only valid if a NEW operation can never be accepted
// between the reconciler's protection check and the reconciler's write of the
// same dataset. The reconciler checks and writes inside the dataset lock
// (LocalWriteLocks, tenant + dataset). So an operation must be accepted while
// holding the locks of every dataset it touches.
//
// A rule in a comment is not a guarantee, so the journal enforces it: when an
// [AcceptBoundary] is installed on a storage, [OperationJournal.accept]
// refuses (before reserving a sequence number or writing anything) unless the
// calling code holds those locks, and PINS them until the acceptance is
// durable: a call started inside the lock but left unawaited cannot outlive
// the caller's section and write after the reconciler has taken the lock. The boundary is installed per PHYSICAL
// storage (StorageCoordinator.sharedState), so a second journal instance over
// the same storage is bound by it too.
//
// WHAT IS NOT ENFORCED, and why that is safe:
//  * outbox materialisation, acknowledgement and deletion-intent writes do not
//    need the dataset lock. Responsibility only moves journal -> outbox ->
//    acknowledged, and a record stays covered by one source at every step
//    (see the PendingIndex). None of them can ADD an unprotected change.
//  * recovery effects belong to an operation that was already accepted, so it
//    is visible in the journal (and protects) before any effect is applied.
//    Handlers still take the dataset lock around their read-modify-write
//    (OperationHandler.applyEffect contract) so repositories do not collide.
//
// An application with a reconciler must install its boundary and resolver
// before enabling journal-based protection. The reconciler and pending
// index are not provided by this package.

/// The dataset (and, when known, the record) an effect or intent lands in.
class EffectTarget {
  const EffectTarget(this.dataset, [this.recordId]);
  final String dataset;
  final String? recordId;
}

/// Maps a physical (box, record key) to the cloud dataset and record id the
/// reconciler uses. Provided by the application adapters. Returning
/// null means "cannot be mapped": the protection then widens to the tenant.
typedef EffectTargetResolver = EffectTarget? Function(
    String tenantId, String box, String recordKey);

/// A hold on dataset locks that keeps them held until [release], even if the
/// section that owned them ends first.
abstract class DatasetPin {
  /// Idempotent.
  void release();
}

/// The synchronisation domain of the reconciler: the real implementation must wrap
/// the application's shared dataset locks.
abstract class DatasetBoundary {
  /// The object whose locks this boundary pins. Any reconciler must use
  /// this very same locking domain.
  Object get domain;

  /// Called SYNCHRONOUSLY by the journal at the start of an acceptance. If the
  /// calling code currently owns the lock of every dataset in [datasets] for
  /// [tenantId], pins them and returns the pin; otherwise returns null and
  /// pins nothing. The pin must keep those locks held until released, even
  /// when the owner's section ends first. An implementation that cannot
  /// pin must return null: it must never authorise by assertion.
  DatasetPin? pin(String tenantId, Set<String> datasets);
}

/// An operation was submitted without the dataset locks it needs. Nothing was
/// written and no sequence number was used.
class BoundaryNotHeld extends DurableOperationError {
  const BoundaryNotHeld(super.message);
}

/// The rule "accept only inside the locks of the datasets you touch, and keep
/// them until the acceptance is durable".
class AcceptBoundary {
  AcceptBoundary({
    required DatasetBoundary boundary,
    required Set<String> allDatasets,
    EffectTargetResolver? resolver,
  })  : _boundary = boundary,
        _resolver = resolver,
        allDatasets = Set<String>.unmodifiable(allDatasets) {
    if (allDatasets.isEmpty) {
      throw ArgumentError.value(
          allDatasets, 'allDatasets', 'must not be empty');
    }
  }

  final DatasetBoundary _boundary;
  final EffectTargetResolver? _resolver;

  /// Every dataset that takes part in locking. An operation whose effects
  /// cannot be mapped must hold ALL of them.
  final Set<String> allDatasets;

  /// The synchronisation domain this boundary pins.
  Object get domain => _boundary.domain;

  /// The datasets the operation touches, or null when an effect cannot be
  /// mapped (the caller must then hold every dataset of the tenant).
  Set<String>? affected(String tenantId, List<EffectManifestEntry> manifest,
      List<CloudObligation> obligations) {
    final out = <String>{for (final o in obligations) o.dataset};
    for (final e in manifest) {
      final t = _resolver?.call(tenantId, e.box, e.recordKey);
      if (t == null) return null;
      out.add(t.dataset);
    }
    return out;
  }

  /// Pins the locks of every dataset the operation touches, synchronously, or
  /// throws [BoundaryNotHeld] having pinned nothing.
  DatasetPin pin(String tenantId, List<EffectManifestEntry> manifest,
      List<CloudObligation> obligations) {
    final needed = affected(tenantId, manifest, obligations) ?? allDatasets;
    final pin = _boundary.pin(tenantId, needed);
    if (pin == null) {
      throw BoundaryNotHeld('an operation must be accepted inside the local '
          'data locks of every dataset it touches; required: '
          '${(needed.toList()..sort()).join(', ')}');
    }
    return pin;
  }

  /// Installs [boundary] on [storage]: every journal over it is bound.
  /// Installing the same boundary again is a no-op. Replacing it with a
  /// different one is refused: operations in flight were pinned against the
  /// first, and two domains would stop protecting each other. There is no
  /// removal.
  static void install(StorageCoordinator storage, AcceptBoundary boundary) {
    final h = storage.sharedState<_Holder>('accept_boundary', _Holder.new);
    final current = h.boundary;
    if (current != null && !identical(current, boundary)) {
      throw StateError('an AcceptBoundary is already installed on this '
          'storage; it cannot be replaced or removed');
    }
    h.boundary = boundary;
  }

  /// The boundary installed on [storage], if any.
  static AcceptBoundary? of(StorageCoordinator storage) =>
      storage.sharedState<_Holder>('accept_boundary', _Holder.new).boundary;
}

class _Holder {
  AcceptBoundary? boundary;
}
