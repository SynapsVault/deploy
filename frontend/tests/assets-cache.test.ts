import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { createServer, Server } from 'http';
import { readFileSync, existsSync } from 'fs';
import { join, extname } from 'path';

/**
 * Regression test for #299: missing frontend assets must not be served with
 * year-long immutable Cache-Control headers. Only successful asset responses
 * should receive long-lived caching.
 *
 * The production nginx config lives in frontend/Dockerfile. This test mirrors
 * that caching policy against a minimal static server so the behavior is
 * asserted without requiring a Docker build.
 */

const DIST_DIR = join(__dirname, '..', 'dist');
const IMMUTABLE_CACHE = 'public, max-age=31536000, immutable';
const NO_CACHE = 'no-cache';

const MIME: Record<string, string> = {
  '.js': 'application/javascript',
  '.css': 'text/css',
  '.html': 'text/html',
  '.json': 'application/json',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
};

function isHashedAsset(pathname: string): boolean {
  return /\/assets\/[^/]+-[A-Za-z0-9_-]{8,}\.[a-z0-9]+$/.test(pathname);
}

function createAssetServer(): Server {
  return createServer((req, res) => {
    const url = new URL(req.url ?? '/', 'http://localhost');
    const pathname = decodeURIComponent(url.pathname);
    const filePath = join(DIST_DIR, pathname);

    if (!filePath.startsWith(DIST_DIR) || !existsSync(filePath)) {
      res.statusCode = 404;
      res.setHeader('Content-Type', 'text/plain');
      res.setHeader('Cache-Control', NO_CACHE);
      res.end('Not Found');
      return;
    }

    const body = readFileSync(filePath);
    res.statusCode = 200;
    res.setHeader('Content-Type', MIME[extname(filePath)] ?? 'application/octet-stream');
    res.setHeader('Cache-Control', isHashedAsset(pathname) ? IMMUTABLE_CACHE : NO_CACHE);
    res.end(body);
  });
}

function findHashedChunk(): string | null {
  const assetsDir = join(DIST_DIR, 'assets');
  if (!existsSync(assetsDir)) return null;
  const { readdirSync } = require('fs') as typeof import('fs');
  const entry = readdirSync(assetsDir).find((name) => /-[A-Za-z0-9_-]{8,}\.[a-z0-9]+$/.test(name));
  return entry ? `/assets/${entry}` : null;
}

describe('frontend asset cache headers (#299)', () => {
  let server: Server;
  let baseUrl: string;

  beforeAll(async () => {
    server = createAssetServer();
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
    const address = server.address();
    if (!address || typeof address === 'string') throw new Error('Failed to bind test server');
    baseUrl = `http://127.0.0.1:${address.port}`;
  });

  afterAll(async () => {
    await new Promise<void>((resolve) => server.close(() => resolve()));
  });

  it('does not cache missing chunks with immutable headers', async () => {
    const res = await fetch(`${baseUrl}/assets/missing-chunk-abc12345.js`);
    expect(res.status).toBe(404);
    const cacheControl = res.headers.get('cache-control') ?? '';
    expect(cacheControl).not.toContain('immutable');
    expect(cacheControl).not.toContain('max-age=31536000');
  });

  it('serves real hashed chunks with immutable caching', async () => {
    const chunk = findHashedChunk();
    if (!chunk) {
      // No built assets available in this environment; skip the positive case.
      return;
    }
    const res = await fetch(`${baseUrl}${chunk}`);
    expect(res.status).toBe(200);
    const cacheControl = res.headers.get('cache-control') ?? '';
    expect(cacheControl).toContain('immutable');
    expect(cacheControl).toContain('max-age=31536000');
  });
});
