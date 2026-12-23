# Initial release verification

Verified on a Linux environment with Dart SDK 3.12.2 and Hive CE 2.26.2.

| Check | Result |
| --- | --- |
| `dart analyze` | No issues found |
| `dart test` | 340 passed |
| Separate-process demo: partial operation, restart, recovery | Completed, only the missing task applied |
| Separate-process demo: repeated recovery | Skipped final operation; both values retained |
| Imported source dependencies | No Flutter SDK or proprietary application package imports |

The suite includes operation identity, immutable manifests, journal/registry consistency, write outcomes and failure injection, counters, stamps, synthetic storage adapters, locking, quarantine, reversal eligibility, handover, and recovery decisions. One regression test covers serialization across recovery engine instances on the same storage.

The demo deliberately exits after a flushed write rather than gracefully closing Hive. This is not a power-loss test. Many inherited tests use injected failures and simulated restarts; none certify an application-specific production deployment. No external adoption or production usage is claimed.
