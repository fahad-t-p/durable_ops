import 'dart:convert';

import 'package:durable_ops/src/durable/canonical_json.dart';
import 'package:durable_ops/src/durable/frozen_value.dart';

/// Lifecycle of a durable operation.
///
/// accepted -> applied -> closed, with the side states storage_blocked and
/// needs_review, and reversed for an operation whose reversal has closed.
/// There is no "applying" marker: whether an effect happened is established
/// from durable evidence (such as operation stamps), never from a state flag.
enum OperationState {
  accepted('accepted'),
  applied('applied'),
  closed('closed'),
  storageBlocked('storage_blocked'),
  needsReview('needs_review'),
  reversed('reversed');

  const OperationState(this.wire);
  final String wire;

  /// The two states that isolate an operation until a person or verified
  /// storage resolves it.
  bool get isUnresolved =>
      this == OperationState.storageBlocked ||
      this == OperationState.needsReview;

  /// Recovery never changes an operation in one of these states.
  bool get isFinal =>
      this == OperationState.closed || this == OperationState.reversed;

  static OperationState? parse(Object? wire) {
    for (final s in OperationState.values) {
      if (s.wire == wire) return s;
    }
    return null;
  }
}

/// The only legal moves. Anything else throws [InvalidTransition].
///
///  * accepted -> applied | needs_review | storage_blocked
///  * applied -> closed | needs_review | storage_blocked
///  * storage_blocked -> accepted (only after verified storage; the effects
///    are probed again from scratch) | needs_review
///  * needs_review -> reversed (only through a reversal that has closed).
///    Nothing moves an operation out of needs_review automatically, and
///    nothing "accepts the current state" (binding condition 6).
///  * closed -> reversed (only through a reversal that has closed)
///  * reversed -> nothing
const Map<OperationState, Set<OperationState>> operationTransitions = {
  OperationState.accepted: {
    OperationState.applied,
    OperationState.needsReview,
    OperationState.storageBlocked,
  },
  OperationState.applied: {
    OperationState.closed,
    OperationState.needsReview,
    OperationState.storageBlocked,
  },
  OperationState.storageBlocked: {
    OperationState.accepted,
    OperationState.needsReview,
  },
  OperationState.needsReview: {OperationState.reversed},
  OperationState.closed: {OperationState.reversed},
  OperationState.reversed: <OperationState>{},
};

bool isLegalTransition(OperationState from, OperationState to) =>
    operationTransitions[from]?.contains(to) ?? false;

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

abstract class DurableOperationError implements Exception {
  const DurableOperationError(this.message);
  final String message;
  @override
  String toString() => '$runtimeType: $message';
}

/// An id or tenant that is empty or has characters that could break a key.
class InvalidOperationId extends DurableOperationError {
  const InvalidOperationId(super.message);
}

/// The same operation id was submitted again with a different payload,
/// operation type or tenant content. A programming error: never executed.
class ConflictingOperationId extends DurableOperationError {
  const ConflictingOperationId(super.message);
}

class InvalidTransition extends DurableOperationError {
  const InvalidTransition(super.message);
}

/// The operation was not in the state the caller expected (someone else moved
/// it first). Re-read it and decide again.
class StaleTransition extends DurableOperationError {
  const StaleTransition(super.message);
}

class OperationNotFound extends DurableOperationError {
  const OperationNotFound(super.message);
}

/// A record on disk cannot be trusted. It is never overwritten or removed.
class JournalCorruption extends DurableOperationError {
  const JournalCorruption(super.message);
}

class ReversalRefused extends DurableOperationError {
  const ReversalRefused(super.message);
}

// ---------------------------------------------------------------------------
// Identity checks
// ---------------------------------------------------------------------------

final RegExp _idPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$');

/// Ids become part of storage keys ("tenant/opId"), so '/' and anything
/// unusual is refused.
void requireValidId(String what, String value) {
  if (!_idPattern.hasMatch(value)) {
    throw InvalidOperationId('$what "$value" is empty, too long or has '
        'characters that are not allowed');
  }
}

String operationKey(String tenantId, String opId) => '$tenantId/$opId';

// ---------------------------------------------------------------------------
// Effect manifest and cloud obligations (frozen at accept time)
// ---------------------------------------------------------------------------

