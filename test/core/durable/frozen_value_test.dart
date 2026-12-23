import 'package:test/test.dart';
import 'package:durable_ops/src/durable/durable_write.dart';
import 'package:durable_ops/src/durable/frozen_value.dart';
import 'package:durable_ops/src/durable/sha256.dart';

import 'durable_test_support.dart';

class _Model {
  _Model(this.tags);
  final List<String> tags;
  Object? toJson() => {'tags': tags}; // leaks its internal list on purpose
}

void main() {
  group('ownership (pure)', () {
    test('changing the input after freezing never changes the frozen value',
        () {
      final inner = <String, Object?>{'x': 1};
      final list = <Object?>[1, inner];
      final input = <String, Object?>{'a': 1, 'l': list, 'm': inner};
      final frozen = FrozenValue.freeze(input);
      final before = frozen.canonical;

      input['a'] = 9;
      list.add(3);
      inner['x'] = 2;
      (input['m'] as Map)['y'] = 5;

      expect(frozen.canonical, before);
      expect(FrozenValue.freeze(frozen.toMutable()).hash, frozen.hash);
    });

    test('the frozen value is unmodifiable all the way down', () {
      final frozen = FrozenValue.freeze({
        'l': [
          1,
          {
            'k': [2]
          }
        ],
        'm': {'n': 1},
      });
      final root = frozen.asMap();
      expect(() => root['z'] = 1, throwsUnsupportedError);
      final l = root['l'] as List;
      expect(() => l.add(1), throwsUnsupportedError);
      final nested = (l[1] as Map)['k'] as List;
      expect(() => nested.add(1), throwsUnsupportedError);
      expect(() => (root['m'] as Map)['n'] = 2, throwsUnsupportedError);
    });

    test('toMutable is a fresh deep copy each time', () {
      final frozen = FrozenValue.freeze({
        'l': [1, 2],
        'm': {'n': 1},
      });
      final a = frozen.toMutable() as Map;
      (a['l'] as List).add(3);
      (a['m'] as Map)['n'] = 9;
      a['new'] = 1;
      final b = frozen.toMutable() as Map;
      expect(b['l'], [1, 2]);
      expect((b['m'] as Map)['n'], 1);
      expect(b.containsKey('new'), isFalse);
      expect(identical(a, b), isFalse);
      expect(frozen.canonical, FrozenValue.freeze(b).canonical);
    });

    test('a model whose toJson leaks an internal list is still isolated', () {
      final model = _Model(['a', 'b']);
      final frozen = FrozenValue.freezeModel<_Model>(model, (m) => m.toJson());
      model.tags.add('c');
      expect(frozen.toMutable(), {
        'tags': ['a', 'b']
      });
    });

    test('unsupported values are refused, never converted', () {
      for (final bad in <Object?>[
        DateTime(2026),
        <int>{1},
        Object(),
        double.nan,
        double.infinity,
        <Object?, Object?>{1: 'x'},
        [DateTime(2026)],
        {'k': Object()},
      ]) {
        expect(() => FrozenValue.freeze(bad),
            throwsA(isA<UnsupportedFrozenValue>()),
            reason: '$bad');
      }
    });

    test(
        'the hash does not depend on key order and is the SHA-256 of the '
        'canonical text', () {
      final a = FrozenValue.freeze({'a': 1, 'b': 2});
      final b = FrozenValue.freeze({'b': 2, 'a': 1});
      expect(a.hash, b.hash);
      expect(a, b);
      expect(a.hash, sha256OfString(a.canonical));
      expect(FrozenValue.freeze({'a': 1}).hash,
          isNot(FrozenValue.freeze({'a': 1.0}).hash),
          reason: 'an int and a double are different values');
    });
  });

  group('persisted text', () {
    test('canonical text round-trips', () {
      final f = FrozenValue.freeze({
        'z': [1, 2.5, null, true],
        'a': 'x',
      });
      final again = FrozenValue.fromCanonical(f.canonical);
      expect(again, f);
      expect(FrozenValue.fromStored(f.canonical), f);
    });

    test('anything that is not exactly canonical text is corrupt', () {
      for (final bad in <String>[
        '{"b":1,"a":2}', // keys not sorted
        ' {"a":1}', // whitespace
        '{"a": 1}',
        '[1,2',
        '',
        '1.0e2', // not the canonical spelling of 100.0
      ]) {
        expect(() => FrozenValue.fromCanonical(bad),
            throwsA(isA<CorruptFrozenValue>()),
            reason: bad);
      }
      expect(
          () => FrozenValue.fromStored(5), throwsA(isA<CorruptFrozenValue>()));
      expect(() => FrozenValue.fromStored(<String>['{}']),
          throwsA(isA<CorruptFrozenValue>()));
    });

    test('FrozenRead distinguishes absent, corrupt and present', () {
      expect(FrozenRead.of(null).isAbsent, isTrue);
      expect(FrozenRead.of('{"b":1,"a":2}').isCorrupt, isTrue);
      expect(FrozenRead.of(5).isCorrupt, isTrue);
      final ok = FrozenRead.of('{"a":1}');
      expect(ok.value!.asMap()['a'], 1);
      expect(ok.isAbsent, isFalse);
      expect(ok.isCorrupt, isFalse);
    });
  });

  group('durable storage of frozen values (real Hive)', () {
    late DurableHarness h;
    var n = 0;
    String boxName() => 'frozen_box_${n++}';

    setUp(() async {
      h = DurableHarness();
      await h.start();
    });
    tearDown(() => h.dispose());

    test(
        'what is stored is the canonical text; nothing mutable leaves the '
        'box', () async {
      final name = boxName();
      final box = await h.storage.openManaged<String>(name);
      final input = <String, Object?>{
        'l': [1, 2],
        'm': {'a': 1}
      };
      final frozen = FrozenValue.freeze(input);
      final r = await h.writer.putFrozen(box, 'k', frozen);
      expect(r.isApplied, isTrue);

      expect(box.get('k'), frozen.canonical);
      expect(box.length, 1);
      expect(box.values.single, frozen.canonical);

      // A retained input reference cannot change what is stored.
      (input['l'] as List).add(3);
      input['m'] = 'changed';
      expect(box.get('k'), frozen.canonical);

      // A mutable copy taken from a read cannot change what is stored.
      final read = FrozenRead.of(box.get('k')).value!;
      final copy = read.toMutable() as Map;
      (copy['l'] as List).add(99);
      expect(box.get('k'), frozen.canonical);
      expect(FrozenRead.of(box.get('k')).value!.hash, frozen.hash);
    });

    test('the value survives close and reopen with the same hash', () async {
      final name = boxName();
      final box = await h.storage.openManaged<String>(name);
      final frozen = FrozenValue.freeze({
        'q': 8.5,
        'ids': ['a', 'b']
      });
      (await h.writer.putFrozen(box, 'k', frozen)).requireApplied(name, 'k');
      await h.restart();
      final reopened = await h.storage.openManaged<String>(name);
      final read = FrozenRead.of(reopened.get('k'));
      expect(read.value!.hash, frozen.hash);
      expect(read.value!.canonical, frozen.canonical);
    });

    test('a damaged stored text is reported as corrupt, not repaired',
        () async {
      final name = boxName();
      final box = await h.storage.openManaged<String>(name);
      await box.put('k', '{"b":1,"a":2}');
      final read = FrozenRead.of(box.get('k'));
      expect(read.isCorrupt, isTrue);
      expect(box.get('k'), '{"b":1,"a":2}', reason: 'left untouched');
    });

    test(
        'the write is verified against the persisted text: committed then '
        'thrown is applied, verified after quarantine', () async {
      final name = boxName();
      final box = await h.storage.openManaged<String>(name);
      final frozen = FrozenValue.freeze({'a': 1});
      h.writer.failNext(Fault.applyThenThrow, box: name);
      final r = await h.writer.putFrozen(box, 'k', frozen);
      expect(r.outcome, WriteOutcome.applied);
      expect(r.verifiedAfterQuarantine, isTrue);
      expect(
          FrozenRead.of((await h.storage.openManaged<String>(name)).get('k'))
              .value!
              .hash,
          frozen.hash);
    });

    test('a failure before anything is written is a confirmed non-effect',
        () async {
      final name = boxName();
      final box = await h.storage.openManaged<String>(name);
      h.writer.failNext(Fault.throwBeforeApply, box: name);
      final r =
          await h.writer.putFrozen(box, 'k', FrozenValue.freeze({'a': 1}));
      expect(r.outcome, WriteOutcome.notApplied);
      // The box was reopened by the verification: ask for a fresh handle.
      final fresh = await h.storage.openManaged<String>(name);
      expect(fresh.containsKey('k'), isFalse);
    });

    test('a different value left behind is an unknown outcome', () async {
      final name = boxName();
      final box = await h.storage.openManaged<String>(name);
      final other = FrozenValue.freeze({'a': 2});
      h.writer.failNext(Fault.otherValueThenThrow,
          box: name, otherValue: other.canonical);
      final r =
          await h.writer.putFrozen(box, 'k', FrozenValue.freeze({'a': 1}));
      expect(r.outcome, WriteOutcome.unknown);
    });

    test(
        'writing the same frozen value again is unknown unless declared '
        'idempotent, exactly like any other value', () async {
      final frozen = FrozenValue.freeze({'a': 1});

      // Not declared idempotent: the value already there equals the new one,
      // so a commit-then-throw cannot be told from a write that never ran.
      final nameA = boxName();
      final boxA = await h.storage.openManaged<String>(nameA);
      await h.writer.putFrozen(boxA, 'k', frozen);
      h.writer.failNext(Fault.applyThenThrow, box: nameA);
      final r = await h.writer.putFrozen(boxA, 'k', frozen);
      expect(r.outcome, WriteOutcome.unknown);
      // The box is now quarantined, by design; it is not reopened here.

      // Declared idempotent: the same situation is accepted as applied.
      final nameB = boxName();
      final boxB = await h.storage.openManaged<String>(nameB);
      await h.writer.putFrozen(boxB, 'k', frozen);
      h.writer.failNext(Fault.applyThenThrow, box: nameB);
      final r2 = await h.writer.putFrozen(boxB, 'k', frozen, idempotent: true);
      expect(r2.outcome, WriteOutcome.applied);
    });

    test('lazy boxes hold frozen values the same way', () async {
      final name = boxName();
      final lazy = await h.storage.openManagedLazy<String>(name);
      final frozen = FrozenValue.freeze({
        'a': [1, 2]
      });
      final r = await h.writer.putFrozenLazy(lazy, 'k', frozen);
      expect(r.isApplied, isTrue);
      expect(FrozenRead.of(await lazy.get('k')).value!.hash, frozen.hash);
    });

    test('the generic put still refuses structured values', () async {
      final box = await h.storage.openManaged<dynamic>(boxName());
      await expectLater(h.writer.put<dynamic>(box, 'k', <int>[1]),
          throwsA(isA<ArgumentError>()));
      await expectLater(h.writer.put<dynamic>(box, 'k', <String, int>{'a': 1}),
          throwsA(isA<ArgumentError>()));
    });
  });
}
