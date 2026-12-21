'use strict';

// Unit tests for scripts/05-seed-catalog.js and scripts/06-smoke-test.js
// exercised end-to-end offline using test/friendbot-fetch-stub.mjs.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync, spawn } = require('child_process');
const http = require('http');
const { pathToFileURL } = require('url');
const { Keypair } = require('@stellar/stellar-sdk');

const ROOT = path.resolve(__dirname, '..');
const SEED_SCRIPT = path.join(ROOT, 'scripts', '05-seed-catalog.js');
const SMOKE_SCRIPT = path.join(ROOT, 'scripts', '06-smoke-test.js');
const FETCH_STUB = path.join(__dirname, 'friendbot-fetch-stub.mjs');

function runWithStub(scriptPath, scenario, extraEnv = {}, scriptArgs = []) {
  const log = path.join(
    os.tmpdir(),
    `script-stub-${process.pid}-${Math.random().toString(36).slice(2)}.log`
  );

  let status = 0;
  let stdout = '';
  let stderr = '';
  try {
    stdout = execFileSync(
      process.execPath,
      ['--import', pathToFileURL(FETCH_STUB).href, scriptPath, ...scriptArgs],
      {
        env: {
          ...process.env,
          BACKEND_URL: 'http://stub.local:3000',
          PUBLISHER1_PUBLIC: Keypair.random().publicKey(),
          PUBLISHER2_PUBLIC: Keypair.random().publicKey(),
          ADMIN_API_KEY: 'test-admin-key',
          FRIENDBOT_STUB: JSON.stringify(scenario),
          FRIENDBOT_STUB_LOG: log,
          ...extraEnv,
        },
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'pipe'],
      }
    );
  } catch (err) {
    status = err.status ?? 1;
    stdout = err.stdout ?? '';
    stderr = err.stderr ?? '';
  }

  let requested = [];
  try {
    requested = fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean);
  } catch {
    /* stub was not called */
  }
  fs.rmSync(log, { force: true });

  return { status, stdout, stderr, requested };
}

test('05-seed-catalog.js creates publishers, publishes 3 resources, and verifies catalog', () => {
  const { status, stdout, requested } = runWithStub(SEED_SCRIPT, [
    { status: 200, json: { resources: [] } },
    { status: 200, json: { apiKey: 'pub1_api_key_123456' } },
    { status: 200, json: { apiKey: 'pub2_api_key_654321' } },
    { status: 200, json: { id: 'res-1', accessUrl: 'http://stub.local:3000/resources/res-1' } },
    { status: 200, json: { id: 'res-2', accessUrl: 'http://stub.local:3000/resources/res-2' } },
    { status: 200, json: { id: 'res-3', accessUrl: 'http://stub.local:3000/resources/res-3' } },
    { status: 200, json: { resources: [{ id: 'res-1' }, { id: 'res-2' }, { id: 'res-3' }] } },
  ]);

  assert.equal(status, 0);
  assert.match(stdout, /Catalog seeded ✅/);
  assert.match(stdout, /res-1/);
  assert.equal(requested.length, 7);
});

const HEALTHY = { status: 'healthy' };
const REGISTRY = { resourceCount: 3, network: 'testnet' };

function smokeScenario(overrides = {}) {
  return [
    { status: 200, json: HEALTHY },
    { status: 200, json: HEALTHY },
    { status: 200, json: REGISTRY },
    { status: 200, json: { resources: [{ id: 'res-1' }, { id: 'res-2' }] } },
    { status: 402, json: { error: 'Payment Required' } },
    { status: 401, json: {} },
    { status: 403, json: {} },
    { status: 200, json: { resources: 2, publishers: 2 } },
    { status: 200, json: { openapi: '3.0.0', info: { title: 'API', version: '1.0.0' } } },
    ...(overrides.tail ?? []),
  ];
}

