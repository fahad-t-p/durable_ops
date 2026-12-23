# Contributing

Please open an issue with a reproducible scenario, Dart/Hive versions, expected outcome, and observed recovery decision. Use synthetic data; do not include customer records, passwords, private application code, account credentials, or production journal dumps.

For a pull request:

1. Explain the bug or use case and the relevant safety assumptions.
2. Add a focused test, preferably including an ambiguous write or restart scenario if relevant.
3. Run `dart format lib test example`, `dart analyze`, and `dart test`.
4. Preserve the wire format or document an explicit migration. Avoid claiming stronger durability guarantees than the evidence supports.

Security-sensitive issues should not contain exploit details or private data in public issues. Use GitHub's private vulnerability reporting if enabled, or ask the maintainer for a private reporting channel.
