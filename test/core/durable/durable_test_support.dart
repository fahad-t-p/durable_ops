import 'dart:async';
import 'dart:io';

import 'package:hive_ce/hive_ce.dart';
import 'package:durable_ops/src/durable/durable_counters.dart';
import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/durable/operation_journal.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/reversal_contract.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';
import 'package:durable_ops/src/storage/storage_gate.dart';

/// A box that forwards to a real Hive box but can be told to misbehave, so a
/// failure can be made to happen at an exact point. Only the members the
/// storage layer uses are implemented.
class FaultyBox<E> implements Box<E> {
  FaultyBox(this.inner, {this.putBehavior, this.flushBehavior});

  final Box<E> inner;
  Future<void> Function(Box<E> inner, dynamic key, E value)? putBehavior;
  Future<void> Function(Box<E> inner)? flushBehavior;

  @override
  String get name => inner.name;
  @override
  bool get isOpen => inner.isOpen;
  @override
  bool containsKey(dynamic key) => inner.containsKey(key);
  @override
  E? get(dynamic key, {E? defaultValue}) =>
      inner.get(key, defaultValue: defaultValue);
  @override
  Iterable<dynamic> get keys => inner.keys;
  @override
  Iterable<E> get values => inner.values;
  @override
  int get length => inner.length;
  @override
  Future<void> put(dynamic key, E value) => putBehavior != null
      ? putBehavior!(inner, key, value)
      : inner.put(key, value);
  @override
  Future<void> flush() =>
      flushBehavior != null ? flushBehavior!(inner) : inner.flush();
  @override
  Future<void> close() => inner.close();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('FaultyBox.${invocation.memberName}');
}

enum Fault {
  /// The put fails before anything is written.
  throwBeforeApply,

  /// The put is written, then it throws (as Hive can after a commit).
  applyThenThrow,

  /// The put succeeds and the flush throws.
  flushThrows,

  /// A DIFFERENT value is written, then the put throws: nobody can tell.
  otherValueThenThrow,
}

class _Plan {
  _Plan(this.box, this.keyPrefix, this.fault, this.otherValue, this.hold);
  final String? box;
  final String? keyPrefix;
  final Fault? fault;
  final Object? otherValue;
  final Completer<void>? hold;
}

/// A [DurableWriter] that follows a script. A planned call is made against a
/// [FaultyBox] wrapped around the real box; every other call is normal.
class ScriptedWriter extends DurableWriter {
  ScriptedWriter(this.storage, {super.settleTimeout}) : super(storage);

  final StorageCoordinator storage;
  final List<_Plan> _plans = <_Plan>[];
  int calls = 0;

  /// The next write that matches [box] (and [keyPrefix]) fails as [fault].
  void failNext(Fault fault,
      {String? box, String? keyPrefix, Object? otherValue}) {
    _plans.add(_Plan(box, keyPrefix, fault, otherValue, null));
  }

  /// The next matching write waits for [release] inside its storage section.
  ///
  /// With [thenFault], the held write is released INTO that fault (the write
  /// is delayed, then fails or half-succeeds as planned).
  void holdNext(Completer<void> release,
      {String? box, String? keyPrefix, Fault? thenFault, Object? otherValue}) {
    _plans.add(_Plan(box, keyPrefix, thenFault, otherValue, release));
  }

  @override
  Future<DurableWriteResult> put<E>(
    ManagedBox<E> box,
    dynamic key,
    E value, {
    bool flush = true,
    bool Function(E? a, E? b)? same,
    bool idempotent = false,
  }) async {
    calls++;
    final index = _plans.indexWhere((p) =>
        (p.box == null || p.box == box.name) &&
        (p.keyPrefix == null || '$key'.startsWith(p.keyPrefix!)));
    if (index < 0) {
      return super.put<E>(box, key, value,
          flush: flush, same: same, idempotent: idempotent);
    }
    final plan = _plans.removeAt(index);
    if (plan.hold != null) await plan.hold!.future;
    final fault = plan.fault;
    if (fault == null) {
      return super.put<E>(box, key, value,
          flush: flush, same: same, idempotent: idempotent);
    }
    final real = Hive.box<E>(box.name);
    final faulty = FaultyBox<E>(real);
    switch (fault) {
      case Fault.throwBeforeApply:
        faulty.putBehavior = (inner, k, v) async => throw StateError('boom');
      case Fault.applyThenThrow:
        faulty.putBehavior = (inner, k, v) async {
          await inner.put(k, v);
          throw StateError('boom after commit');
        };
      case Fault.flushThrows:
        faulty.flushBehavior = (inner) async => throw StateError('flush');
      case Fault.otherValueThenThrow:
        faulty.putBehavior = (inner, k, v) async {
          await inner.put(k, plan.otherValue as E);
          throw StateError('boom with other value');
        };
    }
    final handle = storage.adoptBox<E>(faulty);
    return super.put<E>(handle, key, value,
        flush: flush, same: same, idempotent: idempotent);
  }
}