test('06-smoke-test.js exits 0 when all 6 checks pass', () => {
  const { status, stdout, requested } = runWithStub(SMOKE_SCRIPT, smokeScenario());

  assert.equal(status, 0);
  assert.match(stdout, /6 passed  \/  0 failed/);
  assert.equal(requested.length, 9);
});

test('06-smoke-test.js exits 1 when docs endpoint returns HTML (SPA fallback)', () => {
  const { status, stdout, stderr } = runWithStub(SMOKE_SCRIPT, [
    { status: 200, json: { status: 'healthy' } },
    { status: 200, json: { status: 'healthy' } },
    { status: 200, json: { resourceCount: 3 } },
    { status: 200, json: { resources: [{ id: 'res-1' }, { id: 'res-2' }] } },
    { status: 402, json: { error: 'Payment Required' } },
    { status: 401, json: {} },
    { status: 403, json: {} },
    { status: 200, json: { resources: 2, publishers: 2 } },
    { status: 200, text: '<html>Swagger</html>' },
  ]);

  assert.equal(status, 1);
  assert.match(stderr, /docs/i);
  assert.match(stdout, /5 passed  \/  1 failed/);
});

test('06-smoke-test.js exits nonzero within a bounded time when the server never responds', async () => {
  // A server that accepts TCP connections but never writes a response.
  const sockets = new Set();
  const server = http.createServer(() => {
    /* intentionally never respond */
  });
  server.on('connection', (socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  const { port } = server.address();

  const startedAt = Date.now();
  let status = 0;
  let stdout = '';
  let stderr = '';

  try {
    await new Promise((resolve) => {
      const child = spawn(process.execPath, [SMOKE_SCRIPT], {
        env: {
          ...process.env,
          BACKEND_URL: `http://127.0.0.1:${port}`,
          PUBLISHER1_PUBLIC: Keypair.random().publicKey(),
          PUBLISHER2_PUBLIC: Keypair.random().publicKey(),
          ADMIN_API_KEY: 'test-admin-key',
        },
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      child.stdout.on('data', (chunk) => {
        stdout += chunk;
      });
      child.stderr.on('data', (chunk) => {
        stderr += chunk;
      });
      child.on('close', (code) => {
        status = code ?? 1;
        resolve();
      });
    });
  } finally {
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => server.close(resolve));
  }

  const elapsedMs = Date.now() - startedAt;

  assert.notEqual(status, 0, 'smoke test should fail when the server never responds');
  // Bounded: every request must be aborted well before this generous ceiling.
  assert.ok(
    elapsedMs < 120000,
    `smoke test should finish within a bounded time, took ${elapsedMs}ms`
  );
  assert.match(stdout + stderr, /timed out|abort/i);
});

test('06-smoke-test.js exits 1 when paywall does not return 402', () => {
  const { status, stdout, stderr } = runWithStub(SMOKE_SCRIPT, [
    { status: 200, json: HEALTHY },
    { status: 200, json: HEALTHY },
    { status: 200, json: { resourceCount: 3 } },
    { status: 200, json: { resources: [{ id: 'res-1' }] } },
    { status: 200, json: { leaked: true } },
    { status: 401, json: {} },
    { status: 403, json: {} },
    { status: 200, json: { resources: 1, publishers: 1 } },
    { status: 200, json: { openapi: '3.0.0', info: { title: 'API', version: '1.0.0' } } },
    { status: 200, json: { resources: 1, publishers: 1, network: 'testnet' } },
    { status: 200, text: '<html>Swagger</html>' },
  ]);

  assert.equal(status, 1);
  assert.match(stderr, /Expected 402 for resource res-1, got 200/);
  assert.match(stdout, /5 passed  \/  1 failed/);
});

test('06-smoke-test.js fails when health returns HTTP 200 with degraded status', () => {
  const scenario = smokeScenario();
  scenario[1] = { status: 200, json: { status: 'degraded' } };
  const { status, stdout, stderr } = runWithStub(SMOKE_SCRIPT, scenario);

  assert.equal(status, 1);
  assert.match(stderr, /health/i);
  assert.match(stderr, /degraded/);
  assert.match(stdout, /5 passed  \/  1 failed/);
});

test('06-smoke-test.js fails when health returns HTTP 200 with malformed payload', () => {
  const scenario = smokeScenario();
  scenario[1] = { status: 200, json: { ok: true } };
  const { status, stdout, stderr } = runWithStub(SMOKE_SCRIPT, scenario);

  assert.equal(status, 1);
  assert.match(stderr, /health/i);
  assert.match(stdout, /5 passed  \/  1 failed/);
});

test('06-smoke-test.js fails when registry counts are malformed', () => {
  const scenario = smokeScenario();
  scenario[2] = { status: 200, json: { resourceCount: 'many', publishers: 2, network: 'testnet' } };
  const { status, stdout, stderr } = runWithStub(SMOKE_SCRIPT, scenario);

  assert.equal(status, 1);
  assert.match(stderr, /registry/i);
  assert.match(stdout, /5 passed  \/  1 failed/);
});

test('06-smoke-test.js fails when registry network is incompatible', () => {
  const scenario = smokeScenario();
  scenario[2] = { status: 200, json: { resourceCount: 2, publishers: 2, network: 'mainnet' } };
  const { status, stdout, stderr } = runWithStub(SMOKE_SCRIPT, scenario, {
    EXPECTED_NETWORK: 'testnet',
  });

  assert.equal(status, 1);
  assert.match(stderr, /network/i);
  assert.match(stderr, /mainnet/);
  assert.match(stdout, /5 passed  \/  1 failed/);
});

test('06-smoke-test.js --report writes sanitized JSON and keeps nonzero exit on failure', () => {
  const reportPath = path.join(
    os.tmpdir(),
    `smoke-report-${process.pid}-${Math.random().toString(36).slice(2)}.json`
  );
  const scenario = smokeScenario();
  scenario[4] = { status: 200, json: { leaked: true } };

  const { status } = runWithStub(SMOKE_SCRIPT, scenario, {
    SMOKE_REPORT_PATH: reportPath,
  });

  assert.equal(status, 1);
  const raw = fs.readFileSync(reportPath, 'utf8');
  fs.rmSync(reportPath, { force: true });

  assert.ok(!raw.includes('test-admin-key'), 'report must not contain admin credentials');
  const report = JSON.parse(raw);
  assert.ok(Array.isArray(report.checks));
  assert.ok(report.checks.length >= 6);
  for (const check of report.checks) {
    assert.equal(typeof check.name, 'string');
    assert.equal(typeof check.durationMs, 'number');
    assert.equal(typeof check.ok, 'boolean');
  }
  const failed = report.checks.filter((c) => !c.ok);
  assert.equal(failed.length, 1);
  assert.match(failed[0].error, /402/);
});

test('06-smoke-test.js --frontend-url passes when config.js matches expected network and API base', () => {
  const configJs = `window.APP_CONFIG = ${JSON.stringify({
    network: 'testnet',
    apiBase: 'http://stub.local:3000',
  })};`;
  const { status, stdout } = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario({ tail: [{ status: 200, text: configJs }] }),
    {
      FRONTEND_URL: 'http://frontend.local',
      EXPECTED_NETWORK: 'testnet',
    }
  );

  assert.equal(status, 0);
  assert.match(stdout, /7 passed  \/  0 failed/);
});

test('06-smoke-test.js --frontend-url fails when config.js targets the wrong environment', () => {
  const configJs = `window.APP_CONFIG = ${JSON.stringify({
    network: 'mainnet',
    apiBase: 'https://api.example.org',
  })};`;
  const { status, stdout, stderr } = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario({ tail: [{ status: 200, text: configJs }] }),
    {
      FRONTEND_URL: 'http://frontend.local',
      EXPECTED_NETWORK: 'testnet',
    }
  );

  assert.equal(status, 1);
  assert.match(stderr, /frontend/i);
  assert.match(stdout, /6 passed  \/  1 failed/);
});

test('06-smoke-test.js rejects invalid SMOKE_READY_TIMEOUT_MS before any network calls', () => {
  for (const value of ['NaN', 'Infinity', '-1', '0']) {
    const { status, stderr, requested } = runWithStub(
      SMOKE_SCRIPT,
      [],
      { SMOKE_READY_TIMEOUT_MS: value }
    );

    assert.equal(status, 1, `expected exit 1 for SMOKE_READY_TIMEOUT_MS=${value}`);
    assert.match(
      stderr,
      /SMOKE_READY_TIMEOUT_MS/,
      `expected configuration error mentioning SMOKE_READY_TIMEOUT_MS for ${value}`
    );
    assert.equal(
      requested.length,
      0,
      `expected no network calls for SMOKE_READY_TIMEOUT_MS=${value}`
    );
  }
});

test('06-smoke-test.js normalizes a root base URL without double slashes', () => {
  const { status, requested } = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario(),
    { BACKEND_URL: 'https://host/' }
  );

  assert.equal(status, 0);
  assert.ok(requested.length > 0);
  for (const url of requested) {
    assert.ok(
      !/https?:\/\/[^/]*\/\//.test(url),
      `expected no double slash in request URL: ${url}`
    );
  }
});

