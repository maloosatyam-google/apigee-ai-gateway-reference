/**
 * MCP Products catalog and pure mutation helpers for the Admin Console.
 *
 * Covers the Enterprise APIs MCP gateway (`mcp`: Customer Service & Business Insights tools).
 * Kept in plain ESM JS so `node --test` unit suites can import and verify it directly.
 */

export const MCP_SERVERS = {
  mcp: {
    id: 'mcp',
    label: 'Enterprise APIs MCP',
    shortLabel: 'Enterprise APIs',
    basePath: '/mcp',
    subtitle: 'Customer Service & Business Insights tools',
    badgeClass: 'bg-cyan-50 text-cyan-800 border-cyan-200',
    activeCardClass: 'bg-cyan-50/90 border-cyan-500 text-cyan-950 ring-2 ring-cyan-500/20 shadow-xs',
    activeIconClass: 'bg-cyan-600 text-white shadow-2xs',
    idleIconClass: 'bg-cyan-100 text-cyan-700',
    activePillClass: 'bg-cyan-600 text-white',
    cardBorderClass: 'border-cyan-200/90',
    defaultDiscoveryLimit: '10',
  },
};

export const CATALOG_MCP_TOOLS = [
  // Core Enterprise APIs MCP Gateway — Customer Service domain (7 tools)
  { id: 'searchCustomers', apiSource: 'mcp', domain: 'Customers', domainClass: 'bg-sky-50 text-sky-700 border-sky-200', defaultLimit: '20', desc: 'Search customer profiles by name, email or ID' },
  { id: 'getCustomer', apiSource: 'mcp', domain: 'Customers', domainClass: 'bg-sky-50 text-sky-700 border-sky-200', defaultLimit: '20', desc: 'Retrieve customer account profile and tier' },
  { id: 'listCustomerOrders', apiSource: 'mcp', domain: 'Orders', domainClass: 'bg-blue-50 text-blue-700 border-blue-200', defaultLimit: '20', desc: 'List recent orders placed by a customer' },
  { id: 'getOrderStatus', apiSource: 'mcp', domain: 'Orders', domainClass: 'bg-blue-50 text-blue-700 border-blue-200', defaultLimit: '20', desc: 'Check fulfilment and delivery status for an order' },
  { id: 'getProductPrice', apiSource: 'mcp', domain: 'Pricing', domainClass: 'bg-cyan-50 text-cyan-700 border-cyan-200', defaultLimit: '20', desc: 'Look up catalog item pricing and inventory' },
  { id: 'createSupportCase', apiSource: 'mcp', domain: 'Support', domainClass: 'bg-teal-50 text-teal-700 border-teal-200', defaultLimit: '10', desc: 'Log a customer support case' },
  { id: 'issueRefund', apiSource: 'mcp', domain: 'Refunds', domainClass: 'bg-indigo-50 text-indigo-700 border-indigo-200', defaultLimit: '5', desc: 'Issue an order refund (gateway policy caps Support & Sales at $50)' },

  // Core Enterprise APIs MCP Gateway — Business Insights domain (5 tools)
  { id: 'getRevenueTrends', apiSource: 'mcp', domain: 'Finance', domainClass: 'bg-amber-50 text-amber-700 border-amber-200', defaultLimit: '20', desc: 'Aggregated quarterly and regional revenue trends' },
  { id: 'getSupportMetrics', apiSource: 'mcp', domain: 'Customer Analytics', domainClass: 'bg-orange-50 text-orange-700 border-orange-200', defaultLimit: '20', desc: 'Aggregated support ticket volume, CSAT and SLA metrics' },
  { id: 'getChurnRisk', apiSource: 'mcp', domain: 'Customer Analytics', domainClass: 'bg-orange-50 text-orange-700 border-orange-200', defaultLimit: '20', desc: 'Cohort-level churn risk breakdown (no individual PII)' },
  { id: 'getProductMargins', apiSource: 'mcp', domain: 'Finance', domainClass: 'bg-amber-50 text-amber-700 border-amber-200', defaultLimit: '20', desc: 'Confidential gross margin percentages by product line' },
  { id: 'runForecast', apiSource: 'mcp', domain: 'Finance', domainClass: 'bg-amber-50 text-amber-700 border-amber-200', defaultLimit: '2', desc: 'Compute-intensive demand forecast (2 calls/min burst-protection demo)' },
];