enum EffectKind {
  /// A record the operation creates. Needs its record id.
  createRecord('create'),

  /// A record the operation changes. Needs the complete before-image.
  editRecord('edit'),

  /// A record the operation removes or converts. Needs the complete image.
  deleteRecord('delete'),

  /// A document number or other counter value consumed. Never returned.
  consumeNumber('number'),

  /// Any other persistent state. Must carry a full before-image to be
  /// reversible; otherwise the operation is not reversible.
  other('other');

  const EffectKind(this.wire);
  final String wire;

  static EffectKind? parse(Object? wire) {
    for (final k in EffectKind.values) {
      if (k.wire == wire) return k;
    }
    return null;
  }
}

class EffectManifestEntry {
  EffectManifestEntry({
    required this.effectId,
    required this.kind,
    required this.box,
    required this.recordKey,
    Map<String, Object?>? beforeImage,
    Map<String, Object?>? afterImage,
    this.note,
  })  : beforeImage = beforeImage == null
            ? null
            : freezeJson(beforeImage) as Map<String, Object?>,
        afterImage = afterImage == null
            ? null
            : freezeJson(afterImage) as Map<String, Object?>;

  /// Unique inside the operation.
  final String effectId;
  final EffectKind kind;

  /// The physical box the effect lands in.
  final String box;
  final String recordKey;
  final Map<String, Object?>? beforeImage;
  final Map<String, Object?>? afterImage;
  final String? note;

  Map<String, Object?> toJson() => {
        'effectId': effectId,
        'kind': kind.wire,
        'box': box,
        'recordKey': recordKey,
        'beforeImage': beforeImage,
        'afterImage': afterImage,
        'note': note,
      };

  static EffectManifestEntry fromJson(Object? json) {
    final m = _asMap(json, 'manifest entry');
    final kind = EffectKind.parse(m['kind']);
    if (kind == null) throw FormatException('unknown effect kind ${m['kind']}');
    return EffectManifestEntry(
      effectId: _str(m, 'effectId'),
      kind: kind,
      box: _str(m, 'box'),
      recordKey: _str(m, 'recordKey'),
      beforeImage: _optMap(m, 'beforeImage'),
      afterImage: _optMap(m, 'afterImage'),
      note: m['note'] as String?,
    );
  }
}

/// Another obligation (of the same tenant) that must be durably acknowledged
/// before this one may be sent. Names it exactly; never inferred from
/// generation numbers.
class ObligationDependency {
  ObligationDependency({
    required this.dataset,
    required this.recordId,
    required this.opId,
    required this.obligationKey,
  }) {
    if (dataset.isEmpty || recordId.isEmpty || obligationKey.isEmpty) {
      throw const InvalidOperationId('a dependency needs dataset, record and '
          'obligation key');
    }
    requireValidId('dependency operation id', opId);
  }

  final String dataset;
  final String recordId;
  final String opId;
  final String obligationKey;

  Map<String, Object?> toJson() => {
        'dataset': dataset,
        'recordId': recordId,
        'opId': opId,
        'obligationKey': obligationKey,
      };

  static ObligationDependency fromJson(Object? json) {
    final m = _asMap(json, 'dependency');
    if (m.length != 4) throw const FormatException('dependency has wrong keys');
    try {
      return ObligationDependency(
        dataset: _str(m, 'dataset'),
        recordId: _str(m, 'recordId'),
        opId: _str(m, 'opId'),
        obligationKey: _str(m, 'obligationKey'),
      );
    } on InvalidOperationId catch (e) {
      throw FormatException(e.message);
    }
  }
}

/// A cloud change the operation owes (materialised by an application-supplied downstream mechanism).
///
/// Two schema versions exist:
///  * version 1 (legacy): dataset, record and action only. It can
///    be journalled but can NOT be handed to the outbox: it carries no
///    payload identity, so it can never be verified.
///  * version 2: adds the effect identity, an ordinal, the exact
///    frozen payload (upsert) or the explicit absence of one (delete), the
///    payload hash and the dependencies. Every field is part of
///    [OperationRequest.payloadHash], so it is covered by the accepted
///    operation's identity.
/// Both serialise to their own exact shape; an unknown version, a missing or
/// extra field, or a payload that does not match its hash is refused.
class CloudObligation {
  const CloudObligation({
    required this.dataset,
    required this.recordId,
    required this.action,
  })  : schemaVersion = 1,
        effectId = null,
        ordinal = 0,
        dependsOn = const [],
        _frozen = null;

