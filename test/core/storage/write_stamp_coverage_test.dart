import 'dart:io';

import 'package:test/test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:durable_ops/src/storage/storage_coordinator.dart';
import 'package:durable_ops/src/storage/storage_gate.dart';

// The write stamps are the INTERNAL verification stamps (in
// memory, per process). They are not the persistent business-operation stamps
// of the recovery evidence layer. Every mutation that goes through the storage layer must move
// the stamp of the key it touches, or of the whole box for bulk operations.

void main() {
  late Directory dir;
  late StorageCoordinator storage;
  var n = 0;
  String boxName() => 'stamp_box_${n++}';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('durable_ops_stamps_');
    Hive.init(dir.path);
    StorageCoordinator.resetPhysicalStateForTesting(Hive);
    storage = StorageCoordinator.isolatedForTesting(Hive,
        gate: StorageGate(acquireTimeout: const Duration(seconds: 2)));
  });

  tearDown(() async {
    await Hive.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('put and delete move the key stamp, other keys are untouched', () async {
    final name = boxName();
    final box = await storage.openManaged<String>(name);
    final a = storage.writeStamp(name, 'a');
    final b = storage.writeStamp(name, 'b');
    await box.put('a', '1');
    expect(storage.writeStamp(name, 'a'), a + 1);
    await box.delete('a');
    expect(storage.writeStamp(name, 'a'), a + 2);
    expect(storage.writeStamp(name, 'b'), b);
  });

  test('every bulk operation moves the stamp of every key of the box',
      () async {
    final name = boxName();
    final box = await storage.openManaged<String>(name);
    var last = storage.writeStamp(name, 'x');
    Future<void> expectMoved(Future<void> Function() op) async {
      await op();
      final now = storage.writeStamp(name, 'x');
      expect(now, greaterThan(last));
      last = now;
    }

    await expectMoved(() => box.putAll({'x': '1', 'y': '2'}));
    await expectMoved(() async => box.add('3'));
    await expectMoved(() => box.deleteAll(['y']));
    await expectMoved(() async => box.clear());
  });

  test('lazy-box put and delete move the key stamp', () async {
    final name = boxName();
    final box = await storage.openManagedLazy<String>(name);
    final before = storage.writeStamp(name, 'k');
    await box.put('k', 'v');
    await box.delete('k');
    expect(storage.writeStamp(name, 'k'), before + 2);
  });

  test(
      'the stamp is shared by every coordinator and every handle over one '
      'Hive', () async {
    final name = boxName();
    final first = await storage.openManaged<String>(name);
    final other = StorageCoordinator.isolatedForTesting(Hive);
    final second = await other.openManaged<String>(name);
    final before = storage.writeStamp(name, 'k');
    await first.put('k', '1');
    await second.put('k', '2');
    expect(storage.writeStamp(name, 'k'), before + 2);
    expect(other.writeStamp(name, 'k'), before + 2);
  });

  test(
      'close, reopen and quarantine verification never lower or reset a '
      'stamp', () async {
    final name = boxName();
    final box = await storage.openManaged<String>(name);
    await box.put('k', '1');
    final before = storage.writeStamp(name, 'k');
    await storage.quarantineVerifyRelease<String>(name, (v) => true);
    expect(storage.writeStamp(name, 'k'), before);
    final fresh = await storage.openManaged<String>(name);
    await fresh.put('k', '2');
    expect(storage.writeStamp(name, 'k'), before + 1);
  });

  test('box names differing only in case share stamps', () async {
    final name = boxName();
    final box = await storage.openManaged<String>(name);
    final before = storage.writeStamp(name.toUpperCase(), 'k');
    await box.put('k', '1');
    expect(storage.writeStamp(name.toUpperCase(), 'k'), before + 1);
  });
}
