import 'dart:async';

import 'package:test/test.dart';
import 'package:durable_ops/src/services/local_write_locks.dart';

// Deterministic: every ordering below is forced with gates (completers) and
// event-loop turns, never with "wait and hope" delays. The only real time used
// is in the two tests about giving up on a lock, where a short limit is the
// thing being tested.

/// A door the test opens when it wants the held operation to carry on.
class Gate {
  final _c = Completer<void>();
  Future<void> get wait => _c.future;
  void open() {
    if (!_c.isCompleted) _c.complete();
  }
}

/// Lets everything that can run right now run (many event-loop turns).
Future<void> settle() async {
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

const t1 = 'tenant-1';
const t2 = 'tenant-2';

void main() {
  late LocalWriteLocks locks;
  setUp(() => locks = LocalWriteLocks());

  group('one dataset of one business', () {
    test('actions run one after another, in the order they asked', () async {
      final log = <String>[];
      final gate = Gate();

      final a = locks.run(t1, 'products', () async {
        log.add('a start');
        await gate.wait;
        log.add('a end');
      });
      final b = locks.run(t1, 'products', () async {
        log.add('b start');
        log.add('b end');
      });
      final c = locks.run(t1, 'products', () async => log.add('c'));

      await settle();
      expect(log, ['a start'], reason: 'b and c must wait for a');

      gate.open();
      await Future.wait([a, b, c]);
      expect(log, ['a start', 'a end', 'b start', 'b end', 'c']);
    });

    test('the value of the action is returned', () async {
      expect(await locks.run(t1, 'x', () async => 42), 42);
    });

    test('rapid read-change-write sequences never overwrite each other',
        () async {
      var stored = 0;
      Future<void> addOne() => locks.run(t1, 'products', () async {
            final read = stored;
            await Future<void>.delayed(Duration.zero); // the window
            stored = read + 1;
          });

      await Future.wait([for (var i = 0; i < 50; i++) addOne()]);
      expect(stored, 50);
    });

    test('control: the same sequence WITHOUT the lock does lose updates',
        () async {
      var stored = 0;
      Future<void> addOne() async {
        final read = stored;
        await Future<void>.delayed(Duration.zero);
        stored = read + 1;
      }

      await Future.wait([for (var i = 0; i < 50; i++) addOne()]);
      expect(stored, lessThan(50));
    });

    test('nothing stays locked once everything is done', () async {
      await Future.wait([
        for (var i = 0; i < 5; i++) locks.run(t1, 'products', () async {}),
      ]);
      expect(locks.isLocked(t1, 'products'), isFalse);
      expect(locks.activeLockCount, 0);
    });
  });

  group('different businesses and datasets do not block each other', () {
    test('two datasets of the same business run at the same time', () async {
      final started = <String>[];
      final gate = Gate();
      final a = locks.run(t1, 'products', () async {
        started.add('products');
        await gate.wait;
      });
      final b = locks.run(t1, 'parties', () async {
        started.add('parties');
        await gate.wait;
      });
      await settle();
      expect(started, unorderedEquals(['products', 'parties']));
      gate.open();
      await Future.wait([a, b]);
    });

    test('the same dataset of two businesses runs at the same time', () async {
      final started = <String>[];
      final gate = Gate();
      final a = locks.run(t1, 'products', () async {
        started.add(t1);
        await gate.wait;
      });
      final b = locks.run(t2, 'products', () async {
        started.add(t2);
        await gate.wait;
      });
      await settle();
      expect(started, unorderedEquals([t1, t2]));
      gate.open();
      await Future.wait([a, b]);
    });
  });

  group('holding several locks', () {
    test('asking again for a lock already held does not deadlock', () async {
      final log = <String>[];
      await locks.run(t1, 'products', () async {
        log.add('outer');
        await locks.run(t1, 'products', () async => log.add('inner'));
        log.add('back');
      }).timeout(const Duration(seconds: 5));
      expect(log, ['outer', 'inner', 'back']);
    });

    test('a later lock can be taken while holding an earlier one', () async {
      await locks.run(t1, 'a', () async {
        await locks.run(t1, 'b', () async {});
      }).timeout(const Duration(seconds: 5));
    });

    test('an earlier lock requested while holding a later one is refused',
        () async {
      await expectLater(
        locks.run(t1, 'b', () => locks.run(t1, 'a', () async {})),
        throwsA(isA<LockOrderViolation>()),
      );
      expect(locks.activeLockCount, 0, reason: 'the refusal must not leak');
    });

    test(
        'runAll takes locks in sorted order, so opposite orders cannot '
        'deadlock', () async {
      final gate = Gate();
      final done = <String>[];

      final first =
          locks.runAll(t1, ['products', 'product_categories'], () async {
        await gate.wait;
        done.add('first');
      });
      final second =
          locks.runAll(t1, ['product_categories', 'products'], () async {
        done.add('second');
      });
      final third = locks.runAll(t1, ['products', 'parties'], () async {
        done.add('third');
      });

      await settle();
      gate.open();
      await Future.wait([first, second, third])
          .timeout(const Duration(seconds: 5));
      expect(done, hasLength(3));
      expect(done.first, 'first');
      expect(locks.activeLockCount, 0);
    });

    test('runAll holds every lock while the action runs', () async {
      final gate = Gate();
      final held = locks.runAll(t1, ['a', 'b'], () => gate.wait);
      await settle();
      expect(locks.isLocked(t1, 'a'), isTrue);
      expect(locks.isLocked(t1, 'b'), isTrue);
      gate.open();
      await held;
      expect(locks.isLocked(t1, 'a'), isFalse);
      expect(locks.isLocked(t1, 'b'), isFalse);
    });

    test('runAll with a repeated dataset takes it once', () async {
      await locks
          .runAll(t1, ['a', 'a', 'b'], () async {})
          .timeout(const Duration(seconds: 5));
    });
  });

  group('failure, timeout and giving up', () {
    test('an exception releases the lock and the next action runs', () async {
      await expectLater(
        locks.run(t1, 'products', () async => throw StateError('disk error')),
        throwsA(isA<StateError>()),
      );
      expect(locks.isLocked(t1, 'products'), isFalse);

      final result = await locks.run(t1, 'products', () async => 'ok');
      expect(result, 'ok');
    });

    test('an exception in one action does not stop those waiting behind it',
        () async {
      final gate = Gate();
      final failing = locks.run(t1, 'products', () async {
        await gate.wait;
        throw StateError('boom');
      });
      final waiting = locks.run(t1, 'products', () async => 'ran');
      // Attach the expectation before the failure happens.
      final failed = expectLater(failing, throwsA(isA<StateError>()));
      await settle();
      gate.open();
      await failed;
      expect(await waiting, 'ran');
    });

    test('a caller that gives up waiting does not leak or free the lock early',
        () async {
      final gate = Gate();
      var ended = false;
      final impatient = locks.run(t1, 'products', () async {
        await gate.wait;
        ended = true;
      }).timeout(const Duration(milliseconds: 20));

      await expectLater(impatient, throwsA(isA<TimeoutException>()));
      // The action cannot be cancelled, so the lock is still held...
      expect(locks.isLocked(t1, 'products'), isTrue);
      expect(ended, isFalse);

      // ...and is released as soon as the action really finishes.
      gate.open();
      await settle();
      expect(ended, isTrue);
      expect(locks.isLocked(t1, 'products'), isFalse);
      expect(await locks.run(t1, 'products', () async => 1), 1);
    });

    test('waiting too long for a lock fails without running the action',
        () async {
      final impatientLocks =
          LocalWriteLocks(acquireTimeout: const Duration(milliseconds: 30));
      final gate = Gate();
      final holder = impatientLocks.run(t1, 'products', () => gate.wait);
      var ran = false;

      await expectLater(
        impatientLocks.run(t1, 'products', () async => ran = true),
        throwsA(isA<LocalWriteLockTimeout>()),
      );
      expect(ran, isFalse);

      // The queue is intact: once the holder is done, new work goes through.
      gate.open();
      await holder;
      expect(
          await impatientLocks.run(t1, 'products', () async => 'next'), 'next');
      expect(impatientLocks.activeLockCount, 0);
    });

    test('a waiter that gave up does not block the one queued behind it',
        () async {
      final impatientLocks =
          LocalWriteLocks(acquireTimeout: const Duration(milliseconds: 30));
      final gate = Gate();
      final holder = impatientLocks.run(t1, 'products', () => gate.wait);

      // This one gives up while the holder still has the lock.
      await expectLater(impatientLocks.run(t1, 'products', () async {}),
          throwsA(isA<LocalWriteLockTimeout>()));

      // A new one joins the queue behind the one that gave up, and the holder
      // finishes straight away: the new one must get its turn.
      final behind = impatientLocks.run(t1, 'products', () async => 'turn');
      gate.open();
      await holder;
      expect(await behind, 'turn');
      expect(impatientLocks.activeLockCount, 0);
    });
  });

  group('ownership expires when the lock is released', () {
    test('a delayed child cannot use a lock its parent already released',
        () async {
      final log = <String>[];
      final childMayAsk = Gate();
      final otherDone = Gate();
      late Future<void> child;

      await locks.run(t1, 'products', () async {
        // Started INSIDE the lock, never awaited by it.
        child = () async {
          await childMayAsk.wait;
          await locks.run(t1, 'products', () async => log.add('child'));
        }();
      });
      expect(locks.isLocked(t1, 'products'), isFalse);

      // Somebody else now holds the lock.
      final other = locks.run(t1, 'products', () async {
        log.add('other start');
        await otherDone.wait;
        log.add('other end');
      });
      await settle();

      childMayAsk.open();
      await settle();
      expect(log, ['other start'],
          reason: 'the child must queue behind the new holder');

      otherDone.open();
      await Future.wait([other, child]).timeout(const Duration(seconds: 5));
      expect(log, ['other start', 'other end', 'child']);
      expect(locks.activeLockCount, 0);
    });

    test('a delayed child (Timer based) is refused the same way', () async {
      final log = <String>[];
      final otherDone = Gate();
      final childRan = Completer<void>();
      final fire = Gate();

      await locks.run(t1, 'products', () async {
        unawaited(fire.wait
            .then((_) => Future<void>.delayed(Duration.zero))
            .then((_) => locks.run(t1, 'products', () async {
                  log.add('child');
                  childRan.complete();
                })));
      });
      final other = locks.run(t1, 'products', () async {
        log.add('other');
        await otherDone.wait;
      });
      await settle();
      fire.open();
      await settle();
      expect(log, ['other']);
      otherDone.open();
      await other;
      await childRan.future.timeout(const Duration(seconds: 5));
      expect(log, ['other', 'child']);
    });

    test(
        'a read-change-write started by an unawaited child cannot overlap a '
        'later holder', () async {
      var stored = 0;
      final childMayStart = Gate();
      late Future<void> child;

      await locks.run(t1, 'products', () async {
        child = () async {
          await childMayStart.wait;
          await locks.run(t1, 'products', () async {
            final read = stored;
            await Future<void>.delayed(Duration.zero);
            stored = read + 1;
          });
        }();
      });

      final later = locks.run(t1, 'products', () async {
        final read = stored;
        await settle();
        stored = read + 10;
      });
      childMayStart.open();
      await Future.wait([later, child]);
      expect(stored, 11, reason: 'neither update may be lost');
    });

    test('an expired token does not trigger the order check', () async {
      final childMayAsk = Gate();
      late Future<void> child;
      await locks.run(t1, 'b', () async {
        child = () async {
          await childMayAsk.wait;
          // "a" sorts before "b": would be refused if "b" still counted as held.
          await locks.run(t1, 'a', () async {});
        }();
      });
      childMayAsk.open();
      await child.timeout(const Duration(seconds: 5));
    });

    test(
        'a child of a nested hold gets nothing from either lock once both '
        'are released', () async {
      final log = <String>[];
      final childMayAsk = Gate();
      final otherDone = Gate();
      late Future<void> child;

      await locks.run(t1, 'a', () async {
        await locks.run(t1, 'b', () async {
          child = () async {
            await childMayAsk.wait;
            await locks.runAll(t1, ['a', 'b'], () async => log.add('child'));
          }();
        });
      });

      final other = locks.runAll(t1, ['a', 'b'], () async {
        log.add('other');
        await otherDone.wait;
      });
      await settle();
      childMayAsk.open();
      await settle();
      expect(log, ['other']);
      otherDone.open();
      await Future.wait([other, child]).timeout(const Duration(seconds: 5));
      expect(log, ['other', 'child']);
    });

    test(
        'while the owner is still running, awaited nested work is still '
        're-entrant', () async {
      final log = <String>[];
      await locks.run(t1, 'products', () async {
        await Future<void>.delayed(Duration.zero);
        await locks.run(t1, 'products', () async => log.add('inner'));
      }).timeout(const Duration(seconds: 5));
      expect(log, ['inner']);
    });

    test('a failed owner also expires its token', () async {
      final childMayAsk = Gate();
      final otherDone = Gate();
      final log = <String>[];
      late Future<void> child;
      await expectLater(
        locks.run(t1, 'products', () async {
          child = () async {
            await childMayAsk.wait;
            await locks.run(t1, 'products', () async => log.add('child'));
          }();
          throw StateError('boom');
        }),
        throwsA(isA<StateError>()),
      );
      final other = locks.run(t1, 'products', () async {
        log.add('other');
        await otherDone.wait;
      });
      await settle();
      childMayAsk.open();
      await settle();
      expect(log, ['other']);
      otherDone.open();
      await Future.wait([other, child]);
      expect(log, ['other', 'child']);
    });
  });

  group('exclusive sections', () {
    test('waits for the locks that are held, then runs alone', () async {
      final log = <String>[];
      final gate = Gate();
      final holder = locks.run(t1, 'products', () async {
        log.add('holder start');
        await gate.wait;
        log.add('holder end');
      });
      final exclusive = locks.runExclusive(() async => log.add('exclusive'));
      await settle();
      expect(log, ['holder start'], reason: 'must wait for the holder');
      expect(locks.isExclusive, isTrue);

      gate.open();
      await Future.wait([holder, exclusive]);
      expect(log, ['holder start', 'holder end', 'exclusive']);
      expect(locks.isExclusive, isFalse);
      expect(locks.activeLockCount, 0);
    });

    test('work that asks while it is waiting or running waits for it',
        () async {
      final log = <String>[];
      final holderGate = Gate();
      final exclusiveGate = Gate();
      final holder = locks.run(t1, 'products', () => holderGate.wait);
      final exclusive = locks.runExclusive(() async {
        log.add('exclusive start');
        await exclusiveGate.wait;
        log.add('exclusive end');
      });
      await settle();

      // Different dataset, different business: all of them wait.
      final late1 = locks.run(t1, 'parties', () async => log.add('late1'));
      final late2 = locks.run(t2, 'products', () async => log.add('late2'));
      await settle();
      expect(log, isEmpty);

      holderGate.open();
      await settle();
      expect(log, ['exclusive start'], reason: 'late work still waits');

      exclusiveGate.open();
      await Future.wait([holder, exclusive, late1, late2]);
      expect(log.take(2), ['exclusive start', 'exclusive end']);
      expect(log.skip(2), unorderedEquals(['late1', 'late2']));
    });

    test(
        'a chain that already holds a lock may take its next one while the '
        'section waits (no deadlock)', () async {
      final beforeNext = Gate();
      final log = <String>[];
      final chain = locks.run(t1, 'a', () async {
        await beforeNext.wait; // the section starts while we wait here
        await locks.run(t1, 'b', () async => log.add('chain got b'));
      });
      await settle();
      final exclusive = locks.runExclusive(() async => log.add('exclusive'));
      await settle();
      expect(locks.isExclusive, isTrue);

      beforeNext.open();
      await Future.wait([chain, exclusive]).timeout(const Duration(seconds: 5));
      expect(log, ['chain got b', 'exclusive']);
    });

    test('a failing action lifts the gate', () async {
      await expectLater(
        locks.runExclusive(() async => throw StateError('disk')),
        throwsA(isA<StateError>()),
      );
      expect(locks.isExclusive, isFalse);
      expect(await locks.run(t1, 'products', () async => 'ok'), 'ok');
    });

    test(
        'locks that never drain end in a timeout, nothing runs and the '
        'gate is lifted', () async {
      final impatient =
          LocalWriteLocks(acquireTimeout: const Duration(milliseconds: 40));
      final gate = Gate();
      final holder = impatient.run(t1, 'products', () => gate.wait);
      var ran = false;
      await expectLater(
        impatient.runExclusive(() async => ran = true),
        throwsA(isA<LocalWriteLockTimeout>()),
      );
      expect(ran, isFalse);
      expect(impatient.isExclusive, isFalse);
      gate.open();
      await holder;
      expect(await impatient.run(t1, 'products', () async => 1), 1);
    });

    test('cannot be started from inside a lock', () async {
      await expectLater(
        locks.run(t1, 'products', () => locks.runExclusive(() async {})),
        throwsA(isA<StateError>()),
      );
      expect(locks.activeLockCount, 0);
    });

    test('two exclusive sections run one after the other', () async {
      final log = <String>[];
      final gate = Gate();
      final first = locks.runExclusive(() async {
        log.add('first start');
        await gate.wait;
        log.add('first end');
      });
      final second = locks.runExclusive(() async => log.add('second'));
      await settle();
      expect(log, ['first start']);
      gate.open();
      await Future.wait([first, second]);
      expect(log, ['first start', 'first end', 'second']);
    });
  });
}
