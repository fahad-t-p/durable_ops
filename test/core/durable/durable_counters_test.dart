import 'package:test/test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:durable_ops/src/durable/durable_counters.dart';
import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';

import 'durable_test_support.dart';

void main() {
  late DurableHarness h;

  setUp(() async {
    h = DurableHarness(counterBlock: 4);
    await h.start();
  });
  tearDown(() => h.dispose());

  test('counts 1, 2, 3, ... and reserves a block ahead on disk', () async {
    expect(await h.counters.next('c'), 1);
    expect(await h.counters.next('c'), 2);
    expect(await h.counters.reservedLimit('c'), 4);
    for (var i = 3; i <= 4; i++) {
      expect(await h.counters.next('c'), i);
    }
    expect(await h.counters.reservedLimit('c'), 4);
    expect(await h.counters.next('c'), 5);
    expect(await h.counters.reservedLimit('c'), 8);
  });

  test('counters are independent', () async {
    expect(await h.counters.next('a'), 1);
    expect(await h.counters.next('b'), 1);
    expect(await h.counters.next('a'), 2);
  });

  test('a restart never repeats a number that may have been handed out',
      () async {
    final seen = <int>[];
    for (var i = 0; i < 6; i++) {
      seen.add(await h.counters.next('c'));
    }
    await h.restart();
    final afterRestart = await h.counters.next('c');
    expect(afterRestart, greaterThan(seen.last));
    expect(seen.contains(afterRestart), isFalse);
    // Several restarts in a row keep rising.
    var last = afterRestart;
    for (var i = 0; i < 3; i++) {
      await h.restart();
      final next = await h.counters.next('c');
      expect(next, greaterThan(last));
      last = next;
    }
  });

  test('concurrent allocation gives unique, gap-free-in-process numbers',
      () async {
    final results =
        await Future.wait([for (var i = 0; i < 40; i++) h.counters.next('c')]);
    expect(results.toSet().length, 40);
    final sorted = [...results]..sort();
    expect(sorted, [for (var i = 1; i <= 40; i++) i]);
  });

  test(
      'a reservation that confirmably failed hands out nothing and a retry '
      'works', () async {
    h.writer.failNext(Fault.throwBeforeApply, box: DurableCounters.metaBoxName);
    await expectLater(h.counters.next('c'), throwsA(isA<WriteNotApplied>()));
    expect(await h.counters.reservedLimit('c'), 0);
    expect(await h.counters.next('c'), 1);
  });

  test(
      'a reservation that threw after it was committed is verified from '
      'disk and used', () async {
    h.writer.failNext(Fault.applyThenThrow, box: DurableCounters.metaBoxName);
    expect(await h.counters.next('c'), 1);
    expect(await h.counters.reservedLimit('c'), 4);
    expect(await h.counters.next('c'), 2);
  });

  test(
      'an unverifiable reservation hands out nothing; after a restart the '
      'counter is above anything that could have been given', () async {
    h.writer.failNext(Fault.otherValueThenThrow,
        box: DurableCounters.metaBoxName, otherValue: 100);
    await expectLater(
        h.counters.next('c'), throwsA(isA<UnknownWriteOutcome>()));
    expect(h.storage.isQuarantined(DurableCounters.metaBoxName), isTrue);
    // While quarantined nothing can be allocated.
    await expectLater(
        h.counters.next('c'), throwsA(isA<StorageAccessException>()));
    await h.restart();
    expect(await h.counters.next('c'), 101);
  });

  test('invalid counter names are refused', () async {
    await expectLater(h.counters.next('a/b'), throwsArgumentError);
    await expectLater(h.counters.next(''), throwsArgumentError);
  });

  test('a stored value that is not a number is never used', () async {
    final raw = await Hive.openBox<dynamic>(DurableCounters.metaBoxName);
    await raw.put('counter/bad', 'abc');
    await raw.close();
    await expectLater(h.counters.next('bad'), throwsA(anything));
    // Other counters still work after the failure.
    expect(await h.counters.next('good'), 1);
  });

  test('resetCache reloads from disk and never goes backwards', () async {
    expect(await h.counters.next('c'), 1);
    h.counters.resetCache();
    expect(await h.counters.next('c'), 5); // the whole block counted as used
  });

  group('hardening', () {
    test('two instances over one storage never hand out the same number',
        () async {
      final other = DurableCounters(h.storage, writer: h.writer, blockSize: 4);
      final results = await Future.wait([
        for (var i = 0; i < 20; i++) h.counters.next('c'),
        for (var i = 0; i < 20; i++) other.next('c'),
      ]);
      expect(results.toSet().length, 40);
    });

    test('a stale instance re-reads the disk limit before reserving', () async {
      final other = DurableCounters(h.storage, writer: h.writer, blockSize: 4);
      expect(await h.counters.next('c'), 1);
      for (var i = 0; i < 4; i++) {
        await other.next('c'); // 5..8 (other reserved 5..8)
      }
      // h.counters exhausts its block (2,3,4) and must reserve above 8.
      final seen = <int>[];
      for (var i = 0; i < 4; i++) {
        seen.add(await h.counters.next('c'));
      }
      expect(seen.every((n) => n > 8 || n <= 4), isTrue);
      expect(seen.toSet().length, 4);
    });

    test('a damaged record blocks allocation and is not overwritten', () async {
      final raw = await Hive.openBox<dynamic>(DurableCounters.metaBoxName);
      await raw.put('counter/bad', -5);
      await raw.close();
      await expectLater(h.counters.next('bad'), throwsA(isA<CounterCorrupt>()));
      await expectLater(h.counters.next('bad'), throwsA(isA<CounterCorrupt>()));
      final again =
          await h.storage.openManaged<int>(DurableCounters.metaBoxName);
      expect(again.get('counter/bad'), -5);
    });

    test('a missing record is unverifiable when fresh is not allowed',
        () async {
      await expectLater(h.counters.next('c', allowFresh: false),
          throwsA(isA<CounterUnverifiable>()));
      expect(await h.counters.reservedLimitOrNull('c'), isNull);
    });

    test('the counter stops before the exact-integer limit', () async {
      await h.counters.raiseTo('c', DurableCounters.maxCounter - 4);
      for (var i = 0; i < 4; i++) {
        expect(await h.counters.next('c'), DurableCounters.maxCounter - 3 + i);
      }
      await expectLater(h.counters.next('c'), throwsA(isA<CounterExhausted>()));
    });

    test('raiseTo only raises', () async {
      await h.counters.raiseTo('c', 50);
      await h.counters.raiseTo('c', 10);
      expect(await h.counters.reservedLimit('c'), 50);
      expect(await h.counters.next('c'), 51);
    });
  });
}
