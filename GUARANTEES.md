# Guarantees, preconditions, and limitations

The library separates intent acceptance, application effects, state transitions, and evidence. These guarantees hold only under the following integration model.

## Storage model

- Hive CE 2.26.x, a single owning process and isolate per storage directory. Managed box handles and the storage gate coordinate activity inside that owner; they are not interprocess locks.
- The operation journal, registry, and counter boxes use reserved names `op_journal_v1`, `op_registry_v1`, and `storage_meta_v1`. Do not use those names for unrelated data. Isolate test, production, and demo storage.
- Every applicable local writer uses the managed storage and shared application lock domain. Do not bypass it with raw Hive box writes, mutate live values behind its back, or allow older application versions to discard evidence fields.
- Freeze structured values as canonical JSON, or implement the owned-write contract. Write the effect and its evidence as a single stored value. A mere matching amount or record image is not sufficient evidence.
- The storage gate precedes dataset locks, which precede per-key writes. Use stable dataset names, acquire multiple dataset locks in sorted order, await all work, and avoid network or user interaction inside locks.
- When recovery runs, prevent conflicting live changes to the affected records. A recovery mutex only coordinates recovery calls, not unrelated application writes. Start recovery before enabling normal application activity.
- If an app uses a sync/reconcile process, install an appropriate `AcceptBoundary` and implement pending-change safeguards in the app before allowing concurrent reconciliation. The included boundary is a contract, not a sync engine.

## What the library is designed to do

- Persist and flush an immutable intent before acceptance is acknowledged.
- Identify repeat requests with the same tenant and operation ID, reject identity conflicts, and rebuild a lagging registry when journal evidence allows.
- Distinguish confirmed writes, confirmed non-effects and unknown outcomes under the writer's verification model.
- Recover non-final operations only through an application-supplied handler. Missing effects are applied from frozen inputs; effects must be re-probed and durably sealed before closure.
- Leave unknown or superseded effects unresolved rather than applying a speculative correction.
- Require verifiable downstream handover before marking an operation closed when cloud obligations exist.

## What it cannot promise

- Cross-box atomicity, ACID transactions spanning multiple records, or general exactly-once execution.
- Survival of arbitrary filesystem corruption, media failure, or sudden power loss. The flush/reopen model and test suite verify a narrower set of process and write-failure scenarios.
- Safety with concurrent raw Hive writers, another process, unregistered writers, unsafe downgrades, or restored counters/journal files without a coherent restore procedure.
- Automatic attestation that a dataset's writers account for every change. Only an application adapter with authoritative evidence may construct a verified probe context.
- Automatic tenant access control or encryption. Tenant IDs scope the journal; applications must enforce tenant isolation, authorization, storage protection, and data minimization for their actual records.
- Safe physical deletion from an absence alone. Logical deletions require a durable marker.
- An automatic outbox, remote synchronization, backup/restore system, reversal executor, journal retention/pruning policy, or production recovery UI.
- Complete platform coverage. The initial test run is on Linux/Dart VM; Flutter, web, mobile and other operating systems need separate verification.

Journal entries retain frozen inputs and image evidence indefinitely in this release. Do not put passwords, credentials or unnecessary sensitive data into intents; design retention, access control and upgrade policies before real deployment.

## Recovery decisions

- `completed` / `skippedFinal`: the operation was closed or was already final.
- `deferred` / `probeFailed` / `handoverPending`: the operation remains pending; inspect the report and decide when a retry is appropriate.
- `needsReview` / `storageBlocked` / `unresolvedUnchanged` / `corrupt` / `unsupported` / `blockedConflict` / `blockedByPrerequisite`: no speculative correction. Isolate the affected records until the application establishes a safe resolution.

Do not pass `storageVerified: true` merely to clear blocked states. Verify the actual storage first. Never delete the journal to make an error disappear.
