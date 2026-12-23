import 'dart:convert';

import 'package:test/test.dart';
import 'package:durable_ops/src/durable/canonical_json.dart';
import 'package:durable_ops/src/durable/sha256.dart';

void main() {
  group('sha256', () {
    test('standard test vectors', () {
      expect(sha256OfString(''),
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
      expect(sha256OfString('abc'),
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
      expect(
          sha256OfString(
              'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
          '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1');
    });

    test('padding boundaries (55, 56, 63, 64, 65, 119, 120 bytes)', () {
      const expected = {
        55: '9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318',
        56: 'b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a',
        63: '7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34',
        64: 'ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb',
        65: '635361c48bb9eab14198e76ea8ab7f1a41685d6ad62aa9146d301d4f17eb0ae0',
        119: '31eba51c313a5c08226adf18d4a359cfdfd8d2e816b13f4af952f7ea6584dcfb',
        120: '2f3d335432c70b580af0e8e1b3674a7c020d683aa5f73aaaedfdc55af904c21c',
      };
      expected.forEach((n, hex) {
        expect(sha256OfString('a' * n), hex, reason: '$n bytes');
      });
    });

    test('multi-byte text and one million bytes', () {
      expect(sha256OfString('héllo €'),
          '9cb52b6d1cfc1eae34c63c2b0ff0d49ed8ef2c82482b3c455747594c83754098');
      expect(sha256OfString('a' * 1000000),
          'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0');
    });
  });

  group('canonical JSON', () {
    test('map key order does not matter, nesting is sorted too', () {
      final a = {
        'b': 1,
        'a': {
          'y': 2,
          'x': [3, 4]
        }
      };
      final b = {
        'a': {
          'x': [3, 4],
          'y': 2
        },
        'b': 1
      };
      expect(canonicalJson(a), canonicalJson(b));
      expect(canonicalJson(a), '{"a":{"x":[3,4],"y":2},"b":1}');
      expect(canonicalHash(a), canonicalHash(b));
    });

    test('list order matters and values change the hash', () {
      expect(canonicalHash([1, 2]), isNot(canonicalHash([2, 1])));
      expect(canonicalHash({'a': 1}), isNot(canonicalHash({'a': 2})));
      expect(canonicalHash({'a': null}),
          isNot(canonicalHash(<String, Object?>{})));
    });

    test('an int and a double are different values', () {
      expect(canonicalJson(2), '2');
      expect(canonicalJson(2.0), '2.0');
    });

    test('strings are escaped', () {
      expect(canonicalJson('a"b\n'), r'"a\"b\n"');
    });

    test('the hash is stable through a JSON round trip', () {
      final value = {
        'total': 100.5,
        'n': 3,
        'name': 'Zoë "Z" €',
        'list': [1, 2.5, null, true],
        'nested': {'k': 'v'},
      };
      final back = jsonDecode(jsonEncode(value));
      expect(canonicalHash(back), canonicalHash(value));
    });

    test('values without a canonical form are refused', () {
      expect(
          () => canonicalJson(double.nan), throwsA(isA<NotCanonicalizable>()));
      expect(() => canonicalJson(double.infinity),
          throwsA(isA<NotCanonicalizable>()));
      expect(() => canonicalJson(DateTime(2026)),
          throwsA(isA<NotCanonicalizable>()));
      expect(() => canonicalJson({1: 'x'}), throwsA(isA<NotCanonicalizable>()));
      expect(() => canonicalJson({'a': Object()}),
          throwsA(isA<NotCanonicalizable>()));
    });

    test('freezeJson is a deep, unmodifiable copy', () {
      final source = <String, Object?>{
        'a': [1, 2],
        'm': {'k': 'v'},
      };
      final frozen = freezeJson(source) as Map<String, Object?>;
      source['a'] = [9];
      (source['m'] as Map)['k'] = 'changed';
      expect(frozen['a'], [1, 2]);
      expect((frozen['m'] as Map)['k'], 'v');
      expect(() => frozen['x'] = 1, throwsUnsupportedError);
      expect(() => (frozen['a'] as List).add(3), throwsUnsupportedError);
      expect(() => (frozen['m'] as Map)['k'] = 'z', throwsUnsupportedError);
    });
  });
}
