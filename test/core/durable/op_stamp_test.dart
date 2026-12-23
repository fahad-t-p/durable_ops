import 'package:test/test.dart';
import 'package:durable_ops/src/durable/op_stamp.dart';

void main() {
  group('OpStamps', () {
    test('null is no stamps; a valid map is read', () {
      expect(OpStamps.fromStored(null).isEmpty, isTrue);
      final s = OpStamps.fromStored(<dynamic, dynamic>{'op-1': 3, 'op-2': 9});
      expect(s.seqOf('op-1'), 3);
      expect(s.seqOf('op-2'), 9);
      expect(s.seqOf('op-3'), isNull);
      expect(s.length, 2);
    });

    test('every wrong shape is refused', () {
      for (final bad in <Object?>[
        'x',
        5,
        [1],
        <dynamic, dynamic>{1: 2},
        <dynamic, dynamic>{'op-1': '3'},
        <dynamic, dynamic>{'op-1': 3.0},
        <dynamic, dynamic>{'op-1': 0},
        <dynamic, dynamic>{'op-1': -2},
        <dynamic, dynamic>{'a/b': 1},
        <dynamic, dynamic>{'': 1},
      ]) {
        expect(() => OpStamps.fromStored(bad), throwsA(isA<MalformedStamp>()),
            reason: '$bad');
      }
    });

    test(
        'withStamp is immutable, idempotent, and refuses a changed '
        'sequence', () {
      final a = OpStamps.empty;
      final b = a.withStamp('op-1', 4);
      expect(a.isEmpty, isTrue);
      expect(b.seqOf('op-1'), 4);
      expect(identical(b.withStamp('op-1', 4), b), isTrue);
      expect(() => b.withStamp('op-1', 5), throwsA(isA<StampConflict>()));
      expect(() => b.withStamp('op-2', 0), throwsA(isA<MalformedStamp>()));
    });

    test('toStored is a fresh mutable copy: changing it changes nothing', () {
      final s = OpStamps.of({'op-1': 2});
      final stored = s.toStored();
      stored['op-9'] = 7;
      stored['op-1'] = 99;
      expect(s.seqOf('op-1'), 2);
      expect(s.seqOf('op-9'), isNull);
    });

    test('a snapshot is not changed by the map it was read from', () {
      final source = <String, int>{'op-1': 2};
      final s = OpStamps.fromStored(source);
      source['op-1'] = 50;
      source['op-2'] = 1;
      expect(s.seqOf('op-1'), 2);
      expect(s.length, 1);
    });

    test('the hold threshold is above 64 stamps', () {
      var s = OpStamps.empty;
      for (var i = 1; i <= 64; i++) {
        s = s.withStamp('op-$i', i);
      }
      expect(s.exceedsHoldThreshold, isFalse);
      s = s.withStamp('op-65', 65);
      expect(s.exceedsHoldThreshold, isTrue);
    });
  });

  group('effectImageHash', () {
    test('evidence fields never change the hash', () {
      final base = {'id': 'p1', 'qty': 8.0};
      final stamped = {
        ...base,
        'opStamps': {'op-1': 3},
        'opId': 'op-1',
        'deleted': {'opId': 'op-2', 'seq': 4, 'beforeImageHash': 'h'},
      };
      expect(effectImageHash(stamped), effectImageHash(base));
    });

    test('a business field does change it; key order does not', () {
      expect(effectImageHash({'id': 'p1', 'qty': 8.0}),
          isNot(effectImageHash({'id': 'p1', 'qty': 7.0})));
      expect(
          effectImageHash({'a': 1, 'b': 2}), effectImageHash({'b': 2, 'a': 1}));
    });
  });

  group('LogicalDeletion', () {
    test('round-trips and rejects bad data', () {
      final d = LogicalDeletion(opId: 'op-1', seq: 4, beforeImageHash: 'abc');
      final again = LogicalDeletion.fromStored(d.toStored());
      expect(again.opId, 'op-1');
      expect(again.seq, 4);
      expect(again.beforeImageHash, 'abc');
      for (final bad in <Object?>[
        null,
        'x',
        <String, Object?>{'opId': 'op-1', 'seq': 4},
        <String, Object?>{'opId': 'op-1', 'seq': '4', 'beforeImageHash': 'a'},
        <String, Object?>{'opId': 'a/b', 'seq': 4, 'beforeImageHash': 'a'},
        <String, Object?>{'opId': 'op-1', 'seq': 0, 'beforeImageHash': 'a'},
        <String, Object?>{'opId': 'op-1', 'seq': 1, 'beforeImageHash': ''},
      ]) {
        expect(() => LogicalDeletion.fromStored(bad),
            throwsA(isA<MalformedStamp>()),
            reason: '$bad');
      }
    });
  });
}
