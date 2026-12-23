import 'package:test/test.dart';
import 'package:durable_ops/src/durable/canonical_json.dart';
import 'package:durable_ops/src/durable/op_stamp.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/stamp_probe.dart';

import 'durable_test_support.dart';

// Regression tests for evidence verification (superseded evidence, reserved names, missing
// preconditions).

const _before = {'qty': 10};
const _after = {'qty': 8};
const _third = {'qty': 5};
const _fourth = {'qty': 1};

/// A directory the test controls completely.
class _FakeDirectory implements OperationDirectory {
  _FakeDirectory(this.byId);
  final Map<String, OperationFacts> byId;
  @override
  Future<OperationFacts?> facts(String tenantId, String opId) async =>
      byId[opId];
  @override
  Future<List<OperationFacts>> targeting(
          String tenantId, String box, String recordKey) async =>
      const <OperationFacts>[];
}

void main() {
  late DurableHarness h;
  late StampProbe probe;
  const ctx =
      ProbeContext.attested(writersAccountedFor: true, boxVerified: true);

  setUp(() async {
    h = DurableHarness();
    await h.start();
    probe = StampProbe(JournalOperationDirectory(h.journal));
  });
  tearDown(() => h.dispose());

  EffectManifestEntry edit(Map<String, Object?> from, Map<String, Object?> to,
          {String box = 'inventory_box', String key = 'p1'}) =>
      EffectManifestEntry(
          effectId: 'stock',
          kind: EffectKind.editRecord,
          box: box,
          recordKey: key,
          beforeImage: from,
          afterImage: to);

  Future<JournalEntry> accept(String opId, EffectManifestEntry e) async {
    await h.journal
        .accept(request(opId: opId, manifest: [e], payload: {'o': opId}));
    return (await h.journal.read('t1', opId))!.entry!;
  }

  RecordObservation present(Map<String, Object?> image, Map<String, int> st) =>
      RecordObservation.present(
          imageHash: effectImageHash(image), stamps: OpStamps.of(st));

  Future<StampVerdict> verdict(
          JournalEntry e, EffectManifestEntry eff, RecordObservation o,
          [ProbeContext c = ctx]) async =>
      (await probe.assess(entry: e, effect: eff, observed: o, context: c))
          .verdict;

  group('A. superseded needs the stored image to be the later operation\'s',
      () {
    test('a later stamp with the OLD image stored is unverifiable', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final b = await accept('op-0002', edit(_after, _third));
      // The record still holds op-1's image although op-2's stamp is on it.
      expect(
          await verdict(
              a,
              edit(_before, _after),
              present(
                  _after, {'op-0001': a.intent.seq, 'op-0002': b.intent.seq})),
          StampVerdict.unverifiable);
    });

    test('an image that is nobody\'s is unverifiable', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final b = await accept('op-0002', edit(_after, _third));
      expect(
          await verdict(
              a,
              edit(_before, _after),
              present({'qty': 99},
                  {'op-0001': a.intent.seq, 'op-0002': b.intent.seq})),
          StampVerdict.unverifiable);
    });

    test(
        'with several later operations only the NEWEST one explains the '
        'image', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final b = await accept('op-0002', edit(_after, _third));
      final c = await accept('op-0003', edit(_third, _fourth));
      final stamps = {
        'op-0001': a.intent.seq,
        'op-0002': b.intent.seq,
        'op-0003': c.intent.seq
      };
      expect(await verdict(a, edit(_before, _after), present(_third, stamps)),
          StampVerdict.unverifiable,
          reason: "op-2's image is not the newest operation's");
      expect(await verdict(a, edit(_before, _after), present(_fourth, stamps)),
          StampVerdict.superseded);
    });

    test(
        'a later operation on a DIFFERENT box with the same key is not the '
        'same record', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final b = await accept('op-0002', edit(_after, _third, box: 'other_box'));
      expect(
          await verdict(
              a,
              edit(_before, _after),
              present(
                  _third, {'op-0001': a.intent.seq, 'op-0002': b.intent.seq})),
          StampVerdict.unverifiable);
    });

    test('a later create with no usable after-image cannot supersede',
        () async {
      final a = await accept('op-0001', edit(_before, _after));
      final noImage = EffectManifestEntry(
          effectId: 'make',
          kind: EffectKind.createRecord,
          box: 'inventory_box',
          recordKey: 'p1');
      final b = await accept('op-0002', noImage);
      expect(
          await verdict(
              a,
              edit(_before, _after),
              present(
                  _third, {'op-0001': a.intent.seq, 'op-0002': b.intent.seq})),
          StampVerdict.unverifiable);
    });

    test(
        'a later DELETE operation with the record still present cannot '
        'supersede', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final del = EffectManifestEntry(
          effectId: 'del',
          kind: EffectKind.deleteRecord,
          box: 'inventory_box',
          recordKey: 'p1',
          beforeImage: _after);
      final b = await accept('op-0002', del);
      expect(
          await verdict(
              a,
              edit(_before, _after),
              present(
                  _after, {'op-0001': a.intent.seq, 'op-0002': b.intent.seq})),
          StampVerdict.unverifiable);
    });

    test(
        'a logical deletion by an operation that is NOT the newest is '
        'unverifiable', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final b = await accept('op-0002', edit(_after, _third));
      final del = LogicalDeletion(
          opId: 'op-0001', seq: a.intent.seq, beforeImageHash: 'x');
      // Deleted by op-1 itself while op-2 is later: not a supersession of op-1.
      expect(
          await verdict(
              a,
              edit(_before, _after),
              RecordObservation.logicallyDeleted(
                  deletion: del,
                  stamps: OpStamps.of(
                      {'op-0001': a.intent.seq, 'op-0002': b.intent.seq}))),
          StampVerdict.unverifiable);
    });

    test(
        'later operations that are reversed or storage_blocked, or that name '
        'the record twice, cannot supersede', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final target = OperationFacts.targetKey('inventory_box', 'p1');
      OperationFacts later(OperationState s, {Set<String> amb = const {}}) =>
          OperationFacts(
              opId: 'op-0002',
              seq: a.intent.seq + 1,
              state: s,
              targets: {target: EffectKind.editRecord},
              afterImageHashes: {target: manifestImageHash(_third)},
              ambiguousTargets: amb);
      final obs = present(
          _third, {'op-0001': a.intent.seq, 'op-0002': a.intent.seq + 1});
      for (final bad in [
        later(OperationState.reversed),
        later(OperationState.storageBlocked),
        later(OperationState.needsReview),
        later(OperationState.accepted, amb: {target}),
      ]) {
        final p = StampProbe(_FakeDirectory({'op-0002': bad}));
        expect(await verdict0(p, a, edit(_before, _after), obs),
            StampVerdict.unverifiable,
            reason: bad.state.wire);
      }
      // Control: the same facts in a good state DO supersede.
      final ok = StampProbe(
          _FakeDirectory({'op-0002': later(OperationState.applied)}));
      expect(await verdict0(ok, a, edit(_before, _after), obs),
          StampVerdict.superseded);
    });

    test(
        'a later operation that is only accepted CAN supersede when its '
        'stamp and frozen image are on the record (the stamp is the effect '
        'evidence)', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final b = await accept('op-0002', edit(_after, _third));
      expect(
          await verdict(
              a,
              edit(_before, _after),
              present(
                  _third, {'op-0001': a.intent.seq, 'op-0002': b.intent.seq})),
          StampVerdict.superseded);
    });
  });

  group('B. reserved names', () {
    test(
        'only the top level is stripped: nested fields with reserved names '
        'stay in the hash', () {
      expect(
          effectImageHash({
            'a': {'deleted': true}
          }),
          isNot(effectImageHash({
            'a': {'deleted': false}
          })));
      expect(
          effectImageHash({
            'a': {'opId': 'x1'}
          }),
          isNot(effectImageHash({
            'a': {'opId': 'x2'}
          })));
      expect(
          effectImageHash({
            'items': [
              {'opStamps': 1}
            ]
          }),
          isNot(effectImageHash({
            'items': [
              {'opStamps': 2}
            ]
          })));
    });

    test(
        'a business field named like evidence fails closed instead of '
        'vanishing', () {
      for (final bad in <Map<String, Object?>>[
        {'qty': 1, 'deleted': true},
        {'qty': 1, 'deleted': 1},
        {'qty': 1, 'opId': 42},
        {'qty': 1, 'opId': 'has/slash'},
        {'qty': 1, 'opStamps': 'x'},
        {
          'qty': 1,
          'opStamps': {'op-1': 'three'}
        },
        {
          'qty': 1,
          'deleted': {'opId': 'op-1'}
        },
      ]) {
        expect(
            () => effectImageHash(bad), throwsA(isA<ReservedFieldCollision>()),
            reason: '$bad');
      }
    });

    test('real evidence is stripped and null evidence is allowed', () {
      final base = {'qty': 1};
      final stamped = {
        'qty': 1,
        'opStamps': {'op-1': 2},
        'opId': 'op-1',
        'deleted': {'opId': 'op-2', 'seq': 3, 'beforeImageHash': 'h'},
      };
      expect(effectImageHash(stamped), effectImageHash(base));
      expect(effectImageHash({'qty': 1, 'deleted': null, 'opId': null}),
          effectImageHash(base));
    });

    test('a manifest image may not contain a reserved name at all', () {
      for (final k in ['opStamps', 'opId', 'deleted']) {
        expect(() => manifestImageHash({'qty': 1, k: null}),
            throwsA(isA<ReservedFieldCollision>()));
      }
      expect(manifestImageHash(_after), canonicalHash(_after));
    });

    test('unsupported values fail closed (an exception, never a hash)', () {
      expect(
          () => effectImageHash({'when': DateTime(2026)}), throwsA(anything));
      expect(() => manifestImageHash({'n': double.nan}), throwsA(anything));
    });

    test(
        'an effect whose manifest image has a reserved name is '
        'unverifiable, never applied', () async {
      final bad = EffectManifestEntry(
          effectId: 'stock',
          kind: EffectKind.editRecord,
          box: 'inventory_box',
          recordKey: 'p1',
          beforeImage: _before,
          afterImage: {'qty': 8, 'deleted': null});
      final a = await accept('op-0001', bad);
      expect(await verdict(a, bad, present(_after, {'op-0001': a.intent.seq})),
          StampVerdict.unverifiable);
    });

    test(
        'a later operation whose after-image has a reserved name cannot '
        'supersede', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final badLater = edit(_after, {'qty': 5, 'opId': null});
      final b = await accept('op-0002', badLater);
      expect(
          await verdict(
              a,
              edit(_before, _after),
              present(
                  _third, {'op-0001': a.intent.seq, 'op-0002': b.intent.seq})),
          StampVerdict.unverifiable);
    });
  });

  group('C. missing needs authoritative context', () {
    test('the default context asserts nothing: missing is impossible',
        () async {
      final a = await accept('op-0001', edit(_before, _after));
      expect(
          await verdict(a, edit(_before, _after), present(_before, {}),
              const ProbeContext.unverified()),
          StampVerdict.unverifiable);
      final c = EffectManifestEntry(
          effectId: 'make',
          kind: EffectKind.createRecord,
          box: 'inventory_box',
          recordKey: 'p2',
          afterImage: _after);
      final cc = await accept('op-0002', c);
      expect(
          await verdict(cc, c, RecordObservation.absent(),
              const ProbeContext.unverified()),
          StampVerdict.unverifiable);
    });

    test(
        'a later operation accepted AFTER the observation was taken blocks '
        'a missing verdict (stale observation)', () async {
      final a = await accept('op-0001', edit(_before, _after));
      final observed = present(_before, {}); // taken now
      await accept('op-0002', edit(_after, _third)); // arrives afterwards
      expect(await verdict(a, edit(_before, _after), observed),
          StampVerdict.unverifiable);
    });

    test('a closed operation is never reported missing', () async {
      final a = await accept('op-0001', edit(_before, _after));
      for (final to in [OperationState.applied, OperationState.closed]) {
        final intent = (await h.journal.read('t1', 'op-0001'))!.entry!.intent;
        await h.journal
            .transition('t1', 'op-0001', to, evidence: evidenceFor(intent));
      }
      final closed = (await h.journal.read('t1', 'op-0001'))!.entry!;
      expect(a.state, OperationState.accepted);
      expect(await verdict(closed, edit(_before, _after), present(_before, {})),
          StampVerdict.unverifiable);
    });

    test('a journal that cannot be read completely never yields missing',
        () async {
      final a = await accept('op-0001', edit(_before, _after));
      await (await h.journalBox()).put('t1/op-bad', 'garbage');
      expect(await verdict(a, edit(_before, _after), present(_before, {})),
          StampVerdict.unverifiable);
    });

    test('an earlier unresolved operation on the record blocks missing',
        () async {
      await accept('op-0001', edit(_third, _before));
      final b = await accept('op-0002', edit(_before, _after));
      expect(await verdict(b, edit(_before, _after), present(_before, {})),
          StampVerdict.unverifiable);
    });
  });
}

Future<StampVerdict> verdict0(StampProbe p, JournalEntry e,
        EffectManifestEntry eff, RecordObservation o) async =>
    (await p.assess(
            entry: e,
            effect: eff,
            observed: o,
            context: const ProbeContext.attested(
                writersAccountedFor: true, boxVerified: true)))
        .verdict;
