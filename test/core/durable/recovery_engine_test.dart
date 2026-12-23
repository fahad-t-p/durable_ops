import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/durable/operation_journal.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/recovery_engine.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

import 'durable_test_support.dart';

/// The "durable evidence" of the tests. It lives outside the engine and the
/// journal, so it survives a simulated restart like files would.
class World {
  /// opId/effectId pairs that are present.
  final Set<String> present = {};

  /// opId/effectId pairs that a later operation has superseded.
  final Set<String> superseded = {};

  /// opId/effectId pairs the evidence cannot decide.
  final Set<String> unknown = {};

  final List<String> applyLog = [];
  final List<String> sealed = [];
  final List<String> materialised = [];
  final List<Map<String, Object?>> payloadsSeen = [];

  /// Failures to raise when an effect is applied (consumed once).
  final Map<String, Object> applyFailures = {};
  Object? sealFailure;
  Object? probeFailure;
  List<EffectProbe> Function(OperationIntent, List<EffectProbe>)? probeTweak;
  Completer<void>? applyGate;

  /// Obligation keys the downstream mechanism durably holds.
  final Set<String> handedOver = {};

  /// When true, materialise returns without handing anything over.
  bool materialiseNoop = false;
  Object? materialiseFailure;

  /// When set, materialise hands over only the first N obligations and then
  /// throws (an interruption in the middle).
  int? materialiseInterruptAfter;
  Object? verifyHandoverFailure;
  HandoverStatus? verifyOverride;
}

class TestHandler implements OperationHandler {
  TestHandler(this.world, {this.opType = 'sale', this.versions = const {1}});
  final World world;
  @override
  final String opType;
  final Set<int> versions;

  @override
  Set<int> get supportedSchemaVersions => versions;

  String _k(OperationIntent i, String effect) =>
      '${i.tenantId}/${i.opId}/$effect';

  @override
  Future<List<EffectProbe>> probe(OperationIntent intent) async {
    final failure = world.probeFailure;
    if (failure != null) throw failure;
    final probes = [
      for (final m in intent.manifest)
        EffectProbe(
          m.effectId,
          world.unknown.contains(_k(intent, m.effectId))
              ? EffectStatus.unknown
              : world.present.contains(_k(intent, m.effectId))
                  ? EffectStatus.present
                  : world.superseded.contains(_k(intent, m.effectId))
                      ? EffectStatus.missingSuperseded
                      : EffectStatus.missing,
          world.present.contains(_k(intent, m.effectId))
              ? 'stamp:${m.effectId}'
              : null,
        )
    ];
    final tweak = world.probeTweak;
    return tweak == null ? probes : tweak(intent, probes);
  }

  @override
  Future<void> applyEffect(OperationIntent intent, String effectId) async {
    final gate = world.applyGate;
    if (gate != null) await gate.future;
    final key = _k(intent, effectId);
    final failure = world.applyFailures.remove(key);
    if (failure != null) throw failure;
    world.payloadsSeen.add(Map<String, Object?>.of(intent.payload));
    world.applyLog.add(key);
    world.present.add(key);
  }

  @override
  Future<void> sealEffects(OperationIntent intent) async {
    final f = world.sealFailure;
    if (f != null) throw f;
    world.sealed.add('${intent.tenantId}/${intent.opId}');
  }

  @override
  Future<List<HandoverProbe>> verifyHandover(OperationIntent intent) async {
    final f = world.verifyHandoverFailure;
    if (f != null) throw f;
    return [
      for (final o in intent.obligations)
        world.verifyOverride != null
            ? HandoverProbe(o.key, world.verifyOverride!, 'x')
            : world.handedOver.contains(_k(intent, o.key))
                ? HandoverProbe(
                    o.key, HandoverStatus.handedOver, 'outbox:${o.key}')
                : HandoverProbe(o.key, HandoverStatus.pending),
    ];
  }

  @override
  Future<void> materialise(OperationIntent intent) async {
    world.materialised.add('${intent.tenantId}/${intent.opId}');
    final f = world.materialiseFailure;
    if (f != null) throw f;
    if (world.materialiseNoop) return;
    var n = 0;
    for (final o in intent.obligations) {
      if (world.materialiseInterruptAfter != null &&
          n >= world.materialiseInterruptAfter!) {
        world.materialiseInterruptAfter = null;
        throw StateError('interrupted');
      }
      world.handedOver.add(_k(intent, o.key));
      n++;
    }
  }
}

