#!/usr/bin/env node
/**
 * Verify the deploy workflow has bounded job and step durations (#158).
 * Usage: node scripts/check-deploy-timeouts.mjs [path/to/deploy-k8s.yml]
 */
import { readFileSync } from 'node:fs';

const file = process.argv[2] ?? '.github/workflows/deploy-k8s.yml';
const lines = readFileSync(file, 'utf8').split(/\r?\n/);
const errors = [];

const jobStart = lines.findIndex((line) => /^  deploy:\s*$/.test(line));
if (jobStart === -1) {
    errors.push('missing deploy job');
} else {
    const jobEnd = lines.findIndex(
        (line, index) => index > jobStart && /^  [a-zA-Z]/.test(line),
    );
    const jobLines = lines.slice(jobStart, jobEnd === -1 ? undefined : jobEnd);
    const jobTimeout = jobLines.find((line) => /^    timeout-minutes:\s*\d+/.test(line));
    if (!jobTimeout) {
        errors.push('deploy job has no timeout-minutes');
    } else {
        const minutes = Number(jobTimeout.split(':')[1].trim());
        if (minutes < 1 || minutes > 60) errors.push(`job timeout ${minutes} is outside 1..60 minutes`);
    }

    let steps = 0;
    for (const line of jobLines) {
        if (/^      - (?:name|uses):/.test(line)) {
            steps += 1;
            const index = jobLines.indexOf(line);
            const stepLines = jobLines.slice(index, index + 6);
            if (!stepLines.some((candidate) => /^        timeout-minutes:\s*\d+/.test(candidate))) {
                errors.push(`step missing timeout-minutes: ${line.trim()}`);
            }
        }
    }
    if (steps === 0) errors.push('no deploy steps found');
}

// #358: environment-scoped concurrency that never cancels an in-flight deploy.
const concurrencyStart = lines.findIndex((line) => /^concurrency:\s*$/.test(line));
if (concurrencyStart === -1) {
    errors.push('missing top-level concurrency block');
} else {
    const concurrencyEnd = lines.findIndex(
        (line, index) => index > concurrencyStart && /^[a-zA-Z]/.test(line),
    );
    const concurrencyLines = lines.slice(
        concurrencyStart,
        concurrencyEnd === -1 ? undefined : concurrencyEnd,
    );
    const groupLine = concurrencyLines.find((line) => /^\s+group:/.test(line));
    if (!groupLine) {
        errors.push('concurrency block has no group');
    } else {
        const groupValue = groupLine.replace(/^\s+group:\s*/, '').trim();
        if (!/environment|inputs\.environment|github\.event\.inputs/.test(groupValue)) {
            errors.push(`concurrency group is not environment-scoped: ${groupValue}`);
        }
    }
    const cancelLine = concurrencyLines.find((line) => /^\s+cancel-in-progress:/.test(line));
    if (!cancelLine) {
        errors.push('concurrency block has no cancel-in-progress');
    } else if (!/^\s+cancel-in-progress:\s*false\s*$/.test(cancelLine)) {
        errors.push('concurrency cancel-in-progress must be false');
    }
}

// #356: the migration Job must be waited on with a bounded timeout before rollout.
const migrateStart = lines.findIndex((line) => /^  migrate:\s*$/.test(line));
if (migrateStart === -1) {
    errors.push('missing migrate job');
} else {
    const migrateEnd = lines.findIndex(
        (line, index) => index > migrateStart && /^  [a-zA-Z]/.test(line),
    );
    const migrateLines = lines.slice(migrateStart, migrateEnd === -1 ? undefined : migrateEnd);
    const migrateTimeout = migrateLines.find((line) => /^    timeout-minutes:\s*\d+/.test(line));
    if (!migrateTimeout) {
        errors.push('migrate job has no timeout-minutes');
    } else {
        const minutes = Number(migrateTimeout.split(':')[1].trim());
        if (minutes < 1 || minutes > 60) {
            errors.push(`migrate job timeout ${minutes} is outside 1..60 minutes`);
        }
    }
    const waitStep = migrateLines.findIndex((line) => /^      - (?:name|uses):/.test(line) && /wait/i.test(line));
    if (waitStep === -1) {
        errors.push('migrate job has no wait step');
    } else {
        const waitLines = migrateLines.slice(waitStep, waitStep + 6);
        if (!waitLines.some((candidate) => /^        timeout-minutes:\s*\d+/.test(candidate))) {
            errors.push('migrate wait step missing timeout-minutes');
        }
    }
}

if (errors.length > 0) {
    for (const error of errors) console.error(`::error::${error}`);
    process.exit(1);
}
console.log('Deploy job and all steps have bounded timeouts.');
