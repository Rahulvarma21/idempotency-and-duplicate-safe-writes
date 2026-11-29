const crypto = require('crypto');
const { db } = require('./db');

const OPERATION = 'POST:/incidents';
const VALID_SEVERITIES = new Set(['P1', 'P2', 'P3', 'P4']);
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * Recursively canonicalizes a JSON-serializable value by sorting object keys
 * lexicographically and omitting undefined properties while preserving array order.
 */
function canonicalize(value) {
  if (value === null || typeof value !== 'object') {
    return value;
  }
  if (value instanceof Date) {
    return value.toISOString();
  }
  if (Array.isArray(value)) {
    return value.map(canonicalize);
  }
  const sorted = {};
  for (const key of Object.keys(value).sort()) {
    if (value[key] !== undefined) {
      sorted[key] = canonicalize(value[key]);
    }
  }
  return sorted;
}

/**
 * Computes a deterministic SHA-256 hex digest of a request payload.
 */
function hashRequest(payload) {
  const canonicalJson = JSON.stringify(canonicalize(payload ?? null));
  return crypto.createHash('sha256').update(canonicalJson).digest('hex');
}

/**
 * Validates the incoming incident creation payload and returns an error code or null.
 */
function validateBody(body) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return 'invalid_request_body';
  }
  if (typeof body.title !== 'string' || body.title.trim().length === 0) {
    return 'invalid_title';
  }
  if (typeof body.severity !== 'string' || !VALID_SEVERITIES.has(body.severity)) {
    return 'invalid_severity';
  }
  if (typeof body.serviceId !== 'string' || !UUID_RE.test(body.serviceId)) {
    return 'invalid_service_id';
  }
  return null;
}

/**
 * Handles duplicate-safe POST /incidents requests using a scoped PostgreSQL
 * idempotency claim, incident write, and durable paging job in one transaction.
 */
async function createIncident(req, res) {
  const rawKey = req.get('Idempotency-Key');
  const key = typeof rawKey === 'string' ? rawKey.trim() : '';
  if (!key) {
    return res.status(400).json({ error: 'idempotency_key_required' });
  }
  if (key.length > 255) {
    return res.status(400).json({ error: 'idempotency_key_too_long' });
  }

  const tenantId = req.user && req.user.tenantId;
  if (!tenantId || !UUID_RE.test(tenantId)) {
    return res.status(401).json({ error: 'authentication_required' });
  }

  const bodyError = validateBody(req.body);
  if (bodyError) {
    return res.status(400).json({ error: bodyError });
  }

  const { title, severity, serviceId } = req.body;
  const requestHash = hashRequest(req.body);

  const outcome = await db.tx(async (t) => {
    // Reclaim an expired key before attempting an atomic claim.
    await t.none(
      `DELETE FROM idempotency_keys
       WHERE tenant_id = $1 AND operation = $2 AND key = $3 AND expires_at <= now()`,
      [tenantId, OPERATION, key]
    );

    const claimed = await t.oneOrNone(
      `INSERT INTO idempotency_keys (tenant_id, operation, key, request_hash, state, expires_at)
       VALUES ($1, $2, $3, $4, 'processing', now() + interval '24 hours')
       ON CONFLICT (tenant_id, operation, key) DO NOTHING
       RETURNING id`,
      [tenantId, OPERATION, key, requestHash]
    );

    if (!claimed) {
      const existing = await t.one(
        `SELECT request_hash, state, response_status, response_body
         FROM idempotency_keys
         WHERE tenant_id = $1 AND operation = $2 AND key = $3`,
        [tenantId, OPERATION, key]
      );

      if (existing.request_hash !== requestHash) {
        return { status: 409, body: { error: 'idempotency_key_conflict' }, headers: {} };
      }

      if (existing.state === 'completed') {
        return {
          status: existing.response_status,
          body: existing.response_body,
          headers: { 'Idempotent-Replayed': 'true' },
        };
      }

      if (existing.state === 'processing') {
        return { status: 409, body: { error: 'operation_in_progress' }, headers: {} };
      }

      if (existing.state === 'failed') {
        return { status: 409, body: { error: 'prior_operation_failed' }, headers: {} };
      }

      return { status: 409, body: { error: 'idempotency_key_conflict' }, headers: {} };
    }

    const incident = await t.one(
      `INSERT INTO incidents (tenant_id, service_id, title, severity)
       VALUES ($1, $2, $3, $4)
       RETURNING *`,
      [tenantId, serviceId, title, severity]
    );

    await t.none(
      `INSERT INTO paging_jobs (tenant_id, incident_id, service_id, severity, status)
       VALUES ($1, $2, $3, $4, 'pending')`,
      [tenantId, incident.id, serviceId, severity]
    );

    await t.none(
      `UPDATE idempotency_keys
       SET state = 'completed',
           response_status = $2,
           response_body = $3::jsonb,
           updated_at = now()
       WHERE id = $1`,
      [claimed.id, 201, JSON.stringify(incident)]
    );

    return { status: 201, body: incident, headers: {} };
  });

  for (const [header, value] of Object.entries(outcome.headers)) {
    res.set(header, value);
  }
  return res.status(outcome.status).json(outcome.body);
}

module.exports = { createIncident, hashRequest, canonicalize };