void main() {
  late DurableHarness h;
  late World world;
  late RecoveryEngine engine;

  RecoveryEngine build(World w, {List<OperationHandler>? handlers}) =>
      RecoveryEngine(h.storage, h.journal, handlers ?? [TestHandler(w)]);

  setUp(() async {
    h = DurableHarness();
    await h.start();
    world = World();
    engine = build(world);
  });
  tearDown(() => h.dispose());

  Future<JournalEntry> stateOf(String t, String id) async =>
      (await h.journal.read(t, id))!.entry!;

  RecoveryItem only(RecoveryReport r) {
    expect(r.items, hasLength(1));
    return r.items.single;
  }

  group('decisions', () {
    test(
        'all effects present: flush, applied, closed; nothing '
        'is applied again', () async {
      await h.journal.accept(request());
      world.present
        ..add('t1/op-0001/invoice')
        ..add('t1/op-0001/stock');
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.completed);
      expect(item.from, OperationState.accepted);
      expect(item.to, OperationState.closed);
      expect(world.applyLog, isEmpty);
      expect(world.sealed, ['t1/op-0001']);
      expect(world.materialised, isEmpty, reason: 'no obligations');
      expect((await stateOf('t1', 'op-0001')).state, OperationState.closed);
    });

    test(
        'missing effects are rolled forward from the frozen inputs in '
        'manifest order', () async {
      await h.journal.accept(request());
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.completed);
      expect(item.appliedEffects, ['invoice', 'stock']);
      expect(world.applyLog, ['t1/op-0001/invoice', 't1/op-0001/stock']);
      expect(world.payloadsSeen.first['total'], 100.5);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.closed);
    });

    test('a partly applied operation applies only what is missing', () async {
      await h.journal.accept(request());
      world.present.add('t1/op-0001/invoice');
      await engine.recoverTenant('t1');
      expect(world.applyLog, ['t1/op-0001/stock']);
    });

    test('repeating recovery produces no duplicate effects and the same state',
        () async {
      await h.journal.accept(request());
      await engine.recoverTenant('t1');
      final log = [...world.applyLog];
      final entry = await stateOf('t1', 'op-0001');
      for (var i = 0; i < 3; i++) {
        final item = only(await engine.recoverTenant('t1'));
        expect(item.decision, RecoveryDecision.skippedFinal);
      }
      expect(world.applyLog, log);
      expect((await stateOf('t1', 'op-0001')).stateVersion, entry.stateVersion);
      expect(world.sealed, hasLength(1));
      expect(world.materialised, isEmpty);
    });

    test(
        'an "applied" marker is never trusted alone: a missing effect is '
        'rolled forward', () async {
      await h.journal.accept(request());
      await h.journal.transition('t1', 'op-0001', OperationState.applied,
          evidence: evidenceFor(
              (await h.journal.read('t1', 'op-0001'))!.entry!.intent));
      world.present.add('t1/op-0001/invoice'); // the stock effect is missing
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.completed);
      expect(world.applyLog, ['t1/op-0001/stock']);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.closed);
    });

    test('crash after the applied marker and before closing resumes cleanly',
        () async {
      await h.journal.accept(request());
      world.present
        ..add('t1/op-0001/invoice')
        ..add('t1/op-0001/stock');
      await h.journal.transition('t1', 'op-0001', OperationState.applied,
          evidence: evidenceFor(
              (await h.journal.read('t1', 'op-0001'))!.entry!.intent));
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.completed);
      expect(world.applyLog, isEmpty);
    });

    test(
        'a missing effect superseded by a later operation goes to review, '
        'nothing is applied', () async {
      await h.journal.accept(request());
      world.superseded.add('t1/op-0001/stock');
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.needsReview);
      expect(item.detail, contains('superseded_by_later_operation: stock'));
      expect(world.applyLog, isEmpty);
      final e = await stateOf('t1', 'op-0001');
      expect(e.state, OperationState.needsReview);
      expect(e.reason, contains('superseded'));
      // It never leaves review by itself.
      final again = only(await engine.recoverTenant('t1'));
      expect(again.decision, RecoveryDecision.unresolvedUnchanged);
      expect(world.applyLog, isEmpty);
    });

    test('insufficient evidence goes to review; no guessing', () async {
      await h.journal.accept(request());
      world.unknown.add('t1/op-0001/invoice');
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.needsReview);
      expect(item.detail, contains('insufficient_evidence'));
      expect(world.applyLog, isEmpty);
    });

    test('an operation with no effect manifest cannot be recovered', () async {
      await h.journal.accept(request(manifest: const []));
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.needsReview);
      expect(item.detail, 'no_effect_manifest');
    });

    test('a probe that does not match the manifest is a contract violation',
        () async {
      await h.journal.accept(request());
      world.probeTweak = (i, probes) => probes.sublist(1); // one missing
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.needsReview);
      expect(item.detail, startsWith('probe_contract_violation'));
      world.probeTweak = null;
      expect(
          (await stateOf('t1', 'op-0001')).state, OperationState.needsReview);
    });

    test(
        'an effect that is still not present after being applied is not '
        'accepted', () async {
      await h.journal.accept(request());
      var calls = 0;
      world.probeTweak = (i, probes) {
        calls++;
        // First probe is honest; the probe after the apply lies "missing".
        return calls == 1
            ? probes
            : [
                for (final p in probes)
                  EffectProbe(p.effectId, EffectStatus.missing)
              ];
      };
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.needsReview);
      expect(item.detail, 'effect_not_confirmed_after_apply');
    });
  });

  group('failures during recovery', () {
    test(
        'a storage refusal defers the operation, state unchanged; the next '
        'run completes it', () async {
      await h.journal.accept(request());
      world.applyFailures['t1/op-0001/stock'] =
          const StorageUnavailable('inventory_box');
      final first = only(await engine.recoverTenant('t1'));
      expect(first.decision, RecoveryDecision.deferred);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.accepted);
      final second = only(await engine.recoverTenant('t1'));
      expect(second.decision, RecoveryDecision.completed);
      // 'invoice' was applied by the first run and not repeated.
      expect(world.applyLog, ['t1/op-0001/invoice', 't1/op-0001/stock']);
    });

    test('a confirmed non-effect also defers', () async {
      await h.journal.accept(request());
      world.applyFailures['t1/op-0001/invoice'] =
          const WriteNotApplied('b', 'k', 'refused');
      expect(only(await engine.recoverTenant('t1')).decision,
          RecoveryDecision.deferred);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.accepted);
    });

    test(
        'an unknown write outcome blocks the operation until storage is '
        'verified', () async {
      await h.journal.accept(request());
      world.applyFailures['t1/op-0001/invoice'] =
          const UnknownWriteOutcome('sales_box', 'op-0001', 'unverifiable');
      final first = only(await engine.recoverTenant('t1'));
      expect(first.decision, RecoveryDecision.storageBlocked);
      final blocked = await stateOf('t1', 'op-0001');
      expect(blocked.state, OperationState.storageBlocked);
      expect(blocked.reason, contains('sales_box'));

      final second = only(await engine.recoverTenant('t1'));
      expect(second.decision, RecoveryDecision.unresolvedUnchanged);
      expect(world.applyLog, isEmpty);

      final third =
          only(await engine.recoverTenant('t1', storageVerified: true));
      expect(third.decision, RecoveryDecision.completed);
      expect(world.applyLog, ['t1/op-0001/invoice', 't1/op-0001/stock']);
    });

    test(
        'an unexpected failure in the middle of roll-forward isolates the '
        'operation for review', () async {
      await h.journal.accept(request());
      world.applyFailures['t1/op-0001/stock'] = StateError('bug');
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.needsReview);
      expect(item.detail, 'apply stock_failed:StateError');
      expect(item.appliedEffects, ['invoice']);
      expect(
          (await stateOf('t1', 'op-0001')).state, OperationState.needsReview);
    });

    test('a failing probe changes nothing and is reported', () async {
      await h.journal.accept(request());
      world.probeFailure = StateError('probe bug');
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.probeFailed);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.accepted);
      world.probeFailure = null;
      expect(only(await engine.recoverTenant('t1')).decision,
          RecoveryDecision.completed);
    });

    test('a failing seal is not an excuse to mark the operation applied',
        () async {
      await h.journal.accept(request());
      world.sealFailure = const StorageUnavailable('sales_box');
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.deferred);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.accepted);
      expect(world.materialised, isEmpty);
    });

    test(
        'a quarantined journal box refuses the whole run instead of '
        'reporting an empty result', () async {
      await h.journal.accept(request());
      h.storage.markQuarantined(OperationJournal.journalBoxName);
      // Reading the journal itself is refused: the whole run refuses.
      await expectLater(
          engine.recoverTenant('t1'), throwsA(isA<BoxQuarantined>()));
    });
  });

  group('unsupported and damaged records', () {
    test('an unknown operation type or schema version is left untouched',
        () async {
      await h.journal.accept(request(type: 'mystery', opId: 'op-0001'));
      await h.journal.accept(request(schema: 7, opId: 'op-0002'));
      final report = await engine.recoverTenant('t1');
      expect(report.count(RecoveryDecision.unsupported), 2);
      expect(report.hasUnresolved, isTrue);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.accepted);
      expect((await stateOf('t1', 'op-0002')).state, OperationState.accepted);
      expect(world.applyLog, isEmpty);
    });

    test(
        'damaged records are reported, never executed, never removed; the '
        'rest is still recovered', () async {
      await h.journal.accept(request(opId: 'op-0001'));
      final box = await h.journalBox();
      await box.put('t1/bad-0001', '{oops');
      await box.put('stray', 'x');
      final report = await engine.recoverAll();
      expect(report.count(RecoveryDecision.corrupt), 2);
      expect(report.count(RecoveryDecision.completed), 1);
      expect(report.hasUnresolved, isTrue);
      final corrupt = report.items
          .where((i) => i.decision == RecoveryDecision.corrupt)
          .toList();
      expect(corrupt.map((i) => i.key).toSet(), {'t1/bad-0001', 'stray'});
      expect(corrupt.firstWhere((i) => i.key == 'stray').tenantId, isNull);
      expect(box.get('t1/bad-0001'), '{oops');
      expect(box.get('stray'), 'x');
      // Repeating gives the same findings.
      final again = await engine.recoverAll();
      expect(again.count(RecoveryDecision.corrupt), 2);
    });

    test('a tampered record (payload no longer matches its hash) is corrupt',
        () async {
      await h.journal.accept(request());
      final box = await h.journalBox();
      final m = jsonDecode(box.get('t1/op-0001')!) as Map<String, dynamic>;
      m['payload'] = {'total': 1};
      await box.put('t1/op-0001', jsonEncode(m));
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.corrupt);
      expect(item.detail, startsWith('hashMismatch'));
      expect(world.applyLog, isEmpty);
    });
  });

  group('isolation, ordering and concurrency', () {
    test('recoverTenant touches only that tenant', () async {
      await h.journal.accept(request(tenant: 't1', opId: 'op-0001'));
      await h.journal.accept(request(tenant: 't2', opId: 'op-0001'));
      final report = await engine.recoverTenant('t1');
      expect(report.items.map((i) => i.tenantId).toSet(), {'t1'});
      expect(world.applyLog.every((k) => k.startsWith('t1/')), isTrue);
      expect((await stateOf('t2', 'op-0001')).state, OperationState.accepted);
      final all = await engine.recoverAll();
      expect(all.items.map((i) => i.tenantId).toSet(), {'t1', 't2'});
      expect((await stateOf('t2', 'op-0001')).state, OperationState.closed);
    });

    test('operations are processed in sequence order', () async {
      for (final id in ['op-0003', 'op-0001', 'op-0002']) {
        await h.journal.accept(request(opId: id));
      }
      await engine.recoverTenant('t1');
      final order = world.applyLog
          .where((k) => k.endsWith('/invoice'))
          .map((k) => k.split('/')[1])
          .toList();
      expect(order, ['op-0003', 'op-0001', 'op-0002']); // accept order = seq
    });

    test('two concurrent runs apply each effect once', () async {
      await h.journal.accept(request());
      final gate = Completer<void>();
      world.applyGate = gate;
      final a = engine.recoverTenant('t1');
      final b = engine.recoverTenant('t1');
      await pump(50);
      gate.complete();
      final ra = await a;
      final rb = await b;
      expect(world.applyLog, ['t1/op-0001/invoice', 't1/op-0001/stock']);
      expect([ra.items.single.decision, rb.items.single.decision],
          [RecoveryDecision.completed, RecoveryDecision.skippedFinal]);
    });

    test('two engine instances over one storage share the recovery lock',
        () async {
      await h.journal.accept(request());
      final gate = Completer<void>();
      world.applyGate = gate;
      final secondEngine = build(world);
      final first = engine.recoverTenant('t1');
      final second = secondEngine.recoverTenant('t1');
      await pump(50);
      gate.complete();
      final reports = await Future.wait([first, second]);
      expect(world.applyLog, ['t1/op-0001/invoice', 't1/op-0001/stock']);
      expect(reports.map((r) => r.items.single.decision),
          [RecoveryDecision.completed, RecoveryDecision.skippedFinal]);
    });

    test('recovery works after closing and reopening storage', () async {
      await h.journal.accept(request(opId: 'op-0001'));
      await h.journal.accept(request(opId: 'op-0002'));
      await h.journal.transition('t1', 'op-0001', OperationState.applied,
          evidence: evidenceFor(
              (await h.journal.read('t1', 'op-0001'))!.entry!.intent));
      world.present
        ..add('t1/op-0001/invoice')
        ..add('t1/op-0001/stock');
      await h.restart();
      engine = build(world);
      final report = await engine.recoverTenant('t1');
      expect(report.count(RecoveryDecision.completed), 2);
      expect(world.applyLog, ['t1/op-0002/invoice', 't1/op-0002/stock']);
      await h.restart();
      engine = build(world);
      final second = await engine.recoverTenant('t1');
      expect(second.count(RecoveryDecision.skippedFinal), 2);
      expect(world.applyLog, hasLength(2));
    });

    test(
        'an intent that was accepted but never acknowledged is rolled '
        'forward exactly once, and a resubmission does not run it again',
        () async {
      await h.journal.accept(request());
      await h.restart(); // the caller never learned the result
      engine = build(world);
      await engine.recoverTenant('t1');
      final again = await h.journal.accept(request());
      expect(again.duplicate, isTrue);
      expect(again.entry!.state, OperationState.closed);
      expect(world.applyLog.where((k) => k.endsWith('/invoice')), hasLength(1));
    });
  });

  group('obligation handover', () {
    OperationRequest withObligations({String opId = 'op-0001'}) => request(
          opId: opId,
          obligations: const [
            CloudObligation(
                dataset: 'sales', recordId: 'inv-1', action: 'upsert'),
            CloudObligation(
                dataset: 'inventory', recordId: 'p1', action: 'upsert'),
          ],
        );

    test('closes only after the handover is verified', () async {
      await h.journal.accept(withObligations());
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.completed);
      expect(world.materialised, ['t1/op-0001']);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.closed);
    });

    test('a callback that returns without handing over never closes', () async {
      await h.journal.accept(withObligations());
      world.materialiseNoop = true;
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.handoverPending);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.applied);
      world.materialiseNoop = false;
      expect(only(await engine.recoverTenant('t1')).decision,
          RecoveryDecision.completed);
    });

    test(
        'an interrupted partial handover is completed by the next pass '
        'without duplicating', () async {
      await h.journal.accept(withObligations());
      world.materialiseInterruptAfter = 1;
      final first = only(await engine.recoverTenant('t1'));
      expect(first.decision, RecoveryDecision.handoverPending);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.applied);
      expect(world.handedOver, hasLength(1));
      final second = only(await engine.recoverTenant('t1'));
      expect(second.decision, RecoveryDecision.completed);
      expect(world.handedOver, hasLength(2));
    });

    test('an already handed-over obligation is not handed over again',
        () async {
      await h.journal.accept(withObligations());
      world.handedOver
        ..add('t1/op-0001/sales/inv-1/upsert')
        ..add('t1/op-0001/inventory/p1/upsert');
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.completed);
      expect(world.materialised, isEmpty);
    });

    test('handedOver without evidence or an unknown state never closes',
        () async {
      await h.journal.accept(withObligations());
      world.verifyOverride = HandoverStatus.unknown;
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.handoverPending);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.applied);
    });

    test('a verify failure keeps the operation applied', () async {
      await h.journal.accept(withObligations());
      world.verifyHandoverFailure = const StorageUnavailable('outbox');
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.deferred);
      expect((await stateOf('t1', 'op-0001')).state, OperationState.applied);
    });

    test('a present probe without evidence is a contract violation', () async {
      await h.journal.accept(request());
      world.present
        ..add('t1/op-0001/invoice')
        ..add('t1/op-0001/stock');
      world.probeTweak = (i, probes) =>
          [for (final p in probes) EffectProbe(p.effectId, p.status)];
      final item = only(await engine.recoverTenant('t1'));
      expect(item.decision, RecoveryDecision.needsReview);
    });
  });
}