test('06-smoke-test.js preserves an /api base path prefix', () => {
  const { status, requested } = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario(),
    { BACKEND_URL: 'https://host/api/' }
  );

  assert.equal(status, 0);
  assert.ok(requested.length > 0);
  for (const url of requested) {
    assert.ok(
      !/https?:\/\/[^/]*\/\//.test(url),
      `expected no double slash in request URL: ${url}`
    );
    assert.ok(
      url.startsWith('https://host/api/'),
      `expected /api prefix preserved in request URL: ${url}`
    );
  }
});

test('06-smoke-test.js rejects missing and placeholder ADMIN_API_KEY before any network calls', () => {
  const cases = [
    { label: 'missing', env: { ADMIN_API_KEY: '' } },
    { label: 'placeholder', env: { ADMIN_API_KEY: 'change_me' } },
  ];

  for (const { label, env } of cases) {
    const { status, stderr, requested } = runWithStub(SMOKE_SCRIPT, [], env);

    assert.equal(status, 1, `expected exit 1 for ${label} ADMIN_API_KEY`);
    assert.match(
      stderr,
      /ADMIN_API_KEY/,
      `expected configuration error mentioning ADMIN_API_KEY for ${label} key`
    );
    assert.ok(
      !stderr.includes('change_me'),
      `expected redacted error for ${label} key, got: ${stderr}`
    );
    assert.equal(
      requested.length,
      0,
      `expected no network calls for ${label} ADMIN_API_KEY`
    );
  }
});

