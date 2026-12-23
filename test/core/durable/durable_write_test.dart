import 'package:test/test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

import 'durable_test_support.dart';

// Real Hive files in a temporary folder. Failures are injected with
// FaultyBox at exact points; nothing else is mocked.

void main() {
  late DurableHarness h;
  late DurableWriter writer;
  var n = 0;
  String boxName() => 'dw_box_${n++}';

  setUp(() async {
    h = DurableHarness();
    await h.start();
    writer =
        DurableWriter(h.storage, settleTimeout: const Duration(seconds: 1));
  });

  tearDown(() => h.dispose());

  /// A managed handle on a faulty wrapper of a real box.
  Future<ManagedBox<String>> faultyHandle(String name,
      {Future<void> Function(Box<String> inner, dynamic key, String value)? put,
      Future<void> Function(Box<String> inner)? flush}) async {
    final real = await Hive.openBox<String>(name);
    final faulty =
        FaultyBox<String>(real, putBehavior: put, flushBehavior: flush);
    return h.storage.adoptBox<String>(faulty);
  }

  test('a normal write is applied and readable', () async {
    final box = await h.storage.openManaged<String>(boxName());
    final r = await writer.put<String>(box, 'k', 'v');
    expect(r.outcome, WriteOutcome.applied);
    expect(r.verifiedAfterQuarantine, isFalse);
    expect(box.get('k'), 'v');
    r.requireApplied(box.name, 'k'); // does not throw
  });

  test('a call refused before reaching the box is a confirmed non-effect',
      () async {
    final box = await h.storage.openManaged<String>(boxName());
    await h.storage.closeAll(); // the handle is stale now
    final r = await writer.put<String>(box, 'k', 'v');
    expect(r.outcome, WriteOutcome.notApplied);
    expect(r.error, isA<StaleStorageHandle>());
    expect(
        () => r.requireApplied(box.name, 'k'), throwsA(isA<WriteNotApplied>()));
  });

  test('a write on a quarantined box is refused before it starts', () async {
    final name = boxName();
    final box = await h.storage.openManaged<String>(name);
    h.storage.markQuarantined(name);
    final r = await writer.put<String>(box, 'k', 'v');
    expect(r.outcome, WriteOutcome.notApplied);
    expect(r.error, isA<BoxQuarantined>());
  });

  test('an exception after a committed write is not proof of absence',
      () async {
    final name = boxName();
    final box = await faultyHandle(name, put: (inner, k, v) async {
      await inner.put(k, v);
      throw StateError('compaction failed after the commit');
    });
    final r = await writer.put<String>(box, 'k', 'new');
    expect(r.outcome, WriteOutcome.applied);
    expect(r.verifiedAfterQuarantine, isTrue);
    expect(r.evidence, contains('new value was found'));
    // The box was released and offers fresh handles; the old one is stale.
    expect(h.storage.isQuarantined(name), isFalse);
    expect(() => box.get('k'), throwsA(isA<StaleStorageHandle>()));
    final fresh = await h.storage.openManaged<String>(name);
    expect(fresh.get('k'), 'new');
  });

  test('an exception before anything was written is verified as not applied',
      () async {
    final name = boxName();
    final box = await faultyHandle(name,
        put: (inner, k, v) async => throw StateError('disk said no'));
    final r = await writer.put<String>(box, 'k', 'new');
    expect(r.outcome, WriteOutcome.notApplied);
    expect(r.verifiedAfterQuarantine, isTrue);
    expect(h.storage.isQuarantined(name), isFalse);
    final fresh = await h.storage.openManaged<String>(name);
    expect(fresh.containsKey('k'), isFalse);
  });

  test('over an existing value: old value found means not applied', () async {
    final name = boxName();
    final plain = await h.storage.openManaged<String>(name);
    await plain.put('k', 'old');
    final box = await faultyHandle(name,
        put: (inner, k, v) async => throw StateError('boom'));
    final r = await writer.put<String>(box, 'k', 'new');
    expect(r.outcome, WriteOutcome.notApplied);
    expect((await h.storage.openManaged<String>(name)).get('k'), 'old');
  });

  test('a failing flush after the put is verified from the file', () async {
    final name = boxName();
    final box = await faultyHandle(name,
        flush: (inner) async => throw StateError('flush failed'));
    final r = await writer.put<String>(box, 'k', 'v');
    expect(r.outcome, WriteOutcome.applied);
    expect(r.verifiedAfterQuarantine, isTrue);
  });

  test(
      'writing the value that is already there cannot be attributed to this '
      'write unless the caller declares it idempotent', () async {
    final name = boxName();
    final plain = await h.storage.openManaged<String>(name);
    await plain.put('k', 'same');
    final box = await faultyHandle(name,
        put: (inner, k, v) async => throw StateError('boom'));
    final r = await writer.put<String>(box, 'k', 'same');
    expect(r.outcome, WriteOutcome.unknown,
        reason: 'old == new: the evidence cannot say whether this write ran');
    await h.storage.quarantineVerifyRelease<String>(name, (v) => true);
    final box2 = await faultyHandle(name,
        put: (inner, k, v) async => throw StateError('boom'));
    final r2 = await writer.put<String>(box2, 'k', 'same', idempotent: true);
    expect(r2.outcome, WriteOutcome.applied);
  });

  test('a value that is neither old nor new is UNKNOWN and stays quarantined',
      () async {
    final name = boxName();
    final plain = await h.storage.openManaged<String>(name);
    await plain.put('k', 'old');
    final box = await faultyHandle(name, put: (inner, k, v) async {
      await inner.put(k, 'something else');
      throw StateError('boom');
    });
    final r = await writer.put<String>(box, 'k', 'new');
    expect(r.outcome, WriteOutcome.unknown);
    expect(r.verifiedAfterQuarantine, isTrue);
    expect(h.storage.isQuarantined(name), isTrue);
    expect(
        () => r.requireApplied(name, 'k'), throwsA(isA<UnknownWriteOutcome>()));
    // EVERY reader and writer of the physical box is refused, whichever
    // code path or tenant it belongs to.
    await expectLater(
        h.storage.openManaged<String>(name), throwsA(isA<BoxQuarantined>()));
    expect(() => plain.get('k'), throwsA(isA<BoxQuarantined>()));
    expect(() => plain.keys, throwsA(isA<BoxQuarantined>()));
    await expectLater(plain.put('x', 'y'), throwsA(isA<BoxQuarantined>()));
  });

  group('concurrency', () {
    test(
        'concurrent durable writes to one key are serialised and each sees '
        'its own pre-image', () async {
      final name = boxName();
      final box = await h.storage.openManaged<String>(name);
      final results = await Future.wait([
        for (var i = 0; i < 10; i++) writer.put<String>(box, 'k', 'v$i'),
      ]);
      expect(results.every((r) => r.isApplied), isTrue);
      expect(box.get('k'), 'v9');
    });

    test(
        'a foreign writer on the same key during a failing write makes the '
        'outcome unknown', () async {
      final name = boxName();
      final plain = await h.storage.openManaged<String>(name);
      final box = await faultyHandle(name, put: (inner, k, v) async {
        // A writer that bypasses DurableWriter writes the SAME value.
        await plain.put(k, v);
        throw StateError('boom');
      });
      final r = await writer.put<String>(box, 'k', 'new');
      expect(r.outcome, WriteOutcome.unknown);
    });

    test('delete and recreate with the same value is not proof', () async {
      final name = boxName();
      final plain = await h.storage.openManaged<String>(name);
      await plain.put('k', 'x');
      final box = await faultyHandle(name, put: (inner, k, v) async {
        await plain.delete(k);
        await plain.put(k, v);
        throw StateError('boom');
      });
      final r = await writer.put<String>(box, 'k', 'x');
      expect(r.outcome, WriteOutcome.unknown);
    });
  });

  group('mutable values are refused', () {
    test('a list or map value is rejected before anything is written',
        () async {
      final box = await h.storage.openManaged<dynamic>(boxName());
      await expectLater(writer.put<dynamic>(box, 'k', <int>[1]),
          throwsA(isA<ArgumentError>()));
      await expectLater(writer.put<dynamic>(box, 'k', <String, int>{'a': 1}),
          throwsA(isA<ArgumentError>()));
      expect(box.containsKey('k'), isFalse);
      expect((await writer.put<dynamic>(box, 'k', 'ok')).isApplied, isTrue);
    });
  });
}
