const DEFAULT_PAGE_SIZE = 10;
const DEFAULT_MAX_REQUESTS = 20;

function isUsableId(value) {
  if (value === null || value === undefined) {
    return false;
  }
  if (typeof value === 'string') {
    return value.trim().length > 0;
  }
  if (typeof value === 'number') {
    return Number.isFinite(value);
  }
  if (typeof value === 'bigint') {
    return true;
  }
  return false;
}

function isUsableCreator(value) {
  if (value === null || value === undefined) {
    return false;
  }
  if (typeof value === 'string') {
    return value.trim().length > 0;
  }
  return typeof value === 'object' || typeof value === 'number' || typeof value === 'bigint';
}

function parsePrice(value) {
  if (value === null || value === undefined) {
    return null;
  }
  if (typeof value === 'bigint') {
    return value;
  }
  if (typeof value === 'number') {
    return Number.isFinite(value) ? BigInt(Math.trunc(value)) : null;
  }
  if (typeof value === 'string') {
    const trimmed = value.trim();
    if (trimmed.length === 0) {
      return null;
    }
    try {
      return BigInt(trimmed);
    } catch {
      return null;
    }
  }
  if (typeof value === 'object') {
    for (const key of ['price', 'amount', 'value']) {
      if (key in value) {
        const parsed = parsePrice(value[key]);
        if (parsed !== null) {
          return parsed;
        }
      }
    }
  }
  return null;
}

function getResourcePrice(resource) {
  if (!resource || typeof resource !== 'object') {
    return null;
  }
  for (const key of ['price', 'amount', 'cost']) {
    if (key in resource) {
      const parsed = parsePrice(resource[key]);
      if (parsed !== null) {
        return parsed;
      }
    }
  }
  return null;
}

function getResourceId(resource) {
  if (!resource || typeof resource !== 'object') {
    return null;
  }
  for (const key of ['id', 'resourceId', 'resource_id']) {
    if (key in resource && isUsableId(resource[key])) {
      return resource[key];
    }
  }
  return null;
}

function getResourceCreator(resource) {
  if (!resource || typeof resource !== 'object') {
    return null;
  }
  for (const key of ['creator', 'owner', 'provider', 'seller']) {
    if (key in resource && isUsableCreator(resource[key])) {
      return resource[key];
    }
  }
  return null;
}

function isEligibleResource(resource) {
  if (!resource || typeof resource !== 'object') {
    return false;
  }
  const price = getResourcePrice(resource);
  if (price === null || price <= 0n) {
    return false;
  }
  if (!isUsableId(getResourceId(resource))) {
    return false;
  }
  if (!isUsableCreator(getResourceCreator(resource))) {
    return false;
  }
  return true;
}

function extractRecords(response) {
  if (Array.isArray(response)) {
    return response;
  }
  if (!response || typeof response !== 'object') {
    return [];
  }
  for (const key of ['resources', 'items', 'records', 'results', 'data']) {
    if (Array.isArray(response[key])) {
      return response[key];
    }
  }
  return [];
}

function pageFingerprint(records) {
  try {
    return JSON.stringify(records, (_key, value) =>
      typeof value === 'bigint' ? value.toString() : value
    );
  } catch {
    return null;
  }
}

/**
 * Read-only paginated search for a positively priced registry resource with a
 * usable ID and creator.
 *
 * Calls `registry.list({ start, limit })` repeatedly, advancing `start` by the
 * number of records returned, until a valid resource is found, the registry is
 * exhausted (an empty page or a short page), a repeated page is detected, or
 * `maxRequests` calls have been made.
 *
 * @param {object} options
 * @param {{ list: (args: { start: number, limit: number }) => Promise<any> }} options.registry
 * @param {number} [options.pageSize=10]
 * @param {number} [options.maxRequests=20] Documented upper bound on RPC calls.
 * @param {number} [options.start=0]
 * @returns {Promise<
 *   | { status: 'found', resource: any, page: number, requests: number }
 *   | { status: 'exhausted', requests: number, reason: string }
 *   | { status: 'repeated', requests: number, page: number }
 *   | { status: 'error', error: Error, requests: number, page: number }
 * >}
 */
async function selectRegistryResource(options = {}) {
  const {
    registry,
    pageSize = DEFAULT_PAGE_SIZE,
    maxRequests = DEFAULT_MAX_REQUESTS,
    start: initialStart = 0,
  } = options;

  if (!registry || typeof registry.list !== 'function') {
    return {
      status: 'error',
      error: new Error('registry.list is not available'),
      requests: 0,
      page: 0,
    };
  }

  const limit = Number.isFinite(pageSize) && pageSize > 0 ? Math.trunc(pageSize) : DEFAULT_PAGE_SIZE;
  const requestCap =
    Number.isFinite(maxRequests) && maxRequests > 0 ? Math.trunc(maxRequests) : DEFAULT_MAX_REQUESTS;

  const seenPages = new Set();
  let start = Number.isFinite(initialStart) && initialStart >= 0 ? Math.trunc(initialStart) : 0;
  let requests = 0;
  let page = 0;

  while (requests < requestCap) {
    page += 1;
    requests += 1;

    let response;
    try {
      response = await registry.list({ start, limit });
    } catch (error) {
      return {
        status: 'error',
        error: error instanceof Error ? error : new Error(String(error)),
        requests,
        page,
      };
    }

    const records = extractRecords(response);

    if (records.length === 0) {
      return {
        status: 'exhausted',
        requests,
        reason: 'empty page',
      };
    }

    const fingerprint = pageFingerprint(records);
    if (fingerprint !== null) {
      if (seenPages.has(fingerprint)) {
        return {
          status: 'repeated',
          requests,
          page,
        };
      }
      seenPages.add(fingerprint);
    }

    for (const resource of records) {
      if (isEligibleResource(resource)) {
        return {
          status: 'found',
          resource,
          page,
          requests,
        };
      }
    }

    if (records.length < limit) {
      return {
        status: 'exhausted',
        requests,
        reason: 'short page',
      };
    }

    start += records.length;
  }

  return {
    status: 'exhausted',
    requests,
    reason: `request limit reached (${requestCap})`,
  };
}

module.exports = {
  DEFAULT_PAGE_SIZE,
  DEFAULT_MAX_REQUESTS,
  selectRegistryResource,
  isEligibleResource,
  getResourcePrice,
  getResourceId,
  getResourceCreator,
  extractRecords,
};