test('06-smoke-test.js fails cross-origin redirect without forwarding X-Admin-Key', () => {
  const scenario = smokeScenario();
  scenario[7] = { status: 302, headers: { location: 'https://evil.example.com/admin/stats' } };
  const { status, stderr, requested } = runWithStub(SMOKE_SCRIPT, scenario);

  assert.equal(status, 1);
  assert.match(stderr, /redirect/i);
  for (const url of requested) {
    assert.ok(
      !url.startsWith('https://evil.example.com'),
      `expected no request to redirected origin, got: ${url}`
    );
  }
});

// ---------------------------------------------------------------------------
// Registry resource selector helper (scripts/lib/registry-resource-selector.cjs)
// ---------------------------------------------------------------------------

const SELECTOR_PATH = path.join(ROOT, 'scripts', 'lib', 'registry-resource-selector.cjs');

function loadSelector() {
  assert.ok(
    fs.existsSync(SELECTOR_PATH),
    `expected registry resource selector helper at ${SELECTOR_PATH}`
  );
  return require(SELECTOR_PATH);
}

function makeResource(id, overrides = {}) {
  return {
    id,
    name: `Resource ${id}`,
    price: '1000000',
    creator: Keypair.random().publicKey(),
    ...overrides,
  };
}

function makeListResponse(resources) {
  return { ok: true, status: 200, json: async () => ({ resources }) };
}

