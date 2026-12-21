const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const repo = path.resolve(__dirname, '..');
const checker = path.join(repo, 'scripts/check-deploy-timeouts.mjs');
const workflow = fs.readFileSync(
    path.join(repo, '.github/workflows/deploy-k8s.yml'),
    'utf8',
);

test('every deploy step and the job itself are bounded', () => {
    const result = spawnSync('node', [checker, '.github/workflows/deploy-k8s.yml'], {
        cwd: repo,
        encoding: 'utf8',
    });
    assert.equal(result.status, 0, `${result.stdout}${result.stderr}`);
    assert.match(result.stdout, /bounded timeouts/);
});

test('a workflow with an unbounded step is rejected', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'deploy-timeout-'));
    const file = path.join(dir, 'deploy-k8s.yml');
    // Remove one step timeout to simulate a stalled step that could run forever.
    fs.writeFileSync(file, workflow.replace(/^        timeout-minutes: 10$/gm, ''));
    const result = spawnSync('node', [checker, file], { cwd: repo, encoding: 'utf8' });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /step missing timeout-minutes/);
});

test('a workflow without a job ceiling is rejected', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'deploy-timeout-'));
    const file = path.join(dir, 'deploy-k8s.yml');
    fs.writeFileSync(file, workflow.replace('    timeout-minutes: 30\n', ''));
    const result = spawnSync('node', [checker, file], { cwd: repo, encoding: 'utf8' });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /deploy job has no timeout-minutes/);
});

// --- #356: migration must gate the application rollout ---------------------

const migrationScript = path.join(repo, 'scripts/run-migration-job.mjs');
const imageIdScript = path.join(repo, 'scripts/validate-image-id.mjs');

function runScript(script, args, env = {}) {
    return spawnSync('node', [script, ...args], {
        cwd: repo,
        encoding: 'utf8',
        env: { ...process.env, ...env },
    });
}

// A mock kubectl that answers `get job` from a JSON file describing the
// sequence of job states to report. Each call pops the next state; the last
// state repeats forever so a stuck job never resolves.
function makeMockKubectl(dir, states) {
    const stateFile = path.join(dir, 'job-states.json');
    const counterFile = path.join(dir, 'job-calls.txt');
    fs.writeFileSync(stateFile, JSON.stringify(states));
    fs.writeFileSync(counterFile, '0');
    const bin = path.join(dir, 'kubectl');
    fs.writeFileSync(
        bin,
        `#!/usr/bin/env node
const fs = require('node:fs');
const stateFile = ${JSON.stringify(stateFile)};
const counterFile = ${JSON.stringify(counterFile)};
const states = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
const calls = Number(fs.readFileSync(counterFile, 'utf8'));
fs.writeFileSync(counterFile, String(calls + 1));
const state = states[Math.min(calls, states.length - 1)];
process.stdout.write(JSON.stringify(state) + '\\n');
process.exit(state.exitCode || 0);
`,
        { mode: 0o755 },
    );
    return bin;
}

function migrationEnv(dir, kubectl, extra = {}) {
    return {
        KUBECTL_BIN: kubectl,
        MIGRATION_JOB_NAME: 'backend-migrate-test',
        MIGRATION_NAMESPACE: 'default',
        MIGRATION_TIMEOUT_SECONDS: '5',
        MIGRATION_POLL_SECONDS: '0.05',
        MIGRATION_STATE_DIR: dir,
        ...extra,
    };
}

test('migration job success allows the application rollout to proceed', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'migrate-ok-'));
    const kubectl = makeMockKubectl(dir, [
        { status: { succeeded: 1, conditions: [{ type: 'Complete', status: 'True' }] } },
    ]);
    const result = runScript(migrationScript, [], migrationEnv(dir, kubectl));
    assert.equal(result.status, 0, `${result.stdout}${result.stderr}`);
    assert.match(result.stdout, /migration .*succeeded/i);
});

test('migration job failure blocks the application rollout', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'migrate-fail-'));
    const kubectl = makeMockKubectl(dir, [
        { status: { failed: 1, conditions: [{ type: 'Failed', status: 'True' }] } },
    ]);
    const result = runScript(migrationScript, [], migrationEnv(dir, kubectl));
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /migration .*failed/i);
});

test('a stuck migration job is bounded by the deadline and fails', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'migrate-stuck-'));
    const kubectl = makeMockKubectl(dir, [{ status: { active: 1 } }]);
    const started = Date.now();
    const result = runScript(migrationScript, [], migrationEnv(dir, kubectl));
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /timed out/i);
    assert.ok(Date.now() - started < 10_000, 'deadline was not enforced');
});