  const CloudObligation._v2({
    required this.dataset,
    required this.recordId,
    required this.action,
    required String this.effectId,
    required this.ordinal,
    required this.dependsOn,
    required FrozenValue? frozen,
  })  : schemaVersion = 2,
        _frozen = frozen;

  /// A complete obligation. [payload] is deep-copied and frozen NOW; it is
  /// never re-read from any business record. An upsert needs a payload; a
  /// delete must not have one (there is no after-image).
  factory CloudObligation.v2({
    required String dataset,
    required String recordId,
    required String action,
    required String effectId,
    int ordinal = 0,
    Map<String, Object?>? payload,
    List<ObligationDependency> dependsOn = const [],
  }) {
    if (dataset.isEmpty || recordId.isEmpty) {
      throw const InvalidOperationId('an obligation needs dataset and record');
    }
    requireValidId('obligation effect id', effectId);
    if (action != 'upsert' && action != 'delete') {
      throw InvalidOperationId('obligation action "$action" is not upsert or '
          'delete');
    }
    if (ordinal < 0) {
      throw const InvalidOperationId('ordinal must be 0 or more');
    }
    if (action == 'upsert' && payload == null) {
      throw const InvalidOperationId('an upsert needs its frozen payload');
    }
    if (action == 'delete' && payload != null) {
      throw const InvalidOperationId('a delete has no payload (no '
          'after-image)');
    }
    return CloudObligation._v2(
      dataset: dataset,
      recordId: recordId,
      action: action,
      effectId: effectId,
      ordinal: ordinal,
      dependsOn: List<ObligationDependency>.unmodifiable(dependsOn),
      frozen: payload == null ? null : FrozenValue.freeze(payload),
    );
  }

  final String dataset;
  final String recordId;

  /// "upsert" or "delete" (version 2); free text in version 1.
  final String action;
  final int schemaVersion;

  /// Version 2: the effect of the operation this change belongs to.
  final String? effectId;

  /// Position inside the operation, for a stable order.
  final int ordinal;
  final List<ObligationDependency> dependsOn;
  final FrozenValue? _frozen;

  bool get isComplete => schemaVersion == 2;

  /// The exact frozen payload (deeply unmodifiable), or null for a delete.
  Map<String, Object?>? get payload => _frozen?.asMap();
  FrozenValue? get frozenPayload => _frozen;
  String? get payloadHash => _frozen?.hash;

  /// Identity of the obligation inside its operation. Version 2 percent-encodes
  /// the dataset and record so two different pairs can never produce the same
  /// key.
  String get key => schemaVersion == 2
      ? '${Uri.encodeComponent(dataset)}/${Uri.encodeComponent(recordId)}/'
          '$action'
      : '$dataset/$recordId/$action';

  Map<String, Object?> toJson() => schemaVersion == 1
      ? {'dataset': dataset, 'recordId': recordId, 'action': action}
      : {
          'dataset': dataset,
          'recordId': recordId,
          'action': action,
          'schemaVersion': 2,
          'effectId': effectId,
          'ordinal': ordinal,
          'payload': _frozen?.value,
          'payloadHash': payloadHash,
          'dependsOn': [for (final d in dependsOn) d.toJson()],
        };

  static CloudObligation fromJson(Object? json) {
    final m = _asMap(json, 'obligation');
    if (!m.containsKey('schemaVersion')) {
      if (m.length != 3) {
        throw const FormatException('a version 1 obligation has extra fields');
      }
      return CloudObligation(
        dataset: _str(m, 'dataset'),
        recordId: _str(m, 'recordId'),
        action: _str(m, 'action'),
      );
    }
    final version = _int(m, 'schemaVersion');
    if (version != 2) {
      throw FormatException('unsupported obligation schema version $version');
    }
    const expected = {
      'dataset',
      'recordId',
      'action',
      'schemaVersion',
      'effectId',
      'ordinal',
      'payload',
      'payloadHash',
      'dependsOn',
    };
    if (m.length != expected.length || !m.keys.every(expected.contains)) {
      throw const FormatException('a version 2 obligation has wrong fields');
    }
    final payload = m['payload'];
    try {
      final o = CloudObligation.v2(
        dataset: _str(m, 'dataset'),
        recordId: _str(m, 'recordId'),
        action: _str(m, 'action'),
        effectId: _str(m, 'effectId'),
        ordinal: _int(m, 'ordinal'),
        payload: payload == null ? null : _asMap(payload, 'payload'),
        dependsOn: [
          for (final d in _asList(m['dependsOn'], 'dependsOn'))
            ObligationDependency.fromJson(d)
        ],
      );
      if (m['payloadHash'] != o.payloadHash) {
        throw const FormatException('the payload does not match its hash');
      }
      return o;
    } on InvalidOperationId catch (e) {
      throw FormatException(e.message);
    }
  }
}

