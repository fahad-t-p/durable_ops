// Compile-only smoke check for WASM compatibility.
import 'package:durable_ops/durable_ops.dart';
import 'package:hive_ce/hive_ce.dart';

Future<void> main() async {
  Hive.init(null);
  final storage = StorageCoordinator.instance;
  final journal = OperationJournal(storage, DurableCounters(storage));

  await journal.accept(OperationRequest(
    tenantId: 'wasm-smoke',
    opId: 'sample',
    opType: 'sample',
    schemaVersion: 1,
    payload: {'value': 1},
    manifest: [
      EffectManifestEntry(
        effectId: 'create',
        kind: EffectKind.createRecord,
        box: 'wasm_examples',
        recordKey: 'sample',
        afterImage: {'value': 1},
      ),
    ],
  ));

  final report =
      await RecoveryEngine(storage, journal, []).recoverTenant('wasm-smoke');

  print(report.items.length);
  await storage.closeAll();
}
