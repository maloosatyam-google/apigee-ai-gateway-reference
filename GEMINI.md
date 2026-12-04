# Apigee AI & MCP Tools Gateway Reference

This repository is an enterprise demonstration and development platform for:
1. **Apigee API Management**: API governance, security, rate-limiting, and developer enablement.
2. **Apigee AI Gateway**: Intelligent auto-routing across Gemini and Anthropic Claude models, product-driven LLM token quotas, Model Armor prompt guardrails, response sanitization, semantic caching, and per-request cost attribution.
3. **Apigee Tools Gateway**: Centralized tool/function execution governance, agent authentication, and native MCP (Model Context Protocol) serving over private REST APIs.
4. **Interactive Demo UI**: React + Vite + Tailwind playground with real-time gateway trace inspection, token/latency/cost metrics, Admin Console (with Ask Apigee sandbox governance), and live policy toggles.

> [!NOTE]
> **Active models:** `gemini-3.5-flash-lite` (`simple`), `gemini-4-hydrogen` (`general`), `gemini-4-neon`, `gemini-4-argon` (`deep_reasoning`), `gemini-4-carbon` (`coding` on Engineering & IT), and Anthropic `claude-opus-5-5` (Engineering & IT) + `claude-haiku-5-5` on Vertex AI's global endpoint.
>
> **Token-quota demo:** `claude-haiku-5-5` at **300 tokens/min** on the Engineering & IT and Customer Support & Sales products, enforced by `LLMTokenLimitFlow`. `JS-FormatClaudeResponse` populates `usageMetadata.totalTokenCount` in the target response flow before `LTQ-TokenCount` reads it in PostFlow.
>
> **Rate card:** Read model pricing and cost tiers from [`model_rate_card.json`](apigee/config/model_rate_card.json) (synced to the `ai-model-rates` KVM via [`sync_rate_card.sh`](apigee/scripts/sync_rate_card.sh)). Thinking tokens (`usageMetadata.thoughtsTokenCount`) are billed at the output rate alongside `candidatesTokenCount`. Retired model keys remain in the rate card so historical analytics retain their original pricing.

---

## Repository Structure Overview
- [`.gemini/rules/`](.gemini/rules/): Coding standards for Apigee XML and React/Tailwind.
- [`.gemini/skills/`](.gemini/skills/): Procedural playbooks for proxy generation and policy configuration.
- [`.gemini/agents/`](.gemini/agents/): Subagent personas (Apigee Architect, Gateway Tester).
- [`apigee/`](apigee/): Apigee X proxy bundles (`proxies/`), API products (`products/`), developer apps (`apps/`), templates, and deployment scripts (`scripts/`).
- [`terraform/`](terraform/): Conditional Apigee X foundation module (PSC external HTTPS LB, PAYG `INTERMEDIATE` `dev`/`prod` environments, API Analytics), invoked by [`scripts/provision_apigee.sh`](scripts/provision_apigee.sh) only when no Apigee org exists.
- [`services/`](services/): Cloud Run REST backend services (`customer-service-api`, `business-insights-api`) fronted by Apigee and exposed as MCP tools.
- [`ui/`](ui/): React + Vite + Tailwind demo playground with live gateway telemetry, served in production by [`server.js`](ui/server.js) on Node.
- [`docs/`](docs/): Architecture references, deployment guides, and demo walkthrough scripts.

### Proxy bundles
| Bundle | Status | Purpose |
| --- | --- | --- |
| `ai-gateway-v1` | **Primary / active** | The AI Gateway (`/ai/v1`). |
| `mcp` | **Active (UI-managed)** | Native MCP Tools Gateway (`/mcp`). Managed in the Apigee UI. |
| `customer-service-v1` | **Active** | Private REST proxy (`/customer-service/v1`) backing Customer Service MCP tools. |
| `business-insights-v1` | **Active** | Private REST proxy (`/business-insights/v1`) backing Business Insights MCP tools. |

---

## Core Development Guidelines

1. **Apigee Standards**: Keep proxy bundles compliant with Apigee X directory structures (`apiproxy/{proxies,targets,policies,resources}`). Name policies with the established type prefixes (`AM-`, `CORS-`, `DC-`, `DJWT-`, `EV-`, `JS-`, `KVM-`, `LTQ-`, `ML-`, `MLC-`, `OAS-`, `QC-`, `RF-`, `SCL-`, `SCP-`, `SMR-`, `SUP-`, `VA-` in `ai-gateway-v1`, plus `PP-` and `Q-` in MCP proxies). [`apigee/templates/ai-gateway/policies/`](apigee/templates/ai-gateway/policies/) is a separate `apigee-go-gen` YAML template set with its own naming conventions.

