# Idempotency and Duplicate-Safe Writes

Build duplicate-safe `POST /incidents` endpoint that returns one durable result when same logical request arrives more than once.

## Why This Repository Exists

Current starter inserts incident on every request. It has no idempotency record, duplicate claim, stored replay result, or durable paging job. Supplied tests describe required contract.

## Repository Structure

```text
.
├── db/
│   └── schema.sql              # incidents table; add idempotency and paging tables
├── scripts/
│   └── resetDb.js              # recreates exercise database
├── src/
│   ├── app.js                  # Express route and error handler
│   ├── auth.js                 # provides authenticated exercise tenant/user
│   ├── db.js                   # PostgreSQL connection
│   └── incidents.js            # broken handler to repair
├── tests/
│   └── idempotency.test.js     # 14 supplied contract tests
├── docker-compose.yml          # local PostgreSQL on port 54329
├── package.json
└── package-lock.json
```

## Prerequisites

- Git
- Node.js 18 or newer
- npm
- Docker with Docker Compose
- GitHub account

## Setup

1. Fork repository to your GitHub account.
2. Clone your fork:

```bash
git clone https://github.com/<your-username>/idempotency-and-duplicate-safe-writes.git
cd idempotency-and-duplicate-safe-writes
git checkout -b idempotent-incidents
```

3. Start PostgreSQL and install dependencies:

```bash
docker compose up -d
npm install
```

4. Reset database and run tests:

```bash
npm run db:reset
npm test
```

Starter tests fail until required schema and handler are implemented. This is expected.

## What to Implement

### Database

Add:

- scoped idempotency record with key, request hash, state, replay metadata, and expiry;
- unique ownership for authenticated tenant + operation + key;
- durable paging-job table.

### Handler

Implement:

- required `Idempotency-Key` validation;
- authenticated tenant scope;
- canonical request hash;
- atomic key claim before incident creation;
- completed replay, changed-request conflict, and processing response;
- one transaction for key, incident, paging job, and completed response.

Do not call external queue/provider inside database transaction.

### README Decisions

Explain:

1. why database uniqueness is needed;
2. how request contents are canonicalized and compared;
3. what 24-hour expiry means;
4. why paging job is stored in same transaction;
5. privacy and size risks of stored responses.

## Design Decisions

### 1. Why Database Uniqueness Is Needed

Application-level checks (`SELECT` before `INSERT`) or in-memory maps fail under concurrency and across multiple server instances. Two simultaneous duplicate requests can both read "no existing key" and both insert an incident, causing duplicate writes and duplicate pages. Enforcing `UNIQUE (tenant_id, operation, key)` in PostgreSQL paired with `INSERT ... ON CONFLICT (tenant_id, operation, key) DO NOTHING` makes claiming the key atomic: exactly one transaction wins the claim while concurrent duplicates wait on the index lock until the winner commits (and then replay the completed response) or rolls back. Scoping the constraint to `(tenant_id, operation, key)` also isolates keys across authenticated tenants and endpoints.

### 2. How Request Contents Are Canonicalized and Compared

Before hashing, the JSON request body is recursively canonicalized by `canonicalize()` in `src/incidents.js`: object keys are sorted lexicographically at every nesting level, `undefined` properties are omitted, `Date` values are normalized to ISO strings, and array element order is preserved. The canonical JSON string is hashed with SHA-256 (`hashRequest()`). On replay, the incoming request's hash is compared against `idempotency_keys.request_hash`: if they differ, the server rejects the request with `409 idempotency_key_conflict` instead of silently replaying a mismatched operation, while semantically identical payloads with reordered JSON keys produce the same hash and replay safely.

### 3. What 24-Hour Expiry Means

Each newly claimed idempotency record sets `expires_at = now() + interval '24 hours'`. Within that 24-hour window, retries (including lost-response retries after network timeouts) replay the stored result rather than creating a new incident. Once `expires_at <= now()`, the key is considered expired: the handler deletes the stale record before claiming, allowing the key to be reused as a fresh operation and enabling bounded retention via periodic cleanup of expired rows rather than unbounded table growth. Clients must not assume a key deduplicates requests indefinitely beyond the 24-hour retention window.

### 4. Why the Paging Job Is Stored in the Same Transaction

Creating the `idempotency_keys` record, inserting the `incidents` row, inserting the `paging_jobs` outbox row, and updating `idempotency_keys` to `completed` all occur inside a single `db.tx(...)` transaction. If any step fails, PostgreSQL rolls back all writes so no orphaned incident exists without a paging job (and no paging job exists without an incident). External paging providers or queues are never called inside the database transaction, because slow or failing network calls would hold database locks open and risk split-brain state where an external page was sent before a transaction rolled back; instead, a background worker can asynchronously poll and dispatch committed `pending` rows from `paging_jobs`.

### 5. Privacy and Size Risks of Stored Responses

Persisting `response_body` in `idempotency_keys` duplicates response payloads for up to 24 hours:

- **Privacy / PII exposure**: Any sensitive fields returned in the response (user emails, tokens, customer metadata, or internal payload details) remain persisted in `idempotency_keys` even if the underlying resource is later redacted or deleted. Responses stored for replay should exclude secrets/credentials and follow the same encryption, access-control, and retention/purge policies as primary tables.
- **Storage & memory bloat**: Storing large or deeply nested JSON payloads per request inflates database disk usage, WAL volume, and buffer cache pressure. Keeping responses compact (returning resource identifiers/summaries rather than large blobs), capping stored payload sizes, and purging rows past `expires_at` prevents unbounded storage growth.

## Test Coverage

Supplied tests check:

- missing key;
- first request;
- sequential replay;
- replay response header;
- changed payload conflict;
- tenant isolation;
- 20 concurrent duplicates;
- exactly one incident and paging job;
- lost response retry;
- processing and failed states;
- transaction rollback;
- canonical hash;
- stored scope and operation.

Do not change tests.

## Submit Pull Request

```bash
git add .
git commit -m "Implement duplicate-safe incident creation"
git push -u origin idempotent-incidents
```

Open pull request from `idempotent-incidents` into your fork's `main` branch. Include:

- summary of approach;
- design decisions;
- passing test output.

Submit pull-request URL, not repository homepage, branch, commit, or PDF link.

## Troubleshooting

**Docker port conflict:** stop process using port 54329 or change port consistently in Compose and `DATABASE_URL`.

**Database connection failed:** wait until PostgreSQL is healthy, then run `npm run db:reset` again.

**Tests say idempotency table is missing:** implement schema TODOs and rerun reset before tests.

**Resetting production data:** never point `DATABASE_URL` at shared or production database. Reset script is destructive.
