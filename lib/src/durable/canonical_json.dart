import 'dart:convert';

import 'package:durable_ops/src/durable/sha256.dart';

/// Thrown for a value that has no canonical form (a DateTime, a NaN, a map
/// with a non-string key, ...). Callers must convert such values themselves
/// before freezing an operation.
class NotCanonicalizable implements Exception {
  const NotCanonicalizable(this.message);
  final String message;
  @override
  String toString() => 'NotCanonicalizable: $message';
}

/// A deterministic text form of a JSON-like value: map keys sorted, no
/// whitespace, strings escaped by `jsonEncode`. The same value always gives
/// the same text, so its hash can identify a payload.
///
/// Allowed: null, bool, int, finite double, String, List, and maps with
/// String keys.
/// An int and a double with the same numeric value are DIFFERENT ("2" and
/// "2.0"): the payload is frozen once, so this stays stable.
String canonicalJson(Object? value) {
  final out = StringBuffer();
  _write(out, value, 'value');
  return out.toString();
}

/// SHA-256 (hex) of [canonicalJson].
String canonicalHash(Object? value) => sha256OfString(canonicalJson(value));

void _write(StringBuffer out, Object? v, String path) {
  if (v == null) {
    out.write('null');
  } else if (v is bool) {
    out.write(v ? 'true' : 'false');
  } else if (v is int) {
    out.write(v.toString());
  } else if (v is double) {
    if (!v.isFinite) throw NotCanonicalizable('$path is not a finite number');
    out.write(v.toString());
  } else if (v is String) {
    out.write(jsonEncode(v));
  } else if (v is List) {
    out.write('[');
    for (var i = 0; i < v.length; i++) {
      if (i > 0) out.write(',');
      _write(out, v[i], '$path[$i]');
    }
    out.write(']');
  } else if (v is Map) {
    final keys = <String>[];
    for (final k in v.keys) {
      if (k is! String) {
        throw NotCanonicalizable('$path has a non-string key: $k');
      }
      keys.add(k);
    }
    keys.sort();
    out.write('{');
    for (var i = 0; i < keys.length; i++) {
      if (i > 0) out.write(',');
      out.write(jsonEncode(keys[i]));
      out.write(':');
      _write(out, v[keys[i]], '$path.${keys[i]}');
    }
    out.write('}');
  } else {
    throw NotCanonicalizable('$path has an unsupported type ${v.runtimeType}');
  }
}

/// A deep, unmodifiable copy of a JSON-like value. Throws
/// [NotCanonicalizable] for anything [canonicalJson] would refuse.
Object? freezeJson(Object? v) {
  // Validates by canonicalising first, so a frozen value is always hashable.
  canonicalJson(v);
  return _freeze(v);
}

Object? _freeze(Object? v) {
  if (v is Map) {
    return Map<String, Object?>.unmodifiable(
        {for (final e in v.entries) e.key as String: _freeze(e.value)});
  }
  if (v is List) {
    return List<Object?>.unmodifiable(v.map(_freeze));
  }
  return v;
}
