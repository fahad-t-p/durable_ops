import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:durable_ops/src/durable/durable_counters.dart';
import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/durable/operation_journal.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/reversal_contract.dart';
import 'package:durable_ops/src/services/local_write_locks.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

import 'durable_test_support.dart';

void main() {
  late DurableHarness h;

  setUp(() async {
    h = DurableHarness(reversalPolicies: {
      'sale': ReversalPolicy(isImageComplete: (e, i) => i.containsKey('qty')),
    });
    await h.start();
  });
  tearDown(() => h.dispose());

  Future<JournalEntry> entryOf(String tenant, String opId) async {
    final read = await h.journal.read(tenant, opId);
    expect(read, isNotNull, reason: 'no record for $tenant/$opId');
    expect(read!.entry, isNotNull, reason: '${read.problem}');
    return read.entry!;
  }

  /// A transition to applied/closed with the exact evidence the journal
  /// requires, read from the stored intent.
  Future<JournalEntry> moveTo(String tenant, String opId, OperationState to,
      {OperationState? expectedFrom}) async {
    // A missing or unreadable entry has no intent: let the journal report it.
    final intent = (await h.journal.read(tenant, opId))?.entry?.intent;
    return h.journal.transition(tenant, opId, to,
        expectedFrom: expectedFrom,
        evidence: intent == null ? null : evidenceFor(intent));
  }

  Future<void> close(String tenant, String opId) async {
    await moveTo(tenant, opId, OperationState.applied);
    await moveTo(tenant, opId, OperationState.closed);
  }

  group('operation identity and acceptance', () {
    test('the complete intent is stored and read back identically', () async {
      final req = request(obligations: [
        const CloudObligation(
            dataset: 'sales', recordId: 'op-0001', action: 'upsert')
      ]);
      final res = await h.journal.accept(req);
      expect(res.duplicate, isFalse);
      final e = await entryOf('t1', 'op-0001');
      expect(e.state, OperationState.accepted);
      expect(e.stateVersion, 1);
      expect(e.intent.seq, 1);
      expect(e.intent.payloadHash, req.payloadHash);
      expect(e.intent.payload, req.payload);
      expect(e.intent.manifest.map((m) => m.effectId), ['invoice', 'stock']);
      expect(e.intent.manifest[1].beforeImage, {'qty': 10});
      expect(e.intent.obligations.single.dataset, 'sales');
      final reg = (await h.journal.readRegistry('t1', 'op-0001'))!.record!;
      expect(reg.state, OperationState.accepted);
      expect(reg.payloadHash, req.payloadHash);
    });

    test('the accepted payload is immutable', () async {
      await h.journal.accept(request());
      final e = await entryOf('t1', 'op-0001');
      expect(() => e.intent.payload['total'] = 1, throwsUnsupportedError);
      expect(() => (e.intent.payload['items'] as List).add(3),
          throwsUnsupportedError);
    });

    test('identity survives a restart', () async {
      final first = await h.journal.accept(request());
      await h.restart();
      final e = await entryOf('t1', 'op-0001');
      expect(e.intent.seq, first.entry!.intent.seq);
      final again = await h.journal.accept(request());
      expect(again.duplicate, isTrue);
      expect(again.entry!.intent.seq, first.entry!.intent.seq);
      // A new operation gets a later sequence than every earlier one.
      final next = await h.journal.accept(request(opId: 'op-0002'));
      expect(next.entry!.intent.seq, greaterThan(first.entry!.intent.seq));
    });

    test(
        'a duplicate submission returns the existing operation and uses no '
        'new sequence number', () async {
      final a = await h.journal.accept(request());
      final b = await h.journal.accept(request());
      expect(b.duplicate, isTrue);
      expect(b.entry!.intent.seq, a.entry!.intent.seq);
      final c = await h.journal.accept(request(opId: 'op-0002'));
      expect(c.entry!.intent.seq, a.entry!.intent.seq + 1);
    });

    test('the same id with different content is refused and changes nothing',
        () async {
      await h.journal.accept(request());
      final before = (await h.journalBox()).get('t1/op-0001');
      await expectLater(h.journal.accept(request(payload: {'total': 999})),
          throwsA(isA<ConflictingOperationId>()));
      await expectLater(h.journal.accept(request(type: 'purchase')),
          throwsA(isA<ConflictingOperationId>()));
      expect((await h.journalBox()).get('t1/op-0001'), before);
    });

    test('a changed manifest or obligation list is also a different payload',
        () async {
      await h.journal.accept(request());
      await expectLater(
          h.journal.accept(request(manifest: [
            EffectManifestEntry(
                effectId: 'invoice',
                kind: EffectKind.createRecord,
                box: 'sales_box',
                recordKey: 'op-0001')
          ])),
          throwsA(isA<ConflictingOperationId>()));
    });

    test(
        'tenants are isolated: the same id in another tenant is a separate '
        'operation', () async {
      await h.journal.accept(request(tenant: 't1'));
      final other =
          await h.journal.accept(request(tenant: 't2', payload: {'total': 5}));
      expect(other.duplicate, isFalse);
      final scan1 = await h.journal.scan('t1');
      final scan2 = await h.journal.scan('t2');
      expect(scan1.entries.map((e) => e.tenantId).toSet(), {'t1'});
      expect(scan2.entries.map((e) => e.tenantId).toSet(), {'t2'});
      expect((await entryOf('t2', 'op-0001')).intent.payload['total'], 5);
    });

    test('ids that could break a storage key are refused', () {
      expect(() => request(tenant: 'a/b'), throwsA(isA<InvalidOperationId>()));
      expect(() => request(opId: ''), throwsA(isA<InvalidOperationId>()));
      expect(
          () => request(opId: 'x' * 200), throwsA(isA<InvalidOperationId>()));
      expect(
          () => request(type: 'bad type'), throwsA(isA<InvalidOperationId>()));
      expect(() => request(schema: 0), throwsA(isA<InvalidOperationId>()));
    });

    test('two effects with one id are refused', () {
      expect(
          () => request(manifest: [
                EffectManifestEntry(
                    effectId: 'x',
                    kind: EffectKind.createRecord,
                    box: 'b',
                    recordKey: 'k'),
                EffectManifestEntry(
                    effectId: 'x',
                    kind: EffectKind.createRecord,
                    box: 'b',
                    recordKey: 'k2'),
              ]),
          throwsA(isA<InvalidOperationId>()));
    });

    test('concurrent submissions of one operation register it exactly once',
        () async {
      final results = await Future.wait(
          [for (var i = 0; i < 20; i++) h.journal.accept(request())]);
      expect(results.where((r) => !r.duplicate).length, 1);
      expect(results.map((r) => r.entry!.intent.seq).toSet().length, 1);
      expect((await h.journal.scan('t1')).entries, hasLength(1));
    });

    test(
        'concurrent registration of different operations gives distinct '
        'sequence numbers', () async {
      final results = await Future.wait([
        for (var i = 0; i < 25; i++)
          h.journal.accept(request(opId: 'op-${1000 + i}'))
      ]);
      final seqs = results.map((r) => r.entry!.intent.seq).toList();
      expect(seqs.toSet().length, 25);
      final scan = await h.journal.scan('t1');
      expect(scan.entries.map((e) => e.intent.seq).toList(), [...seqs]..sort());
    });
  });

  group('lifecycle', () {
    test('accepted -> applied -> closed, versions and registry follow',
        () async {
      await h.journal.accept(request());
      final applied = await moveTo('t1', 'op-0001', OperationState.applied);
      expect(applied.stateVersion, 2);
      final closed = await moveTo('t1', 'op-0001', OperationState.closed);
      expect(closed.stateVersion, 3);
      expect(closed.state, OperationState.closed);
      final reg = (await h.journal.readRegistry('t1', 'op-0001'))!.record!;
      expect(reg.state, OperationState.closed);
      expect(reg.closedAtMs, closed.updatedAtMs);
      // The intent never changes.
      expect(closed.intent.payloadHash, request().payloadHash);
    });

    test('illegal moves are refused', () async {
      await h.journal.accept(request());
      await expectLater(moveTo('t1', 'op-0001', OperationState.closed),
          throwsA(isA<InvalidTransition>()));
      await close('t1', 'op-0001');
      await expectLater(moveTo('t1', 'op-0001', OperationState.applied),
          throwsA(isA<InvalidTransition>()));
      await expectLater(
          h.journal.transition('t1', 'op-0001', OperationState.accepted),
          throwsA(isA<InvalidTransition>()));
    });

    test('a move to the current state is a harmless no-op', () async {
      await h.journal.accept(request());
      await moveTo('t1', 'op-0001', OperationState.applied);
      final again = await moveTo('t1', 'op-0001', OperationState.applied);
      expect(again.stateVersion, 2);
    });

    test('expectedFrom makes a move a compare-and-set', () async {
      await h.journal.accept(request());
      await expectLater(
          moveTo('t1', 'op-0001', OperationState.applied,
              expectedFrom: OperationState.storageBlocked),
          throwsA(isA<StaleTransition>()));
    });

    test(
        'unresolved states need a reason and cannot be left except by a '
        'closed reversal (no "accept the current state")', () async {
      await h.journal.accept(request());
      await expectLater(
          h.journal.transition('t1', 'op-0001', OperationState.needsReview),
          throwsA(isA<InvalidTransition>()));
      final nr = await h.journal.transition(
          't1', 'op-0001', OperationState.needsReview,
          reason: 'superseded');
      expect(nr.reason, 'superseded');
      for (final to in [
        OperationState.accepted,
        OperationState.applied,
        OperationState.closed,
        OperationState.storageBlocked,
      ]) {
        await expectLater(h.journal.transition('t1', 'op-0001', to),
            throwsA(isA<InvalidTransition>()),
            reason: 'needs_review -> ${to.wire}');
      }
    });

    test('storage_blocked can only return to accepted or go to review',
        () async {
      await h.journal.accept(request());
      await h.journal.transition('t1', 'op-0001', OperationState.storageBlocked,
          reason: 'unknown write');
      await expectLater(moveTo('t1', 'op-0001', OperationState.closed),
          throwsA(isA<InvalidTransition>()));
      final back =
          await h.journal.transition('t1', 'op-0001', OperationState.accepted);
      expect(back.reason, isNull);
    });

    test('moving an unknown operation fails clearly', () async {
      await expectLater(moveTo('t1', 'nope-0001', OperationState.applied),
          throwsA(isA<OperationNotFound>()));
    });

    test('the transition table has no way out of reversed', () {
      expect(operationTransitions[OperationState.reversed], isEmpty);
      expect(
          isLegalTransition(
              OperationState.needsReview, OperationState.accepted),
          isFalse);
    });
  });

  group('reversal identity', () {
    Future<void> closedOriginal() async {
      await h.journal.accept(request());
      await close('t1', 'op-0001');
    }

    test(
        'one reversal per operation, no reversal of a reversal, only of a '
        'closed original with a registered policy', () async {
      await h.journal.accept(request());
      await expectLater(
          h.journal.accept(request(opId: 'rev-0001', reverses: 'op-0001')),
          throwsA(isA<ReversalRefused>()),
          reason: 'accepted original');
      await close('t1', 'op-0001');

      final rev = await h.journal
          .accept(request(opId: 'rev-0001', reverses: 'op-0001'));
      expect(rev.duplicate, isFalse);
      final claim = (await h.journal.readRegistry('t1', 'op-0001'))!
          .record!
          .reversalClaimOpId;
      expect(claim, 'rev-0001');

      await expectLater(
          h.journal.accept(request(opId: 'rev-0002', reverses: 'op-0001')),
          throwsA(isA<ReversalRefused>()),
          reason: 'second reversal');
      await expectLater(
          h.journal.accept(request(opId: 'rev-0003', reverses: 'rev-0001')),
          throwsA(isA<ReversalRefused>()),
          reason: 'reversal of a reversal');
      // The same reversal submitted again is a duplicate, not a refusal.
      final dup = await h.journal
          .accept(request(opId: 'rev-0001', reverses: 'op-0001'));
      expect(dup.duplicate, isTrue);
    });

    test('an unknown original is refused', () async {
      await expectLater(
          h.journal.accept(request(opId: 'rev-0001', reverses: 'ghost-0001')),
          throwsA(isA<ReversalRefused>()));
    });

    test('the original becomes reversed only when its reversal has closed',
        () async {
      await closedOriginal();
      await h.journal.accept(request(opId: 'rev-0001', reverses: 'op-0001'));
      await expectLater(
          h.journal.transition('t1', 'op-0001', OperationState.reversed,
              reversalOpId: 'rev-0001'),
          throwsA(isA<InvalidTransition>()),
          reason: 'reversal not closed yet');
      await close('t1', 'rev-0001');
      final done = await h.journal.transition(
          't1', 'op-0001', OperationState.reversed,
          reversalOpId: 'rev-0001');
      expect(done.reversedByOpId, 'rev-0001');
      final reg = (await h.journal.readRegistry('t1', 'op-0001'))!.record!;
      expect(reg.state, OperationState.reversed);
      expect(reg.reversedByOpId, 'rev-0001');
      final noop =
          await h.journal.transition('t1', 'op-0001', OperationState.reversed);
      expect(noop.state, OperationState.reversed,
          reason: 'already reversed is a no-op');
    });

    test('a reversal naming the wrong original cannot close the original',
        () async {
      await closedOriginal();
      await h.journal.accept(request(opId: 'op-0002'));
      await close('t1', 'op-0002');
      await h.journal.accept(request(opId: 'rev-0001', reverses: 'op-0002'));
      await close('t1', 'rev-0001');
      await expectLater(
          h.journal.transition('t1', 'op-0001', OperationState.reversed,
              reversalOpId: 'rev-0001'),
          throwsA(isA<InvalidTransition>()));
    });
  });

  group('reversal hardening', () {
    test('a lost claim write cannot admit a second reversal', () async {
      await h.journal.accept(request());
      await close('t1', 'op-0001');
      await h.journal.accept(request(opId: 'rev-0001', reverses: 'op-0001'));
      final reg = await h.registryBox();
      final rec = (await h.journal.readRegistry('t1', 'op-0001'))!.record!;
      // Simulate the claim write having been lost.
      await reg.put(
          't1/op-0001',
          jsonEncode({
            'v': 1,
            'tenantId': 't1',
            'opId': 'op-0001',
            'opType': rec.opType,
            'payloadHash': rec.payloadHash,
            'state': 'closed',
            'closedAtMs': rec.closedAtMs,
            'reversesOpId': null,
            'reversalClaimOpId': null,
            'reversedByOpId': null,
          }));
      await h.restart();
      await expectLater(
          h.journal.accept(request(opId: 'rev-0002', reverses: 'op-0001')),
          throwsA(isA<ReversalRefused>()));
    });

    test('a reversal cannot cross tenants', () async {
      await h.journal.accept(request());
      await close('t1', 'op-0001');
      await expectLater(
          h.journal.accept(
              request(tenant: 't2', opId: 'rev-0001', reverses: 'op-0001')),
          throwsA(isA<ReversalRefused>()));
    });

    test('concurrent reversals: exactly one is accepted', () async {
      await h.journal.accept(request());
      await close('t1', 'op-0001');
      final results = await Future.wait([
        for (final id in ['rev-0001', 'rev-0002', 'rev-0003'])
          h.journal
              .accept(request(opId: id, reverses: 'op-0001'))
              .then<Object>((r) => r, onError: (Object e) => e),
      ]);
      expect(results.whereType<AcceptResult>().length, 1);
      expect(results.whereType<ReversalRefused>().length, 2);
    });

    test('an incomplete before-image refuses the reversal', () async {
      await h.journal.accept(request(manifest: [
        EffectManifestEntry(
            effectId: 'stock',
            kind: EffectKind.editRecord,
            box: 'inventory_box',
            recordKey: 'p1',
            beforeImage: {'other': 1},
            afterImage: {'qty': 8}),
      ]));
      await close('t1', 'op-0001');
      await expectLater(
          h.journal.accept(request(opId: 'rev-0001', reverses: 'op-0001')),
          throwsA(isA<ReversalRefused>()));
    });

    test('a missing policy refuses every reversal', () async {
      final bare = DurableHarness();
      await bare.start();
      addTearDown(bare.dispose);
      await bare.journal.accept(request());
      final intent = (await bare.journal.read('t1', 'op-0001'))!.entry!.intent;
      await bare.journal.transition('t1', 'op-0001', OperationState.applied,
          evidence: evidenceFor(intent));
      await bare.journal.transition('t1', 'op-0001', OperationState.closed,
          evidence: evidenceFor(intent));
      await expectLater(
          bare.journal.accept(request(opId: 'rev-0001', reverses: 'op-0001')),
          throwsA(isA<ReversalRefused>()));
    });

    test('needs_review is not reversible without proof of presence', () async {
      await h.journal.accept(request());
      await h.journal
          .transition('t1', 'op-0001', OperationState.needsReview, reason: 'x');
      await expectLater(
          h.journal.accept(request(opId: 'rev-0001', reverses: 'op-0001')),
          throwsA(isA<ReversalRefused>()));
    });
  });

  group('transition evidence', () {
    test('applied and closed need exact evidence', () async {
      await h.journal.accept(request(obligations: [
        const CloudObligation(
            dataset: 'sales', recordId: 'op-0001', action: 'upsert'),
      ]));
      final intent = (await h.journal.read('t1', 'op-0001'))!.entry!.intent;
      await expectLater(
          h.journal.transition('t1', 'op-0001', OperationState.applied),
          throwsA(isA<InvalidTransition>()));
      await expectLater(
          h.journal.transition('t1', 'op-0001', OperationState.applied,
              evidence: TransitionEvidence(effectsPresent: ['invoice'])),
          throwsA(isA<InvalidTransition>()));
      await h.journal.transition('t1', 'op-0001', OperationState.applied,
          evidence: evidenceFor(intent, obligations: false));
      await expectLater(
          h.journal.transition('t1', 'op-0001', OperationState.closed,
              evidence: evidenceFor(intent, obligations: false)),
          throwsA(isA<InvalidTransition>()),
          reason: 'obligations not handed over');
      final closed = await h.journal.transition(
          't1', 'op-0001', OperationState.closed,
          evidence: evidenceFor(intent));
      expect(closed.state, OperationState.closed);
    });
  });

  group('registry and journal interruption', () {
    test('a closed registry-only duplicate is never re-run', () async {
      await h.journal.accept(request());
      await close('t1', 'op-0001');
      final jb = await h.journalBox();
      await jb.delete('t1/op-0001');
      await h.restart();
      final again = await h.journal.accept(request());
      expect(again.duplicate, isTrue);
      expect(again.entry, isNull);
    });

    test('conflicting content is refused even when the registry is missing',
        () async {
      await h.journal.accept(request());
      final reg = await h.registryBox();
      await reg.delete('t1/op-0001');
      await h.restart();
      await expectLater(h.journal.accept(request(payload: {'total': 999})),
          throwsA(isA<ConflictingOperationId>()));
    });

    test('repair is idempotent and automatic after a restart', () async {
      await h.journal.accept(request());
      final reg = await h.registryBox();
      await reg.delete('t1/op-0001');
      await h.restart();
      final first = await h.journal.reconcile('t1');
      final second = await h.journal.reconcile('t1');
      expect(first.created, ['t1/op-0001']);
      expect(second.created, isEmpty);
      expect(second.updated, isEmpty);
      expect(second.conflicts, isEmpty);
    });

    test(
        'a registry record with no journal entry is a conflict that blocks '
        'the operation', () async {
      await h.journal.accept(request());
      final jb = await h.journalBox();
      await jb.delete('t1/op-0001');
      await h.restart();
      final report = await h.journal.reconcile('t1');
      expect(report.conflicts, contains('t1/op-0001'));
      expect(h.journal.blockedKeys, contains('t1/op-0001'));
    });
  });

  group('interrupted writes', () {
    test('a crash between the intent and its registry record is repaired',
        () async {
      // The registry write fails: the intent is already durable.
      h.writer.failNext(Fault.throwBeforeApply,
          box: OperationJournal.registryBoxName);
      await expectLater(
          h.journal.accept(request()), throwsA(isA<WriteNotApplied>()));
      final reg = await h.journal.readRegistry('t1', 'op-0001');
      expect(reg, isNull);
      expect((await entryOf('t1', 'op-0001')).state, OperationState.accepted);

      await h.restart();
      // The same submission finds the intent, repairs the tombstone and is
      // a duplicate: it must not run again.
      final again = await h.journal.accept(request());
      expect(again.duplicate, isTrue);
      expect((await h.journal.readRegistry('t1', 'op-0001'))!.record!.state,
          OperationState.accepted);
    });

    test('repairRegistry creates missing tombstones and catches up states',
        () async {
      await h.journal.accept(request());
      await h.journal.accept(request(opId: 'op-0002'));
      final reg = await h.registryBox();
      await reg.delete('t1/op-0001');
      await moveTo('t1', 'op-0002', OperationState.applied);
      // Make the registry lag behind the journal for op-0002.
      final old = (await h.journal.readRegistry('t1', 'op-0002'))!.record!;
      await reg.put(
          't1/op-0002',
          jsonEncode({
            'v': 1,
            'tenantId': 't1',
            'opId': 'op-0002',
            'opType': old.opType,
            'payloadHash': old.payloadHash,
            'state': 'accepted',
            'closedAtMs': null,
            'reversesOpId': null,
            'reversalClaimOpId': null,
            'reversedByOpId': null,
          }));
      final report = await h.journal.repairRegistry('t1');
      expect(report.created, ['t1/op-0001']);
      expect(report.updated, ['t1/op-0002']);
      expect(report.conflicts, isEmpty);
      expect((await h.journal.readRegistry('t1', 'op-0002'))!.record!.state,
          OperationState.applied);
    });

    test('repairRegistry never overwrites a record that disagrees on identity',
        () async {
      await h.journal.accept(request());
      final reg = await h.registryBox();
      final tampered = jsonEncode({
        'v': 1,
        'tenantId': 't1',
        'opId': 'op-0001',
        'opType': 'sale',
        'payloadHash': 'f' * 64,
        'state': 'accepted',
      });
      await reg.put('t1/op-0001', tampered);
      final report = await h.journal.repairRegistry('t1');
      expect(report.conflicts, ['t1/op-0001']);
      expect(reg.get('t1/op-0001'), tampered);
    });

    test('an intent write that threw after committing is verified and accepted',
        () async {
      h.writer.failNext(Fault.applyThenThrow,
          box: OperationJournal.journalBoxName, keyPrefix: 't1/');
      final res = await h.journal.accept(request());
      expect(res.duplicate, isFalse);
      expect(res.resolvedAmbiguousWrite, isTrue);
      expect((await entryOf('t1', 'op-0001')).state, OperationState.accepted);
      expect(h.storage.isQuarantined(OperationJournal.journalBoxName), isFalse);
    });

    test(
        'an intent write that confirmably did not happen leaves nothing and '
        'can be retried', () async {
      h.writer.failNext(Fault.throwBeforeApply,
          box: OperationJournal.journalBoxName, keyPrefix: 't1/');
      await expectLater(
          h.journal.accept(request()), throwsA(isA<WriteNotApplied>()));
      expect(await h.journal.read('t1', 'op-0001'), isNull);
      final retry = await h.journal.accept(request());
      expect(retry.duplicate, isFalse);
      expect(retry.entry!.intent.seq, greaterThan(0));
    });

    test('a lifecycle update that threw after committing is verified',
        () async {
      await h.journal.accept(request());
      h.writer.failNext(Fault.flushThrows,
          box: OperationJournal.journalBoxName, keyPrefix: 't1/');
      final moved = await moveTo('t1', 'op-0001', OperationState.applied);
      expect(moved.state, OperationState.applied);
      expect((await entryOf('t1', 'op-0001')).state, OperationState.applied);
    });

    test(
        'a lifecycle update with an unknown outcome blocks the box; after a '
        'restart the damaged record is reported, never executed or removed',
        () async {
      await h.journal.accept(request());
      await h.journal.accept(request(opId: 'op-0002'));
      h.writer.failNext(Fault.otherValueThenThrow,
          box: OperationJournal.journalBoxName,
          keyPrefix: 't1/op-0001',
          otherValue: '{not json');
      await expectLater(moveTo('t1', 'op-0001', OperationState.applied),
          throwsA(isA<UnknownWriteOutcome>()));
      // The physical journal box is refused to everybody.
      await expectLater(
          h.journal.read('t1', 'op-0002'), throwsA(isA<BoxQuarantined>()));
      await expectLater(h.journal.scan('t2'), throwsA(isA<BoxQuarantined>()));

      await h.restart();
      final scan = await h.journal.scan('t1');
      expect(scan.entries.map((e) => e.opId), ['op-0002']);
      expect(scan.problems.single.kind, ProblemKind.malformed);
      expect(scan.problems.single.key, 't1/op-0001');
      expect((await h.journalBox()).get('t1/op-0001'), '{not json');
    });
  });

  group('damaged records', () {
    test(
        'malformed, unsupported, tampered and misfiled records are reported '
        'and left alone', () async {
      await h.journal.accept(request());
      final box = await h.journalBox();
      final good = jsonDecode(box.get('t1/op-0001')!) as Map<String, dynamic>;

      await box.put('t1/bad-0001', 'not json at all');
      await box.put('t1/ver-0001', jsonEncode({...good, 'v': 99}));
      await box.put('t1/nov-0001', jsonEncode({...good}..remove('v')));
      await box.put(
          't1/hash-0001',
          jsonEncode({
            ...good,
            'opId': 'hash-0001',
            'payload': {'total': 1},
          }));
      await box.put('t1/moved-0001', jsonEncode(good)); // body says op-0001
      await box.put('t1/state-0001',
          jsonEncode({...good, 'opId': 'state-0001', 'state': 'weird'}));
      await box.put('nokey', 'x');

      final scan = await h.journal.scan('t1');
      expect(scan.entries.map((e) => e.opId), ['op-0001']);
      final kinds = {for (final p in scan.problems) p.key: p.kind};
      expect(kinds['t1/bad-0001'], ProblemKind.malformed);
      expect(kinds['t1/ver-0001'], ProblemKind.unsupportedVersion);
      expect(kinds['t1/nov-0001'], ProblemKind.malformed);
      expect(kinds['t1/hash-0001'], ProblemKind.hashMismatch);
      expect(kinds['t1/moved-0001'], ProblemKind.tenantMismatch);
      expect(kinds['t1/state-0001'], ProblemKind.unknownState);
      expect(kinds.containsKey('nokey'), isFalse,
          reason: 'another tenant scope: not decoded');

      final all = await h.journal.scanEverything();
      expect(all.problems.map((p) => p.key), contains('nokey'));

      // Nothing can overwrite or move a damaged record.
      final before = box.get('t1/ver-0001');
      await expectLater(moveTo('t1', 'ver-0001', OperationState.applied),
          throwsA(isA<JournalCorruption>()));
      await expectLater(h.journal.accept(request(opId: 'ver-0001')),
          throwsA(isA<JournalCorruption>()));
      expect(box.get('t1/ver-0001'), before);
    });
  });

  group('no pruning', () {
    test('closed operations stay registered and cannot run again', () async {
      for (var i = 0; i < 30; i++) {
        final id = 'op-${2000 + i}';
        await h.journal.accept(request(opId: id));
        await close('t1', id);
      }
      expect((await h.registryBox()).length, 30);
      final again = await h.journal.accept(request(opId: 'op-2000'));
      expect(again.duplicate, isTrue);
      expect(again.entry!.state, OperationState.closed);
      await h.restart();
      expect((await h.registryBox()).length, 30);
    });
  });

  group('coordination with the storage hierarchy', () {
    test('accepting inside a dataset lock does not deadlock', () async {
      final locks = LocalWriteLocks(gate: h.storage.gate);
      final res =
          await locks.run('t1', 'sales', () => h.journal.accept(request()));
      expect(res.duplicate, isFalse);
    });

    test(
        'an exclusive section waits for an accept in progress and the accept '
        'completes', () async {
      final release = Completer<void>();
      h.writer.holdNext(release,
          box: OperationJournal.journalBoxName, keyPrefix: 't1/');
      final accepting = h.journal.accept(request());
      await pump();
      var exclusiveRan = false;
      final exclusive = h.storage.runExclusive(() async {
        exclusiveRan = true;
      });
      await pump(100);
      expect(exclusiveRan, isFalse, reason: 'must wait for the accept');
      release.complete();
      final res = await accepting;
      await exclusive;
      expect(res.duplicate, isFalse);
      expect(exclusiveRan, isTrue);
    });

    test('work started while an exclusive section runs waits for it', () async {
      final started = Completer<void>();
      final finish = Completer<void>();
      final exclusive = h.storage.runExclusive(() async {
        started.complete();
        await finish.future;
      });
      await started.future;
      var accepted = false;
      final accepting = h.journal.accept(request()).then((r) {
        accepted = true;
        return r;
      });
      await pump(100);
      expect(accepted, isFalse);
      finish.complete();
      await exclusive;
      await accepting;
      expect(accepted, isTrue);
    });
  });

  group('several journal instances over one storage', () {
    late OperationJournal other;
    setUp(() {
      // A second instance with its own counters and writer object.
      other = OperationJournal(
        h.storage,
        DurableCounters(h.storage, writer: h.writer, blockSize: 4),
        writer: h.writer,
        clock: h.clock.call,
        reversalPolicies: h.reversalPolicies,
      );
    });

    Future<Object> outcome(Future<AcceptResult> f) =>
        f.then<Object>((r) => r, onError: (Object e) => e);

    test('the same id with different content: exactly one wins', () async {
      final results = await Future.wait([
        outcome(h.journal.accept(request(payload: {'total': 1}))),
        outcome(other.accept(request(payload: {'total': 2}))),
      ]);
      expect(results.whereType<AcceptResult>().length, 1);
      expect(results.whereType<ConflictingOperationId>().length, 1);
      final stored = (await h.journal.read('t1', 'op-0001'))!.entry!;
      final winner = results.whereType<AcceptResult>().single;
      expect(stored.intent.payloadHash, winner.entry!.intent.payloadHash);
    });

    test(
        'the same id with the same content: one accepted, one duplicate, '
        'one sequence number', () async {
      final results = await Future.wait([
        h.journal.accept(request()),
        other.accept(request()),
      ]);
      expect(results.where((r) => r.duplicate).length, 1);
      expect(results.map((r) => r.entry!.intent.seq).toSet().length, 1);
    });

    test('concurrent reversals through two instances: exactly one', () async {
      await h.journal.accept(request());
      await close('t1', 'op-0001');
      final results = await Future.wait([
        outcome(
            h.journal.accept(request(opId: 'rev-0001', reverses: 'op-0001'))),
        outcome(other.accept(request(opId: 'rev-0002', reverses: 'op-0001'))),
      ]);
      expect(results.whereType<AcceptResult>().length, 1);
      expect(results.whereType<ReversalRefused>().length, 1);
    });

    test('two reversals that name each other cannot deadlock', () async {
      await h.journal.accept(request(opId: 'a-0001'));
      await close('t1', 'a-0001');
      final results = await Future.wait([
        outcome(h.journal.accept(request(opId: 'b-0001', reverses: 'a-0001'))),
        outcome(other.accept(request(opId: 'a-0002', reverses: 'b-0001'))),
      ]).timeout(const Duration(seconds: 20));
      expect(results, hasLength(2));
    });

    test('interleaved accepts from two instances give unique sequences',
        () async {
      final results = await Future.wait([
        for (var i = 0; i < 10; i++)
          h.journal.accept(request(opId: 'a-${1000 + i}')),
        for (var i = 0; i < 10; i++)
          other.accept(request(opId: 'b-${1000 + i}')),
      ]);
      expect(results.map((r) => r.entry!.intent.seq).toSet().length, 20);
    });

    test(
        'a registry write lost after another instance reconciled is still '
        'repaired by the next accept', () async {
      await h.journal.accept(request());
      await other.reconcile('t1');
      final reg = await h.registryBox();
      await reg.delete('t1/op-0001');
      final again = await other.accept(request());
      expect(again.duplicate, isTrue);
      expect(
          (await h.journal.readRegistry('t1', 'op-0001'))!.record, isNotNull);
    });

    test('a conflict found by one instance blocks the other', () async {
      await h.journal.accept(request());
      final reg = await h.registryBox();
      final rec = (await h.journal.readRegistry('t1', 'op-0001'))!.record!;
      await reg.put(
          't1/op-0001',
          jsonEncode({
            'v': 1,
            'tenantId': 't1',
            'opId': 'op-0001',
            'opType': rec.opType,
            'payloadHash': 'f' * 64,
            'state': 'accepted',
            'closedAtMs': null,
            'reversesOpId': null,
            'reversalClaimOpId': null,
            'reversedByOpId': null,
          }));
      final report = await other.reconcile('t1');
      expect(report.conflicts, contains('t1/op-0001'));
      expect(h.journal.blockedKeys, contains('t1/op-0001'));
      await expectLater(
          h.journal.accept(request()), throwsA(isA<JournalCorruption>()));
    });
  });
}
