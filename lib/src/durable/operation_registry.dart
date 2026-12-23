import 'dart:convert';

import 'package:durable_ops/src/durable/operation_models.dart';

/// The permanent tombstone of an operation: enough to refuse a second
/// execution under the same id, whatever happens to the journal body.
///
/// NEVER PRUNED. There is deliberately no delete or expiry in this class or
/// anywhere else: duplicate protection must not depend on how long ago the
/// first submission was. Growth is measured, not trimmed.
class RegistryRecord {
  const RegistryRecord({
    required this.tenantId,
    required this.opId,
    required this.opType,
    required this.payloadHash,
    required this.state,
    this.closedAtMs,
    this.reversesOpId,
    this.reversalClaimOpId,
    this.reversedByOpId,
  });

  final String tenantId;
  final String opId;
  final String opType;
  final String payloadHash;
  final OperationState state;
  final int? closedAtMs;

  /// Set on a reversal: the operation it reverses.
  final String? reversesOpId;

  /// Set on an original: the ONE reversal that has claimed it (at accept).
  final String? reversalClaimOpId;

  /// Set on an original once its reversal has closed.
  final String? reversedByOpId;

  String get key => operationKey(tenantId, opId);

  RegistryRecord copyWith({
    OperationState? state,
    int? closedAtMs,
    String? reversalClaimOpId,
    String? reversedByOpId,
  }) =>
      RegistryRecord(
        tenantId: tenantId,
        opId: opId,
        opType: opType,
        payloadHash: payloadHash,
        state: state ?? this.state,
        closedAtMs: closedAtMs ?? this.closedAtMs,
        reversesOpId: reversesOpId,
        reversalClaimOpId: reversalClaimOpId ?? this.reversalClaimOpId,
        reversedByOpId: reversedByOpId ?? this.reversedByOpId,
      );
}

class RegistryRead {
  const RegistryRead.ok(RegistryRecord this.record) : problem = null;
  const RegistryRead.bad(RecordProblem this.problem) : record = null;
  final RegistryRecord? record;
  final RecordProblem? problem;
}

class RegistryCodec {
  static const int currentVersion = 1;
  static const Set<int> supportedVersions = {1};

  static String encode(RegistryRecord r) => jsonEncode(<String, Object?>{
        'v': currentVersion,
        'tenantId': r.tenantId,
        'opId': r.opId,
        'opType': r.opType,
        'payloadHash': r.payloadHash,
        'state': r.state.wire,
        'closedAtMs': r.closedAtMs,
        'reversesOpId': r.reversesOpId,
        'reversalClaimOpId': r.reversalClaimOpId,
        'reversedByOpId': r.reversedByOpId,
      });

  static RegistryRead decode(String key, Object? raw) {
    if (raw is! String) {
      return RegistryRead.bad(
          RecordProblem(ProblemKind.malformed, key, 'value is not text'));
    }
    try {
      final m = asStrictMap(jsonDecode(raw), 'registry record');
      final v = m['v'];
      if (v is! int) {
        return RegistryRead.bad(RecordProblem(
            ProblemKind.malformed, key, 'missing or invalid version'));
      }
      if (!supportedVersions.contains(v)) {
        return RegistryRead.bad(RecordProblem(
            ProblemKind.unsupportedVersion, key, 'record version $v'));
      }
      final state = OperationState.parse(m['state']);
      if (state == null) {
        return RegistryRead.bad(RecordProblem(
            ProblemKind.unknownState, key, 'state ${m['state']}'));
      }
      final r = RegistryRecord(
        tenantId: readStr(m, 'tenantId'),
        opId: readStr(m, 'opId'),
        opType: readStr(m, 'opType'),
        payloadHash: readStr(m, 'payloadHash'),
        state: state,
        closedAtMs: m['closedAtMs'] as int?,
        reversesOpId: m['reversesOpId'] as String?,
        reversalClaimOpId: m['reversalClaimOpId'] as String?,
        reversedByOpId: m['reversedByOpId'] as String?,
      );
      if (r.key != key) {
        return RegistryRead.bad(RecordProblem(
            ProblemKind.tenantMismatch, key, 'record says ${r.key}'));
      }
      return RegistryRead.ok(r);
    } catch (e) {
      return RegistryRead.bad(
          RecordProblem(ProblemKind.malformed, key, '${e.runtimeType}: $e'));
    }
  }
}