/// A fixed clock that moves one second on every read.
class TickClock {
  TickClock([int startMs = 1700000000000]) : _ms = startMs;
  int _ms;
  DateTime call() {
    _ms += 1000;
    return DateTime.fromMillisecondsSinceEpoch(_ms);
  }
}

/// Real Hive in a temporary folder, with a way to simulate a restart.
class DurableHarness {
  late Directory dir;
  late StorageCoordinator storage;
  late ScriptedWriter writer;
  late DurableCounters counters;
  late OperationJournal journal;
  final TickClock clock = TickClock();
  int counterBlock;

  DurableHarness({this.counterBlock = 4, this.reversalPolicies = const {}});
  final Map<String, ReversalPolicy> reversalPolicies;

  Future<void> start({bool newDir = true}) async {
    if (newDir) dir = await Directory.systemTemp.createTemp('durable_ops_');
    Hive.init(dir.path);
    StorageCoordinator.resetPhysicalStateForTesting(Hive);
    storage = StorageCoordinator.isolatedForTesting(
      Hive,
      gate: StorageGate(acquireTimeout: const Duration(seconds: 2)),
    );
    writer = ScriptedWriter(storage, settleTimeout: const Duration(seconds: 1));
    counters =
        DurableCounters(storage, writer: writer, blockSize: counterBlock);
    journal = OperationJournal(storage, counters,
        writer: writer, clock: clock.call, reversalPolicies: reversalPolicies);
  }

  /// A new "process": everything in memory is dropped, files stay.
  Future<void> restart() async {
    await Hive.close();
    await start(newDir: false);
  }

  Future<void> dispose() async {
    await Hive.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  Future<ManagedBox<String>> journalBox() =>
      storage.openManaged<String>(OperationJournal.journalBoxName);
  Future<ManagedBox<String>> registryBox() =>
      storage.openManaged<String>(OperationJournal.registryBoxName);
}

OperationRequest request({
  String tenant = 't1',
  String opId = 'op-0001',
  String type = 'sale',
  int schema = 1,
  Map<String, Object?>? payload,
  List<EffectManifestEntry>? manifest,
  List<CloudObligation> obligations = const [],
  String? reverses,
}) =>
    OperationRequest(
      tenantId: tenant,
      opId: opId,
      opType: type,
      schemaVersion: schema,
      payload: payload ??
          <String, Object?>{
            'total': 100.5,
            'items': [1, 2]
          },
      manifest: manifest ??
          [
            EffectManifestEntry(
                effectId: 'invoice',
                kind: EffectKind.createRecord,
                box: 'sales_box',
                recordKey: opId),
            EffectManifestEntry(
                effectId: 'stock',
                kind: EffectKind.editRecord,
                box: 'inventory_box',
                recordKey: 'p1',
                beforeImage: {'qty': 10},
                afterImage: {'qty': 8}),
          ],
      obligations: obligations,
      reversesOpId: reverses,
    );

Future<void> pump([int ms = 30]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// Exact evidence for closing [intent]: every manifest effect present and
/// every obligation handed over.
TransitionEvidence evidenceFor(OperationIntent intent,
        {bool obligations = true}) =>
    TransitionEvidence(
      effectsPresent: [for (final m in intent.manifest) m.effectId],
      obligationsHandedOver:
          obligations ? [for (final o in intent.obligations) o.key] : const [],
    );