test('registry selector finds a valid resource on page two', async () => {
  const { selectRegistryResource } = loadSelector();
  const pageOne = [
    makeResource('res-1', { price: '0' }),
    makeResource('res-2', { creator: '' }),
    makeResource('res-3', { price: null }),
  ];
  const pageTwo = [makeResource('res-4')];

  const calls = [];
  const listResources = async ({ start, limit }) => {
    calls.push({ start, limit });
    return makeListResponse(start === 0 ? pageOne : pageTwo);
  };

  const outcome = await selectRegistryResource({ listResources, pageSize: 3, maxRequests: 5 });

  assert.equal(outcome.status, 'found');
  assert.equal(outcome.resource.id, 'res-4');
  assert.equal(outcome.requests, 2);
  assert.deepEqual(calls, [
    { start: 0, limit: 3 },
    { start: 3, limit: 3 },
  ]);
});

test('registry selector reports an exhausted search for an empty registry', async () => {
  const { selectRegistryResource } = loadSelector();

  const calls = [];
  const listResources = async ({ start, limit }) => {
    calls.push({ start, limit });
    return makeListResponse([]);
  };

  const outcome = await selectRegistryResource({ listResources, pageSize: 10, maxRequests: 5 });

  assert.equal(outcome.status, 'exhausted');
  assert.equal(outcome.resource, undefined);
  assert.equal(outcome.requests, 1);
  assert.equal(calls.length, 1);
});

test('registry selector stops on repeated pages', async () => {
  const { selectRegistryResource } = loadSelector();
  const page = [makeResource('res-1', { price: '0' })];

  const calls = [];
  const listResources = async ({ start, limit }) => {
    calls.push({ start, limit });
    return makeListResponse(page);
  };

  const outcome = await selectRegistryResource({ listResources, pageSize: 1, maxRequests: 5 });

  assert.equal(outcome.status, 'repeated');
  assert.equal(outcome.resource, undefined);
  assert.equal(outcome.requests, 2);
  assert.equal(calls.length, 2);
});

test('registry selector distinguishes an RPC error from an exhausted search', async () => {
  const { selectRegistryResource } = loadSelector();

  const listResources = async () => ({
    ok: false,
    status: 500,
    json: async () => ({ error: 'rpc unavailable' }),
  });

  const outcome = await selectRegistryResource({ listResources, pageSize: 10, maxRequests: 5 });

  assert.equal(outcome.status, 'error');
  assert.equal(outcome.resource, undefined);
  assert.match(String(outcome.error), /500|rpc unavailable/i);
});

