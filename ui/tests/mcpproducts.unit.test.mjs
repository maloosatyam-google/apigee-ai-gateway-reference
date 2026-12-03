import test from 'node:test';
import assert from 'node:assert/strict';
import { Readable } from 'node:stream';
import { DEFAULT_MCP_PRODUCTS } from '../server/defaultMcpProducts.js';
import {
  handleConsoleMcpProducts,
  handleConsoleMcpProductsReset,
} from '../server/consoleEnv.js';
import {
  CATALOG_MCP_TOOLS,
  catalogMcpToolsForPack,
  extractConfiguredMcpTools,
  extractMcpDiscoveryServers,
  addToolToMcpProductDraft,
  removeToolFromMcpProductDraft,
  updateMcpToolQuotaDraft,
  toggleMcpDiscoveryDraft,
  updateMcpDiscoveryQuotaDraft,
} from '../src/utils/mcpCatalog.js';

function makeReq(method, bodyObj) {
  const raw = bodyObj === undefined ? '' : JSON.stringify(bodyObj);
  const stream = Readable.from(raw ? [Buffer.from(raw)] : []);
  stream.method = method;
  return stream;
}

function makeRes() {
  const headers = {};
  let body = '';
  return {
    statusCode: 200,
    setHeader(k, v) { headers[k] = v; },
    end(chunk = '') { body += chunk; },
    json() { return JSON.parse(body || '{}'); },
    headers,
  };
}

test('CATALOG_MCP_TOOLS matches all 12 tools in Enterprise Tools MCP on mcp', () => {
  const enterpriseTools = extractConfiguredMcpTools(DEFAULT_MCP_PRODUCTS['Enterprise Tools MCP']);
  assert.equal(enterpriseTools.length, 12);
  assert.equal(CATALOG_MCP_TOOLS.length, 12);

  const enterprisePairs = enterpriseTools.map((t) => `${t.apiSource}:${t.tool}`).sort();
  const catalogPairs = CATALOG_MCP_TOOLS.map((t) => `${t.apiSource}:${t.id}`).sort();
  assert.deepEqual(catalogPairs, enterprisePairs);

  const analystsTools = extractConfiguredMcpTools(DEFAULT_MCP_PRODUCTS['Business Insights Tools MCP']);
  const supportTools = extractConfiguredMcpTools(DEFAULT_MCP_PRODUCTS['Customer Service Tools MCP']);
  assert.equal(analystsTools.filter((t) => t.apiSource === 'mcp').length, 5);
  assert.equal(supportTools.filter((t) => t.apiSource === 'mcp').length, 7);
});

test('addToolToMcpProductDraft auto-adds tools/list when granting the first tool on an MCP server', () => {
  const draft = { name: 'Empty Tools MCP', payloadOperationGroup: { operationConfigs: [] } };
  const beforeServers = extractMcpDiscoveryServers(draft);
  assert.equal(beforeServers.find((s) => s.apiSource === 'mcp')?.enabled, false);

  addToolToMcpProductDraft(draft, 'getCustomer', 'mcp', {
    limit: '10',
    interval: '1',
    timeUnit: 'minute',
  });

  const tools = extractConfiguredMcpTools(draft);
  assert.ok(tools.some((t) => t.tool === 'getCustomer' && t.apiSource === 'mcp' && t.limit === '10'));

  const afterServers = extractMcpDiscoveryServers(draft);
  const srv = afterServers.find((s) => s.apiSource === 'mcp');
  assert.equal(srv?.enabled, true);
  assert.equal(srv?.toolCount, 1);
  assert.equal(srv?.limit, '10');
});

