import 'package:test/test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:durable_ops/src/durable/op_stamp.dart';
import 'package:durable_ops/src/durable/operation_models.dart';
import 'package:durable_ops/src/durable/stamp_probe.dart';

import 'durable_test_support.dart';

// A SYNTHETIC record type (not a production entity) proves the storage
// record-stamp mechanism: the business value and its stamps live in
// ONE Hive value, so one write puts both on disk or neither. Nothing here
// touches a production adapter or box.

class SynthRecord {
  SynthRecord({
    required this.id,
    required this.qty,
    OpStamps? stamps,
    this.opId,
    this.deleted,
  }) : stamps = stamps ?? OpStamps.empty;
  final String id;
  final double qty;
  final OpStamps stamps;
  final String? opId;
  final LogicalDeletion? deleted;

  Map<String, Object?> get image => {'id': id, 'qty': qty};

  SynthRecord withQty(double q, String op, int seq) => SynthRecord(
      id: id, qty: q, stamps: stamps.withStamp(op, seq), opId: opId);
}

/// Version 2: knows the stamp fields.
class SynthV2Adapter extends TypeAdapter<SynthRecord> {
  @override
  final int typeId = 201;
  @override
  SynthRecord read(BinaryReader r) {
    final n = r.readByte();
    final f = <int, dynamic>{
      for (var i = 0; i < n; i++) r.readByte(): r.read(),
    };
    return SynthRecord(
      id: f[0] as String,
      qty: f[1] as double,
      stamps: OpStamps.fromStored(f[2]),
      opId: f[3] as String?,
      deleted: f[4] == null ? null : LogicalDeletion.fromStored(f[4]),
    );
  }

  @override
  void write(BinaryWriter w, SynthRecord o) {
    w
      ..writeByte(5)
      ..writeByte(0)
      ..write(o.id)
      ..writeByte(1)
      ..write(o.qty)
      ..writeByte(2)
      ..write(o.stamps.toStored())
      ..writeByte(3)
      ..write(o.opId)
      ..writeByte(4)
      ..write(o.deleted?.toStored());
  }
}

/// Version 1: an older build that knows only id and qty. It reads a V2 value
/// (Hive skips nothing: it reads every field, but V1 keeps only 0 and 1) and,
/// crucially, WRITES only id and qty.
class SynthV1Adapter extends TypeAdapter<SynthRecord> {
  @override
  final int typeId = 201;
  @override
  SynthRecord read(BinaryReader r) {
    final n = r.readByte();
    final f = <int, dynamic>{
      for (var i = 0; i < n; i++) r.readByte(): r.read(),
    };
    return SynthRecord(id: f[0] as String, qty: f[1] as double);
  }

  @override
  void write(BinaryWriter w, SynthRecord o) {
    w
      ..writeByte(2)
      ..writeByte(0)
      ..write(o.id)
      ..writeByte(1)
      ..write(o.qty);
  }
}

String _hash(SynthRecord r) => effectImageHash(r.image);

RecordObservation observe(SynthRecord? r) {
  if (r == null) return RecordObservation.absent();
  final del = r.deleted;
  if (del != null) {
    return RecordObservation.logicallyDeleted(deletion: del, stamps: r.stamps);
  }
  return RecordObservation.present(
      imageHash: _hash(r), stamps: r.stamps, createdByOpId: r.opId);
}