/** Server metadata for any `apiSource`. */
export function mcpServerMeta(apiSource) {
  if (MCP_SERVERS[apiSource]) return MCP_SERVERS[apiSource];
  const m = /^([a-z0-9-]+)-mcp$/.exec(String(apiSource || ''));
  const slug = m ? m[1] : String(apiSource || 'mcp');
  const title = slug
    .split('-')
    .map((w) => (w ? w[0].toUpperCase() + w.slice(1) : ''))
    .join(' ');
  return {
    id: String(apiSource || 'mcp'),
    label: `${title} MCP`,
    shortLabel: title,
    basePath: m ? `/${slug}/mcp` : `/${slug}`,
    subtitle: `${title} MCP tool server`,
    badgeClass: 'bg-slate-100 text-slate-700 border-slate-200',
    activeCardClass: 'bg-cyan-50/90 border-cyan-500 text-cyan-950 ring-2 ring-cyan-500/20 shadow-xs',
    activeIconClass: 'bg-cyan-600 text-white shadow-2xs',
    idleIconClass: 'bg-slate-100 text-slate-700',
    activePillClass: 'bg-cyan-600 text-white',
    cardBorderClass: 'border-cyan-200/90',
    defaultDiscoveryLimit: '10',
  };
}

/** Catalog tools for the Enterprise APIs MCP server (12 tools). */
export function catalogMcpToolsForPack() {
  return CATALOG_MCP_TOOLS;
}

/** Extract `tools/call/<tool>` entries from an MCP API product in product order. */
export function extractConfiguredMcpTools(product) {
  const configs = product?.payloadOperationGroup?.operationConfigs;
  if (!Array.isArray(configs)) return [];
  const seen = new Set();
  const out = [];
  for (const cfg of configs) {
    const apiSource = cfg?.apiSource || 'mcp';
    for (const op of cfg?.operations || []) {
      const m = /^tools\/call\/(.+)$/.exec(op?.operation || '');
      if (!m) continue;
      const key = `${apiSource}:${m[1]}`;
      if (seen.has(key)) continue;
      seen.add(key);
      out.push({
        tool: m[1],
        apiSource,
        limit: cfg?.quota?.limit || '20',
        interval: cfg?.quota?.interval || '1',
        timeUnit: cfg?.quota?.timeUnit || 'minute',
      });
    }
  }
  return out;
}

/**
 * Extract the 3 demo MCP servers (plus any custom server on the product) with their
 * granted tool count, total catalog count, and `tools/list` discovery settings.
 */
