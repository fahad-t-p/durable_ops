import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:durable_ops/src/services/local_write_locks.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';
import 'package:durable_ops/src/storage/storage_gate.dart';

// These tests use REAL Hive files in a temporary folder. Nothing about the
// storage is mocked.

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  late Directory dir;
  late StorageCoordinator storage;
  late int boxCounter;

  String boxName() => 'coord_test_${boxCounter++}';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('durable_ops_storage_');
    Hive.init(dir.path);
    boxCounter = 0;
    storage = StorageCoordinator.isolatedForTesting(
      Hive,
      gate: StorageGate(acquireTimeout: const Duration(milliseconds: 300)),
    );
  });

  tearDown(() async {
    await Hive.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  group('one coordinator per storage', () {
    test('forHive always returns the same coordinator', () {
      expect(
          identical(StorageCoordinator.forHive(Hive),
              StorageCoordinator.forHive(Hive)),
          isTrue);
      expect(
          identical(
              StorageCoordinator.instance, StorageCoordinator.forHive(Hive)),
          isTrue);
    });

    test('an isolated coordinator is a different object (tests only)', () {
      expect(identical(storage, StorageCoordinator.forHive(Hive)), isFalse);
    });
  });

  group('managed boxes behave like the box underneath', () {
    test('put, get, delete, keys, values, toMap and persistence', () async {
      final name = boxName();
      final box = await storage.openManaged<dynamic>(name);

      expect(box.get('missing'), isNull);
      expect(box.get('missing', defaultValue: 7), 7);

      await box.put('a', 1);
      await box.put('b', 'two');
      expect(box.get('a'), 1);
      expect(box.containsKey('b'), isTrue);
      expect(box.length, 2);
      expect(box.keys.toSet(), {'a', 'b'});
      expect(box.values.toSet(), {1, 'two'});
      expect(box.toMap(), {'a': 1, 'b': 'two'});

      await box.delete('a');
      expect(box.containsKey('a'), isFalse);

      await box.putAll({'c': 3, 'd': 4});
      expect(box.length, 3);
      await box.deleteAll(['c', 'd']);
      expect(box.length, 1);

      final key = await box.add('auto');
      expect(box.get(key), 'auto');

      // The data really is on disk: close everything, open again.
      await storage.closeAll();
      final again = await storage.openManaged<dynamic>(name);
      expect(again.get('b'), 'two');
      expect(again.get(key), 'auto');
    });

    test('typed boxes keep their type', () async {
      final box = await storage.openManaged<List<dynamic>>(boxName());
      await box.put('list', <dynamic>[1, 2, 3]);
      final List<dynamic>? read = box.get('list');
      expect(read, [1, 2, 3]);
    });

    test('opening the same box twice returns the same handle', () async {
      final name = boxName();
      final a = await storage.openManaged<dynamic>(name);
      final b = await storage.openManaged<dynamic>(name);
      expect(identical(a, b), isTrue);
    });

    test('lazy boxes read, write and delete', () async {
      final box = await storage.openManagedLazy<String>(boxName());
      expect(await box.get('k'), isNull);
      await box.put('k', 'v');
      expect(await box.get('k'), 'v');
      expect(box.containsKey('k'), isTrue);
      expect(box.keys.toList(), ['k']);
      await box.delete('k');
      expect(await box.get('k'), isNull);
    });

    test('a box the test opened itself can be adopted', () async {
      final raw = await Hive.openBox<dynamic>(boxName());
      final adopted = storage.adoptBox<dynamic>(raw);
      await adopted.put('x', 1);
      expect(raw.get('x'), 1);
    });

    test('a failing write releases its section', () async {
      final box = await storage.openManaged<dynamic>(boxName());
      // Hive cannot store an object it has no adapter for.
      await expectLater(box.put('bad', Object()), throwsA(anything));
      expect(storage.gate.inFlightCount, 0);
      await box.put('good', 1);
      expect(box.get('good'), 1);
    });
  });

  group('shared permits', () {
    test('writes to different boxes run at the same time', () async {
      final a = await storage.openManaged<dynamic>(boxName());
      final b = await storage.openManaged<dynamic>(boxName());

      final f1 = a.put('k', 1);
      final f2 = b.put('k', 2);
      // Both counted before either finished: nothing serialised them.
      expect(storage.gate.inFlightCount, 2);
      await Future.wait([f1, f2]);
      expect(storage.gate.inFlightCount, 0);
      expect(a.get('k'), 1);
      expect(b.get('k'), 2);
    });
  });

  group('closing every box (exclusive)', () {
    test('waits for a running write, which still completes', () async {
      final name = boxName();
      final box = await storage.openManaged<dynamic>(name);

      final write = box.put('k', 'value');
      final close = storage.closeAll();
      await Future.wait([write, close]);

      final again = await storage.openManaged<dynamic>(name);
      expect(again.get('k'), 'value');
    });

    test('waits for a long running shared section and does not cut it short',
        () async {
      final release = Completer<void>();
      var workFinished = false;
      final work = storage.runShared(() async {
        await release.future;
        workFinished = true;
      });
      await _settle();

      var closed = false;
      final close = storage.closeAll().then((_) => closed = true);
      await _settle();
      expect(closed, isFalse);

      release.complete();
      await Future.wait([work, close]);
      expect(workFinished, isTrue);
      expect(closed, isTrue);
    });

    test('closeAll that cannot get the gate fails and closes nothing',
        () async {
      final name = boxName();
      final box = await storage.openManaged<dynamic>(name);
      final release = Completer<void>();
      final work = storage.runShared(() => release.future);
      await _settle();

      await expectLater(storage.closeAll(), throwsA(isA<StorageGateTimeout>()));
      expect(box.isOpen, isTrue, reason: 'nothing was closed');
      await box.put('still', 'works');

      release.complete();
      await work;
    });

    test(
        'a write that was waiting behind closeAll fails cleanly instead of '
        'touching a closed box', () async {
      final name = boxName();
      final box = await storage.openManaged<dynamic>(name);
      final release = Completer<void>();
      final blocker = storage.runShared(() => release.future);
      await _settle();

      final close = storage.closeAll();
      await _settle();
      final lateWrite = box.put('k', 'late'); // arrives while closeAll drains
      final lateResult =
          expectLater(lateWrite, throwsA(isA<StaleStorageHandle>()));

      release.complete();
      await Future.wait([blocker, close]);
      await lateResult;

      final fresh = await storage.openManaged<dynamic>(name);
      expect(fresh.containsKey('k'), isFalse);
    });
  });

  group('handle lifecycle', () {
    test('handles from before closeAll are stale, fresh ones work', () async {
      final name = boxName();
      final old = await storage.openManaged<dynamic>(name);
      await old.put('k', 1);
      expect(old.isOpen, isTrue);

      await storage.closeAll();
      expect(old.isOpen, isFalse);
      expect(() => old.get('k'), throwsA(isA<StaleStorageHandle>()));
      expect(() => old.keys, throwsA(isA<StaleStorageHandle>()));
      await expectLater(old.put('k', 2), throwsA(isA<StaleStorageHandle>()));

      final fresh = await storage.openManaged<dynamic>(name);
      expect(identical(fresh, old), isFalse);
      expect(fresh.get('k'), 1);
      expect(storage.epoch, 1);
    });

    test('a box closed from outside is reopened as a new handle', () async {
      final name = boxName();
      final first = await storage.openManaged<dynamic>(name);
      await first.put('k', 1);
      await Hive.close(); // something else closed it
      Hive.init(dir.path);
      final second = await storage.openManaged<dynamic>(name);
      expect(identical(first, second), isFalse);
      expect(second.get('k'), 1);
    });

    test('lazy handles go stale too', () async {
      final name = boxName();
      final old = await storage.openManagedLazy<String>(name);
      await storage.closeAll();
      await expectLater(old.get('k'), throwsA(isA<StaleStorageHandle>()));
    });
  });

  group('compaction coordination', () {
    test(
        'an explicit compaction waits for running storage work and keeps '
        'the data', () async {
      final name = boxName();
      final box = await storage.openManaged<dynamic>(name);
      for (var i = 0; i < 100; i++) {
        await box.put('k', i); // leaves dead entries behind
      }
      final release = Completer<void>();
      final work = storage.runShared(() => release.future);
      await _settle();

      var compacted = false;
      final compaction = storage.compact(name).then((_) => compacted = true);
      await _settle();
      expect(compacted, isFalse, reason: 'must wait for the running work');

      release.complete();
      await Future.wait([work, compaction]);
      expect(compacted, isTrue);
      expect(box.get('k'), 99);

      await storage.closeAll();
      final again = await storage.openManaged<dynamic>(name);
      expect(again.get('k'), 99);
    });

    test('compacting a box the coordinator does not know is refused', () async {
      await expectLater(storage.compact('never_opened'), throwsStateError);
    });

    test(
        'Hive compacts by itself inside writes, so many overwrites never '
        'overlap an exclusive section and lose nothing', () async {
      final name = boxName();
      final box = await storage.openManaged<dynamic>(name);

      var exclusiveSawWrites = false;
      final writes = <Future<void>>[];
      for (var i = 0; i < 300; i++) {
        writes.add(box.put('k', i));
      }
      final exclusive = storage.runExclusive(() async {
        // Every write that started before us has finished: none is running.
        exclusiveSawWrites = storage.gate.inFlightCount != 0;
      });
      await Future.wait([...writes, exclusive]);
      expect(exclusiveSawWrites, isFalse);

      await storage.closeAll();
      final again = await storage.openManaged<dynamic>(name);
      expect(again.get('k'), 299);
    });
  });

  group('lock order with LocalWriteLocks', () {
    test(
        'writers under dataset locks and a restore-style exclusive section '
        '(LocalWriteLocks first, gate second) never deadlock', () async {
      final locks = LocalWriteLocks();
      final box = await storage.openManaged<dynamic>(boxName());

      final writers = <Future<void>>[
        for (var i = 0; i < 8; i++)
          locks.run('tenant-1', 'products', () async {
            await box.put('w$i', i);
            await box.put('w$i-again', i);
          }),
      ];
      final restore = locks.runExclusive(() => storage.closeAll());

      await Future.wait([...writers, restore])
          .timeout(const Duration(seconds: 10));
      expect(storage.gate.inFlightCount, 0);
    });

    test(
        'a storage call made while holding a dataset lock completes even '
        'when an exclusive request is waiting', () async {
      final locks = LocalWriteLocks();
      final box = await storage.openManaged<dynamic>(boxName());
      final hold = Completer<void>();

      final writer = locks.run('t', 'sales', () async {
        await hold.future;
        await box.put('k', 1);
      });
      await _settle();

      // Restore-style order: dataset locks first. It waits for the writer.
      final restore = locks.runExclusive(() => storage.closeAll());
      await _settle();

      hold.complete();
      await Future.wait([writer, restore]).timeout(const Duration(seconds: 10));
      expect(storage.gate.isExclusivePending, isFalse);
    });

    test('the gate does not ask for a dataset lock itself', () async {
      // An exclusive storage section that runs while nobody holds a dataset
      // lock must be able to finish without touching LocalWriteLocks at all.
      final locks = LocalWriteLocks();
      await storage.runExclusive(() async {});
      expect(locks.activeLockCount, 0);
    });
  });

  group('synchronous reads and maintenance', () {
    test(
        'reads from outside are refused while boxes are being closed, the '
        'maintenance itself can still read, and reads work again afterwards',
        () async {
      final box = await storage.openManaged<dynamic>(boxName());
      await box.put('k', 'v');
      final inside = Completer<void>();
      final hold = Completer<void>();
      Object? outsideError;
      dynamic ownerRead;

      final maintenance = storage.runExclusive(() async {
        ownerRead = box.get('k'); // the owner may read
        inside.complete();
        await hold.future;
      }, blocksReads: true);
      await inside.future;

      // A read from code that is not part of the maintenance, in the root
      // zone so that it cannot inherit anything.
      Zone.root.run(() {
        try {
          box.get('k');
        } catch (e) {
          outsideError = e;
        }
      });
      expect(outsideError, isA<StorageUnavailable>(),
          reason: 'a refusal must be an exception, never an empty result');
      expect(() => Zone.root.run(() => box.keys),
          throwsA(isA<StorageUnavailable>()));
      expect(() => Zone.root.run(() => box.values),
          throwsA(isA<StorageUnavailable>()));
      expect(() => Zone.root.run(() => box.toMap()),
          throwsA(isA<StorageUnavailable>()));
      expect(() => Zone.root.run(() => box.containsKey('k')),
          throwsA(isA<StorageUnavailable>()));

      hold.complete();
      await maintenance;
      expect(ownerRead, 'v');
      expect(box.get('k'), 'v');
      expect(storage.isReadBlocked, isFalse);
    });

    test('a maintenance section that only copies files can leave reads on',
        () async {
      final box = await storage.openManaged<dynamic>(boxName());
      await box.put('k', 'v');
      final hold = Completer<void>();
      final inside = Completer<void>();
      final snapshot = storage.runExclusive(() async {
        inside.complete();
        await hold.future;
      });
      await inside.future;
      expect(Zone.root.run(() => box.get('k')), 'v');
      hold.complete();
      await snapshot;
    });

    test('reads are not refused while an exclusive request is only waiting',
        () async {
      final box = await storage.openManaged<dynamic>(boxName());
      await box.put('k', 'v');
      final release = Completer<void>();
      final running = storage.runShared(() => release.future);
      await _settle();
      final close = storage.closeAll();
      await _settle();
      expect(box.get('k'), 'v', reason: 'nothing is closed yet');
      release.complete();
      await Future.wait([running, close]);
    });

    test('writes wait for maintenance instead of failing', () async {
      final name = boxName();
      final box = await storage.openManaged<dynamic>(name);
      final inside = Completer<void>();
      final hold = Completer<void>();
      final maintenance = storage.runExclusive(() async {
        inside.complete();
        await hold.future;
      }, blocksReads: true);
      await inside.future;

      var written = false;
      final write = box.put('k', 'v').then((_) => written = true);
      await _settle();
      expect(written, isFalse);

      hold.complete();
      await Future.wait([maintenance, write]);
      expect(box.get('k'), 'v');
    });

    test('closeAllWhileExclusive outside an exclusive section is refused',
        () async {
      await expectLater(storage.closeAllWhileExclusive(), throwsStateError);
    });

    test('a read through a stale handle is an exception, not an empty result',
        () async {
      final box = await storage.openManaged<dynamic>(boxName());
      await box.put('k', 'v');
      await storage.closeAll();
      expect(() => box.get('k'), throwsA(isA<StorageAccessException>()));
      expect(() => box.values, throwsA(isA<StorageAccessException>()));
    });

    test(
        'keys and values are copies that cannot be used to reach the live '
        'box later', () async {
      final box = await storage.openManaged<dynamic>(boxName());
      await box.put('a', 1);
      final keys = box.keys;
      final values = box.values;
      await box.put('b', 2);
      await box.delete('a');
      expect(keys.toList(), ['a']);
      expect(values.toList(), [1]);
      expect(box.keys.toSet(), {'b'});

      await storage.closeAll();
      // The copies stay readable and unchanged; they hold no box.
      expect(keys.toList(), ['a']);
    });

    test('lazy box keys are a copy too', () async {
      final box = await storage.openManagedLazy<String>(boxName());
      await box.put('a', 'x');
      final keys = box.keys;
      await box.put('b', 'y');
      expect(keys.toList(), ['a']);
    });
  });

  group('one logical operation, many writes', () {
    test(
        'an exclusive request during a multi-write operation waits for the '
        'whole operation (storage operation)', () async {
      final box = await storage.openManaged<dynamic>(boxName());
      final middle = Completer<void>();
      final proceed = Completer<void>();
      Map<dynamic, dynamic>? seenInside;

      final operation = storage.runOperation(() async {
        await box.put('a', 1);
        middle.complete();
        await proceed.future; // the exclusive request arrives here
        await box.put('b', 2);
      });
      await middle.future;

      final maintenance = storage.runExclusive(() async {
        seenInside = Map<dynamic, dynamic>.of(box.toMap());
      });
      await _settle();
      expect(seenInside, isNull, reason: 'must not start between the writes');

      proceed.complete();
      await Future.wait([operation, maintenance]);
      expect(seenInside, {'a': 1, 'b': 2});
    });

    test('the same holds for an operation under LocalWriteLocks', () async {
      final locks = LocalWriteLocks(gate: storage.gate);
      final box = await storage.openManaged<dynamic>(boxName());
      final middle = Completer<void>();
      final proceed = Completer<void>();
      Map<dynamic, dynamic>? seenInside;

      final operation = locks.runAll('t', ['products', 'parties'], () async {
        await box.put('a', 1);
        middle.complete();
        await proceed.future;
        await box.put('b', 2);
      });
      await middle.future;

      final maintenance = locks.runExclusive(() async {
        seenInside = Map<dynamic, dynamic>.of(box.toMap());
      });
      await _settle();
      expect(seenInside, isNull);

      proceed.complete();
      await Future.wait([operation, maintenance]);
      expect(seenInside, {'a': 1, 'b': 2});
    });

    test(
        'a call the operation left unawaited is still finished before an '
        'exclusive section starts', () async {
      final box = await storage.openManaged<dynamic>(boxName());
      await storage.runOperation(() async {
        unawaited(box.put('k', 'late'));
      });
      Object? seen;
      await storage.runExclusive(() async {
        seen = box.get('k');
      });
      expect(seen, 'late');
    });
  });

  group('one lock hierarchy: storage gate, then dataset locks', () {
    test('taking a dataset lock enters the storage gate first', () async {
      final locks = LocalWriteLocks(gate: storage.gate);
      expect(storage.gate.isHeldHere, isFalse);
      await locks.run('t', 'sales', () async {
        expect(storage.gate.isHeldHere, isTrue);
        expect(storage.gate.isExclusiveHeldHere, isFalse);
      });
    });

    test(
        'the exclusive request, an operation holding a lock and another '
        'operation waiting for that lock finish in order, with no deadlock',
        () async {
      final locks = LocalWriteLocks(gate: storage.gate);
      final box = await storage.openManaged<dynamic>(boxName());
      final aHoldsLock = Completer<void>();
      final releaseA = Completer<void>();
      final bWantsLock = Completer<void>();
      final log = <String>[];

      // A: holds the dataset lock (and a gate section) and then writes.
      final a = locks.run('t', 'sales', () async {
        aHoldsLock.complete();
        await releaseA.future;
        await box.put('a', 1); // nested call: never waits for the gate
        log.add('A done');
      });
      await aHoldsLock.future;

      // B: holds a gate section and then asks for A's lock.
      final b = storage.runOperation(() async {
        bWantsLock.complete();
        await locks.run('t', 'sales', () async {
          await box.put('b', 2);
          log.add('B done');
        });
      });
      await bWantsLock.future;

      // An exclusive request arrives while both are in flight.
      final exclusive = locks.runExclusive(() async {
        log.add('exclusive');
      });
      await _settle();
      expect(log, isEmpty);

      releaseA.complete();
      await Future.wait([a, b, exclusive]).timeout(const Duration(seconds: 10));
      expect(log, ['A done', 'B done', 'exclusive']);
    });

    test(
        'an exclusive request cannot be made from inside an operation or '
        'from inside a lock', () async {
      final locks = LocalWriteLocks(gate: storage.gate);
      await expectLater(
        storage.runOperation(() => storage.runExclusive(() async {})),
        throwsStateError,
      );
      await expectLater(
        locks.run('t', 'sales', () => storage.runExclusive(() async {})),
        throwsStateError,
      );
      await expectLater(
        locks.run('t', 'sales', () => locks.runExclusive(() async {})),
        throwsStateError,
      );
      await expectLater(
        storage.runOperation(() => locks.runExclusive(() async {})),
        throwsStateError,
      );
      expect(storage.gate.inFlightCount, 0);
    });

    test('LocalWriteLocks.runExclusive is the exclusive storage section',
        () async {
      final locks = LocalWriteLocks(gate: storage.gate);
      final inside = Completer<void>();
      final hold = Completer<void>();
      final log = <String>[];

      final maintenance = locks.runExclusive(() async {
        expect(storage.gate.isExclusiveHeldHere, isTrue);
        inside.complete();
        await hold.future;
        log.add('maintenance end');
      });
      await inside.future;

      final operation = storage.runOperation(() async => log.add('operation'));
      final locked = locks.run('t', 'sales', () async => log.add('locked'));
      await _settle();
      expect(log, isEmpty);

      hold.complete();
      await Future.wait([maintenance, operation, locked]);
      expect(log.first, 'maintenance end');
    });

    test(
        'the restore order (storage exclusive, then locks exclusive, then '
        'close) works and leaves no lock behind', () async {
      final locks = LocalWriteLocks(gate: storage.gate);
      final box = await storage.openManaged<dynamic>(boxName());
      await box.put('k', 1);
      await storage.runExclusive(() => locks.runExclusive(() async {
            await storage.closeAllWhileExclusive();
          }));
      expect(locks.isExclusive, isFalse);
      expect(locks.activeLockCount, 0);
      expect(storage.gate.isExclusivePending, isFalse);
      expect(() => box.get('k'), throwsA(isA<StaleStorageHandle>()));
    });

    test('the shared locks and the app coordinator use one gate', () {
      expect(
          identical(
              LocalWriteLocks.shared.gate, StorageCoordinator.instance.gate),
          isTrue);
      expect(
          identical(StorageCoordinator.forHive(Hive).gate,
              StorageCoordinator.instance.gate),
          isTrue);
    });
  });
}
