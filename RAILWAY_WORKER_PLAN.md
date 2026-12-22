# Independent Railway worker service — implementation plan

## Current state and non-goals

The API currently starts recurring loops in `api.core.workers.start_periodic_sweep()` on every API replica. ARQ already provides durable Redis-backed queues for selected on-demand functions, but `WorkerSettings` does not schedule the recurring financial, order, auction, or notification passes. This PR does **not** remove API loops, deploy a worker, or change Railway production configuration.

The target is a separate private worker service. API instances should only serve requests and enqueue work; they must not independently execute scheduled maintenance after cutover.

## Target architecture

1. **Durable scheduler**
   - Add a worker-only scheduler entrypoint that reads due schedules and enqueues idempotent ARQ jobs.
   - Use the same operation names and lease names as the current loops during shadow deployment so API and worker replicas cannot both execute one operation.
   - Persist due work in the existing database rows and Redis queues. A worker restart must not erase a schedule or a claimed job.
   - Railway cron may wake the scheduler, but it is only a trigger; it is not the system of record.

2. **Safe leasing and fencing**
   - Acquire Redis leases with `SET NX`, a unique token, bounded TTL, renewal, and token-checked release.
   - Renew before expiry. If renewal fails beyond the TTL or the lease is lost, cancel the active pass and record expiration; never continue after another replica can acquire it.
   - Use PostgreSQL advisory locks only as a bounded development/failover fallback, with autocommit connections and acquisition/execution timeouts. Critical production jobs should fail closed when Redis is unavailable rather than risk duplicate execution.
   - Preserve row claims, compare-and-swap updates, idempotency keys, ledger entries, and reconciliation alerts. A lease is an optimization, not a substitute for financial idempotency.

3. **Durable execution and retries**
   - Register every critical task with ARQ, including payment, M-Pesa, escrow, dispute, store-order, auction, and notification work.
   - Use bounded job timeouts, exponential backoff, bounded attempts, and a dead-letter/reconciliation path for ambiguous provider outcomes.
   - Make worker shutdown cancellation-safe: stop taking new jobs, cancel active work, release sessions/connections, and leave claims for retry or reconciliation.
   - Run one worker initially. Scale only after two-replica tests prove that competing leases allow one winner and financial operations remain idempotent.

4. **Observability and rollout**
   - Emit the lease mechanism, acquisition/release/expiration/failure events, task duration, query/connection counts, timeout/retry counts, and success/failure counts to the existing operations samples.
   - Shadow the worker with API loops still present and shared leases. Compare task counts and pool metrics before cutover.
   - Disable API-hosted scheduled loops only after the worker has processed a full critical-job cycle successfully. Then remove the old loop entrypoint in a later reviewed change.

## Railway configuration required

Create a **private worker service** from the same repository/image, with no public HTTP listener:

- Command after the scheduler entrypoint is implemented: `arq api.core.workers.WorkerSettings` plus the worker-only scheduler process/supervisor. The current API image already contains ARQ and the task functions.
- Shared environment: `DATABASE_URL`, `REDIS_URL`, `SECRET_KEY`, `ENV=production`, `BROKA_NATIVE=required`, and the existing payment/provider/notification variables. Do not copy secrets into the PR or logs.
- `AUTO_MIGRATE_SCHEMA=false` for API and worker replicas. Run the existing explicit migration command as a separate release step.
- A durable managed Redis deployment with persistence and no eviction of queue, lease, idempotency, or scheduler keys. Use TLS/authentication if required by the provider.
- Separate API and worker pool budgets. Size each service from its own replica count and the database connection limit; do not increase the existing pool as a substitute for fixing holds.
- Private networking only for the worker. No public port, tunnel, or unauthenticated scheduler endpoint.
- Resource limits and restart policy appropriate for long reconciliation jobs. Health checks must not start duplicate schedulers.
- A later feature flag such as `BROKA_API_SCHEDULED_WORKERS=disabled` may control API loop startup during cutover; it is not implemented or enabled by this PR.

## Cutover and rollback

1. Deploy the worker in shadow mode with shared leases and no API loop changes.
2. Run PostgreSQL/Redis integration tests, including worker termination, competing replicas, Redis recovery, and payment/order idempotency.
3. Compare critical-task completion and database pool behavior against the API baseline.
4. Disable API scheduled loops only after the shadow run is clean; keep the worker as the sole scheduler.
5. To roll back, stop the worker, re-enable the previous API image/loops, and retain Redis queues and database claims for reconciliation. Do not delete queues, reset tables, or change production secrets during rollback.

## Validation required before production

- Redis available, unavailable, timeout, and recovery.
- Two API/worker replicas competing for each critical lease.
- Long optional maintenance alongside urgent auction, notification, and dispute work.
- Worker termination during execution and connection cleanup after failures.
- Payment, M-Pesa, escrow, order, and notification idempotency under retries.
- Readiness and pool behavior under connection pressure.
