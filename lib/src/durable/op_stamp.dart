import 'package:durable_ops/src/durable/canonical_json.dart';
import 'package:durable_ops/src/durable/operation_models.dart';

// PERSISTENT OPERATION STAMPS
// ---------------------------------------------
// A stamp says "operation X, which was accepted at sequence N, wrote this
// value". It is stored INSIDE the value it describes, so the value and its
// evidence are one Hive value. Application adapters must preserve these
// fields on every write. These are not in-memory write-verification counters.
//
// Stored shape: a Map<String,int> (operation id -> sequence). Only Hive
// primitives are used, so an OLDER app can still READ such a record. That is
// backward readability and nothing more. An older app that rewrites the
// record drops the stamps; applications must enforce writer compatibility.

/// Stored stamp data that is not in the exact shape.
class MalformedStamp implements Exception {
  const MalformedStamp(this.message);
  final String message;
  @override
  String toString() => 'MalformedStamp: $message';
}

/// The same operation is already stamped with a different sequence.
class StampConflict implements Exception {
  const StampConflict(this.message);
  final String message;
  @override
  String toString() => 'StampConflict: $message';
}

/// Above this many stamps on one record the eventual hold mechanism must be
/// raised by the application. This package only exposes the threshold.
const int stampCountHoldThreshold = 64;

/// Keys of a record image that carry evidence, not business data. They are
/// removed before an image is hashed, so a stamp never changes the hash of the
/// value it stamps.
const Set<String> evidenceImageKeys = {'opStamps', 'opId', 'deleted'};

/// A business image uses a name reserved for evidence, or a reserved field
/// does not have the exact evidence shape. Fails closed: the caller treats
/// the effect as unverifiable.
class ReservedFieldCollision implements Exception {
  const ReservedFieldCollision(this.message);
  final String message;
  @override
  String toString() => 'ReservedFieldCollision: $message';
}

/// RESERVED-NAME CONTRACT. `opStamps`, `opId` and `deleted` are reserved at
/// the TOP LEVEL of a stored record for evidence. Nested objects are never
/// touched. A business entity that has its own field with one of these names
/// cannot be given stamps until that field is renamed.
///
/// Enforcement here: a stripped field must have exactly the evidence shape
/// (opStamps: valid stamp map, opId: valid id, deleted: valid logical
/// deletion; null is allowed for each). A business `deleted: true` or a
/// `opId: 42` therefore throws instead of silently disappearing from the
/// hash. A business `opId` that happens to be a valid id string cannot be
/// told from evidence; applications must refuse such entities.
void _requireEvidenceShape(String key, Object? value) {
  if (value == null) return;
  try {
    switch (key) {
      case 'opStamps':
        OpStamps.fromStored(value);
      case 'opId':
        if (value is! String) throw const MalformedStamp('opId is not text');
        requireValidId('opId', value);
      case 'deleted':
        LogicalDeletion.fromStored(value);
    }
  } on MalformedStamp catch (e) {
    throw ReservedFieldCollision(
        'reserved field "$key" is not evidence: ${e.message}');
  } on InvalidOperationId catch (e) {
    throw ReservedFieldCollision('reserved field "$key" is not evidence: $e');
  }
}

/// Hash of a STORED record image: the business fields only. Evidence fields
/// (validated, see above) are removed at the top level only.
String effectImageHash(Map<String, Object?> image) {
  final business = <String, Object?>{};
  for (final e in image.entries) {
    if (evidenceImageKeys.contains(e.key)) {
      _requireEvidenceShape(e.key, e.value);
    } else {
      business[e.key] = e.value;
    }
  }
  return canonicalHash(business);
}

/// Hash of an image written in an operation MANIFEST. A manifest image is the
/// complete business image: it may not contain a reserved name at all.
String manifestImageHash(Map<String, Object?> image) {
  for (final k in image.keys) {
    if (evidenceImageKeys.contains(k)) {
      throw ReservedFieldCollision(
          'a manifest image may not contain the reserved field "$k"');
    }
  }
  return canonicalHash(image);
}

void _checkStamp(String opId, int seq) {
  try {
    requireValidId('stamp operation id', opId);
  } on InvalidOperationId catch (e) {
    throw MalformedStamp(e.toString());
  }
  if (seq < 1) throw MalformedStamp('stamp sequence for $opId is $seq');
}

class OpStamps {
  OpStamps._(Map<String, int> map) : _map = Map<String, int>.unmodifiable(map);

  static final OpStamps empty = OpStamps._(const {});

  factory OpStamps.of(Map<String, int> map) {
    for (final e in map.entries) {
      _checkStamp(e.key, e.value);
    }
    return OpStamps._(Map<String, int>.of(map));
  }

  /// Reads what storage returned. Null means "no stamps". Any other shape
  /// than a map of valid operation ids to positive integers is refused.
  factory OpStamps.fromStored(Object? stored) {
    if (stored == null) return empty;
    if (stored is! Map) {
      throw MalformedStamp('stamps must be a map, found ${stored.runtimeType}');
    }
    final out = <String, int>{};
    for (final e in stored.entries) {
      final k = e.key;
      final v = e.value;
      if (k is! String || v is! int) {
        throw const MalformedStamp('stamps map String to int only');
      }
      _checkStamp(k, v);
      out[k] = v;
    }
    return OpStamps._(out);
  }

  final Map<String, int> _map;

  int get length => _map.length;
  bool get isEmpty => _map.isEmpty;
  bool get exceedsHoldThreshold => _map.length > stampCountHoldThreshold;
  Iterable<MapEntry<String, int>> get entries => _map.entries;
  int? seqOf(String opId) => _map[opId];

  /// A copy with one more stamp. Stamping the same operation again with the
  /// same sequence is a no-op; with another sequence it is a conflict.
  OpStamps withStamp(String opId, int seq) {
    _checkStamp(opId, seq);
    final existing = _map[opId];
    if (existing == seq) return this;
    if (existing != null) {
      throw StampConflict('$opId is already stamped at sequence $existing');
    }
    return OpStamps._({..._map, opId: seq});
  }

  /// A fresh, mutable map for the record that is about to be stored.
  Map<String, int> toStored() => Map<String, int>.of(_map);
}

/// A logical deletion: the record stays, marked as removed by one operation,
/// in the SAME value. Because the deleted state and the operation identity
/// are one value, this can prove that the deletion happened. Applications
/// must implement the logical deletion adapter; physical deletion is not proven.
class LogicalDeletion {
  LogicalDeletion({
    required this.opId,
    required this.seq,
    required this.beforeImageHash,
  }) {
    _checkStamp(opId, seq);
    if (beforeImageHash.isEmpty) {
      throw const MalformedStamp('a deletion needs the before-image hash');
    }
  }

  factory LogicalDeletion.fromStored(Object? stored) {
    if (stored is! Map) {
      throw const MalformedStamp('a deletion must be a map');
    }
    final opId = stored['opId'];
    final seq = stored['seq'];
    final hash = stored['beforeImageHash'];
    if (opId is! String || seq is! int || hash is! String) {
      throw const MalformedStamp('a deletion needs opId, seq and a hash');
    }
    return LogicalDeletion(opId: opId, seq: seq, beforeImageHash: hash);
  }

  final String opId;
  final int seq;
  final String beforeImageHash;

  Map<String, Object?> toStored() =>
      {'opId': opId, 'seq': seq, 'beforeImageHash': beforeImageHash};
}
