import 'package:test/test.dart';
import 'package:durable_ops/src/durable/op_stamp.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/recovery_engine.dart';
import 'package:durable_ops/src/durable/stamp_probe.dart';

import 'durable_test_support.dart';

const _before = {'qty': 10};
const _after = {'qty': 8};
const _third = {'qty': 5};

String _h(Map<String, Object?> image) => effectImageHash(image);

void main() {
  late DurableHarness h;
  late StampProbe probe;

  const verified =
      ProbeContext.attested(writersAccountedFor: true, boxVerified: true);
  const unaccounted =
      ProbeContext.attested(writersAccountedFor: false, boxVerified: true);
  const unverifiedBox =
      ProbeContext.attested(writersAccountedFor: true, boxVerified: false);

  setUp(() async {
    h = DurableHarness();
    await h.start();
    probe = StampProbe(JournalOperationDirectory(h.journal));
  });
  tearDown(() => h.dispose());

  EffectManifestEntry edit({
    Map<String, Object?> before = _before,
    Map<String, Object?> after = _after,
    String key = 'p1',
  }) =>
      EffectManifestEntry(
          effectId: 'stock',
          kind: EffectKind.editRecord,
          box: 'inventory_box',
          recordKey: key,
          beforeImage: before,
          afterImage: after);

  EffectManifestEntry create({Map<String, Object?> after = _after}) =>
      EffectManifestEntry(
          effectId: 'make',
          kind: EffectKind.createRecord,
          box: 'inventory_box',
          recordKey: 'p1',
          afterImage: after);

  EffectManifestEntry delete({Map<String, Object?> before = _before}) =>
      EffectManifestEntry(
          effectId: 'del',
          kind: EffectKind.deleteRecord,
          box: 'inventory_box',
          recordKey: 'p1',
          beforeImage: before);

  Future<JournalEntry> accept(String opId, EffectManifestEntry effect,
      {String tenant = 't1'}) async {
    await h.journal.accept(request(
        tenant: tenant, opId: opId, manifest: [effect], payload: {'o': opId}));
    return (await h.journal.read(tenant, opId))!.entry!;
  }

  Future<void> close(String opId, {String tenant = 't1'}) async {
    for (final to in [OperationState.applied, OperationState.closed]) {
      final intent = (await h.journal.read(tenant, opId))!.entry!.intent;
      await h.journal
          .transition(tenant, opId, to, evidence: evidenceFor(intent));
    }
  }

  Future<StampAssessment> assess(
          JournalEntry e, EffectManifestEntry effect, RecordObservation o,
          [ProbeContext c = verified]) =>
      probe.assess(entry: e, effect: effect, observed: o, context: c);

  RecordObservation present(Map<String, Object?> image, OpStamps stamps,
          {String? createdBy}) =>
      RecordObservation.present(
          imageHash: _h(image), stamps: stamps, createdByOpId: createdBy);

  group('applied', () {
    test('own stamp at the journal sequence and the exact after-image',
        () async {
      final e = await accept('op-0001', edit());
      final r = await assess(
          e, edit(), present(_after, OpStamps.of({'op-0001': e.intent.seq})));
      expect(r.verdict, StampVerdict.applied);
      expect(r.evidence, isNotEmpty);
    });

    test('evidence fields in the image do not matter', () async {
      final e = await accept('op-0001', edit());
      final withNoise = RecordObservation.present(
          imageHash: effectImageHash({
            ..._after,
            'opStamps': {'op-9': 1}
          }),
          stamps: OpStamps.of({'op-0001': e.intent.seq}));
      expect(
          (await assess(e, edit(), withNoise)).verdict, StampVerdict.applied);
    });

    test('a wrong stamp sequence is unverifiable, never applied', () async {
      final e = await accept('op-0001', edit());
      final r = await assess(e, edit(),
          present(_after, OpStamps.of({'op-0001': e.intent.seq + 7})));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('own stamp but a different image, nobody later: unverifiable',
        () async {
      final e = await accept('op-0001', edit());
      final r = await assess(
          e, edit(), present(_third, OpStamps.of({'op-0001': e.intent.seq})));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('a create needs the creator identity too', () async {
      final e = await accept('op-0001', create());
      final stamps = OpStamps.of({'op-0001': e.intent.seq});
      expect(
          (await assess(
                  e, create(), present(_after, stamps, createdBy: 'op-0001')))
              .verdict,
          StampVerdict.applied);
      expect(
          (await assess(
                  e, create(), present(_after, stamps, createdBy: 'op-9')))
              .verdict,
          StampVerdict.unverifiable);
      expect((await assess(e, create(), present(_after, stamps))).verdict,
          StampVerdict.unverifiable);
    });

    test('an after-image with no stamp is never applied (erased stamp)',
        () async {
      final e = await accept('op-0001', edit());
      final r = await assess(e, edit(), present(_after, OpStamps.empty));
      expect(r.verdict, StampVerdict.unverifiable);
    });
  });

  group('superseded needs a validated later operation', () {
    Future<(JournalEntry, JournalEntry)> pair() async {
      final a = await accept('op-0001', edit());
      final b = await accept('op-0002', edit(before: _after, after: _third));
      return (a, b);
    }

    test('stamp of a later, accepted, same-record operation', () async {
      final (a, b) = await pair();
      final stamps =
          OpStamps.of({'op-0001': a.intent.seq, 'op-0002': b.intent.seq});
      final r = await assess(a, edit(), present(_third, stamps));
      expect(r.verdict, StampVerdict.superseded);
      expect(StampProbe.toEffectProbe('stock', r).status,
          EffectStatus.missingSuperseded);
    });

    test('our stamp erased but a validated later stamp remains', () async {
      final (a, b) = await pair();
      final r = await assess(
          a, edit(), present(_third, OpStamps.of({'op-0002': b.intent.seq})));
      expect(r.verdict, StampVerdict.superseded);
    });

    test('a later sequence alone is not enough: not in the journal', () async {
      final a = await accept('op-0001', edit());
      final r = await assess(
          a,
          edit(),
          present(
              _third, OpStamps.of({'op-0001': a.intent.seq, 'op-ghost': 99})));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('stamp sequence disagrees with the journal', () async {
      final (a, b) = await pair();
      final r = await assess(
          a,
          edit(),
          present(
              _third,
              OpStamps.of(
                  {'op-0001': a.intent.seq, 'op-0002': b.intent.seq + 5})));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('the later operation does not target this record', () async {
      final a = await accept('op-0001', edit());
      final b = await accept('op-0002', edit(key: 'other'));
      final r = await assess(
          a,
          edit(),
          present(_third,
              OpStamps.of({'op-0001': a.intent.seq, 'op-0002': b.intent.seq})));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('the later operation is in needs_review', () async {
      final (a, b) = await pair();
      await h.journal.transition('t1', 'op-0002', OperationState.needsReview,
          reason: 'test');
      final r = await assess(
          a,
          edit(),
          present(_third,
              OpStamps.of({'op-0001': a.intent.seq, 'op-0002': b.intent.seq})));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('a same-named operation of another tenant is not accepted evidence',
        () async {
      final a = await accept('op-0001', edit());
      final other = await accept('op-0002', edit(before: _after, after: _third),
          tenant: 't2');
      final r = await assess(
          a,
          edit(),
          present(
              _third,
              OpStamps.of(
                  {'op-0001': a.intent.seq, 'op-0002': other.intent.seq})));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('every later stamp must validate, not just one', () async {
      final (a, b) = await pair();
      final r = await assess(
          a,
          edit(),
          present(
              _third,
              OpStamps.of({
                'op-0001': a.intent.seq,
                'op-0002': b.intent.seq,
                'op-ghost': 99,
              })));
      expect(r.verdict, StampVerdict.unverifiable);
    });
  });

  group('missing needs positive proof', () {
    test('before-image, no stamp, all writers accounted for', () async {
      final e = await accept('op-0001', edit());
      final r = await assess(e, edit(), present(_before, OpStamps.empty));
      expect(r.verdict, StampVerdict.missing);
      expect(StampProbe.toEffectProbe('stock', r).status, EffectStatus.missing);
    });

    test('writers not accounted for: unverifiable', () async {
      final e = await accept('op-0001', edit());
      final r = await assess(
          e, edit(), present(_before, OpStamps.empty), unaccounted);
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('box not verified: unverifiable', () async {
      final e = await accept('op-0001', edit());
      final r = await assess(
          e, edit(), present(_before, OpStamps.empty), unverifiedBox);
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test(
        'a later operation targeting the record blocks it (it could have '
        'applied and been reversed)', () async {
      final e = await accept('op-0001', edit());
      await accept('op-0002', edit(before: _after, after: _third));
      final r = await assess(e, edit(), present(_before, OpStamps.empty));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('an earlier unclosed operation blocks it; a closed one does not',
        () async {
      await accept('op-0001', edit(before: _third, after: _before));
      final e = await accept('op-0002', edit());
      var r = await assess(e, edit(), present(_before, OpStamps.empty));
      expect(r.verdict, StampVerdict.unverifiable);
      await close('op-0001');
      r = await assess(e, edit(), present(_before, OpStamps.empty));
      expect(r.verdict, StampVerdict.missing);
    });

    test('an unreadable journal record makes the answer unverifiable',
        () async {
      final e = await accept('op-0001', edit());
      final jbox = await h.journalBox();
      await jbox.put('t1/op-bad', 'not a journal record');
      final r = await assess(e, edit(), present(_before, OpStamps.empty));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('an image matching neither before nor after: unverifiable', () async {
      final e = await accept('op-0001', edit());
      final r = await assess(e, edit(), present(_third, OpStamps.empty));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('absent create: missing only with proof; absent edit: never missing',
        () async {
      final c = await accept('op-0001', create());
      expect((await assess(c, create(), RecordObservation.absent())).verdict,
          StampVerdict.missing);
      expect(
          (await assess(c, create(), RecordObservation.absent(), unaccounted))
              .verdict,
          StampVerdict.unverifiable);
      final e = await accept('op-0002', edit(key: 'p2'));
      expect(
          (await assess(e, edit(key: 'p2'), RecordObservation.absent()))
              .verdict,
          StampVerdict.unverifiable);
    });

    test(
        'a present record with a create effect but no stamp is not '
        'missing (somebody else made it)', () async {
      final c = await accept('op-0001', create());
      expect(
          (await assess(c, create(), present(_after, OpStamps.empty))).verdict,
          StampVerdict.unverifiable);
    });
  });

  group('deletes', () {
    test('an absent record is never evidence of a delete', () async {
      final d = await accept('op-0001', delete());
      expect((await assess(d, delete(), RecordObservation.absent())).verdict,
          StampVerdict.unverifiable);
    });

    test('a still-present before-image can be missing, with proof', () async {
      final d = await accept('op-0001', delete());
      expect(
          (await assess(d, delete(), present(_before, OpStamps.empty))).verdict,
          StampVerdict.missing);
      expect(
          (await assess(
                  d, delete(), present(_before, OpStamps.empty), unaccounted))
              .verdict,
          StampVerdict.unverifiable);
    });

    test('a present record that differs from the before-image', () async {
      final d = await accept('op-0001', delete());
      expect(
          (await assess(d, delete(), present(_third, OpStamps.empty))).verdict,
          StampVerdict.unverifiable);
    });

    test('a logical deletion naming this operation is applied', () async {
      final d = await accept('op-0001', delete());
      final del = LogicalDeletion(
          opId: 'op-0001', seq: d.intent.seq, beforeImageHash: _h(_before));
      final r = await assess(
          d,
          delete(),
          RecordObservation.logicallyDeleted(
              deletion: del, stamps: OpStamps.of({'op-0001': d.intent.seq})));
      expect(r.verdict, StampVerdict.applied);
    });

    test('a logical deletion that does not match is not applied', () async {
      final d = await accept('op-0001', delete());
      final wrongHash = LogicalDeletion(
          opId: 'op-0001', seq: d.intent.seq, beforeImageHash: _h(_third));
      final stamps = OpStamps.of({'op-0001': d.intent.seq});
      expect(
          (await assess(
                  d,
                  delete(),
                  RecordObservation.logicallyDeleted(
                      deletion: wrongHash, stamps: stamps)))
              .verdict,
          StampVerdict.unverifiable);
      final noStamp = LogicalDeletion(
          opId: 'op-0001', seq: d.intent.seq, beforeImageHash: _h(_before));
      expect(
          (await assess(
                  d,
                  delete(),
                  RecordObservation.logicallyDeleted(
                      deletion: noStamp, stamps: OpStamps.empty)))
              .verdict,
          StampVerdict.unverifiable);
    });

    test('a deletion by a validated later operation supersedes an edit',
        () async {
      final a = await accept('op-0001', edit());
      final b = await accept('op-0002', delete(before: _after));
      final del = LogicalDeletion(
          opId: 'op-0002', seq: b.intent.seq, beforeImageHash: _h(_after));
      final r = await assess(
          a,
          edit(),
          RecordObservation.logicallyDeleted(
              deletion: del,
              stamps: OpStamps.of(
                  {'op-0001': a.intent.seq, 'op-0002': b.intent.seq})));
      expect(r.verdict, StampVerdict.superseded);
    });

    test('a deletion by an unknown operation is unverifiable', () async {
      final a = await accept('op-0001', edit());
      final del =
          LogicalDeletion(opId: 'op-ghost', seq: 99, beforeImageHash: 'x');
      final r = await assess(
          a,
          edit(),
          RecordObservation.logicallyDeleted(
              deletion: del, stamps: OpStamps.of({'op-ghost': 99})));
      expect(r.verdict, StampVerdict.unverifiable);
    });
  });

  group('everything else is unverifiable', () {
    test('an unreadable record', () async {
      final e = await accept('op-0001', edit());
      final r = await assess(e, edit(), RecordObservation.unreadable('bad'));
      expect(r.verdict, StampVerdict.unverifiable);
    });

    test('consumeNumber and other effects have no stamp contract', () async {
      var n = 0;
      for (final kind in [EffectKind.consumeNumber, EffectKind.other]) {
        n++;
        final eff = EffectManifestEntry(
            effectId: 'x', kind: kind, box: 'b', recordKey: 'k');
        final id = 'op-kind$n';
        await h.journal
            .accept(request(opId: id, manifest: [eff], payload: {'k': n}));
        final e = (await h.journal.read('t1', id))!.entry!;
        final r = await assess(e, eff, present(_after, OpStamps.empty));
        expect(r.verdict, StampVerdict.unverifiable, reason: kind.wire);
      }
    });

    test('unverifiable maps to the engine status unknown', () {
      final p = StampProbe.toEffectProbe(
          'x', const StampAssessment(StampVerdict.unverifiable, 'because'));
      expect(p.status, EffectStatus.unknown);
    });

    test('applied maps to present with non-empty detail', () {
      final p = StampProbe.toEffectProbe('x',
          const StampAssessment(StampVerdict.applied, 'why', 'stamp:op@1'));
      expect(p.status, EffectStatus.present);
      expect(p.detail, isNotEmpty);
    });
  });
}
