import 'package:test/test.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/operation_registry.dart';
import 'package:durable_ops/src/durable/reversal_contract.dart';

import 'durable_test_support.dart';

JournalEntry entryFor(OperationRequest r,
        {OperationState state = OperationState.closed}) =>
    JournalEntry(
      intent: buildIntent(r, seq: 1, createdAtMs: 1),
      state: state,
      stateVersion: 3,
      updatedAtMs: 2,
      reason: state.isUnresolved ? 'r' : null,
    );

EffectManifestEntry fx(String id, EffectKind kind,
        {Map<String, Object?>? before, Map<String, Object?>? after}) =>
    EffectManifestEntry(
        effectId: id,
        kind: kind,
        box: 'b',
        recordKey: 'k-$id',
        beforeImage: before,
        afterImage: after);

void main() {
  test(
      'a fully described closed operation is eligible, and still requires '
      'the newest-stamp check', () {
    final e = entryFor(request(manifest: [
      fx('rec', EffectKind.createRecord),
      fx('stock', EffectKind.editRecord,
          before: {'qty': 10}, after: {'qty': 8}),
      fx('gone', EffectKind.deleteRecord, before: {'id': 'x', 'v': 1}),
      fx('no', EffectKind.consumeNumber),
    ]));
    final r = evaluateReversal(e);
    expect(r.reasons, isEmpty);
    expect(r.eligible, isTrue);
    expect(r.requiresNewestStampCheck, isTrue);
  });

  test(
      'a needs_review operation is refused unless every effect is proven '
      'present', () {
    final e = entryFor(request(), state: OperationState.needsReview);
    expect(evaluateReversal(e).eligible, isFalse);
    expect(evaluateReversal(e, effectPresenceProven: true).eligible, isTrue,
        reason: 'proof plus complete before-images');
    final partial = entryFor(
        request(manifest: [
          EffectManifestEntry(
              effectId: 'stock',
              kind: EffectKind.editRecord,
              box: 'inventory_box',
              recordKey: 'p1'),
        ]),
        state: OperationState.needsReview);
    expect(
        evaluateReversal(partial, effectPresenceProven: true).eligible, isFalse,
        reason: 'proof of presence does not replace the before-image');
  });

  test(
      'accepted, applied, blocked and reversed operations are not '
      'reversible', () {
    for (final s in [
      OperationState.accepted,
      OperationState.applied,
      OperationState.storageBlocked,
      OperationState.reversed,
    ]) {
      final r = evaluateReversal(entryFor(request(), state: s));
      expect(r.eligible, isFalse, reason: s.wire);
    }
  });

  test('an edit without a complete before-image is refused (condition 5)', () {
    final e = entryFor(request(manifest: [
      fx('stock', EffectKind.editRecord, after: {'qty': 8}),
    ]));
    final r = evaluateReversal(e);
    expect(r.eligible, isFalse);
    expect(r.reasons.single, contains('before-image'));
    final empty = entryFor(request(manifest: [
      fx('stock', EffectKind.editRecord, before: {}, after: {'qty': 8}),
    ]));
    expect(evaluateReversal(empty).eligible, isFalse);
  });

  test('an edit without an after-image is refused', () {
    final e = entryFor(request(manifest: [
      fx('stock', EffectKind.editRecord, before: {'qty': 10}),
    ]));
    expect(evaluateReversal(e).reasons.single, contains('after-image'));
  });

  test('a deleted or converted record needs its complete image', () {
    final e = entryFor(request(manifest: [
      fx('held', EffectKind.deleteRecord),
    ]));
    expect(evaluateReversal(e).reasons.single, contains('record image'));
  });

  test('other effects need a before-image', () {
    final e = entryFor(request(manifest: [fx('x', EffectKind.other)]));
    expect(evaluateReversal(e).eligible, isFalse);
  });

  test('the operation type decides what "complete" means', () {
    final e = entryFor(request(manifest: [
      fx('stock', EffectKind.editRecord,
          before: {'qty': 10}, after: {'qty': 8}),
    ]));
    final strict = evaluateReversal(e,
        isImageComplete: (effect, image) => image.containsKey('avgCost'));
    expect(strict.eligible, isFalse);
    final ok = evaluateReversal(e,
        isImageComplete: (effect, image) => image.containsKey('qty'));
    expect(ok.eligible, isTrue);
  });

  test(
      'a reversal cannot be reversed; an operation with a claim or a '
      'reversal is refused; an empty manifest is refused', () {
    final rev = entryFor(request(opId: 'rev-0001', reverses: 'op-0001'));
    expect(evaluateReversal(rev).reasons.first, contains('cannot be reversed'));

    final base = entryFor(request());
    const claimed = RegistryRecord(
        tenantId: 't1',
        opId: 'op-0001',
        opType: 'sale',
        payloadHash: 'h',
        state: OperationState.closed,
        reversalClaimOpId: 'rev-0001');
    expect(evaluateReversal(base, registry: claimed).eligible, isFalse);
    const reversed = RegistryRecord(
        tenantId: 't1',
        opId: 'op-0001',
        opType: 'sale',
        payloadHash: 'h',
        state: OperationState.closed,
        reversedByOpId: 'rev-0001');
    expect(evaluateReversal(base, registry: reversed).eligible, isFalse);

    expect(evaluateReversal(entryFor(request(manifest: const []))).eligible,
        isFalse);
  });

  test('every reason is listed, not just the first', () {
    final e = entryFor(
        request(manifest: [
          fx('a', EffectKind.editRecord),
          fx('b', EffectKind.deleteRecord),
        ]),
        state: OperationState.accepted);
    expect(evaluateReversal(e).reasons.length, greaterThanOrEqualTo(4));
  });
}
