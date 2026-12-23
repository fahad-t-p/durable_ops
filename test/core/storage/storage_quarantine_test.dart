import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';
import 'package:durable_ops/src/storage/storage_gate.dart';

import '../durable/durable_test_support.dart';

// Physical-box quarantine, on real Hive files.

void main() {
  late Directory dir;
  late StorageCoordinator storage;
  var n = 0;
  String boxName() => 'q_box_${n++}';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('durable_ops_quarantine_');
    Hive.init(dir.path);
    StorageCoordinator.resetPhysicalStateForTesting(Hive);
    storage = StorageCoordinator.isolatedForTesting(Hive,
        gate: StorageGate(acquireTimeout: const Duration(seconds: 2)));
  });

  tearDown(() async {
    await Hive.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('marking is synchronous and refuses every reader and writer', () async {
    final name = boxName();
    final a = await storage.openManaged<String>(name);
    await a.put('k', 'v');
    storage.markQuarantined(name);

    expect(storage.isQuarantined(name.toUpperCase()), isTrue);
    expect(a.isOpen, isFalse);
    expect(() => a.get('k'), throwsA(isA<BoxQuarantined>()));
    expect(() => a.containsKey('k'), throwsA(isA<BoxQuarantined>()));
    expect(() => a.length, throwsA(isA<BoxQuarantined>()));
    await expectLater(a.put('x', 'y'), throwsA(isA<BoxQuarantined>()));
    await expectLater(a.flush(), throwsA(isA<BoxQuarantined>()));
    await expectLater(
        storage.openManaged<String>(name), throwsA(isA<BoxQuarantined>()));
    await expectLater(
        storage.openManagedLazy<String>(name), throwsA(isA<BoxQuarantined>()));
  });

  test('other boxes are not affected', () async {
    final bad = await storage.openManaged<String>(boxName());
    final good = await storage.openManaged<String>(boxName());
    storage.markQuarantined(bad.name);
    await good.put('k', 'v');
    expect(good.get('k'), 'v');
  });

  test(
      'quarantine closes and reopens the box, verifies, then releases with '
      'fresh handles; every old handle is stale', () async {
    final name = boxName();
    final first = await storage.openManaged<String>(name);
    final second = await storage.openManaged<String>(name); // same physical box
    await first.put('k', 'v');

    final outcome = await storage.quarantineVerifyRelease<String>(name, (view) {
      expect(view.get('k'), 'v');
      expect(view.containsKey('k'), isTrue);
      expect(view.length, 1);
      return true;
    });
    expect(outcome.released, isTrue);
    expect(storage.isQuarantined(name), isFalse);
    expect(() => first.get('k'), throwsA(isA<StaleStorageHandle>()));
    expect(() => second.get('k'), throwsA(isA<StaleStorageHandle>()));
    expect((await storage.openManaged<String>(name)).get('k'), 'v');
  });

  test('a failed verification keeps the box quarantined', () async {
    final name = boxName();
    final box = await storage.openManaged<String>(name);
    final outcome =
        await storage.quarantineVerifyRelease<String>(name, (view) => false);
    expect(outcome.released, isFalse);
    expect(outcome.error, isNull);
    expect(storage.isQuarantined(name), isTrue);
    expect(() => box.get('k'), throwsA(isA<BoxQuarantined>()));
  });

  test('a verification that throws keeps the box quarantined and reports it',
      () async {
    final name = boxName();
    await storage.openManaged<String>(name);
    final outcome = await storage.quarantineVerifyRelease<String>(
        name, (view) => throw StateError('cannot decode'));
    expect(outcome.released, isFalse);
    expect(outcome.error, isA<StateError>());
    expect(storage.isQuarantined(name), isTrue);
  });

  test(
      'a box this coordinator never opened is still opened and verified '
      'by name, then released', () async {
    final outcome = await storage.quarantineVerifyRelease<String>(
        'never_opened', (view) => true);
    expect(outcome.released, isTrue);
    expect(storage.isQuarantined('never_opened'), isFalse);
  });

  test('it waits for calls already running on the box, never cancels them',
      () async {
    final name = boxName();
    final real = await Hive.openBox<String>(name);
    final release = Completer<void>();
    final handle = storage.adoptBox<String>(
        FaultyBox<String>(real, putBehavior: (inner, k, v) async {
      await release.future;
      await inner.put(k, v);
    }));

    final running = handle.put('slow', 'written');
    await pump();
    var finished = false;
    final q = storage
        .quarantineVerifyRelease<String>(
            name, (view) => view.containsKey('slow'))
        .then((o) {
      finished = true;
      return o;
    });
    await pump(100);
    expect(finished, isFalse, reason: 'must wait for the running write');
    // New calls are refused immediately while it waits.
    expect(() => handle.get('slow'), throwsA(isA<BoxQuarantined>()));

    release.complete();
    await running; // the running write completes, it was not cancelled
    final outcome = await q;
    expect(outcome.released, isTrue,
        reason: 'the write landed before the close');
  });

  test('a running call that never finishes keeps the box quarantined',
      () async {
    final name = boxName();
    final real = await Hive.openBox<String>(name);
    final release = Completer<void>();
    final handle = storage.adoptBox<String>(
        FaultyBox<String>(real, putBehavior: (inner, k, v) => release.future));

    final running = handle.put('k', 'v');
    await pump();
    final outcome = await storage.quarantineVerifyRelease<String>(
        name, (view) => true,
        settleTimeout: const Duration(milliseconds: 100));
    expect(outcome.released, isFalse);
    expect(outcome.error, isA<QuarantineSettleTimeout>());
    expect(storage.isQuarantined(name), isTrue);
    release.complete();
    await running;
  });

  test(
      'quarantine runs inside an operation without taking the exclusive '
      'section', () async {
    final name = boxName();
    await storage.openManaged<String>(name);
    final outcome = await storage.runOperation(
        () => storage.quarantineVerifyRelease<String>(name, (view) => true));
    expect(outcome.released, isTrue);
  });

  test('closeAll does not release a quarantine', () async {
    final name = boxName();
    await storage.openManaged<String>(name);
    storage.markQuarantined(name);
    await storage.closeAll();
    expect(storage.isQuarantined(name), isTrue);
    await expectLater(
        storage.openManaged<String>(name), throwsA(isA<BoxQuarantined>()));
  });

  group('hardening', () {
    test(
        'concurrent quarantine requests leave the box usable once all '
        'verified', () async {
      final name = boxName();
      final box = await storage.openManaged<String>(name);
      await box.put('k', 'v');
      final outcomes = await Future.wait([
        for (var i = 0; i < 4; i++)
          storage.quarantineVerifyRelease<String>(
              name, (view) => view.get('k') == 'v'),
      ]);
      expect(outcomes.every((o) => o.released), isTrue);
      expect(storage.isQuarantined(name), isFalse);
      final again = await storage.openManaged<String>(name);
      expect(again.get('k'), 'v');
    });

    test('a failed verification then a successful retry releases the box',
        () async {
      final name = boxName();
      await storage.openManaged<String>(name);
      expect(
          (await storage.quarantineVerifyRelease<String>(name, (v) => false))
              .released,
          isFalse);
      expect(
          (await storage.quarantineVerifyRelease<String>(name, (v) => true))
              .released,
          isTrue);
      expect(storage.isQuarantined(name), isFalse);
    });

    test(
        'a second coordinator over the same Hive cannot bypass a '
        'quarantine', () async {
      final name = boxName();
      await storage.openManaged<String>(name);
      storage.markQuarantined(name);
      final other = StorageCoordinator.isolatedForTesting(Hive);
      expect(other.isQuarantined(name), isTrue);
      await expectLater(
          other.openManaged<String>(name), throwsA(isA<BoxQuarantined>()));
    });

    test('exclusive maintenance and quarantine do not deadlock', () async {
      final name = boxName();
      await storage.openManaged<String>(name);
      final results = await Future.wait<Object?>([
        storage.quarantineVerifyRelease<String>(name, (v) => true),
        storage.closeAll(),
        storage.quarantineVerifyRelease<String>(name, (v) => true),
      ]).timeout(const Duration(seconds: 20));
      expect(results, hasLength(3));
    });

    test('a lazy box can be verified and released', () async {
      final name = boxName();
      final lazy = await storage.openManagedLazy<String>(name);
      await lazy.put('k', 'v');
      final outcome = await storage.quarantineVerifyReleaseLazy<String>(
          name, (view) async => (await view.get('k')) == 'v');
      expect(outcome.released, isTrue);
      final again = await storage.openManagedLazy<String>(name);
      expect(await again.get('k'), 'v');
    });
  });
}