test('registry selector stops at the documented request limit', async () => {
  const { selectRegistryResource, DEFAULT_MAX_REQUESTS } = loadSelector();
  assert.equal(typeof DEFAULT_MAX_REQUESTS, 'number');
  assert.ok(DEFAULT_MAX_REQUESTS > 0);

  let pageIndex = 0;
  const calls = [];
  const listResources = async ({ start, limit }) => {
    calls.push({ start, limit });
    pageIndex += 1;
    // Every page is ineligible and unique, so only the request limit can stop the search.
    return makeListResponse([makeResource(`res-${pageIndex}`, { price: '0' })]);
  };

  const outcome = await selectRegistryResource({
    listResources,
    pageSize: 1,
    maxRequests: 3,
  });

  assert.equal(outcome.status, 'limit');
  assert.equal(outcome.resource, undefined);
  assert.equal(outcome.requests, 3);
  assert.equal(calls.length, 3);
test('06-smoke-test.js --frontend-url rejects a case-only network difference', () => {
  const configJs = `window.APP_CONFIG = ${JSON.stringify({
    network: 'TESTNET',
    apiBase: 'http://stub.local:3000',
  })};`;
  const { status, stdout, stderr } = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario({ tail: [{ status: 200, text: configJs }] }),
    {
      FRONTEND_URL: 'http://frontend.local',
      EXPECTED_NETWORK: 'testnet',
    }
  );

  assert.equal(status, 1);
  assert.match(stderr, /frontend/i);
  assert.match(stderr, /network/i);
  assert.match(stdout, /6 passed  \/  1 failed/);
});

test('06-smoke-test.js --frontend-url rejects a prefixed near-match network', () => {
  const configJs = `window.APP_CONFIG = ${JSON.stringify({
    network: 'not-testnet',
    apiBase: 'http://stub.local:3000',
  })};`;
  const { status, stdout, stderr } = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario({ tail: [{ status: 200, text: configJs }] }),
    {
      FRONTEND_URL: 'http://frontend.local',
      EXPECTED_NETWORK: 'testnet',
    }
  );

  assert.equal(status, 1);
  assert.match(stderr, /frontend/i);
  assert.match(stderr, /network/i);
  assert.match(stdout, /6 passed  \/  1 failed/);
});

test('06-smoke-test.js --frontend-url rejects a genuinely different network', () => {
  const configJs = `window.APP_CONFIG = ${JSON.stringify({
    network: 'public',
    apiBase: 'http://stub.local:3000',
  })};`;
  const { status, stdout, stderr } = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario({ tail: [{ status: 200, text: configJs }] }),
    {
      FRONTEND_URL: 'http://frontend.local',
      EXPECTED_NETWORK: 'testnet',
    }
  );

  assert.equal(status, 1);
  assert.match(stderr, /frontend/i);
  assert.match(stderr, /network/i);
  assert.match(stdout, /6 passed  \/  1 failed/);
});

test('05-seed-catalog.js fails when the final catalog is missing an expected resource', () => {
  const { status, stdout, stderr } = runWithStub(SEED_SCRIPT, [
    { status: 200, json: { resources: [] } },
    { status: 200, json: { apiKey: 'pub1_api_key_123456' } },
    { status: 200, json: { apiKey: 'pub2_api_key_654321' } },
    { status: 200, json: { id: 'res-1', accessUrl: 'http://stub.local:3000/resources/res-1' } },
    { status: 200, json: { id: 'res-2', accessUrl: 'http://stub.local:3000/resources/res-2' } },
    { status: 200, json: { id: 'res-3', accessUrl: 'http://stub.local:3000/resources/res-3' } },
    // Full-sized catalog (3 entries) but one expected resource is missing.
    {
      status: 200,
      json: {
        resources: [
          { id: 'res-1', title: 'Resource One' },
          { id: 'res-2', title: 'Resource Two' },
          { id: 'res-other', title: 'Unrelated Resource' },
        ],
      },
    },
  ]);

  assert.notEqual(status, 0);
  assert.match(stdout + stderr, /missing/i);
  assert.match(stdout + stderr, /res-3/);
});

test('05-seed-catalog.js aborts before writes when the catalog response is HTML', () => {
  const { status, stderr, requested } = runWithStub(SEED_SCRIPT, [
    { status: 200, text: '<html><body>SPA fallback</body></html>' },
  ]);

  assert.notEqual(status, 0);
  assert.match(stderr, /catalog/i);
  assert.equal(requested.length, 1, 'expected only the initial GET, no writes');
  assert.ok(
    requested.every((line) => !/POST/i.test(line)),
    `expected no POST calls, got: ${requested.join(', ')}`
  );
});

