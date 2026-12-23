import 'dart:async';

import 'package:test/test.dart';
import 'package:durable_ops/src/storage/storage_gate.dart';

/// Lets queued microtasks and zero-delay timers run.
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  group('shared sections', () {
    test('several run at the same time', () async {
      final gate = StorageGate();
      final release = Completer<void>();
      final started = <int>[];

      final a = gate.runShared(() async {
        started.add(1);
        await release.future;
      });
      final b = gate.runShared(() async {
        started.add(2);
        await release.future;
      });
      await _settle();

      expect(started, [1, 2], reason: 'the second did not wait for the first');
      expect(gate.inFlightCount, 2);

      release.complete();
      await Future.wait([a, b]);
      expect(gate.inFlightCount, 0);
    });

    test('return the value of the action', () async {
      final gate = StorageGate();
      expect(await gate.runShared(() async => 42), 42);
    });

    test('an exception releases the section', () async {
      final gate = StorageGate();
      await expectLater(
        gate.runShared<void>(() async => throw StateError('boom')),
        throwsStateError,
      );
      expect(gate.inFlightCount, 0);
      // and an exclusive section can run straight away
      expect(await gate.runExclusive(() async => 'ok'), 'ok');
    });

    test('a synchronous throw inside the action also releases it', () async {
      final gate = StorageGate();
      await expectLater(
        gate.runShared<void>(() => throw StateError('sync boom')),
        throwsStateError,
      );
      expect(gate.inFlightCount, 0);
    });
  });

  group('exclusive sections', () {
    test('wait for running shared sections, then run alone', () async {
      final gate = StorageGate();
      final release = Completer<void>();
      final log = <String>[];

      final shared = gate.runShared(() async {
        log.add('shared start');
        await release.future;
        log.add('shared end');
      });
      await _settle();

      final exclusive = gate.runExclusive(() async {
        log.add('exclusive start');
        expect(gate.inFlightCount, 0, reason: 'nothing else runs inside');
        expect(gate.isExclusiveHeldHere, isTrue);
        log.add('exclusive end');
      });
      await _settle();

      expect(log, ['shared start'], reason: 'exclusive must still be waiting');
      expect(gate.isExclusivePending, isTrue);

      release.complete();
      await Future.wait([shared, exclusive]);
      expect(log,
          ['shared start', 'shared end', 'exclusive start', 'exclusive end']);
      expect(gate.isExclusivePending, isFalse);
    });

    test('new top-level shared sections wait while an exclusive one drains',
        () async {
      final gate = StorageGate();
      final release = Completer<void>();
      final log = <String>[];

      final running = gate.runShared(() async {
        await release.future;
        log.add('old shared end');
      });
      await _settle();
      final exclusive = gate.runExclusive(() async {
        log.add('exclusive');
      });
      await _settle();
      final newcomer = gate.runShared(() async {
        log.add('new shared');
      });
      await _settle();

      expect(log, isEmpty, reason: 'neither may jump the queue');

      release.complete();
      await Future.wait([running, exclusive, newcomer]);
      expect(log, ['old shared end', 'exclusive', 'new shared']);
    });

    test('are served one at a time, in the order asked', () async {
      final gate = StorageGate();
      final firstRelease = Completer<void>();
      final log = <String>[];

      final first = gate.runExclusive(() async {
        log.add('1 start');
        await firstRelease.future;
        log.add('1 end');
      });
      await _settle();
      final second = gate.runExclusive(() async {
        log.add('2 start');
        log.add('2 end');
      });
      await _settle();
      expect(log, ['1 start']);

      firstRelease.complete();
      await Future.wait([first, second]);
      expect(log, ['1 start', '1 end', '2 start', '2 end']);
    });

    test('an exception releases the gate', () async {
      final gate = StorageGate();
      await expectLater(
        gate.runExclusive<void>(() async => throw StateError('boom')),
        throwsStateError,
      );
      expect(gate.isExclusivePending, isFalse);
      expect(await gate.runShared(() async => 'ok'), 'ok');
    });
  });

  group('nested ownership', () {
    test(
        'a shared section inside a shared section does not wait, even while '
        'an exclusive request is draining', () async {
      final gate = StorageGate();
      final proceed = Completer<void>();
      var innerRan = false;

      final outer = gate.runShared(() async {
        await proceed.future; // the exclusive request arrives meanwhile
        await gate.runShared(() async => innerRan = true);
      });
      await _settle();
      final exclusive = gate.runExclusive(() async {});
      await _settle();

      proceed.complete();
      await outer.timeout(const Duration(seconds: 5)); // deadlock if it waits
      await exclusive;
      expect(innerRan, isTrue);
    });

    test('a shared section inside an exclusive section does not wait',
        () async {
      final gate = StorageGate();
      final value = await gate
          .runExclusive(() => gate.runShared(() async => 'inner'))
          .timeout(const Duration(seconds: 5));
      expect(value, 'inner');
    });

    test('exclusive inside shared is refused instead of waiting for itself',
        () async {
      final gate = StorageGate();
      await expectLater(
        gate.runShared(() => gate.runExclusive(() async {})),
        throwsStateError,
      );
      expect(gate.inFlightCount, 0);
    });

    test('exclusive inside exclusive is refused', () async {
      final gate = StorageGate();
      await expectLater(
        gate.runExclusive(() => gate.runExclusive(() async {})),
        throwsStateError,
      );
      expect(gate.isExclusivePending, isFalse);
    });

    test('work started outside any section does not inherit ownership',
        () async {
      final gate = StorageGate();
      expect(gate.isHeldHere, isFalse);
      await gate.runShared(() async => expect(gate.isHeldHere, isTrue));
      expect(gate.isHeldHere, isFalse);
    });
  });

  group('expired ownership', () {
    test(
        'delayed unawaited work from a finished section queues behind an '
        'exclusive section', () async {
      final gate = StorageGate();
      final later = Completer<void>();
      final hold = Completer<void>();
      final log = <String>[];

      // A shared section that leaves work behind and ends at once.
      await gate.runShared(() async {
        unawaited(later.future.then((_) => gate.runShared(() async {
              log.add('late work ran');
            })));
      });
      expect(gate.inFlightCount, 0);

      final exclusive = gate.runExclusive(() async {
        log.add('exclusive start');
        await hold.future;
        log.add('exclusive end');
      });
      await _settle();
      expect(log, ['exclusive start']);

      later.complete(); // the delayed work asks for the gate now
      await _settle();
      expect(log, ['exclusive start'],
          reason: 'an expired section proves nothing: it must wait');

      hold.complete();
      await exclusive;
      await _settle();
      expect(log, ['exclusive start', 'exclusive end', 'late work ran']);
    });

    test(
        'delayed work from a finished EXCLUSIVE section is not exclusive '
        'any more', () async {
      final gate = StorageGate();
      final later = Completer<void>();
      final hold = Completer<void>();
      final log = <String>[];

      await gate.runExclusive(() async {
        unawaited(later.future.then((_) async {
          // Would throw StateError("holding the storage gate") if the
          // expired token still counted as held.
          await gate.runExclusive(() async => log.add('late exclusive'));
        }));
      });

      final second = gate.runExclusive(() async {
        log.add('second start');
        await hold.future;
        log.add('second end');
      });
      await _settle();
      later.complete();
      await _settle();
      expect(log, ['second start']);

      hold.complete();
      await second;
      await _settle();
      expect(log, ['second start', 'second end', 'late exclusive']);
    });
  });

  group('timeouts', () {
    test(
        'an exclusive request gives up after the acquisition timeout and '
        'runs nothing', () async {
      final gate =
          StorageGate(acquireTimeout: const Duration(milliseconds: 50));
      final release = Completer<void>();
      var finished = false;
      var exclusiveRan = false;

      final running = gate.runShared(() async {
        await release.future;
        finished = true;
      });
      await _settle();

      await expectLater(
        gate.runExclusive(() async => exclusiveRan = true),
        throwsA(isA<StorageGateTimeout>()),
      );
      expect(exclusiveRan, isFalse);
      expect(gate.isExclusivePending, isFalse, reason: 'the gate is lifted');
      expect(finished, isFalse, reason: 'the timeout did not cancel the work');
      expect(gate.inFlightCount, 1);

      // new shared work is accepted again
      expect(await gate.runShared(() async => 'ok'), 'ok');

      release.complete();
      await running;
      expect(finished, isTrue);
      expect(gate.inFlightCount, 0);
    });

    test(
        'a caller that stops waiting does not stop the storage work, and the '
        'work still counts as running', () async {
      final gate =
          StorageGate(acquireTimeout: const Duration(milliseconds: 50));
      final release = Completer<void>();
      var workFinished = false;

      final call = gate.runShared(() async {
        await release.future;
        workFinished = true;
      });

      // The CALLER gives up after a short while.
      await expectLater(
        call.timeout(const Duration(milliseconds: 30)),
        throwsA(isA<TimeoutException>()),
      );
      expect(workFinished, isFalse);
      expect(gate.inFlightCount, 1,
          reason: 'still running, so it must still block an exclusive section');

      await expectLater(
        gate.runExclusive(() async {}),
        throwsA(isA<StorageGateTimeout>()),
      );

      release.complete();
      await call;
      expect(workFinished, isTrue);
      expect(gate.inFlightCount, 0);
      expect(await gate.runExclusive(() async => 'now it can'), 'now it can');
    });

    test('a null timeout waits as long as it takes', () async {
      final gate = StorageGate(acquireTimeout: null);
      final release = Completer<void>();
      final running = gate.runShared(() => release.future);
      await _settle();
      var ran = false;
      final exclusive = gate.runExclusive(() async => ran = true);
      await _settle();
      expect(ran, isFalse);
      release.complete();
      await Future.wait([running, exclusive]);
      expect(ran, isTrue);
    });
  });

  group('work left running by its parent', () {
    test(
        'a nested call that outlives its parent keeps the section open, so an '
        'exclusive section cannot start under it', () async {
      final gate = StorageGate();
      final childGate = Completer<void>();
      final log = <String>[];

      // The parent starts a nested call, does not await it, and ends.
      await gate.runShared(() async {
        unawaited(gate.runShared(() async {
          await childGate.future;
          log.add('child done');
        }));
      });
      expect(gate.inFlightCount, 1,
          reason: 'the child is still running, so the section is still open');

      final exclusive = gate.runExclusive(() async {
        log.add('exclusive');
      });
      await _settle();
      expect(log, isEmpty, reason: 'exclusive must wait for the child');

      childGate.complete();
      await exclusive;
      expect(log, ['child done', 'exclusive']);
      expect(gate.inFlightCount, 0);
    });

    test(
        'an exclusive section is not released until work it left running '
        'has finished', () async {
      final gate = StorageGate();
      final childGate = Completer<void>();
      final log = <String>[];

      final exclusive = gate.runExclusive(() async {
        unawaited(gate.runShared(() async {
          await childGate.future;
          log.add('child done');
        }));
        log.add('exclusive action end');
      });
      await _settle();
      final newcomer = gate.runShared(() async => log.add('newcomer'));
      await _settle();
      expect(log, ['exclusive action end'],
          reason: 'still exclusive: the child has not finished');

      childGate.complete();
      await Future.wait([exclusive, newcomer]);
      expect(log, ['exclusive action end', 'child done', 'newcomer']);
    });

    test('a child that fails still closes its part of the section', () async {
      final gate = StorageGate();
      await gate.runShared(() async {
        unawaited(gate
            .runShared<void>(() async => throw StateError('child boom'))
            .catchError((Object _) {}));
      });
      await _settle();
      expect(gate.inFlightCount, 0);
    });
  });

  group('starvation', () {
    test(
        'requests that arrive while an exclusive one waits run after it, '
        'so a stream of new work cannot hold it off', () async {
      final gate = StorageGate();
      final oldWork = Completer<void>();
      final order = <String>[];

      final old = gate.runShared(() async {
        await oldWork.future;
        order.add('old');
      });
      await _settle();
      final exclusive = gate.runExclusive(() async => order.add('exclusive'));
      await _settle();

      final newcomers = <Future<void>>[
        for (var i = 0; i < 25; i++)
          gate.runShared(() async => order.add('new $i')),
      ];
      await _settle();
      expect(order, isEmpty);

      oldWork.complete();
      await Future.wait([old, exclusive, ...newcomers]);

      expect(order.first, 'old');
      expect(order[1], 'exclusive',
          reason: 'only the work that was already running was waited for');
      expect(order.length, 27);
    });
  });
}
