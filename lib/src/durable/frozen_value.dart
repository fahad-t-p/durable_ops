import 'dart:convert';

import 'package:durable_ops/src/durable/canonical_json.dart';
import 'package:durable_ops/src/durable/sha256.dart';

// THE OWNERSHIP CONTRACT
// ----------------------
// A [FrozenValue] is a structured (JSON-like) value that owns its content
// completely:
//
//  * It is built by writing the input to its CANONICAL TEXT and decoding that
//    text again. The result shares no object with the input, so a caller that
//    keeps a reference to the input (a list, a map, a map inside a list) and
//    changes it afterwards cannot change the frozen value.
//  * The in-memory form ([value]) is unmodifiable all the way down. Nothing
//    that is handed out can be used to change it, and [toMutable] returns a
//    fresh deep copy every time.
//  * What is PERSISTED is the canonical text itself (a String). A String is
//    immutable, so Hive hands out nothing mutable (get, values and toMap all
//    return Strings), and the hash is the SHA-256 of exactly the persisted
//    text. Verification therefore compares the bytes that are on disk, never
//    a live object.
//  * Only null, bool, int, finite double, String, List and Map with String
//    keys are accepted. Anything else (a model, a DateTime, a Set, a NaN)
//    is refused with [UnsupportedFrozenValue], never silently converted.
//
// A model that is not JSON-like is frozen through an explicit conversion
// ([FrozenValue.freezeModel]); the conversion result is copied again, so a
// toJson that returns internal lists cannot leak them.

/// The input contains something that has no canonical representation.
class UnsupportedFrozenValue implements Exception {
  const UnsupportedFrozenValue(this.message);
  final String message;
  @override
  String toString() => 'UnsupportedFrozenValue: $message';
}

/// Stored text is not a canonical frozen value (damaged, edited, or written
/// by something else). It is reported, never repaired.
class CorruptFrozenValue implements Exception {
  const CorruptFrozenValue(this.message);
  final String message;
  @override
  String toString() => 'CorruptFrozenValue: $message';
}

class FrozenValue {
  FrozenValue._(this._value, this.canonical, this.hash);

  /// Freezes [input]. The returned value shares nothing with it.
  factory FrozenValue.freeze(Object? input) {
    final String text;
    try {
      text = canonicalJson(input);
    } on NotCanonicalizable catch (e) {
      throw UnsupportedFrozenValue(e.message);
    }
    return FrozenValue._(
        freezeJson(jsonDecode(text)), text, sha256OfString(text));
  }

  /// Freezes a model through an explicit conversion.
  static FrozenValue freezeModel<T>(
          T model, Object? Function(T model) toJsonLike) =>
      FrozenValue.freeze(toJsonLike(model));

  /// Rebuilds a frozen value from persisted text. The text must be exactly
  /// canonical: re-encoding what it decodes to must give the same characters.
  /// That ties [hash] to the persisted bytes.
  factory FrozenValue.fromCanonical(String text) {
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw CorruptFrozenValue('not valid JSON: ${e.message}');
    }
    final String again;
    try {
      again = canonicalJson(decoded);
    } on NotCanonicalizable catch (e) {
      throw CorruptFrozenValue(e.message);
    }
    if (again != text) {
      throw const CorruptFrozenValue('text is not in canonical form');
    }
    return FrozenValue._(freezeJson(decoded), text, sha256OfString(text));
  }

  /// Rebuilds a frozen value from what a Hive box returned for a frozen key.
  factory FrozenValue.fromStored(Object? stored) {
    if (stored is! String) {
      throw CorruptFrozenValue(
          'a frozen value is stored as text, found ${stored.runtimeType}');
    }
    return FrozenValue.fromCanonical(stored);
  }

  final Object? _value;

  /// The persisted representation.
  final String canonical;

  /// SHA-256 (hex) of [canonical].
  final String hash;

  /// Deeply unmodifiable. Safe to hand to any caller.
  Object? get value => _value;

  /// The value as a map. Throws [StateError] if it is not one.
  Map<String, Object?> asMap() {
    final v = _value;
    if (v is Map<String, Object?>) return v;
    throw StateError('the frozen value is not a map');
  }

  /// A fresh, deep, MUTABLE copy. Changing it never changes this value.
  Object? toMutable() => jsonDecode(canonical);

  bool sameAs(FrozenValue other) => hash == other.hash;

  @override
  bool operator ==(Object other) => other is FrozenValue && other.hash == hash;

  @override
  int get hashCode => hash.hashCode;

  @override
  String toString() => 'FrozenValue(${hash.substring(0, 12)})';
}

/// What reading a frozen key found.
class FrozenRead {
  const FrozenRead._(this.value, this.problem);

  const FrozenRead.absent() : this._(null, null);

  /// Reads what a Hive box returned. Never throws for bad content.
  factory FrozenRead.of(Object? stored) {
    if (stored == null) return const FrozenRead.absent();
    try {
      return FrozenRead._(FrozenValue.fromStored(stored), null);
    } on CorruptFrozenValue catch (e) {
      return FrozenRead._(null, e.message);
    }
  }

  final FrozenValue? value;

  /// Set when something was stored but is not a valid frozen value.
  final String? problem;

  bool get isAbsent => value == null && problem == null;
  bool get isCorrupt => problem != null;
}
