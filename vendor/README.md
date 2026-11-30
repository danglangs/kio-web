# vendor

Libraries copied from kiolang's `libs/` (each file unchanged; its sha256 is pinned in the
`kio.deps` of every example that uses it). To update: copy the new file, review the diff,
then `kio deps pin` in each dependent example.

| File | From |
|---|---|
| router.kio | kiolang `libs/router/router.kio` (LIB2) |
| sqlmigrate.kio | kiolang `libs/sqlmigrate/sqlmigrate.kio` (LIB8), used by examples/flow since F1.4 |
| jobqueue.kio | kiolang `libs/jobqueue/jobqueue.kio` (LIB25), the queue under examples/flow |
| config.kio | kiolang `libs/config/config.kio` (LIB29), used by examples/monitor (LIB31) |
| cron.kio | kiolang `libs/cron/cron.kio` (LIB22), used by examples/monitor |
| httpjson.kio | kiolang `libs/httpjson/httpjson.kio`, used by examples/monitor |
| retry.kio | kiolang `libs/retry/retry.kio`, used by examples/monitor |
| jwt.kio | kiolang `libs/jwt/jwt.kio` (LIB28), used by examples/monitor |
| template.kio | kiolang `libs/template/template.kio`, used by examples/monitor |
| markdown.kio | kiolang `libs/markdown/markdown.kio`, used by examples/monitor |
| ratelimit.kio | kiolang `libs/ratelimit/ratelimit.kio`, used by examples/monitor |
| log.kio | kiolang `libs/log/log.kio`, used by examples/monitor |

All copied at kiolang 1d78023. router, sqlmigrate and jobqueue are also used by examples/monitor.