export function extractMcpDiscoveryServers(product) {
  const configs = product?.payloadOperationGroup?.operationConfigs || [];
  const defaultSources = ['mcp'];
  const productSources = configs.map((c) => c?.apiSource).filter(Boolean);
  const sources = [...new Set([...defaultSources, ...productSources])];
  const catalog = CATALOG_MCP_TOOLS;

  return sources.map((apiSource) => {
    const meta = mcpServerMeta(apiSource);
    const listCfg = configs.find(
      (c) => c?.apiSource === apiSource && (c.operations || []).some((o) => o?.operation === 'tools/list'),
    );
    const toolCount = configs.reduce((acc, c) => {
      if (c?.apiSource !== apiSource) return acc;
      return acc + (c.operations || []).filter((o) => /^tools\/call\//.test(o?.operation || '')).length;
    }, 0);
    const catalogCount = catalog.filter((t) => t.apiSource === apiSource).length;
    return {
      apiSource,
      label: meta.label,
      shortLabel: meta.shortLabel,
      basePath: meta.basePath,
      subtitle: meta.subtitle,
      badgeClass: meta.badgeClass,
      activeCardClass: meta.activeCardClass,
      activeIconClass: meta.activeIconClass,
      idleIconClass: meta.idleIconClass,
      activePillClass: meta.activePillClass,
      cardBorderClass: meta.cardBorderClass,
      enabled: Boolean(listCfg),
      limit: listCfg?.quota?.limit || meta.defaultDiscoveryLimit,
      interval: listCfg?.quota?.interval || '1',
      timeUnit: listCfg?.quota?.timeUnit || 'minute',
      toolCount,
      catalogCount,
    };
  });
}

/** Mutates a draft MCP product in place to grant `tools/call/<toolName>` (and `tools/list` if absent on `apiSource`). */
export function addToolToMcpProductDraft(
  draft,
  toolName,
  apiSource = 'mcp',
  defaultQuota = { limit: '20', interval: '1', timeUnit: 'minute' },
  activePack = null,
) {
  const trimmed = String(toolName || '').trim().replace(/^tools\/call\//, '');
  if (!trimmed) return;
  const source = String(apiSource || 'mcp').trim() || 'mcp';
  if (!draft.payloadOperationGroup) draft.payloadOperationGroup = { operationConfigs: [] };
  if (!Array.isArray(draft.payloadOperationGroup.operationConfigs)) {
    draft.payloadOperationGroup.operationConfigs = [];
  }
  const configs = draft.payloadOperationGroup.operationConfigs;

  const alreadyGranted = configs.some(
    (c) => c?.apiSource === source && (c.operations || []).some((o) => o?.operation === `tools/call/${trimmed}`),
  );
  if (alreadyGranted) return;

  const hasList = configs.some(
    (c) => c?.apiSource === source && (c.operations || []).some((o) => o?.operation === 'tools/list'),
  );
  if (!hasList) {
    const meta = mcpServerMeta(source, activePack);
    configs.push({
      apiSource: source,
      operations: [{ operation: 'tools/list' }],
      quota: { limit: meta.defaultDiscoveryLimit, interval: '1', timeUnit: 'minute' },
    });
  }

  configs.push({
    apiSource: source,
    operations: [{ operation: `tools/call/${trimmed}` }],
    quota: {
      limit: String(defaultQuota.limit || '20'),
      interval: String(defaultQuota.interval || '1'),
      timeUnit: String(defaultQuota.timeUnit || 'minute'),
    },
  });
}

/** Mutates a draft MCP product in place to remove `tools/call/<toolName>`. */
export function removeToolFromMcpProductDraft(draft, toolName, apiSource) {
  const configs = draft?.payloadOperationGroup?.operationConfigs;
  if (!Array.isArray(configs)) return;
  for (const cfg of configs) {
    if (apiSource && cfg.apiSource !== apiSource) continue;
    cfg.operations = (cfg.operations || []).filter((o) => o?.operation !== `tools/call/${toolName}`);
  }
  draft.payloadOperationGroup.operationConfigs = configs.filter(
    (c) => Array.isArray(c?.operations) && c.operations.length > 0,
  );
}

/** Mutates a draft MCP product in place to update a tool's call quota (splitting shared configs safely). */
export function updateMcpToolQuotaDraft(draft, toolName, apiSource, field, value) {
  const configs = draft?.payloadOperationGroup?.operationConfigs;
  if (!Array.isArray(configs)) return;
  const targetOp = `tools/call/${toolName}`;
  const cfg = configs.find(
    (c) => (!apiSource || c.apiSource === apiSource) && (c.operations || []).some((o) => o?.operation === targetOp),
  );
  if (!cfg) return;
  const baseQuota = {
    limit: cfg.quota?.limit || '20',
    interval: cfg.quota?.interval || '1',
    timeUnit: cfg.quota?.timeUnit || 'minute',
    [field]: value,
  };
  if ((cfg.operations || []).length > 1) {
    cfg.operations = cfg.operations.filter((o) => o?.operation !== targetOp);
    configs.push({
      apiSource: cfg.apiSource,
      operations: [{ operation: targetOp }],
      quota: baseQuota,
    });
  } else {
    cfg.quota = baseQuota;
  }
}

/** Enable or disable `tools/list` discovery on `apiSource` in a draft MCP product. */
export function toggleMcpDiscoveryDraft(draft, apiSource, enabled, activePack = null) {
  if (!draft.payloadOperationGroup) draft.payloadOperationGroup = { operationConfigs: [] };
  if (!Array.isArray(draft.payloadOperationGroup.operationConfigs)) {
    draft.payloadOperationGroup.operationConfigs = [];
  }
  const configs = draft.payloadOperationGroup.operationConfigs;
  if (enabled) {
    const exists = configs.some(
      (c) => c?.apiSource === apiSource && (c.operations || []).some((o) => o?.operation === 'tools/list'),
    );
    if (!exists) {
      const meta = mcpServerMeta(apiSource, activePack);
      configs.unshift({
        apiSource,
        operations: [{ operation: 'tools/list' }],
        quota: { limit: meta.defaultDiscoveryLimit, interval: '1', timeUnit: 'minute' },
      });
    }
  } else {
    for (const cfg of configs) {
      if (cfg.apiSource !== apiSource) continue;
      cfg.operations = (cfg.operations || []).filter((o) => o?.operation !== 'tools/list');
    }
    draft.payloadOperationGroup.operationConfigs = configs.filter(
      (c) => Array.isArray(c?.operations) && c.operations.length > 0,
    );
  }
}

/** Update the `tools/list` discovery quota for `apiSource` in a draft MCP product. */
export function updateMcpDiscoveryQuotaDraft(draft, apiSource, field, value) {
  const configs = draft?.payloadOperationGroup?.operationConfigs;
  if (!Array.isArray(configs)) return;
  const cfg = configs.find(
    (c) => c?.apiSource === apiSource && (c.operations || []).some((o) => o?.operation === 'tools/list'),
  );
  if (!cfg) return;
  const baseQuota = {
    limit: cfg.quota?.limit || '10',
    interval: cfg.quota?.interval || '1',
    timeUnit: cfg.quota?.timeUnit || 'minute',
    [field]: value,
  };
  if ((cfg.operations || []).length > 1) {
    cfg.operations = cfg.operations.filter((o) => o?.operation !== 'tools/list');
    configs.unshift({
      apiSource: cfg.apiSource,
      operations: [{ operation: 'tools/list' }],
      quota: baseQuota,
    });
  } else {
    cfg.quota = baseQuota;
  }
}
