# Backend Dockerfile
# Multi-stage build for the SynapsVault Node.js/TypeScript backend
# (https://github.com/SynapsVault/backend). The build context is a checkout of
# that repository; this file lives in the deploy repo.
#
# Targets:
#   runtime (default)  API server: node dist/index.js on $PORT (3000)
#   migrate            One-shot Drizzle migrations (used as a k8s initContainer)

ARG NODE_VERSION=24
# Override when upstream peer dependency conflicts are resolved.
ARG NPM_FLAGS=--legacy-peer-deps

# OCI image metadata (set at build time via --build-arg)
ARG OCI_IMAGE_SOURCE=https://github.com/SynapsVault/backend
ARG OCI_IMAGE_REVISION=unknown
ARG OCI_IMAGE_CREATED=unknown
ARG OCI_IMAGE_VERSION=unknown

# ---------- Stage 1: All dependencies (build + migrate tooling) ----------
FROM node:${NODE_VERSION}-alpine AS deps
ARG NPM_FLAGS
WORKDIR /app

COPY package.json package-lock.json ./
COPY packages/registry-client/package.json ./packages/registry-client/
# Install the local registry package from its manifest before copying sources.
# Require the committed lockfile to keep the image reproducible.
RUN npm ci --ignore-scripts ${NPM_FLAGS}

# ---------- Stage 2: Production-only dependencies ----------
FROM node:${NODE_VERSION}-alpine AS prod-deps
ARG NPM_FLAGS
WORKDIR /app

COPY package.json package-lock.json ./
COPY packages/registry-client/package.json ./packages/registry-client/
RUN npm ci --omit=dev --ignore-scripts ${NPM_FLAGS}

# ---------- Stage 3: Build ----------
FROM node:${NODE_VERSION}-alpine AS build
WORKDIR /app

COPY --from=deps /app/node_modules ./node_modules
COPY . .

# Remove any stale dist output copied from the build context so the entrypoint
# check below can only pass when this build actually emits dist/index.js.
RUN rm -rf dist

# npm links the local registry package, so build its entrypoint before the API.
RUN npm run build && test -f dist/index.js

# ---------- Target: migrate ----------
# Run the SQL journal with the locked Drizzle runtime and postgres-js.
# Generating migrations needs the compiler. Applying them only needs the driver.
FROM node:${NODE_VERSION}-alpine AS migrate

# OCI image labels
ARG OCI_IMAGE_SOURCE
ARG OCI_IMAGE_REVISION
ARG OCI_IMAGE_CREATED
ARG OCI_IMAGE_VERSION
LABEL org.opencontainers.image.source="${OCI_IMAGE_SOURCE}" \
      org.opencontainers.image.revision="${OCI_IMAGE_REVISION}" \
      org.opencontainers.image.created="${OCI_IMAGE_CREATED}" \
      org.opencontainers.image.version="${OCI_IMAGE_VERSION}" \
      org.opencontainers.image.title="SynapsVault Backend Migrations" \
      org.opencontainers.image.description="One-shot Drizzle migration runner for SynapsVault"

WORKDIR /app
ENV NODE_ENV=production
COPY --from=prod-deps /app/node_modules/postgres ./node_modules/postgres
COPY --from=prod-deps /app/node_modules/drizzle-orm ./node_modules/drizzle-orm
COPY drizzle ./drizzle
RUN printf '%s\n' \
    'import postgres from "postgres";' \
    'import { drizzle } from "drizzle-orm/postgres-js";' \
    'import { migrate } from "drizzle-orm/postgres-js/migrator";' \
    'if (!process.env.DATABASE_URL) throw new Error("DATABASE_URL is required");' \
    'const client = postgres(process.env.DATABASE_URL, { max: 1 });' \
    'try {' \
    '  await migrate(drizzle(client), {' \
    '    migrationsFolder: "./drizzle",' \
    '    migrationsSchema: "public",' \
    '    migrationsTable: "__drizzle_migrations",' \
    '  });' \
    '} finally {' \
    '  await client.end();' \
    '}' > migrate.mjs
USER node
CMD ["node", "migrate.mjs"]

# ---------- Target: runtime (default) ----------
FROM node:${NODE_VERSION}-alpine AS runtime

# OCI image labels
ARG OCI_IMAGE_SOURCE
ARG OCI_IMAGE_REVISION
ARG OCI_IMAGE_CREATED
ARG OCI_IMAGE_VERSION
LABEL org.opencontainers.image.source="${OCI_IMAGE_SOURCE}" \
      org.opencontainers.image.revision="${OCI_IMAGE_REVISION}" \
      org.opencontainers.image.created="${OCI_IMAGE_CREATED}" \
      org.opencontainers.image.version="${OCI_IMAGE_VERSION}" \
      org.opencontainers.image.title="SynapsVault Backend" \
      org.opencontainers.image.description="Node.js/TypeScript API server for SynapsVault"

WORKDIR /app

# tini runs as PID 1 so it reaps zombies and forwards SIGTERM/SIGINT to Node,
# letting the server shut down gracefully during rollouts instead of being
# killed abruptly.
RUN apk add --no-cache tini=0.19.0-r3

ENV NODE_ENV=production \
    PORT=3000

# Copy production dependencies and compiled output
COPY --from=prod-deps --chown=node:node /app/node_modules ./node_modules
COPY --from=build --chown=node:node /app/dist ./dist
COPY --from=build --chown=node:node /app/packages/registry-client ./packages/registry-client
COPY --from=build --chown=node:node /app/package.json ./package.json

# Run as the unprivileged user that ships with the node image
USER node

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD wget -qO- "http://127.0.0.1:${PORT}/health" >/dev/null || exit 1

# tini as PID 1 forwards signals to node and reaps orphaned children.
ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "dist/index.js"]