test('the deploy workflow waits for the migration job before rolling out', () => {
    const migrateIdx = workflow.indexOf('run-migration-job.mjs');
    const rolloutIdx = workflow.indexOf('rollout status');
    assert.ok(migrateIdx !== -1, 'migration step missing from workflow');
    assert.ok(rolloutIdx !== -1, 'rollout status step missing from workflow');
    assert.ok(migrateIdx < rolloutIdx, 'migration must run before rollout');
});

// --- #357: repeated releases and already-running migrations ----------------

test('two releases inside the TTL use distinct migration job names', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'migrate-ttl-'));
    const kubectl = makeMockKubectl(dir, [
        { status: { succeeded: 1, conditions: [{ type: 'Complete', status: 'True' }] } },
    ]);
    const first = runScript(
        migrationScript,
        [],
        migrationEnv(dir, kubectl, { RELEASE_ID: 'release-one' }),
    );
    assert.equal(first.status, 0, `${first.stdout}${first.stderr}`);
    const second = runScript(
        migrationScript,
        [],
        migrationEnv(dir, kubectl, { RELEASE_ID: 'release-two' }),
    );
    assert.equal(second.status, 0, `${second.stdout}${second.stderr}`);
    const names = fs
        .readFileSync(path.join(dir, 'job-calls.txt'), 'utf8')
        .trim();
    assert.ok(Number(names) >= 2, 'second release did not poll its own job');
    const recorded = fs.readFileSync(path.join(dir, 'migration-jobs.log'), 'utf8');
    assert.match(recorded, /release-one/);
    assert.match(recorded, /release-two/);
});

test('an already-running migration is preserved and waited on', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'migrate-running-'));
    const kubectl = makeMockKubectl(dir, [
        { status: { active: 1 } },
        { status: { succeeded: 1, conditions: [{ type: 'Complete', status: 'True' }] } },
    ]);
    const result = runScript(
        migrationScript,
        [],
        migrationEnv(dir, kubectl, { RELEASE_ID: 'release-running' }),
    );
    assert.equal(result.status, 0, `${result.stdout}${result.stderr}`);
    assert.match(result.stdout, /already running/i);
});

// --- #358: environment-scoped concurrency --------------------------------

test('staging and production use distinct concurrency groups', () => {
    const groups = [...workflow.matchAll(/^\s*group:\s*(.+)$/gm)].map((m) => m[1].trim());
    assert.ok(groups.length >= 2, 'expected concurrency groups for both environments');
    const staging = groups.find((g) => /staging/i.test(g));
    const production = groups.find((g) => /prod/i.test(g));
    assert.ok(staging, 'missing staging concurrency group');
    assert.ok(production, 'missing production concurrency group');
    assert.notEqual(staging, production);
});

test('production concurrency never cancels an in-flight deployment', () => {
    const blocks = workflow.split(/^\s*concurrency:\s*$/m).slice(1);
    assert.ok(blocks.length >= 2, 'expected a concurrency block per environment');
    for (const block of blocks) {
        const head = block.split(/\n\s*\n/)[0];
        if (/prod/i.test(head)) {
            assert.match(head, /cancel-in-progress:\s*false/);
        }
    }
});

test('all production triggers share one concurrency group', () => {
    const prodGroups = new Set();
    const triggers = workflow.split(/^  [a-z-]+:\s*$/m);
    for (const trigger of triggers) {
        if (!/production/i.test(trigger)) continue;
        const match = trigger.match(/group:\s*(.+)/);
        if (match) prodGroups.add(match[1].trim());
    }
    assert.ok(prodGroups.size <= 1, `production triggers use ${prodGroups.size} groups`);
});

// --- #359: live image ID validation ---------------------------------------

const validDigest = 'sha256:' + 'a'.repeat(64);
const otherDigest = 'sha256:' + 'b'.repeat(64);

test('repeated identical image IDs collapse to one valid reference', () => {
    const result = runScript(imageIdScript, [], {
        IMAGE_IDS: [validDigest, validDigest, validDigest].join('\n'),
    });
    assert.equal(result.status, 0, `${result.stdout}${result.stderr}`);
    assert.equal(result.stdout.trim(), validDigest);
});

test('two distinct digests are rejected', () => {
    const result = runScript(imageIdScript, [], {
        IMAGE_IDS: [validDigest, otherDigest].join('\n'),
    });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /multiple|more than one/i);
});

test('missing image data is rejected', () => {
    const result = runScript(imageIdScript, [], { IMAGE_IDS: '' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /missing|empty/i);
});

test('a mixed valid and invalid list is rejected and reports the bad value', () => {
    const result = runScript(imageIdScript, [], {
        IMAGE_IDS: [validDigest, 'not-a-digest'].join('\n'),
    });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /not-a-digest/);
});