test('updateMcpToolQuotaDraft, removeToolFromMcpProductDraft and discovery helpers keep operationConfigs valid', () => {
  const draft = {
    name: 'Shared Config Tools MCP',
    payloadOperationGroup: {
      operationConfigs: [
        {
          apiSource: 'mcp',
          operations: [{ operation: 'tools/call/getCustomer' }, { operation: 'tools/call/getOrderStatus' }],
          quota: { limit: '20', interval: '1', timeUnit: 'minute' },
        },
      ],
    },
  };

  // Updating one tool in a shared operationConfig splits it cleanly so the sibling keeps 20/min.
  updateMcpToolQuotaDraft(draft, 'getOrderStatus', 'mcp', 'limit', '50');
  const tools = extractConfiguredMcpTools(draft);
  assert.equal(tools.find((t) => t.tool === 'getCustomer')?.limit, '20');
  assert.equal(tools.find((t) => t.tool === 'getOrderStatus')?.limit, '50');

  removeToolFromMcpProductDraft(draft, 'getOrderStatus', 'mcp');
  assert.equal(extractConfiguredMcpTools(draft).length, 1);

  toggleMcpDiscoveryDraft(draft, 'mcp', true);
  updateMcpDiscoveryQuotaDraft(draft, 'mcp', 'limit', '25');
  const srv = extractMcpDiscoveryServers(draft).find((s) => s.apiSource === 'mcp');
  assert.equal(srv?.enabled, true);
  assert.equal(srv?.limit, '25');

  toggleMcpDiscoveryDraft(draft, 'mcp', false);
  assert.equal(extractMcpDiscoveryServers(draft).find((s) => s.apiSource === 'mcp')?.enabled, false);
  assert.ok(draft.payloadOperationGroup.operationConfigs.every((c) => c.operations.length > 0));
});

test('handleConsoleMcpProducts and handleConsoleMcpProductsReset refuse prod writes and preview missing dev clones', async () => {
  const origFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response('{}', { status: 404 });
  try {
    // 1. GET ?env=dev falls back to preview clones built from DEFAULT_MCP_PRODUCTS with missing: true
    const getRes = makeRes();
    await handleConsoleMcpProducts(makeReq('GET'), getRes, {
      parsedUrl: new URL('http://localhost/api/mcp-products?env=dev'),
      getToken: async () => 'fake-token',
      defaultMcpProducts: DEFAULT_MCP_PRODUCTS,
    });
    assert.equal(getRes.statusCode, 200);
    const getBody = getRes.json();
    assert.equal(getBody.env, 'dev');
    assert.equal(getBody.products.length, 3);
    assert.equal(getBody.products[0].name, 'Enterprise Tools MCP');
    assert.equal(getBody.products[0].apigeeName, 'Enterprise Tools MCP Dev');
    assert.equal(getBody.products[0].missing, true);

    // 2. PUT ?env=prod is refused with 403 prod_read_only
    const putProdRes = makeRes();
    await handleConsoleMcpProducts(
      makeReq('PUT', {
        name: 'Customer Service Tools MCP',
        product: DEFAULT_MCP_PRODUCTS['Customer Service Tools MCP'],
      }),
      putProdRes,
      {
        parsedUrl: new URL('http://localhost/api/mcp-products?env=prod'),
        getToken: async () => 'fake-token',
        defaultMcpProducts: DEFAULT_MCP_PRODUCTS,
      },
    );
    assert.equal(putProdRes.statusCode, 403);
    assert.equal(putProdRes.json().code, 'prod_read_only');

    // 3. POST /reset ?env=prod is refused with 403 prod_read_only
    const resetProdRes = makeRes();
    await handleConsoleMcpProductsReset(
      makeReq('POST', { name: 'all' }),
      resetProdRes,
      {
        parsedUrl: new URL('http://localhost/api/mcp-products/reset?env=prod'),
        getToken: async () => 'fake-token',
        defaultMcpProducts: DEFAULT_MCP_PRODUCTS,
      },
    );
    assert.equal(resetProdRes.statusCode, 403);
    assert.equal(resetProdRes.json().code, 'prod_read_only');
  } finally {
    globalThis.fetch = origFetch;
  }
});
