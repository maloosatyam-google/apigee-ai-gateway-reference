import type { ApiProduct } from '../types';

export interface McpServerMeta {
  id: string;
  label: string;
  shortLabel: string;
  basePath: string;
  subtitle: string;
  badgeClass: string;
  activeCardClass: string;
  activeIconClass: string;
  idleIconClass: string;
  activePillClass: string;
  cardBorderClass: string;
  defaultDiscoveryLimit: string;
}

export interface CatalogMcpTool {
  id: string;
  apiSource: string;
  domain: string;
  domainClass: string;
  defaultLimit: string;
  desc: string;
}

export interface ConfiguredMcpTool {
  tool: string;
  apiSource: string;
  limit: string;
  interval: string;
  timeUnit: string;
}

export interface McpDiscoveryServerEntry {
  apiSource: string;
  label: string;
  shortLabel: string;
  basePath: string;
  subtitle: string;
  badgeClass: string;
  activeCardClass: string;
  activeIconClass: string;
  idleIconClass: string;
  activePillClass: string;
  cardBorderClass: string;
  enabled: boolean;
  limit: string;
  interval: string;
  timeUnit: string;
  toolCount: number;
  catalogCount: number;
}

export const MCP_SERVERS: Record<string, McpServerMeta>;
export const CATALOG_MCP_TOOLS: CatalogMcpTool[];

export function mcpServerMeta(apiSource: string): McpServerMeta;
export function catalogMcpToolsForPack(): CatalogMcpTool[];
export function extractConfiguredMcpTools(product: ApiProduct | undefined): ConfiguredMcpTool[];
export function extractMcpDiscoveryServers(
  product: ApiProduct | undefined,
): McpDiscoveryServerEntry[];
export function addToolToMcpProductDraft(
  draft: ApiProduct,
  toolName: string,
  apiSource?: string,
  defaultQuota?: { limit: string; interval: string; timeUnit: string },
): void;
export function removeToolFromMcpProductDraft(
  draft: ApiProduct,
  toolName: string,
  apiSource?: string,
): void;
export function updateMcpToolQuotaDraft(
  draft: ApiProduct,
  toolName: string,
  apiSource: string,
  field: 'limit' | 'interval' | 'timeUnit',
  value: string,
): void;
export function toggleMcpDiscoveryDraft(
  draft: ApiProduct,
  apiSource: string,
  enabled: boolean,
): void;
export function updateMcpDiscoveryQuotaDraft(
  draft: ApiProduct,
  apiSource: string,
  field: 'limit' | 'interval' | 'timeUnit',
  value: string,
): void;