/// What a caller must show to move an operation to `applied` or `closed`.
/// The journal checks that it names EXACTLY the effects of the manifest and,
/// for closing, EXACTLY the obligations of the intent. It is a structural
/// guard: it keeps the lifecycle from being advanced by a bare call, and it
/// makes every caller state what it verified. The verifying itself is done by
/// the recovery engine from the handler's durable evidence.
class TransitionEvidence {
  TransitionEvidence({
    required Iterable<String> effectsPresent,
    Iterable<String> obligationsHandedOver = const [],
  })  : effectsPresent = Set<String>.unmodifiable(effectsPresent),
        obligationsHandedOver = Set<String>.unmodifiable(obligationsHandedOver);

  /// Effect ids proven present from durable evidence.
  final Set<String> effectsPresent;

  /// [CloudObligation.key]s whose responsibility has been durably handed to
  /// the downstream mechanism.
  final Set<String> obligationsHandedOver;
}

// ---------------------------------------------------------------------------
// Request, intent, journal entry
// ---------------------------------------------------------------------------

/// What a caller submits. Becomes an immutable [OperationIntent] on accept.
class OperationRequest {
  OperationRequest({
    required this.tenantId,
    required this.opId,
    required this.opType,
    required this.schemaVersion,
    required Map<String, Object?> payload,
    List<EffectManifestEntry> manifest = const [],
    List<CloudObligation> obligations = const [],
    this.reversesOpId,
  })  : payload = freezeJson(payload) as Map<String, Object?>,
        manifest = List<EffectManifestEntry>.unmodifiable(manifest),
        obligations = List<CloudObligation>.unmodifiable(obligations) {
    requireValidId('tenant id', tenantId);
    requireValidId('operation id', opId);
    requireValidId('operation type', opType);
    if (schemaVersion < 1) {
      throw const InvalidOperationId('schema version must be 1 or more');
    }
    final seen = <String>{};
    for (final e in this.manifest) {
      requireValidId('effect id', e.effectId);
      if (!seen.add(e.effectId)) {
        throw InvalidOperationId('effect id "${e.effectId}" is used twice');
      }
    }
    final reverses = reversesOpId;
    if (reverses != null) requireValidId('reverses id', reverses);
    // Complete (version 2) obligations are handed to the outbox one by one:
    // their identities must be unique inside the operation.
    final keys = <String>{};
    final effects = <String>{};
    for (final o in this.obligations) {
      if (!o.isComplete) continue;
      if (!keys.add(o.key)) {
        throw InvalidOperationId('obligation "${o.key}" is used twice');
      }
      if (!effects.add(o.effectId!)) {
        throw InvalidOperationId('obligation effect "${o.effectId}" is used '
            'twice');
      }
      for (final d in o.dependsOn) {
        if (d.opId == opId &&
            d.dataset == o.dataset &&
            d.recordId == o.recordId &&
            d.obligationKey == o.key) {
          throw InvalidOperationId('obligation "${o.key}" depends on itself');
        }
      }
    }
  }

  final String tenantId;
  final String opId;
  final String opType;

  /// The schema of [payload] and the manifest for this [opType].
  final int schemaVersion;

  /// The frozen inputs recovery needs. Deep copy, unmodifiable.
  final Map<String, Object?> payload;
  final List<EffectManifestEntry> manifest;
  final List<CloudObligation> obligations;
  final String? reversesOpId;