test('05-seed-catalog.js aborts before writes when the catalog response has an unexpected JSON shape', () => {
  const { status, stderr, requested } = runWithStub(SEED_SCRIPT, [
    { status: 200, json: { items: [], total: 0 } },
  ]);

  assert.notEqual(status, 0);
  assert.match(stderr, /catalog/i);
  assert.equal(requested.length, 1, 'expected only the initial GET, no writes');
  assert.ok(
    requested.every((line) => !/POST/i.test(line)),
    `expected no POST calls, got: ${requested.join(', ')}`
  );
});

test('05-seed-catalog.js performs zero writes when the catalog is fully seeded', () => {
  const { status, stdout, requested } = runWithStub(SEED_SCRIPT, [
    {
      status: 200,
      json: {
        resources: [
          { id: 'res-1', title: 'Resource One' },
          { id: 'res-2', title: 'Resource Two' },
          { id: 'res-3', title: 'Resource Three' },
        ],
      },
    },
  ]);

  assert.equal(status, 0);
  assert.match(stdout, /Catalog seeded ✅/);
  assert.equal(requested.length, 1, 'expected only the initial GET, no writes');
  assert.ok(
    requested.every((line) => !/POST/i.test(line)),
    `expected no POST calls, got: ${requested.join(', ')}`
  );
});

