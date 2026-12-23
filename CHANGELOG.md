## 0.1.1

- Fix example detection on pub.dev.
- Update example references in documentation and CI.

## 0.1.0

- Initial standalone extraction of the operation journal and recovery engine.
- Hive-backed intent storage, duplicate detection, immutable manifests, and sequence counters.
- Evidence-driven roll-forward recovery, storage verification/quarantine, and operation stamps.
- Local storage and dataset locking utilities, fault-injection/restart tests, and a two-process example.
- Serialize recovery calls across engine instances sharing the same storage, with a regression test.
- This is an experimental release for evaluation, not a production reliability certification.
