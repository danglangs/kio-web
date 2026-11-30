# vendor

Libraries copied from kiolang's `libs/` (each file unchanged; its sha256 is pinned in the
`kio.deps` of every example that uses it). To update: copy the new file, review the diff,
then `kio deps pin` in each dependent example.

| File | From |
|---|---|
| router.kio | kiolang `libs/router/router.kio` (LIB2) |
| sqlmigrate.kio | kiolang `libs/sqlmigrate/sqlmigrate.kio` (LIB8), used by examples/flow since F1.4 |
| jobqueue.kio | kiolang `libs/jobqueue/jobqueue.kio` (LIB25), the queue under examples/flow |