test('05-seed-catalog.js creates only the second publisher when the first is fully seeded', () => {
  const { status, stdout, requested } = runWithStub(SEED_SCRIPT, [
    {
      status: 200,
      json: {
        resources: [
          { id: 'res-1', title: 'Resource One' },
          { id: 'res-2', title: 'Resource Two' },
        ],
      },
    },
    { status: 200, json: { apiKey: 'pub2_api_key_654321' } },
    { status: 200, json: { id: 'res-3', accessUrl: 'http://stub.local:3000/resources/res-3' } },
    {
      status: 200,
      json: {
        resources: [
          { id: 'res-1', title: 'Resource One' },
          { id: 'res-2', title: 'Resource Two' },
          { id: 'res-3', title: 'Resource Three' },
        ],
      },
    },
  ]);

  assert.equal(status, 0);
  assert.match(stdout, /Catalog seeded ✅/);
  const posts = requested.filter((line) => /POST/i.test(line));
  assert.equal(posts.length, 2, `expected exactly 2 POST calls, got: ${posts.join(', ')}`);
  assert.ok(
    posts.some((line) => /publishers/i.test(line)),
    `expected a publisher POST, got: ${posts.join(', ')}`
  );
  assert.ok(
    posts.some((line) => /resources/i.test(line)),
    `expected a resource POST, got: ${posts.join(', ')}`
  );
test('06-smoke-test.js rejects missing flag values before any network calls', () => {
  for (const args of [['--report'], ['--frontend-url']]) {
    const { status, stderr, requested } = runWithStub(SMOKE_SCRIPT, [], {}, args);

    assert.equal(status, 1, `expected exit 1 for ${args.join(' ')}`);
    assert.match(
      stderr,
      new RegExp(args[0].replace(/^--/, '')),
      `expected error mentioning ${args[0]}`
    );
    assert.equal(requested.length, 0, `expected no network calls for ${args.join(' ')}`);
  }
});

test('06-smoke-test.js rejects a flag followed by another flag before any network calls', () => {
  const cases = [
    ['--report', '--frontend-url', 'http://frontend.local'],
    ['--frontend-url', '--report', '/tmp/ignored-report.json'],
  ];

  for (const args of cases) {
    const { status, stderr, requested } = runWithStub(SMOKE_SCRIPT, [], {}, args);

    assert.equal(status, 1, `expected exit 1 for ${args.join(' ')}`);
    assert.match(stderr, /--report|--frontend-url/);
    assert.equal(requested.length, 0, `expected no network calls for ${args.join(' ')}`);
  }
});

test('06-smoke-test.js rejects unsupported flags before any network calls', () => {
  const { status, stderr, requested } = runWithStub(
    SMOKE_SCRIPT,
    [],
    {},
    ['--bogus-flag', 'value']
  );

  assert.equal(status, 1);
  assert.match(stderr, /bogus-flag/);
  assert.equal(requested.length, 0);
});

test('06-smoke-test.js rejects surplus positional URLs before any network calls', () => {
  const { status, stderr, requested } = runWithStub(
    SMOKE_SCRIPT,
    [],
    {},
    ['http://frontend.local', 'http://extra.local']
  );

  assert.equal(status, 1);
  assert.match(stderr, /unexpected|positional|argument/i);
  assert.equal(requested.length, 0);
});

test('06-smoke-test.js accepts both --flag value and --flag=value assignment forms', () => {
  const configJs = `window.APP_CONFIG = ${JSON.stringify({
    network: 'testnet',
    apiBase: 'http://stub.local:3000',
  })};`;

  const spaceReport = path.join(
    os.tmpdir(),
    `smoke-report-space-${process.pid}-${Math.random().toString(36).slice(2)}.json`
  );
  const equalsReport = path.join(
    os.tmpdir(),
    `smoke-report-equals-${process.pid}-${Math.random().toString(36).slice(2)}.json`
  );

  const space = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario({ tail: [{ status: 200, text: configJs }] }),
    { EXPECTED_NETWORK: 'testnet' },
    ['--report', spaceReport, '--frontend-url', 'http://frontend.local']
  );
  const equals = runWithStub(
    SMOKE_SCRIPT,
    smokeScenario({ tail: [{ status: 200, text: configJs }] }),
    { EXPECTED_NETWORK: 'testnet' },
    [`--report=${equalsReport}`, '--frontend-url=http://frontend.local']
  );

  try {
    assert.equal(space.status, 0, space.stderr);
    assert.equal(equals.status, 0, equals.stderr);
    assert.match(space.stdout, /7 passed  \/  0 failed/);
    assert.match(equals.stdout, /7 passed  \/  0 failed/);
    assert.ok(fs.existsSync(spaceReport), 'expected report for --flag value form');
    assert.ok(fs.existsSync(equalsReport), 'expected report for --flag=value form');
  } finally {
    fs.rmSync(spaceReport, { force: true });
    fs.rmSync(equalsReport, { force: true });
  }
});

test('06-smoke-test.js writes a failed readiness check to --report when backend is unavailable', () => {
  const reportPath = path.join(
    os.tmpdir(),
    `smoke-report-unavailable-${process.pid}-${Math.random().toString(36).slice(2)}.json`
  );

  // Point at a closed port so the readiness request fails immediately.
  const { status, stderr } = runWithStub(
    SMOKE_SCRIPT,
    [],
    { BACKEND_URL: 'http://127.0.0.1:1' },
    ['--report', reportPath]
  );

  let raw = '';
  try {
    raw = fs.readFileSync(reportPath, 'utf8');
  } finally {
    fs.rmSync(reportPath, { force: true });
  }

  assert.notEqual(status, 0, 'expected nonzero exit when backend is unavailable');
  assert.ok(!raw.includes('test-admin-key'), 'report must not contain admin credentials');

  const report = JSON.parse(raw);
  assert.ok(Array.isArray(report.checks));
  const failed = report.checks.filter((c) => !c.ok);
  assert.ok(failed.length >= 1, 'expected at least one failed check');
  assert.match(failed[0].name, /readiness|ready|health/i);
  assert.equal(typeof failed[0].error, 'string');
  assert.ok(failed[0].error.length > 0, 'expected a sanitized error message');

  const passedCount = report.checks.filter((c) => c.ok).length;
  assert.equal(passedCount, 0, 'expected no passing checks when backend is unavailable');
  assert.equal(failed.length, report.checks.length);
  assert.match(stderr, /readiness|ready|health/i);
});