void main() {
  late DurableHarness h;
  var n = 0;
  String name() => 'synth_${n++}';

  setUp(() async {
    Hive.registerAdapter<SynthRecord>(SynthV2Adapter(), override: true);
    h = DurableHarness();
    await h.start();
  });
  tearDown(() => h.dispose());

  EffectManifestEntry edit(double from, double to) => EffectManifestEntry(
      effectId: 'stock',
      kind: EffectKind.editRecord,
      box: 'synth',
      recordKey: 'p1',
      beforeImage: {'id': 'p1', 'qty': from},
      afterImage: {'id': 'p1', 'qty': to});

  test('value and stamp are one stored value and survive restart', () async {
    final b = await h.storage.openManaged<SynthRecord>(name());
    await b.put('p1', SynthRecord(id: 'p1', qty: 10).withQty(8, 'op-0001', 3));
    final bname = b.name;
    await h.restart();
    final again = await h.storage.openManaged<SynthRecord>(bname);
    final r = again.get('p1')!;
    expect(r.qty, 8);
    expect(r.stamps.seqOf('op-0001'), 3);
  });

  test(
      'a write that commits then throws never leaves a value without its '
      'stamp', () async {
    final b = await h.storage.openManaged<SynthRecord>(name());
    await b.put('p1', SynthRecord(id: 'p1', qty: 10));
    final real = Hive.box<SynthRecord>(b.name);
    final faulty = FaultyBox<SynthRecord>(real)
      ..putBehavior = (inner, k, v) async {
        await inner.put(k, v);
        throw StateError('after commit');
      };
    final handle = h.storage.adoptBox<SynthRecord>(faulty);
    await expectLater(
        handle.put(
            'p1', SynthRecord(id: 'p1', qty: 10).withQty(8, 'op-0001', 3)),
        throwsA(isA<StateError>()));
    final r = real.get('p1')!;
    // Either both or neither; this fault commits, so both.
    expect(r.qty, 8);
    expect(r.stamps.seqOf('op-0001'), 3);
  });

  test('a write that fails before applying leaves value AND stamp unchanged',
      () async {
    final b = await h.storage.openManaged<SynthRecord>(name());
    await b.put('p1', SynthRecord(id: 'p1', qty: 10));
    final real = Hive.box<SynthRecord>(b.name);
    final faulty = FaultyBox<SynthRecord>(real)
      ..putBehavior = (inner, k, v) async => throw StateError('before');
    final handle = h.storage.adoptBox<SynthRecord>(faulty);
    await expectLater(
        handle.put(
            'p1', SynthRecord(id: 'p1', qty: 10).withQty(8, 'op-0001', 3)),
        throwsA(isA<StateError>()));
    final r = real.get('p1')!;
    expect(r.qty, 10);
    expect(r.stamps.isEmpty, isTrue);
  });

  test('the probe over stored synthetic records', () async {
    await h.journal.accept(
        request(opId: 'op-0001', manifest: [edit(10, 8)], payload: {'a': 1}));
    final entry = (await h.journal.read('t1', 'op-0001'))!.entry!;
    final seq = entry.intent.seq;
    final probe = StampProbe(JournalOperationDirectory(h.journal));
    const ctx =
        ProbeContext.attested(writersAccountedFor: true, boxVerified: true);
    final b = await h.storage.openManaged<SynthRecord>(name());

    Future<StampVerdict> verdict() async => (await probe.assess(
            entry: entry,
            effect: entry.intent.manifest.single,
            observed: observe(b.get('p1')),
            context: ctx))
        .verdict;

    await b.put('p1', SynthRecord(id: 'p1', qty: 10));
    expect(await verdict(), StampVerdict.missing);

    await b.put(
        'p1', SynthRecord(id: 'p1', qty: 10).withQty(8, 'op-0001', seq));
    expect(await verdict(), StampVerdict.applied);

    // Same business value, stamp lost: cannot be told from "never stamped".
    await b.put('p1', SynthRecord(id: 'p1', qty: 8));
    expect(await verdict(), StampVerdict.unverifiable);
  });

  test('backward READABILITY: an older adapter reads the business fields',
      () async {
    final b = await h.storage.openManaged<SynthRecord>(name());
    final bname = b.name;
    await b.put('p1', SynthRecord(id: 'p1', qty: 10).withQty(8, 'op-0001', 3));
    await Hive.close();
    Hive.registerAdapter<SynthRecord>(SynthV1Adapter(), override: true);
    Hive.init(h.dir.path);
    final old = await Hive.openBox<SynthRecord>(bname);
    final r = old.get('p1')!;
    expect(r.id, 'p1');
    expect(r.qty, 8);
    await old.close();
  });

  test(
      'UNSAFE backward MUTATION is real: an older writer drops the stamps, '
      'and the probe then refuses to call the effect applied', () async {
    await h.journal.accept(
        request(opId: 'op-0001', manifest: [edit(10, 8)], payload: {'a': 1}));
    final entry = (await h.journal.read('t1', 'op-0001'))!.entry!;
    final b = await h.storage.openManaged<SynthRecord>(name());
    final bname = b.name;
    await b.put('p1',
        SynthRecord(id: 'p1', qty: 10).withQty(8, 'op-0001', entry.intent.seq));
    await Hive.close();

    // An older build rewrites the record.
    Hive.registerAdapter<SynthRecord>(SynthV1Adapter(), override: true);
    Hive.init(h.dir.path);
    final old = await Hive.openBox<SynthRecord>(bname);
    await old.put('p1', old.get('p1')!);
    await old.close();

    // The newer build reads it back: the stamps are gone.
    Hive.registerAdapter<SynthRecord>(SynthV2Adapter(), override: true);
    Hive.init(h.dir.path);
    final fresh = await Hive.openBox<SynthRecord>(bname);
    final r = fresh.get('p1')!;
    expect(r.stamps.isEmpty, isTrue);
    final probe = StampProbe(JournalOperationDirectory(h.journal));
    final a = await probe.assess(
        entry: entry,
        effect: entry.intent.manifest.single,
        observed: observe(r),
        context: const ProbeContext.attested(
            writersAccountedFor: true, boxVerified: true));
    expect(a.verdict, StampVerdict.unverifiable,
        reason: 'lost stamps must never read as applied');
    await fresh.close();
  });

  test('logical deletion lives in the same value and survives restart',
      () async {
    final b = await h.storage.openManaged<SynthRecord>(name());
    final bname = b.name;
    final del = LogicalDeletion(
        opId: 'op-0002',
        seq: 5,
        beforeImageHash: _hash(SynthRecord(id: 'p1', qty: 8)));
    await b.put(
        'p1',
        SynthRecord(
            id: 'p1',
            qty: 8,
            stamps: OpStamps.of({'op-0002': 5}),
            deleted: del));
    await h.restart();
    final again = await h.storage.openManaged<SynthRecord>(bname);
    final r = again.get('p1')!;
    expect(r.deleted!.opId, 'op-0002');
    expect(observe(r).kind, ObservationKind.logicallyDeleted);
  });

  test(
      'stamps read from Hive are a snapshot: changing the stored map '
      'instance cannot change them', () async {
    final b = await h.storage.openManaged<SynthRecord>(name());
    final rec = SynthRecord(id: 'p1', qty: 8).withQty(8, 'op-0001', 2);
    await b.put('p1', rec);
    final read = b.get('p1')!;
    final copy = read.stamps.toStored();
    copy['op-0001'] = 99;
    copy['op-9'] = 1;
    expect(b.get('p1')!.stamps.seqOf('op-0001'), 2);
    expect(b.get('p1')!.stamps.length, 1);
  });
}