2. **Product-Driven Quotas & Budgets**: LLM token limits live in `llmOperationGroup.operationConfigs[].llmTokenQuota` in [`apigee/products/`](apigee/products/) and are read dynamically by `LTQ-TokenEnforce` and `LTQ-TokenCount`. Developer budgets live in the product attributes `developer.budget.limit` / `.interval` / `.timeunit` (Engineering & IT `$20/month`, Analysts & Knowledge Workers `$10/month`, Customer Support & Sales `$5/month`) and are enforced by `QC-EnforceBudgetLimit` and `QC-DeductBudget`.

3. **Product-Driven Auto-Routing**: Each persona AI product declares `routing.model.coding`, `routing.model.deep_reasoning`, `routing.model.simple`, and `routing.model.general`. [`AutoRouting.js`](apigee/proxies/ai-gateway-v1/apiproxy/resources/jsc/AutoRouting.js) resolves `verifyapikey.VA-VerifyAPIKey.apiproduct.routing.model.<category>` directly and falls back to `routing.model.general`.

4. **Semantic Cache Isolation**: `AM-SetCacheHitExpected` constructs `flow.cacheKey` scoped by API product, route, and `systemInstruction` hash (`flow.sys_tag`). `SCL-Semantic-Cache-Lookup` and `SCP-Semantic-Cache-Populate` skip requests that declare `tools` (`flow.has_tools == "true"`), and `SMR-SanitizeModelResponse` runs before `SCP-Semantic-Cache-Populate`.

5. **Traceability**: Gateway responses carry `x-gateway-*` trace headers set by [`AM-SetResponseHeaders`](apigee/proxies/ai-gateway-v1/apiproxy/policies/AM-SetResponseHeaders.xml) (`x-gateway-model`, `x-gateway-provider`, `x-auto-routed`, `x-gateway-cached`, `x-gateway-total-tokens`, `x-gateway-cost-usd`, etc.). Preserve these headers; the UI trace inspector and test suites depend on them.

6. **Entitlements & Resource Globs**: Grant each model explicitly by name (`/models/<model>:*`). Apigee's `*` matches within a single path segment and requires at least one trailing character, so `/auto` and `/auto:*` are declared as separate `operationConfigs` with equal quotas, and each `operationConfig` contains exactly one `llmOperation`.

7. **Unified AI Ingress Surface**: `ai-gateway-v1` exposes `POST /ai/v1/auto` (plus `:generateContent` and `:streamGenerateContent`) and `POST /ai/v1/models/{model}:{generateContent|streamGenerateContent}` using the Gemini `contents` payload format for both Gemini and Claude models (`JS-ClaudeRequestPrep` and `JS-FormatClaudeResponse` translate requests, responses, tool calls, and signed thinking blocks; TargetEndpoint `<EventFlow content-type="text/event-stream">` governs SSE streams via `JS-ProcessStreamEvent`, `LTQ-TokenCount`, `SMR-SanitizeModelResponse`, `JS-AppendStreamTelemetry`, and `DC-ModelAnalytics`).

8. **Ask Apigee Sandbox Isolation**: The Admin Console's Ask Apigee assistant (`ui/server/adminAgentService.js`) writes only to `(Dev)` product clones pinned to the `dev` environment (`assertWritableDevProduct` + `assertDevOnlyEnvironments`) and `dev`-deployed proxy bundle policies (`proxyBundles.js`). Production changes go through pull requests against `apigee/`.

9. **Secrets & Configuration**: Never commit credentials, consumer keys, or private project identifiers. Environment-specific values come from `.env` (see `.env.example`) via `scripts/lib/config.sh`, `scripts/lib/deploy_config.py`, and `ui/server/deployConfig.js`.

10. **Validation & Documentation**: Run `npm test` and `npm run build` in `ui/` and `python3 apigee/scripts/validate_bundle.py` before deploying. Update [`README.md`](README.md) and [`docs/`](docs/) whenever proxy policies, API products, models, rate cards, or UI behaviour change.
