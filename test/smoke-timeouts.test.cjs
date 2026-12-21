const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { performance } = require('node:perf_hooks');
const path = require('node:path');
const fs = require('node:fs');
const os = require('node:os');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const run = promisify(execFile);
const script = path.resolve(__dirname, '../scripts/06-smoke-test.js');

async function probe(t, respond, requestTimeout) {
  let requests = 0;
  const server = http.createServer((req, res) => {
    requests++;
    if (respond) res.writeHead(503).end();
  });
  t.after(() => {
    server.close();
    server.closeAllConnections();
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const start = performance.now();
  const error = await run(process.execPath, [script], {
    env: {
      BACKEND_URL: 'http://127.0.0.1:' + server.address().port,
      ADMIN_API_KEY: 'test-admin-key',
      SMOKE_READY_TIMEOUT_MS: '350',
      SMOKE_REQUEST_TIMEOUT_MS: requestTimeout,
    },
    timeout: 3500,
  }).catch((err) => err);
  const elapsed = performance.now() - start;
  assert.equal(error.code, 1, error.stderr);
  return { requests, elapsed, stderr: error.stderr };
}

test('invalid request timeouts fail before any readiness request', async (t) => {
  for (const value of ['0', '-1', '1.5', 'oops', 'Infinity', '2147483648']) {
    const result = await probe(t, true, value);
    assert.match(result.stderr, /Configuration error: SMOKE_REQUEST_TIMEOUT_MS/, value);
    assert.equal(result.requests, 0, value);
  }
});

for (const respond of [true, false]) {
  test(
    'readiness bounds ' + (respond ? 'retry sleep after 503' : 'a stalled request'),
    async (t) => {
      const result = await probe(t, respond, '10000');
      assert.match(result.stderr, /Backend not ready .* within 350ms/);
      assert.equal(result.requests, 1);
      assert.ok(result.elapsed < 1800, 'elapsed ' + result.elapsed + 'ms');
    }
  );
}

test('writes a sanitized report when backend readiness fails', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'smoke-report-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const reportPath = path.join(dir, 'report.json');
  const secret = 'test-admin-key';
  const error = await run(
    process.execPath,
    [script, '--report', reportPath],
    {
      env: {
        BACKEND_URL: 'http://127.0.0.1:1',
        ADMIN_API_KEY: secret,
        SMOKE_READY_TIMEOUT_MS: '350',
        SMOKE_REQUEST_TIMEOUT_MS: '1000',
      },
      timeout: 3500,
    }
  ).catch((err) => err);
  assert.equal(error.code, 1, error.stderr);
  assert.ok(fs.existsSync(reportPath), 'report file should be written');
  const raw = fs.readFileSync(reportPath, 'utf8');
  assert.ok(!raw.includes(secret), 'report must not leak the admin key');
  const report = JSON.parse(raw);
  const checks = Array.isArray(report.checks) ? report.checks : [];
  const failed = checks.filter((c) => c && c.status === 'failed');
  assert.ok(failed.length >= 1, 'expected a failed readiness check');
  assert.ok(
    failed.some((c) => /readiness|ready/i.test(String(c.name || c.id || ''))),
    'expected a readiness check to be recorded as failed'
  );
  assert.equal(report.summary.failed, failed.length);
  assert.equal(report.summary.passed, checks.length - failed.length);
  assert.equal(report.summary.total, checks.length);
  assert.equal(report.summary.status, 'failed');
});