  /// Hash over everything that defines the operation (not the sequence or
  /// timestamps). Two submissions are "the same" exactly when this matches.
  String get payloadHash => canonicalHash(<String, Object?>{
        'tenantId': tenantId,
        'opType': opType,
        'schemaVersion': schemaVersion,
        'payload': payload,
        'manifest': [for (final e in manifest) e.toJson()],
        'obligations': [for (final o in obligations) o.toJson()],
        'reversesOpId': reversesOpId,
      });
}

/// The accepted, immutable definition of an operation.
class OperationIntent {
  OperationIntent._(this.request, this.seq, this.createdAtMs, this.payloadHash);

  final OperationRequest request;

  /// From the durable operation counter. Recovery runs in this order.
  final int seq;
  final int createdAtMs;
  final String payloadHash;

  String get tenantId => request.tenantId;
  String get opId => request.opId;
  String get opType => request.opType;
  int get schemaVersion => request.schemaVersion;
  Map<String, Object?> get payload => request.payload;
  List<EffectManifestEntry> get manifest => request.manifest;
  List<CloudObligation> get obligations => request.obligations;
  String? get reversesOpId => request.reversesOpId;
}

/// One journal record: the intent plus where the operation is now.
class JournalEntry {
  const JournalEntry({
    required this.intent,
    required this.state,
    required this.stateVersion,
    required this.updatedAtMs,
    this.reason,
    this.reversedByOpId,
  });

  final OperationIntent intent;
  final OperationState state;

  /// 1 when accepted, +1 for every transition.
  final int stateVersion;
  final int updatedAtMs;

  /// Required for storage_blocked and needs_review.
  final String? reason;
  final String? reversedByOpId;

  String get tenantId => intent.tenantId;
  String get opId => intent.opId;

  JournalEntry moved(OperationState to,
          {required int nowMs, String? reason, String? reversedBy}) =>
      JournalEntry(
        intent: intent,
        state: to,
        stateVersion: stateVersion + 1,
        updatedAtMs: nowMs,
        reason: reason,
        reversedByOpId: reversedBy ?? reversedByOpId,
      );
}

OperationIntent buildIntent(OperationRequest r,
        {required int seq, required int createdAtMs}) =>
    OperationIntent._(r, seq, createdAtMs, r.payloadHash);

// ---------------------------------------------------------------------------
// Serialisation
// ---------------------------------------------------------------------------

enum ProblemKind {
  malformed,
  unsupportedVersion,
  hashMismatch,
  tenantMismatch,
  unknownState,
}

/// Why a stored record cannot be used. The record itself is left alone.
class RecordProblem {
  const RecordProblem(this.kind, this.key, this.detail);
  final ProblemKind kind;
  final String key;
  final String detail;
  @override
  String toString() => 'RecordProblem(${kind.name}, $key: $detail)';
}

class JournalRead {
  const JournalRead.ok(JournalEntry this.entry) : problem = null;
  const JournalRead.bad(RecordProblem this.problem) : entry = null;
  final JournalEntry? entry;
  final RecordProblem? problem;
  bool get isOk => entry != null;
}

/// Versioned journal serialisation.
///
/// MIGRATION BOUNDARY: records carry `"v"`. Version 1 is the only one that
/// exists. When a version 2 is introduced, add a migrator from 1 here that
/// returns a version 2 map BEFORE field parsing; a record with a version that
/// is not in [supportedVersions] is reported as unsupported and never
/// executed, rewritten or removed (a downgraded build must not damage records
/// written by a newer one).
class JournalCodec {
  static const int currentVersion = 1;
  static const Set<int> supportedVersions = {1};

  static String encode(JournalEntry e) {
    final i = e.intent;
    return jsonEncode(<String, Object?>{
      'v': currentVersion,
      'opId': i.opId,
      'tenantId': i.tenantId,
      'opType': i.opType,
      'schemaVersion': i.schemaVersion,
      'seq': i.seq,
      'createdAtMs': i.createdAtMs,
      'payloadHash': i.payloadHash,
      'payload': i.payload,
      'manifest': [for (final m in i.manifest) m.toJson()],
      'obligations': [for (final o in i.obligations) o.toJson()],
      'reversesOpId': i.reversesOpId,
      'state': e.state.wire,
      'stateVersion': e.stateVersion,
      'updatedAtMs': e.updatedAtMs,
      'reason': e.reason,
      'reversedByOpId': e.reversedByOpId,
    });
  }

