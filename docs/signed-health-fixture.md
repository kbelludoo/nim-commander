# Signed health-only protocol: offline fixture, not a deployed service

Nim 2.4.4 Linux, OpenSSL 3 Ed25519 and SQLite 3. This test-only module uses public deterministic keys, a synthetic device identifier, a fixed clock and a fake health provider. Do not deploy it, register it as a service, or use its keys for real authentication. No network or arbitrary command execution is implemented.

- Request: exact 121 bytes with domain/version, target, fixed health operation, issuance/expiration, nonce and Ed25519 signature.
- Response: exact 161 bytes with distinct domain, target, original nonce, SHA-256 of the full signed request, state, time, metrics and separate device signature.
- The signed RECEIVED record persists in SQLite before dispatch; an interrupted process is ambiguous, not successful, and the nonce is never dispatched again. EXECUTED/FAILED are separate signed records; this is a process-restart test, not a power-loss proof.

```sh
umask 077
d="$(mktemp -d)"
nim c -d:release --nimcache:"$d/cache" -o:"$d/health" tests/test_health_protocol.nim
"$d/health" init "$d/ledger.db"
"$d/health" test "$d/ledger.db"
"$d/health" crash "$d/ledger.db"; test "$?" -eq 17
"$d/health" reopen "$d/ledger.db"
```

Both debug and release passed native execution, adversarial signature, request binding, expiration, wrong target/action, clock rollback, replay, failure, restart and durable crash receipt tests. Independent concurrent duplicate test produced exactly one exit 17 and one rejected exit 1; SQLite integrity was OK and missing ledger failed without creating a file. Before production: secure independent key provisioning, binding to the real device, protected ledger identity/permissions/rollback handling, actual observation time and response freshness checks, authenticated result retrieval on lost ACK, explicit scope of any operation, transport validation and separate review.
