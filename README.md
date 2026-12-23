# DurableOps

A persistent operation journal and evidence-driven crash-recovery toolkit for Dart applications backed by Hive.

DurableOps addresses a gap between ordinary database writes and a multi-step application operation. If a process exits after the first of several writes, the next process can inspect the accepted intent and its effect evidence, apply only demonstrably missing effects, and report ambiguous outcomes rather than guessing.

**Status: experimental (0.1.0).** The implementation is usable in a controlled local environment and has automated fault-injection and restart tests. It is not a certified transactional database, a cloud-sync engine, or an unconditional exactly-once or power-loss guarantee.

**Validated release:** 340 automated tests passed, static analysis reported no issues, and the separate-process interruption/recovery example completed and skipped the final operation on its second recovery. See [TESTING.md](TESTING.md).

## What it provides

- **Persistent intent journal:** immutable inputs, effect manifests, operation IDs, sequence numbers, and a registry with duplicate/conflict checks.
- **Recovery orchestration:** inspect effects, roll forward missing effects in manifest order, re-probe, flush, and close only when the handler provides the required evidence.
- **Operation stamps:** helpers for exact image hashes, operation identity, logical deletion evidence, and conservative detection of missing, superseded, or unverifiable effects.
- **Verified local writes:** distinguish applied, not applied, and unknown outcomes. Quarantine a box when a write cannot be attributed safely; reopen and inspect it before releasing the quarantine.
- **Coordination:** a shared storage gate, managed Hive handles, per-key serialization, dataset locks, and an optional acceptance-lock boundary.
- **Integration contracts:** downstream obligation handover and reversal eligibility checks. Applications implement their own outbox/transport and reversal execution.

## Try it now

Requires Dart 3.4 or later; this release was validated on Dart 3.12.2 on Linux with Hive 2.2.3. No Flutter SDK is needed.

After cloning or downloading the repository, run:

```sh
dart pub get
dart analyze
dart test
```

The runnable example makes two durable writes to different Hive boxes. The first command accepts the intent, persists only a project record, and exits the process without closing the operation. The next command reopens the same directory and recovers the missing task. Re-running it shows that a closed operation is skipped.

Use a **new, dedicated** directory, never existing application data:

```sh
dart run example/recovery_demo.dart prepare demo-data
dart run example/recovery_demo.dart recover demo-data
dart run example/recovery_demo.dart recover demo-data
```

Expected key output:

```text
Accepted and flushed intent; project persisted; task deliberately not written.
Exiting before marking the operation applied.
create-project: completed; effects applied: task
Journal state: closed
create-project: skippedFinal; effects applied:
Journal state: closed
```

This example models a process interruption after a flushed write, not a power cut or corruption event.

## How it works

```mermaid
flowchart TD
    A[Accept immutable intent] --> B[Persist and flush journal]
    B --> C[Inspect effect evidence]
    C --> D{Effect status}
    D -->|Missing and safe| E[Apply frozen effect and stamp]
    E --> C
    D -->|All present| F[Flush affected boxes]
    F --> G[Mark applied]
    G --> H[Verify downstream handover if required]
    H -->|Verified| I[Close operation]
    H -->|Pending| J[Keep applied for later recovery]
    D -->|Unknown or unsafe| K[Needs review or storage blocked]
```

## Using the API

Use the public entry point `package:durable_ops/durable_ops.dart`. Until the package is published, add it to another Dart or Flutter project via a local path dependency:

```yaml
dependencies:
  durable_ops:
    path: ../durable_ops
  hive: ^2.2.3
```

Initialize Hive once and use its managed storage coordinator. The acceptance call records an intent; it does **not** perform application mutations.

```dart
import 'package:durable_ops/durable_ops.dart';
import 'package:hive/hive.dart';

Future<void> acceptExample(String storageDirectory) async {
  Hive.init(storageDirectory);
  final storage = StorageCoordinator.instance;
  final journal = OperationJournal(storage, DurableCounters(storage));

  final result = await journal.accept(OperationRequest(
    tenantId: 'workspace-1',
    opId: 'create-note-1',
    opType: 'create-note',
    schemaVersion: 1,
    payload: {'id': 'note-1', 'text': 'Hello'},
    manifest: [
      EffectManifestEntry(
        effectId: 'note',
        kind: EffectKind.createRecord,
        box: 'notes',
        recordKey: 'note-1',
        afterImage: {'id': 'note-1', 'text': 'Hello'},
      ),
    ],
  ));

  // Never blindly execute the operation again on a duplicate.
  print(result.duplicate ? 'Already accepted' : 'Accepted');
  // Application supplies an OperationHandler and invokes recovery.
}
```

Implement `OperationHandler` for each supported operation type and schema version:

| Method | Responsibility |
| --- | --- |
| `probe` | Inspect durable operation evidence for every manifest effect. |
| `applyEffect` | Apply one missing effect from the immutable intent, taking the appropriate shared locks and storing evidence with the value. Must be safe to repeat. |
| `sealEffects` | Flush every affected box after effects are proven present. |
| `materialise` | Idempotently hand over any downstream obligations. |
| `verifyHandover` | Verify that each obligation is durably held downstream; a successful call alone is not evidence. |

Then construct `RecoveryEngine(storage, journal, [handler])` and invoke `recoverTenant(tenantId)` or `recoverAll()`. Gate normal writes until startup recovery is complete and unresolved operations are isolated. See the full working handler in [example/recovery_demo.dart](example/recovery_demo.dart).

## Safety and integration contract

Read [GUARANTEES.md](GUARANTEES.md) before integrating. The critical points:

- Use one owning process/isolate per Hive data folder. All relevant access must use the coordinator and the same locking and evidence rules.
- Persist and flush the complete intent before applying effects. Use stable, unique operation IDs; the same ID with different inputs is a conflict.
- Do not claim that an observed business value proves an operation happened. Store and preserve the operation's identity with its effect; reserved top-level names are `opId`, `opStamps`, and `deleted`.
- `ProbeContext.attested` and `storageVerified: true` are **caller assertions**, not automatic verification. Use them only when their prerequisites have been established.
- A successful accept is not an atomic transaction across boxes. Closed operations, unresolved states and corruption require deliberate integration choices.
- Treat this initial release as an experimental toolkit. Test your own adapters, storage failure handling, upgrade policies and data recovery before relying on it for important user data.

## Contributing

Reproducible issues, documentation improvements, additional failure scenarios, and small reviewed pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT. See [LICENSE](LICENSE).