  /// [key] is the storage key ("tenant/opId"). A record whose body names a
  /// different tenant or id than its key is refused.
  static JournalRead decode(String key, Object? raw) {
    if (raw is! String) {
      return JournalRead.bad(
          RecordProblem(ProblemKind.malformed, key, 'value is not text'));
    }
    try {
      final decoded = jsonDecode(raw);
      final m = _asMap(decoded, 'journal record');
      final v = m['v'];
      if (v is! int) {
        return JournalRead.bad(RecordProblem(
            ProblemKind.malformed, key, 'missing or invalid version'));
      }
      if (!supportedVersions.contains(v)) {
        return JournalRead.bad(RecordProblem(
            ProblemKind.unsupportedVersion, key, 'record version $v'));
      }
      final state = OperationState.parse(m['state']);
      if (state == null) {
        return JournalRead.bad(RecordProblem(
            ProblemKind.unknownState, key, 'state ${m['state']}'));
      }
      final request = OperationRequest(
        tenantId: _str(m, 'tenantId'),
        opId: _str(m, 'opId'),
        opType: _str(m, 'opType'),
        schemaVersion: _int(m, 'schemaVersion'),
        payload: _asMap(m['payload'], 'payload'),
        manifest: [
          for (final e in _asList(m['manifest'], 'manifest'))
            EffectManifestEntry.fromJson(e)
        ],
        obligations: [
          for (final o in _asList(m['obligations'], 'obligations'))
            CloudObligation.fromJson(o)
        ],
        reversesOpId: m['reversesOpId'] as String?,
      );
      if (operationKey(request.tenantId, request.opId) != key) {
        return JournalRead.bad(RecordProblem(ProblemKind.tenantMismatch, key,
            'record says ${request.tenantId}/${request.opId}'));
      }
      final storedHash = _str(m, 'payloadHash');
      if (storedHash != request.payloadHash) {
        return JournalRead.bad(RecordProblem(
            ProblemKind.hashMismatch, key, 'payload does not match its hash'));
      }
      final intent = OperationIntent._(
          request, _int(m, 'seq'), _int(m, 'createdAtMs'), storedHash);
      final reason = m['reason'];
      final reversedBy = m['reversedByOpId'];
      if ((reason != null && reason is! String) ||
          (reversedBy != null && reversedBy is! String)) {
        throw const FormatException('reason fields must be text');
      }
      return JournalRead.ok(JournalEntry(
        intent: intent,
        state: state,
        stateVersion: _int(m, 'stateVersion'),
        updatedAtMs: _int(m, 'updatedAtMs'),
        reason: reason as String?,
        reversedByOpId: reversedBy as String?,
      ));
    } catch (e) {
      return JournalRead.bad(
          RecordProblem(ProblemKind.malformed, key, '${e.runtimeType}: $e'));
    }
  }
}

// ---------------------------------------------------------------------------
// Small strict readers
// ---------------------------------------------------------------------------

Map<String, Object?> _asMap(Object? v, String what) {
  if (v is! Map) throw FormatException('$what is not an object');
  final out = <String, Object?>{};
  v.forEach((k, value) {
    if (k is! String) throw FormatException('$what has a non-text key');
    out[k] = value;
  });
  return out;
}

List<Object?> _asList(Object? v, String what) {
  if (v is! List) throw FormatException('$what is not a list');
  return v.cast<Object?>();
}

String _str(Map<String, Object?> m, String k) {
  final v = m[k];
  if (v is! String) throw FormatException('"$k" is missing or not text');
  return v;
}

int _int(Map<String, Object?> m, String k) {
  final v = m[k];
  if (v is! int) throw FormatException('"$k" is missing or not a whole number');
  return v;
}

Map<String, Object?>? _optMap(Map<String, Object?> m, String k) {
  final v = m[k];
  return v == null ? null : _asMap(v, k);
}

/// Strict readers shared with the registry codec.
Map<String, Object?> asStrictMap(Object? v, String what) => _asMap(v, what);
String readStr(Map<String, Object?> m, String k) => _str(m, k);
int readInt(Map<String, Object?> m, String k) => _int(m, k);
