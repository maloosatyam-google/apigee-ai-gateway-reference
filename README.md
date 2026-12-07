# Apigee AI & MCP Tools Gateway Reference

[![Apigee X](https://img.shields.io/badge/Apigee-X-blue.svg)](https://cloud.google.com/apigee)
[![React 18](https://img.shields.io/badge/React-18-61DAFB.svg)](https://reactjs.org/)
[![Node 20](https://img.shields.io/badge/Node-20-339933.svg)](https://nodejs.org/)
[![Cloud Run](https://img.shields.io/badge/Google_Cloud-Cloud_Run-4285F4.svg)](https://cloud.google.com/run)

A clean, deployable reference platform for **Apigee API Management**, the **Apigee AI Gateway**, and
the **Apigee MCP Tools Gateway**. It demonstrates live policy trace telemetry, identity-driven
entitlements, product-driven LLM token quotas, Model Armor guardrails, semantic caching, MCP tool
governance, and Apigee native monetization.

**Watch the demo** (11 min, 4K):

[![Apigee AI & Tools Gateway demo video](https://img.youtube.com/vi/kKV7XHD9tOA/maxresdefault.jpg)](https://www.youtube.com/watch?v=kKV7XHD9tOA)

---

## 🏁 Set it up in your own project

**You need:** a Google Cloud project with billing enabled; `gcloud` signed in as a project Owner;
Node 20+; and Python 3.10+. ([Terraform](https://developer.hashicorp.com/terraform/install) `>= 1.5`
is optional — if Terraform is not installed or blocked in your environment, the installer
automatically falls back to pure `gcloud` + Apigee REST API calls.)

- **Existing Apigee X org?** `bootstrap` detects it, skips Apigee provisioning, and deploys on top of your `dev` and `prod` environments.
- **Brand-new GCP project (no Apigee installed)?** `bootstrap` automatically runs [`scripts/provision_apigee.sh`](scripts/provision_apigee.sh) (or [`scripts/provision_apigee.ps1`](scripts/provision_apigee.ps1) on Windows) to provision a non-peered **Private Service Connect** Apigee X organization (`PAYG` by default), `dev` and `prod` **`INTERMEDIATE`** environments with **API Analytics** enabled, and a Global External HTTPS Load Balancer with `.nip.io` managed TLS certificates — then writes `APIGEE_HOST_PROD` and `APIGEE_HOST_DEV` into `.env`.
- **No Terraform allowed?** Pass `--gcloud` (macOS/Linux) or `-Gcloud` (Windows PowerShell), or set `APIGEE_PROVISIONER=gcloud` in `.env` to run the pure `gcloud` + REST API installer without Terraform.

**macOS / Linux (`bash`):**
```bash
cp .env.example .env                        # set GCP_PROJECT_ID and DEMO_ADMIN_EMAIL
scripts/bootstrap.sh --list                 # list all profiles and individual modules
scripts/bootstrap.sh --select               # interactive checklist: toggle what to deploy
scripts/bootstrap.sh --check                # read-only: shows what exists across selected modules
scripts/bootstrap.sh                        # deploy full stack (pass --gcloud to skip Terraform)
scripts/bootstrap.sh --profile fast         # skip ~30-60m Vector Search semantic cache
scripts/bootstrap.sh --profile minimal      # core AI Gateway + AI products only (~5 min on existing Apigee)
scripts/bootstrap.sh --skip vectorsearch,ui # mix & match: skip specific modules
scripts/bootstrap.sh --only ai-gateway,ai-products
```

**Windows (`PowerShell` 5.1+ or `pwsh`):**
```powershell
Copy-Item .env.example .env                        # set GCP_PROJECT_ID and DEMO_ADMIN_EMAIL
.\scripts\bootstrap.ps1 -List                      # list all profiles and individual modules
.\scripts\bootstrap.ps1 -Select                    # interactive checklist: toggle what to deploy
.\scripts\bootstrap.ps1 -Check                     # read-only: shows what exists across selected modules
.\scripts\bootstrap.ps1                            # deploy full stack (pass -Gcloud to skip Terraform)
.\scripts\bootstrap.ps1 -Profile fast              # skip ~30-60m Vector Search semantic cache
.\scripts\bootstrap.ps1 -Profile minimal           # core AI Gateway + AI products only
.\scripts\bootstrap.ps1 -Skip vectorsearch,ui      # mix & match: skip specific modules
.\scripts\bootstrap.ps1 -Only ai-gateway,ai-products
```

<details>
<summary><strong>Manual <code>gcloud</code> + <code>curl</code> commands</strong> (step-by-step Apigee X PSC + PAYG Intermediate + Analytics backup without Terraform)</summary>

If your environment restricts both Terraform and repo scripts, run these commands directly in Cloud Shell or any terminal with `gcloud` and `curl`:

```bash
export PROJECT_ID="your-gcp-project"
export REGION="asia-southeast1"
TOKEN="$(gcloud auth print-access-token)"

# 1. Enable core APIs
gcloud services enable serviceusage.googleapis.com cloudresourcemanager.googleapis.com \
  apigee.googleapis.com apihub.googleapis.com compute.googleapis.com --project="$PROJECT_ID"

# 2. Create non-peered (PSC) PAYG Apigee X organization (poll LRO until done=true)
curl -sS -X POST "https://apigee.googleapis.com/v1/organizations?parent=projects/${PROJECT_ID}" \
  -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  -H "Content-Type: application/json" \
  -d "{\"name\":\"${PROJECT_ID}\",\"displayName\":\"${PROJECT_ID}\",\"runtimeType\":\"CLOUD\",\"billingType\":\"PAYG\",\"disableVpcPeering\":true,\"analyticsRegion\":\"${REGION}\"}"

# 3. Create PSC consumer VPC, subnet, and Global External IPv4 address
gcloud compute networks create apigee-psc-network --subnet-mode=custom --project="$PROJECT_ID"
gcloud compute networks subnets create apigee-psc-subnet \
  --network=apigee-psc-network --region="$REGION" --range=10.0.0.0/28 --project="$PROJECT_ID"
gcloud compute addresses create apigee-ip --ip-version=IPV4 --global --project="$PROJECT_ID"
LB_IP="$(gcloud compute addresses describe apigee-ip --global --project="$PROJECT_ID" --format='value(address)')"
IP_DASH="${LB_IP//./-}"

# 4. Create Apigee runtime instance (~25-35 min; wait until state=ACTIVE before step 5)
curl -sS -X POST "https://apigee.googleapis.com/v1/organizations/${PROJECT_ID}/instances" \
  -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  -H "Content-Type: application/json" \
  -d "{\"name\":\"${REGION}\",\"location\":\"${REGION}\",\"consumerAcceptList\":[\"${PROJECT_ID}\"]}"

# 5. Create PAYG INTERMEDIATE environments (dev, prod), attach to instance, and enable API Analytics
for ENV in dev prod; do
  curl -sS -X POST "https://apigee.googleapis.com/v1/organizations/${PROJECT_ID}/environments" \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" -H "Content-Type: application/json" \
    -d "{\"name\":\"${ENV}\",\"displayName\":\"${ENV}\",\"type\":\"INTERMEDIATE\"}"
  # Wait ~30s for environment creation LRO, then attach to instance & enable Analytics:
  curl -sS -X POST "https://apigee.googleapis.com/v1/organizations/${PROJECT_ID}/instances/${REGION}/attachments" \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" -H "Content-Type: application/json" \
    -d "{\"environment\":\"${ENV}\"}"
  curl -sS -X POST "https://apigee.googleapis.com/v1/organizations/${PROJECT_ID}/environments/${ENV}/addonsConfig:setAddonEnablement" \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" -H "Content-Type: application/json" \
    -d '{"analyticsEnabled":true}'
  curl -sS -X POST "https://apigee.googleapis.com/v1/organizations/${PROJECT_ID}/envgroups" \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" -H "Content-Type: application/json" \
    -d "{\"name\":\"${ENV}-group\",\"hostnames\":[\"${ENV}-group.${IP_DASH}.nip.io\"]}"
  curl -sS -X POST "https://apigee.googleapis.com/v1/organizations/${PROJECT_ID}/envgroups/${ENV}-group/attachments" \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" -H "Content-Type: application/json" \
    -d "{\"environment\":\"${ENV}\"}"
done

# 6. Wire PSC Network Endpoint Group + Global External HTTPS Load Balancer (.nip.io managed TLS)
SERVICE_ATTACHMENT="$(curl -sS -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  "https://apigee.googleapis.com/v1/organizations/${PROJECT_ID}/instances/${REGION}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["serviceAttachment"])')"
gcloud compute network-endpoint-groups create apigee-neg \
  --network-endpoint-type=private-service-connect --psc-target-service="$SERVICE_ATTACHMENT" \
  --region="$REGION" --network=apigee-psc-network --subnet=apigee-psc-subnet --project="$PROJECT_ID"
gcloud compute backend-services create apigee-backend \
  --load-balancing-scheme=EXTERNAL_MANAGED --protocol=HTTPS --timeout=300 --global --project="$PROJECT_ID"
gcloud compute backend-services add-backend apigee-backend \
  --network-endpoint-group=apigee-neg --network-endpoint-group-region="$REGION" --global --project="$PROJECT_ID"
gcloud compute url-maps create apigee-urlmap --default-service=apigee-backend --project="$PROJECT_ID"
gcloud compute ssl-certificates create apigee-cert \
  --domains="dev-group.${IP_DASH}.nip.io,prod-group.${IP_DASH}.nip.io" --global --project="$PROJECT_ID"
gcloud compute target-https-proxies create apigee-https-proxy \
  --url-map=apigee-urlmap --ssl-certificates=apigee-cert --project="$PROJECT_ID"
gcloud compute forwarding-rules create apigee-fwd-rule \
  --load-balancing-scheme=EXTERNAL_MANAGED --network-tier=PREMIUM \
  --address=apigee-ip --global --target-https-proxy=apigee-https-proxy --ports=443 --project="$PROJECT_ID"
```

Then set `APIGEE_HOST_PROD="prod-group.${IP_DASH}.nip.io"` and `APIGEE_HOST_DEV="dev-group.${IP_DASH}.nip.io"` in `.env`.
</details>

### Modular Profiles & Selectable Components

Choose a preset with `--profile <name>` (`-Profile <name>` on PowerShell, or `DEPLOY_PROFILE=<name>` in `.env`), toggle interactively with `--select` (`-Select`), or filter with `--only` / `--skip` (and `DEPLOY_*=false` in `.env`). Add `--dry-run` (`-DryRun`) to preview the resolved plan without making changes:

| Profile | Included Modules | When to Use |
| :--- | :--- | :--- |
| `full` *(default)* | All 13 modules below | Complete AI Gateway + Semantic Cache + Model Armor + MCP Tools + Demo UI |
| `fast` *(alias: `ai-no-cache`)* | Everything except `vectorsearch` | Full demo without waiting ~30–60 min for Vertex AI Vector Search (`SCL`/`SCP` disabled automatically in `ai-gateway-v1`) |
| `minimal` | `apis`, `apigee`, `iam`, `datacollectors`, `kvms`, `ai-gateway`, `ai-products` | Fastest core AI Gateway + routing + token quotas + rate card (~5 min on an existing Apigee org; no Vector Search, Model Armor, MCP backends, or UI) |
| `ai-only` | `apis`, `apigee`, `iam`, `modelarmor`, `vectorsearch`, `datacollectors`, `kvms`, `ai-gateway`, `ai-products` | AI Gateway with full guardrails & caching, without MCP backends/proxies or UI |
| `mcp-only` | `apis`, `apigee`, `iam`, `backends`, `kvms`, `mcp-proxies`, `mcp-products` | Cloud Run REST backends, private REST proxies, and MCP API products only |
| `headless` | All modules except `ui` | Full AI + MCP gateways for SDK / CLI / external agent consumers without the Cloud Run UI |

| Module | Creates | Notes / Aliases |
| :--- | :--- | :--- |
| `apis` | Enables required Google Cloud APIs | Trimmed automatically to match selected modules |
| `apigee` | **Runs only if Apigee X is not installed**: provisions Apigee X (`PAYG`), `dev` + `prod` `INTERMEDIATE` environments with API Analytics, and a PSC Global External HTTPS Load Balancer (`.nip.io`) | `DEPLOY_APIGEE=false` skips |
| `iam` | Service accounts and IAM roles (UI management SA, proxy runtime SA) | |
| `modelarmor` | Model Armor templates for prompts and responses | Skipping sets `DEPLOY_MODEL_ARMOR=false` and disables `SUP`/`SMR` in `ai-gateway-v1` |
| `vectorsearch` | Vector Search index and endpoint for the semantic cache (first run ~30–60 min; writes IDs to `.env`) | Alias: `semantic-cache`. Skipping sets `DEPLOY_SEMANTIC_CACHE=false` and disables `SCL`/`SCP` in `ai-gateway-v1` |
| `datacollectors` | Apigee analytics data collectors (`dc_*`) | |
| `backends` | Cloud Run REST backends: `customer-service-api` and `business-insights-api` | Part of `mcp-tools` |
| `kvms` | Apigee KVMs: `ai-model-rates` and/or `customer-tools-config` | Scoped to selected gateways |
| `ai-gateway` | Deploys `ai-gateway-v1` to `dev` and `prod` | Part of `proxies` |
| `mcp-proxies` | Deploys `customer-service-v1` and `business-insights-v1` to `dev` and `prod` | Part of `proxies` and `mcp-tools` |
| `ai-products` | 3 persona AI products, developer apps, and optional monetization rate plans | Part of `products` (`--no-monetization` skips rate plans/wallets) |
| `mcp-products` | 3 MCP tool products and persona app bindings | Part of `products` and `mcp-tools` |
| `ui` | Builds and deploys the UI playground to Cloud Run | `DEPLOY_UI=false` skips |

Then put the UI behind IAP and an HTTPS load balancer:
[Cloud Run + IAP deployment guide](docs/cloud_run_iap_deployment_guide.md). To run the UI on your
machine instead, see [Running the UI playground locally](#running-the-ui-playground-locally).

The values in the tables below (`example.com` hosts, `your-gcp-project`) are placeholders; yours come
from `.env`.

---

## 🚀 Live Demo Studio

| Surface | URL | Source of truth |
| :--- | :--- | :--- |
| Interactive UI Playground | `https://ui.example.com/` | IAP-fronted Cloud Run service |
| AI Gateway | `https://api.example.com/ai/v1` | `<BasePath>/ai/v1</BasePath>` in [default.xml](apigee/proxies/ai-gateway-v1/apiproxy/proxies/default.xml#L272) |
| MCP Tools Gateway | `https://api.example.com/mcp` | UI-managed `mcp` proxy, defined in the Apigee UI and not in this repo (see section 7) |
| MCP OAuth Protected Resource Metadata | `https://api.example.com/.well-known/oauth-protected-resource/mcp` | UI-managed `mcp` proxy (Apigee UI) |

---

## ✨ Core Features & Architectural Capabilities

### 1. 🧠 Model Routing (`/ai/v1/auto`)

Routing has two stages: Google **Gemini Decision 1** classifies the prompt, and the
caller's API product decides which model that classification goes to.

**Stage 1: classify.** The `AM-PrepRouterRequest` AssignMessage builds the request natively, and
`SC-ModelRouter` calls **Google Gemini Decision 1** (`gemini-decision-1` on `POST https://generativelanguage.googleapis.com/v1beta/decisions`) authenticated with Apigee's native `<GoogleAccessToken>` IAM (`generative-language` + `cloud-platform` scopes — zero external API keys or KVMs). A `choice` question
pins the answer to one of four categories: `coding`, `deep_reasoning`, `simple`, `general` in a single prefill pass with zero output tokens ($0.10/1M input tokens). The
chain runs in `AutoRoutingFlow`, after the semantic-cache lookup, so cache hits never call the
router.

**Stage 2: entitle.** [AutoRouting.js](apigee/proxies/ai-gateway-v1/apiproxy/resources/jsc/AutoRouting.js)
reads the category and resolves the model from a **custom attribute on the caller's API product**:

```
verifyapikey.VA-VerifyAPIKey.apiproduct.routing.model.<category>
```

The model map lives on the product, so the same classification yields a different model per
persona product:

| Router category | Engineering & IT | Analysts & Knowledge Workers | Customer Support & Sales |
| :--- | :--- | :--- | :--- |
| `coding` | `gemini-4-carbon` | `gemini-4-argon` | `claude-haiku-5-5` *(anthropic)* |
| `deep_reasoning` | `gemini-4-argon` | `gemini-4-argon` | `gemini-4-argon` |
| `simple` | `gemini-3.5-flash-lite` | `gemini-3.5-flash-lite` | `gemini-3.5-flash-lite` |
| `general` | `gemini-4-hydrogen` | `gemini-4-hydrogen` | `gemini-4-hydrogen` |

Only **Engineering & IT** can reach `gemini-4-carbon` and `claude-opus-5-5`. **Analysts & Knowledge Workers**
tops out at `gemini-4-argon` and `gemini-4-neon`. **Customer Support & Sales** calls only
`gemini-3.5-flash-lite` / `gemini-4-hydrogen` / `claude-haiku-5-5` directly, and on
`/auto` uses `gemini-4-argon` only for questions the router classifies `deep_reasoning`.
The key check on `/auto` runs against the `/auto` operation, so the product needs no direct Argon
operation for this; it can never reach `gemini-4-carbon`.

To change the routing map, edit the product, re-run
`apigee/scripts/provision_unified_credentials.py`, and the new mapping takes effect in ~10s with no
proxy redeploy.

**Fallback.** `SC-ModelRouter` is `continueOnError="true"` with a 2.5s timeout, and an empty prompt
skips the callout. If the classifier times out, errors, or returns something unparseable, the
request uses the product's `routing.model.general`. If a product declares no routing attributes,
no model is resolved.

`flow.target_provider` is derived from the resolved model name (`claude…` → `anthropic`) and
selects the Claude Vertex target at route time. The policy writes `flow.target_model`, `flow.model`,
`flow.target_provider`, `flow.autoRouted`, `flow.routerCategory` and `flow.routingTier`; the chosen
category is returned to the caller as `x-gateway-category`. `flow.routingTier` is for tracing only.

`flow.costTier` is set by
[CalculateCost.js](apigee/proxies/ai-gateway-v1/apiproxy/resources/jsc/CalculateCost.js)
from the rate resolved out of the `ai-model-rates` KVM, on cache hits too.

### 2. 🛡️ Access Control & Model Armor

- **Prompt sanitization**: [SUP-UserPrompt.xml](apigee/proxies/ai-gateway-v1/apiproxy/policies/SUP-UserPrompt.xml)
  is a `SanitizeUserPrompt` policy bound to Model Armor template
  `projects/your-gcp-project/locations/asia-southeast1/templates/apigee-sanitize-user-prompt`.
- **Response sanitization**: `SMR-SanitizeModelResponse` runs on successful non-passthrough responses.
- **Identity first**: the request PreFlow resolves identity from a Bearer JWT
  (`DJWT-ExtractUserIdentity` → `AM-SetUserIdentity`) and raises `RF-MissingUserEmail` →
  **HTTP 401** if no `email` claim resolves. The JWT is the only accepted identity source; a
  request that sends only an `X-User-Email` header is rejected.
- **API key verification**: `VA-VerifyAPIKey` runs *after* identity resolution and *before* Model Armor.
- **Blocked calls are attributed**: the proxy's `DefaultFaultRule` runs `DC-FaultAnalytics`,
  which records `dc_user_email` and `dc_model_name` on the fault path, so blocked requests are
  attributed to the caller in analytics.

Anything calling the AI Gateway must send **both** an `x-apikey` *and* an identity JWT. The key
authorises (product, models, quota); the JWT identifies (`email` claim), so ledger, wallet and
token-quota spend are attributed to that person.

> [!IMPORTANT]
> API key verification executes **before** Model Armor in the PreFlow. A request that fails key
> validation, including one naming a model its API Product does not entitle, is rejected with
> **HTTP 401** before any prompt is sent to Model Armor, so an unauthenticated caller cannot
> trigger a billable Model Armor call.

### 3. 🎟️ Tokenomics: Product-Driven LLM Token Quotas

Token limits come from the API product, not the proxy. Both
[LTQ-TokenEnforce.xml](apigee/proxies/ai-gateway-v1/apiproxy/policies/LTQ-TokenEnforce.xml)
and `LTQ-TokenCount.xml` are `LLMTokenQuota` policies that read `limit` / `interval` / `timeUnit`
from the API Product attached to the verified key:

```xml
<LLMTokenQuota continueOnError="false" enabled="true" name="LTQ-TokenEnforce" type="rollingwindow">
  <Allow count="1000" countRef="verifyapikey.VA-VerifyAPIKey.apiproduct.developer.llmQuota.limit"/>
  <Interval ref="verifyapikey.VA-VerifyAPIKey.apiproduct.developer.llmQuota.interval">1</Interval>
  <TimeUnit ref="verifyapikey.VA-VerifyAPIKey.apiproduct.developer.llmQuota.timeunit">minute</TimeUnit>
  <Distributed>true</Distributed>
  <Synchronous>true</Synchronous>
  <Identifier ref="flow.emailId"/>
  <LLMModelSource>{flow.model}</LLMModelSource>
  <EnforceOnly>true</EnforceOnly>
  <SharedName>common-counter</SharedName>
</LLMTokenQuota>
```

The inline `count="1000"` / `1` / `minute` values are fallback defaults only; the `*Ref` attributes win.
`LTQ-TokenEnforce` enforces, `LTQ-TokenCount` counts, and both share the `common-counter` shared name.

> [!NOTE]
> **Token-quota demo model: `claude-haiku-5-5`, 300 tokens/min on every persona product that grants it**
> (Engineering & IT and Customer Support & Sales; Analysts & Knowledge Workers has no Haiku).
> The demo shows a pass, two threshold alerts and then a 429. `JS-FormatClaudeResponse` writes
> `usageMetadata.totalTokenCount` in the *target* response flow, before `LTQ-TokenCount` reads it
> in PostFlow, so token quotas apply to Claude as well as Gemini.
>
> **Current models:** `gemini-3.5-flash-lite` (simple), `gemini-4-hydrogen` (general), `gemini-4-neon`,
> `gemini-4-argon` (deep reasoning), `gemini-4-carbon` (coding on Engineering & IT), and Anthropic `claude-opus-5-5`
> (Engineering & IT) + `claude-haiku-5-5` (global endpoint).
>
> **Retired models:** `gemini-2.5-flash`, `gemini-3.8-flash`, `gemini-3.7-flash`, `gemini-3.6-flash`, `gemini-3.5-flash`,
> `gemini-3.1-pro-preview`, `gemini-3.1-flash-lite`, `gemini-3-flash-preview`, `claude-haiku-4-5` and `claude-opus-4-5`
> are not entitled by any persona product; `gemini-2.5-flash` returns **401** at `VA-VerifyAPIKey`. Keep their rate-card,
> `CalculateCost.js` prefix and analytics-colour entries: `server.js` re-costs historical analytics
> from the rate card, and removing an entry re-prices past traffic at the `default` rate.

**Customer Support & Sales quotas.** `claude-haiku-5-5` is the token-limit demo model at
300 tokens / 1 minute. `/auto` is 40000 tokens / 2 minutes (rolling) and every other operation in
[customer_support_and_sales.json](apigee/products/customer_support_and_sales.json) is 2000 tokens / 1 minute.
`/auto` has a higher cap because multi-turn agent flows chain several model calls and thinking tokens count. The product
declares **5 `operationConfigs` across 4 models** (`auto` has two: `/auto` and `/auto:*`):

| Resource | Model | Token quota |
| :--- | :--- | :--- |
| `/auto` | `auto` | 40000 / 2 min |
| `/auto:*` | `auto` | 40000 / 2 min (must equal `/auto`) |
| `/models/gemini-3.5-flash-lite:*` | `gemini-3.5-flash-lite` | 2000 / 1 min |
| `/models/gemini-4-hydrogen:*` | `gemini-4-hydrogen` | 2000 / 1 min |
| **`/models/claude-haiku-5-5:*`** | `claude-haiku-5-5` | **300 / 1 min** |

Each `operationConfig` holds exactly one `llmOperation`. The Management API rejects more
(`Operations must contain exactly one entity`) and rejects an empty config
(`Operations must contain exactly one entity but found 0 entities`), so to retire a model, delete
its whole `operationConfig`.

> [!NOTE]
> **Keep the two auto-routing quotas equal.** All three persona products declare `/auto` *and*
> `/auto:*` as separate `operationConfigs`, each with its own quota. `/auto:*` lets Gemini-SDK-style
> clients call `/ai/v1/auto:generateContent`; the UI calls bare `/ai/v1/auto`.
> [products.unit.test.mjs](ui/tests/products.unit.test.mjs) fails unless `/auto` and `/auto:*`
> have **equal** `llmTokenQuota` in every persona product JSON and in `DEFAULT_PRODUCTS`, and the Admin
> Console (`MonetizationManager`) edits quotas by model, so both configs change together.
>
> They are two counters, so a caller can spend the limit on `/auto` **and** again on `/auto:*` in
> the same window. `/auto:*` grants both `/auto:generateContent` and `/auto:streamGenerateContent?alt=sse`.

Enforcement runs in the `LLMTokenLimitFlow` conditional flow, which fires on
`/models/claude-haiku-5-5:generateContent`, on `flow.model == "claude-haiku-5-5"`, or on the regex
`^/models/claude-haiku-4-5.*`. Breaching the limit returns **HTTP 429**.

**Threshold alert before the 429.**
[JS-TokenQuotaThreshold.xml](apigee/proxies/ai-gateway-v1/apiproxy/policies/JS-TokenQuotaThreshold.xml)
([TokenQuotaThreshold.js](apigee/proxies/ai-gateway-v1/apiproxy/resources/jsc/TokenQuotaThreshold.js))
runs in PostFlow right after `LTQ-TokenCount`, under the same condition (200 and not cached). It
divides `ratelimit.LTQ-TokenCount.used.count` by the product limit
`verifyapikey.VA-VerifyAPIKey.apiproduct.developer.llmQuota.limit` and sets
`x-gateway-token-quota-status` to `ok` (≤ 50%), `near-threshold` (> 50% and < 100%) or `exhausted`
(≥ 100%), alongside used / limit / percentage / warning headers (see section 6). The threshold is
the policy's `threshold` property (`0.5`). The policy is `continueOnError="true"` and only reports;
it never blocks a call. The Chat Playground shows an amber *Nearing token quota threshold* banner
(rose *Token quota exhausted*) at the top of the chat, driven by the most recent call that carried
the signal, plus a small chip on the message itself, parsed by
[tokenQuota.js](ui/src/utils/tokenQuota.js). Cache hits and errors carry no signal.

**Run the Token Limits demo.** It makes 4 stateless calls (no chat history, `maxOutputTokens: 90`,
~120 tokens each); run them within one minute because the window is rolling. Clicking a later
sub-step directly (e.g. **4. Blocked (429)**) first runs the earlier steps it depends on; the
Semantic Cache **Instant Hit** sub-step likewise seeds first if needed
([scenarioPrereqs.js](ui/src/utils/scenarioPrereqs.js)). In the scenario bar under the prompt
box, click a chip to run its next step; hover for ~0.6 s or click its ▾ to open a picker and
run any step directly:

| Step | Window after the call | Result |
| :--- | :--- | :--- |
| 1 | ~40% | 200, `ok` |
| 2 | ~80% | 200 + `near-threshold` alert |
| 3 | > 100% | 200 + `exhausted` alert. Still admitted: `LTQ-TokenEnforce` is `EnforceOnly` and the counter was under the limit when the request arrived |
| 4 | — | **429** from `LTQ-TokenEnforce` |

Expected values on dev: 117/300 (39%) `ok`, 236/300 (78.7%) `near-threshold`, 361/300 (120.3%)
`exhausted`, then 429. The sequence holds for any per-call size of 100–149 tokens.

> [!IMPORTANT]
> The counter is keyed on `flow.emailId`, the SSO-derived caller identity, **not** on the consumer
> key. Every demo user shares the same `Unified Admin … App` credential, and each person still
> gets their own token window. `LTQ-TokenEnforce` and `LTQ-TokenCount` must declare an
> **identical** `<Identifier>`: they share `common-counter`, and if they differ the quota is no
> longer enforced.

### 4. 💳 Apigee Native Monetization & Prepaid Wallets

- **Cost calculation**: `KVM-GetModelRates` loads the `ai-model-rates` KVM (`rate_card` entry),
  then [CalculateCost.js](apigee/proxies/ai-gateway-v1/apiproxy/resources/jsc/CalculateCost.js)
  computes `flow.tx_cost_micros`.
- **Wallet deduction**: `QC-DeductBudget` debits the developer wallet, and
  `JS-AuditBudgetAccounting` records the outcome in `flow.budget_status`.
  `MLC-EnforceMonetizationLimits` gates the request on the way in with a 403.

- **Budget enforcement**: `QC-EnforceBudgetLimit` checks the counter on the way in and
  `RF-BudgetExceeded` returns **HTTP 429 `RESOURCE_EXHAUSTED`** when it is exhausted.

  > [!IMPORTANT]
  > `QC-EnforceBudgetLimit` is `continueOnError="true"`, so its raw
  > `policies.ratelimit.QuotaViolation` never reaches the client; `RF-BudgetExceeded` raises the
  > 429 in the gateway's standard error envelope. **Removing `RF-BudgetExceeded` disables budget
  > enforcement.** Its condition is
  > `ratelimit.<policy>.failed = true and ratelimit.<policy>.exceed.count > 0`; there is no
  > `ratelimit.<policy>.exceeded` variable.
- **Prepaid provisioning**: [provision_unified_credentials.py](apigee/scripts/provision_unified_credentials.py)
  sets `billingType: PREPAID` and credits a **$20 USD** starting balance for the configured demo developer
  (UI self-service auto-registration via `/api/me/onboard` is commented out by default; see
  [First-run developer onboarding](#first-run-developer-onboarding)).
- **Rate plans & attribution**: available through the `/api/monetization/*` endpoints
  (rate plans, subscriptions, attributions, credit, config).

### 5. ⚡ Cache (Vertex AI Vector Search)

[SCL-Semantic-Cache-Lookup.xml](apigee/proxies/ai-gateway-v1/apiproxy/policies/SCL-Semantic-Cache-Lookup.xml)
embeds `flow.cacheKey` with Vertex AI `text-embedding-005` and queries a Vertex AI Vector Search index
endpoint (`DeployedIndexID: semantic_cache`) with a similarity **threshold of 0.95**.
`AM-SetCacheHitExpected` constructs `flow.cacheKey` as
`[product={apiproduct.name} route={proxy.pathsuffix} sys={flow.sys_tag}] {flow.userPrompt}`, isolating
cached entries across persona products, routes and `systemInstruction` hashes (`flow.sys_tag`, computed by
`ExtractPromptAndModel.js`). `SMR-SanitizeModelResponse` runs before `SCP-Semantic-Cache-Populate` in the
response PostFlow so only sanitized model responses are stored.

Caching is **opt-in per request**: lookup and population run only when the `use-cache` or `x-use-cache`
header is `true` and no tools are declared (`flow.has_tools != "true"`). On a hit, `flow.cached` is `"true"`,
which skips `QC-DeductBudget` and `LTQ-TokenCount`, so a cache hit costs no tokens and no wallet balance.

`KVM-GetModelRates` and `JS-CalculateCost` still run on a hit (they are gated on
`response.status.code = 200` alone), so a cached response carries `x-gateway-cost-tier`.
`CalculateCost.js` sets the cost to zero on a hit. A hit reports `x-gateway-budget-status: skipped_cached`.

### 6. 📡 `x-gateway-*` Trace Telemetry Contract

Every gateway response carries a block of trace headers set by
[AM-SetResponseHeaders.xml](apigee/proxies/ai-gateway-v1/apiproxy/policies/AM-SetResponseHeaders.xml).
The UI trace inspector, the analytics dashboard and the live test suite all read these headers;
do not rename or drop them.

| Header | Source variable | Meaning |
| :--- | :--- | :--- |
| `x-gateway-model` | `flow.target_model` | Model actually invoked upstream |
| `x-gateway-provider` | `flow.target_provider` | `google` or `anthropic`; also selects the Vertex target |
| `x-auto-routed` | `flow.autoRouted` | Whether `AutoRouting.js` chose the model |
| `x-gateway-category` | `flow.routerCategory` | Category the router model returned: `coding` / `deep_reasoning` / `simple` / `general`. Empty when the classifier was skipped or failed |
| `x-gateway-router-category` | `flow.routerCategory` | Alias of the above; the UI trace inspector and the analytics dashboard read either name |
| `x-gateway-cost-tier` | `flow.costTier` | `low` / `medium` / `high` routing classification |
| `x-gateway-cost-usd` | `flow.tx_cost_usd` | Computed request cost |
| `x-gateway-currency` | *(literal `USD`)* | Currency for the cost fields |
| `x-gateway-cached` | `flow.cached` | `"true"` on a semantic cache hit |
| `x-gateway-cache-status` | `flow.cacheStatus` | Cache lookup outcome detail |
| `x-gateway-prompt-tokens` | `flow.promptTokenCount` | Input tokens |
| `x-gateway-completion-tokens` | `flow.candidatesTokenCount` | Output tokens |
| `x-gateway-total-tokens` | `flow.totalTokenCount` | Total tokens, and the quota-counted figure |
| `x-gateway-token-quota-used` | `flow.token_quota_used` | Tokens counted in the current LLM-quota window, this response included |
| `x-gateway-token-quota-limit` | `flow.token_quota_limit` | The product's `llmTokenQuota` limit for the operation |
| `x-gateway-token-quota-used-pct` | `flow.token_quota_used_pct` | Used / limit as a percentage, one decimal place |
| `x-gateway-token-quota-threshold-pct` | `flow.token_quota_threshold_pct` | Alert threshold (`50`) |
| `x-gateway-token-quota-status` | `flow.token_quota_status` | `ok` / `near-threshold` / `exhausted`, set by `JS-TokenQuotaThreshold` |
| `x-gateway-token-quota-warning` | `flow.token_quota_warning` | Human-readable warning; empty when `ok` |
| `x-gateway-budget-status` | `flow.budget_status` | Budget accounting outcome; see below |
| `x-gateway-budget-used-usd` | `flow.budget_used_usd` | Developer spend recorded this interval |
| `x-gateway-budget-limit-usd` | `flow.budget_limit_usd` | Budget cap the counter is measured against |
| `x-gateway-monetization-status` | `mint.limitscheck.status_message` | Monetization limit-check verdict |
| `x-gateway-prepaid-balance` | `mint.limitscheck.prepaid_developer_balance` | Wallet balance at check time |
| `x-gateway-prepaid-currency` | `mint.limitscheck.prepaid_developer_currency` | Wallet currency |
| `x-gateway-balance-remaining` | `flow.prepaid_balance_remaining` | Balance after this request's deduction |

Budget accounting fails open: `QC-DeductBudget` does not raise its own faults, and a
`JS-CalculateCost` failure skips the deduction without a fault. Use `x-gateway-budget-status` to
see the outcome. [AuditBudgetAccounting.js](apigee/proxies/ai-gateway-v1/apiproxy/resources/jsc/AuditBudgetAccounting.js)
runs after every deduction and sets it:

| Value | Meaning |
| :--- | :--- |
| `ok` | Cost computed, counter incremented |
| `skipped_cached` | Semantic cache hit; not charged |
| `skipped_no_cost` | **Silent failure**: costing produced no weight |
| `skipped_not_run` | Step condition matched nothing, or policy disabled |
| `violation` | Quota raised, but the spend *was* recorded; cap now crossed |
| `error` | **Silent failure**: quota faulted before counting; spend lost |

The same values are logged to Cloud Logging as `budgetStatus`; set alerts on that field.

The header policy runs with `continueOnError="true"` and `<IgnoreUnresolvedVariables>true</IgnoreUnresolvedVariables>`,
so an unset variable yields an absent or empty header. Treat every header as optional. On a cache
hit the cost and token variables are not populated; branch on `x-gateway-cached`.

### 7. 🛠️ Native MCP Server & Tools Governance

The `mcp` proxy (`/mcp`, Customer Service / Business Insights / Enterprise tools) governs JSON-RPC 2.0 `tools/list` and
`tools/call` traffic. Create, edit and deploy it in the Apigee UI; its source is not in this repo,
and deploying a repo bundle over it overwrites the UI-managed configuration.
[deploy_proxy.sh](apigee/scripts/deploy_proxy.sh) refuses `--proxy mcp`, and
[proxybundle.unit.test.mjs](ui/tests/proxybundle.unit.test.mjs) fails if `apigee/proxies/mcp`
exists.

Authorization is expressed as **per-operation entries in the API product**, so a persona can only
invoke the tools its product lists:

| Product | Operations | Quotas |
| :--- | :--- | :--- |
| [Customer Service Tools MCP](apigee/products/customer_service_tools_mcp.json) | `tools/list`, `tools/call/searchCustomers`, `getCustomer`, `listCustomerOrders`, `getOrderStatus`, `getProductPrice`, `createSupportCase`, `issueRefund` | `tools/list` 10/min · lookups 20/min each · `createSupportCase` 10/min · `issueRefund` 5/min |
| [Business Insights Tools MCP](apigee/products/business_insights_tools_mcp.json) | `tools/list`, `tools/call/getRevenueTrends`, `getSupportMetrics`, `getChurnRisk`, `getProductMargins`, `runForecast` | `tools/list` 10/min · insights 20/min each · `runForecast` **2/min** |
| [Enterprise Tools MCP](apigee/products/enterprise_tools_mcp.json) | all 12 tools above (same quotas) | per-operation |

The products are created by
[provision_business_products.py](apigee/scripts/provision_business_products.py) and synced by
`provision_unified_credentials.py`. **Customer Service Tools MCP** is attached to the Unified Sales
App (Customer Support & Sales, 7 tools); **Business Insights Tools MCP** to the Unified Loans App
(Analysts & Knowledge Workers, 5 tools); the Engineering & IT key sees all 12 tools.
A call without a key fails with **401** `FailedToResolveAPIKey`; a tool outside the
caller's product (a Support & Sales key calling `getProductMargins`, an Analyst key calling
`getCustomer`) fails with **401** `InvalidApiKeyForGivenResource`. A third `runForecast` in a
minute returns **429**.

The MCP tools are REST APIs converted to MCP by Apigee: they were added in the Apigee UI
(**Add tool**) to the prod `mcp` proxy from the OpenAPI specs that API hub syncs from the REST
proxies below. The dev `mcp-dev` proxy carries no governance policies, so test MCP governance in
prod. POST tools take their JSON body under an argument named `<operationId>Body`
(`issueRefundBody`, `createSupportCaseBody`, `runForecastBody`); flat arguments return JSON-RPC
**-32602**.

#### Customer Service & Business Insights backends

The demo scenario is generic: *your customers*. Two private REST services run on Cloud Run
(project `your-gcp-project`, region `asia-southeast1`, `--no-allow-unauthenticated`; only the Apigee
service account `ai-client@your-gcp-project.iam.gserviceaccount.com` can invoke them). Both are built
from one image in [services/](services), selected by the `SERVICE` env var, over deterministic seed
data ([seed.js](services/shared/seed.js): 150 customers, 1500 orders, 12 products, 500 cases;
demo "today" is 2026-09-25).

| Cloud Run service | Apigee REST proxy | Base path | Spec |
| :--- | :--- | :--- | :--- |
| `customer-service-api` | [customer-service-v1](apigee/proxies/customer-service-v1) | `/customer-service/v1` | [customer-service.yaml](apigee/specs/customer-service.yaml) |
| `business-insights-api` | [business-insights-v1](apigee/proxies/business-insights-v1) | `/business-insights/v1` | [business-insights.yaml](apigee/specs/business-insights.yaml): aggregated data only, no individual customer data |

Each proxy runs PreFlow `CORS` → `KVM-GetConfig` → `JS-CheckCaller` → `RF-NotInternal` →
`SA-Protect` (spike arrest), then one conditional flow per tool starting with
`OAS-ValidateRequest` (the spec is bundled as `resources/oas/*.yaml`, and API hub syncs it from the
proxy); unknown paths return **404**. The target PreFlow runs `AM-RemoveClientAuth`, which strips
`Authorization`, `X-Serverless-Authorization`, `X-Goog-IAP-JWT-Assertion`, `x-api-key` and `x-apikey`,
then authenticates to Cloud Run with `GoogleIDToken`. `ML-CloudLogging` writes to Cloud Logging.

- **Private-API check**: `RF-NotInternal` returns **403** `NOT_INTERNAL` unless the call comes
  from the Apigee MCP server, recognised by the internal hops Google infrastructure appends to
  `X-Forwarded-For` after the external load balancer, or from an allowed Apigee NAT IP configured in KVM.
- **Refund business rule**: `issueRefund` over **$50** is refused at the REST proxy with **403**
  `REFUND_LIMIT` ("Refunds over $50 need supervisor approval") before the backend, for caller
  keys on the **Customer Service Tools MCP** product (KVM `refund.limitedProducts`; the MCP server
  forwards the caller's `x-apikey`, which `AE-CallerKey` resolves). The all-tools Enterprise Tools
  MCP product is not limited. $50 or less is approved. Via MCP it arrives as HTTP 403 with JSON-RPC
  `result.isError=true`.
- **Config**: encrypted per-env KVM `customer-tools-config`: `refund.maxAmount=50`,
  `refund.limitedProducts=Customer Service Tools MCP`,
  `internal.allowedIps` (NAT IPs), `internal.enforce=true`.

| Script | Purpose |
| :--- | :--- |
| [gen_business_proxies.py](apigee/scripts/gen_business_proxies.py) `<cs-url> <bi-url> [--prod-first]` | Generates both REST proxy bundles |
| [deploy_business_proxies.sh](apigee/scripts/deploy_business_proxies.sh) `<env> [enforce]` | Deploys them to an environment |
| [test_business_apis.sh](apigee/scripts/test_business_apis.sh) | Tests the REST proxies |
| [provision_business_products.py](apigee/scripts/provision_business_products.py) | Creates the MCP tool products |

**Demo story.** Customer Jane Doe (`CUST-1001`, Gold) says order `ORD-1042` is late ($144,
Delayed). The support agent checks the order, logs a case and offers a $30 goodwill refund
(approved); a $120 refund is blocked by the $50 rule. The analyst sees last-30-day CSAT 3.2 vs 4.1
before, with "Late delivery" the top issue, checks churn risk, and finds margins confidential
(Support can't see them) and forecasts rate limited.

**In the UI.** The MCP Tools tab's presets walk this story: *Check Order ORD-1042*,
*Customer Profile CUST-1001*, *Log Support Case*, *Refund $30* (approved), *Refund $120*
(403 `REFUND_LIMIT`), *Support Metrics 30 days*, *Churn Risk by Cohort*, *Product Margin
(confidential)* and *Forecast Burst (Quota 429)*.

*Try a task* opens with a numbered flow for the selected persona: two tasks that work, one the
gateway stops, then one more. Each chip carries its expected outcome (Works / Blocked / Limit;
200 / Denied / 429 for Engineering & IT). The rest of the presets follow in catalog order
(`MCP_PERSONA_FLOWS` in [mcpFlows.js](ui/src/utils/mcpFlows.js), re-exported by
[defaultSettings.ts](ui/src/services/defaultSettings.ts)):

| # | Customer Support & Sales | Analysts & Knowledge Workers | Engineering & IT |
| :--- | :--- | :--- | :--- |
| 1 | Where is order 1042? (200) | Why is CSAT dropping? (200) | Order status (200) |
| 2 | $30 goodwill refund (200) | Smart Hub margin (200) | Refund $30 (200) |
| 3 | $120 refund (403 `REFUND_LIMIT`) | Look up a customer (401, not on their product) | Forecast burst (429) |
| 4 | Support trends this month (401, analyst-only) | Revenue forecast (429 on the 3rd call in a minute) | Refund $120 (200, no limit on the all-tools product) |

Object arguments (`issueRefundBody`, `createSupportCaseBody`, `runForecastBody`) are shown as
sub-fields, enums as dropdowns, and blank optional fields are left out of the call so they pass
the proxy's OpenAPI validation.

**Demo data reset.** The Customer Service API keeps its seed data in memory, and the flows change
it (the $30 refund lowers ORD-1042's refundable balance; *Log Support Case* adds a case). The UI
restores the seed data through `POST /api/demo/reset`
([demoReset.js](ui/server/demoReset.js)) from the
**Reset Demo Data** button (*Start fresh* in business voices) next to *Refresh Tools* on the MCP
tab. The server calls the backend's
`/admin/reset` directly (it is not exposed through Apigee) with a Google ID token: the Cloud Run
metadata server's token for `apigee-ui-mgmt-sa` in prod (it holds `roles/run.invoker` on
`customer-service-api`), or `gcloud auth print-identity-token` locally.

Each call is traced through **01 API Key Check → 02 Tools Filter → 03 Rate Limit → 04 MCP Call →
05 JSON-RPC → REST** (step 05 applies only to REST APIs converted and hosted as MCP by Apigee;
third-party MCP servers skip it). The refund limit shows as an amber
business-rule stop after step 05, not as a Tools Filter denial.

### Entitlement tiers: what the products grant

Every grant is listed per model. There are no `model="*"` entitlements and no `**` resource
globs. Each model gets a single gateway-shaped resource:

```
/models/<model>:*
```

| Product | Models | Resources | Token quota |
| :--- | :--- | :--- | :--- |
| **[Engineering & IT](apigee/products/engineering_and_it.json)** | `auto`, `gemini-3.5-flash-lite`, `gemini-4-hydrogen`, `gemini-4-carbon`, `claude-haiku-5-5`, `gemini-4-argon`, `gemini-4-neon`, `claude-opus-5-5` — **8** | 9 `operationConfigs` (`auto` has two) | 10000 / min · `auto` → 100000 / min · `claude-haiku-5-5` → **300 / min** |
| **[Analysts & Knowledge Workers](apigee/products/analysts_and_knowledge_workers.json)** | `auto`, `gemini-4-argon`, `gemini-3.5-flash-lite`, `gemini-4-hydrogen`, `gemini-4-neon` — **5** (no Carbon, no Opus, no Haiku) | 6 `operationConfigs` (`auto` has two) | 5000 / min · `auto` → 60000 / min |
| **[Customer Support & Sales](apigee/products/customer_support_and_sales.json)** | `auto`, `gemini-3.5-flash-lite`, `gemini-4-hydrogen`, `claude-haiku-5-5` — **4** | 5 `operationConfigs` (`auto` has two) | 2000 / min · `auto` → 40000 / 2 min · `claude-haiku-5-5` → **300 / min** |

`auto` is granted as **an exact resource plus a verb-suffix resource** in all three persona products, as two
separate `operationConfigs` with equal quotas:

```
/auto
/auto:*
```

When writing resources, note that Apigee's `*` matches within a single path segment and requires
**at least one character**: `/auto*` does **not** match a bare `/auto`, so grant `/auto` as its own
exact resource. Use `:*` after a model name, not a bare trailing `*`: `/models/gemini-2.5-flash*`
also matches `gemini-2.5-flash-lite`, whereas `:*` only absorbs the `:generateContent` /
`:streamGenerateContent` suffix.

Both `/auto:generateContent` and `/auto:streamGenerateContent?alt=sse` are entitled by `/auto:*` and supported via Apigee `EventFlow`.

`AutoRoutingFlow` matches `proxy.pathsuffix MatchesPath "/auto*"` or the regex `^/auto.*`, so it
serves both bare `/auto` (what the UI calls) and `/auto:generateContent`.
`/models/auto` is not entitled by any product and is rejected with **400** at
`OAS-ValidateRequest`, because the path is absent from the OpenAPI spec.

> [!NOTE]
> Customer Support & Sales **does** include `claude-haiku-5-5`. It does **not** list
> `gemini-4-argon`, `gemini-4-neon`, `gemini-4-carbon`, or `claude-opus-5-5`, so direct calls to those models with a Customer
> Support & Sales key are rejected by `VA-VerifyAPIKey`. Analysts & Knowledge Workers grants
> `gemini-4-argon` and `gemini-4-neon` but neither `claude-haiku-5-5`, `claude-opus-5-5`, nor `gemini-4-carbon`; only Engineering & IT grants Carbon and Opus. All three products use
> `llmOperationGroup.operationConfigs[].llmTokenQuota` with exactly one `llmOperation` per config;
> none uses the classic product `quota` field. The 300 tokens/min `claude-haiku-5-5` demo cap
> applies in **every** product that grants Haiku (Engineering & IT, Customer Support & Sales).

`gemini-2.5-pro` is not entitled in any product. Requests for it, even with an Engineering & IT
key, get **HTTP 401** at `VA-VerifyAPIKey` before any upstream call. Use it in the
"Restricted Model" demo scenario to show an entitlement rejection.

---

### 8. 📜 Full Audit Logs

Every governed call is written to Cloud Logging by
[`ML-CloudLogging`](apigee/proxies/ai-gateway-v1/apiproxy/policies/ML-CloudLogging.xml)
at `projects/your-gcp-project/logs/apigee`. The policy sits in **`PostClientFlow`**, which runs after
the response is flushed **and also on faults**, so successful, blocked and failed calls are
all captured.

Each record carries the identity (`userEmail`), the resolved `model` and path-derived
`requestedModel`, `targetProvider`, `autoRouted`, `cached`, `costUsd`, token counts, the full
`prompt` and `response`, plus `faultName` / `errorMessage`.

In the UI, the **Model Consumption Ledger** (Analytics & Cost) has a **View logs** link on every
`(user, model)` row. It opens a per-call table (timestamp, status, request, response, tokens, cost
and auto-routed / cached flags) with an **Open in Cloud Logging** deep link. Expand a row to see
the untruncated request and response.

The window selector offers `1h / 24h / 7d / 30d` and **opens on the range selected on the
Analytics & Cost tab** (`24h` by default), so the drill-down covers the same period as the
ledger row. Changing it inside the modal does not change the dashboard.

| Piece | Location |
| :--- | :--- |
| Log policy | [`ML-CloudLogging.xml`](apigee/proxies/ai-gateway-v1/apiproxy/policies/ML-CloudLogging.xml) |
| Response-text extraction | [`EV-ModelResponse.xml`](apigee/proxies/ai-gateway-v1/apiproxy/policies/EV-ModelResponse.xml) |
| Read API | `GET /api/logs/calls` in [`server.js`](ui/server.js) |
| UI | [`CallLogsModal.tsx`](ui/src/components/CallLogsModal.tsx) |

> [!IMPORTANT]
> Grant the server identity (`apigee-ui-mgmt-sa@your-gcp-project.iam.gserviceaccount.com`)
> `roles/logging.viewer`. The same service account backs both local development and Cloud Run, so a
> single grant covers both.

> [!CAUTION]
> `prompt` and `response` store **full, untruncated** user content in Cloud Logging. Redact or
> drop those two fields before handling real user data.

Model Armor blocks at `SUP-UserPrompt` in PreFlow, *before* the target model is resolved, so such
a record has an empty `model`. Its `requestedModel` holds the model from the path, and the read API
matches **either** field.

---

### 9. 🤖 Ask Apigee: conversational governance

A chat panel docked to the right of the **Admin Console** that reads and changes gateway
configuration in plain English. Every turn goes out through `/ai/v1`, is metered, and shows up in
the demo's analytics alongside user traffic.

**It only changes dev.** `update_dev_product` writes a `(Dev)` clone of a tier, never the
live product; [`assertWritableDevProduct`](ui/server/adminAgentCore.js) enforces this, and a unit
test asserts no `PUT` is ever addressed to a live tier. There is no promote-to-prod path: change
production by raising a pull request against [`apigee/products/`](apigee/products).
`POST /api/admin-agent/promote` returns a `403` that explains this.

| Concern | How it is handled |
| :--- | :--- |
| Blast radius | Writes land on `… (Dev)` clones pinned to `environments: ['dev']`; `assertDevOnlyEnvironments` refuses any write or `environments` change that would attach a clone to `prod` (or to "all environments") |
| Undo | Byte-exact pre-write snapshot per change; `POST /revert` restores it |
| Going live | Pull request against the product JSON; not available to the agent |
| Secrets | The sandbox consumer key never leaves the server; responses pass through `redactSecrets()` |
| Runaway loops | 8 tool rounds and a 45s wall-clock ceiling per turn, and the loop never throws |

**Tools:** `list_products`, `get_product`, `list_guardrails`, `get_rate_card`,
`update_dev_product`, `run_dev_test`, `revert_change`; insights (`query_usage`,
`query_tool_usage`, `search_call_logs`, `explain_failure`); finance (`get_wallet`,
`list_rate_plans`, `topup_wallet`, `update_dev_rate_card`); MCP tool access (`list_mcp_tools`,
`update_dev_tool_access`, `run_dev_tool_test`); proxy bundle inspection & dev policy editing
(`list_proxy_files`, `read_proxy_file`, `update_dev_proxy_policy`); and `consult_skill`.

**User view.** Every non-console tab has an **Ask Apigee** button. That drawer gets only the
insight tools, pinned server-side to the caller's IAP identity, so a user can ask about their own
usage, costs and failed calls and nobody else's.

**Screening and cache switches.** `ai-gateway-v1` reads three optional API product attributes in
[`AM-ResolveGuardrailToggles`](apigee/proxies/ai-gateway-v1/apiproxy/policies/AM-ResolveGuardrailToggles.xml):
`guardrail.modelArmor.prompt`, `guardrail.modelArmor.response` and `guardrail.semanticCache` (`on`|`off`;
missing = `on`). It reports the result in the `x-gateway-guardrails`
response header. Ask Apigee may flip them on `(Dev)` products only (AI CoE / Platform), and:

- **Skills first.** The server refuses a `guardrail.*` change unless `consult_skill` ran in the same
  turn. The cited skill sections are stored on the change record and shown on its card.
  `consult_skill` serves [`ui/server/skillDigest.json`](ui/server/skillDigest.json), a sectioned
  copy of `.gemini/skills`. Regenerate it with
  `npm run gen:skill-digest`; a unit test fails if it is stale.
- **Prove it.** `run_dev_test` with `sourceProduct` uses a per-product test app
  (`ask-apigee-test-<tier>`, bound to that dev product only). The result's `guardrailsCheck`
  compares what the product asks for with what the gateway applied, and the agent may only call
  the change proven when they match.

**MCP tool access.** Each MCP API product is a persona's tool set: `payloadOperationGroup` lists
`tools/call/<tool>` operations, each with its own per-minute quota. Ask Apigee can allow or remove
tools, or change a tool's quota, following
[`tools-gateway-manager`](.gemini/skills/tools-gateway-manager/SKILL.md)
([`mcpGovernance.js`](ui/server/mcpGovernance.js)):

- Writes go only to a `<product> Dev` clone. It is created from the live product on first use, is
  bound to `dev` only, and is auto-approved. `assertWritableMcpDev` refuses anything else. You can
  only add tools that some product already grants on the same MCP server.
- `consult_skill` (`tools-gateway-manager`) must run in the same turn; other skill consults do
  not count. Citations are stored on the change, and revert restores the clone exactly.
- `run_dev_tool_test` calls the tool on the dev gateway with a test app (`ask-apigee-mcp-test-<product>`)
  that holds only the clone. Apigee's `InvalidApiKeyForGivenResource` means **denied**; any backend
  answer means **allowed**. The result reports `matches` against the clone's tool list.

`run_dev_test` fires a real metered prompt at the dev gateway with the sandbox key. Its test card
shows tokens, cost and latency; ordinary chat turns show none.

#### Model

Ask Apigee uses `gemini-3.5-flash-lite`, entitled on **every** tier. On a 403/404 entitlement
failure it falls back to [`AGENT_FALLBACK_MODEL`](ui/server/adminAgentCore.js)
(`gemini-4-hydrogen`). Its system instruction tells it never to guess a model id and to retry
immediately when an error lists the valid values.

#### Endpoints

All under `/api/admin-agent/*`, served by
[`adminAgentService.js`](ui/server/adminAgentService.js):
`GET /sandbox`, `POST /sandbox/provision`, `POST /chat`, `GET /changes`, `POST /revert`,
`POST /test`, and `POST /promote` (always 403).

> [!IMPORTANT]
> The sandbox app's Apigee resource name is `admin-copilot-dev`; its DisplayName is
> *Admin Agent Dev Sandbox*. Do not rename the app: an Apigee app name cannot be edited in place,
> and recreating it orphans the provisioned consumer key.

---

## 📁 Repository Structure

```
.
├── AGENTS.md                              # Subagent persona registry & playbooks
├── GEMINI.md                              # Repository-level agent instructions
├── README.md
├── apigee/
│   ├── apps/                              # Developer apps (2)
│   │   ├── unified_sales_app.json
│   │   └── unified_loans_app.json
│   ├── products/                          # API products (6)
│   │   ├── engineering_and_it.json
│   │   ├── analysts_and_knowledge_workers.json
│   │   ├── customer_support_and_sales.json
│   │   ├── enterprise_tools_mcp.json
│   │   ├── customer_service_tools_mcp.json
│   │   └── business_insights_tools_mcp.json
│   ├── proxies/
│   │   ├── ai-gateway-v1/                 # PRIMARY AI Gateway
│   │   ├── customer-service-v1/           # Private REST proxy → customer-service-api (generated)
│   │   └── business-insights-v1/          # Private REST proxy → business-insights-api (generated)
│   │   #   (no mcp/: the native MCP Tools Gateway is managed in the Apigee UI)
│   ├── specs/                             # Canonical OpenAPI specs for the REST proxies
│   │   ├── customer-service.yaml
│   │   └── business-insights.yaml
│   ├── scripts/
│   │   ├── deploy_all.sh                  deploy_proxy.sh      package_bundle.sh
│   │   ├── provision_unified_credentials.py / .sh
│   │   ├── provision_business_products.py # Customer Service / Business Insights Tools MCP products
│   │   ├── gen_business_proxies.py        deploy_business_proxies.sh  test_business_apis.sh
│   │   ├── generate_demo_traffic.py       # Synthetic analytics/monetization traffic generator
│   │   ├── sync_rate_card.sh              check_product_docs.py
│   │   ├── test_autorouting.sh            test_token_limit.sh
│   │   └── validate_bundle.py
│   └── templates/ai-gateway/              # Helm-style policy templates (YAML)
├── docs/
│   ├── best_practices_guide.md
│   ├── cloud_run_iap_deployment_guide.md
│   ├── demo_script.md                     # Presenter talk track for the live demo
│   └── unified_credentials_and_products_reference.md
├── scripts/
│   ├── bootstrap.sh / bootstrap.ps1       # End-to-end GCP + Apigee + Cloud Run setup (macOS/Linux & Windows)
│   ├── provision_apigee.sh / .ps1         # Conditional Apigee X installer (Terraform or gcloud+REST fallback)
│   ├── check_public.sh                    # Secret and public-hygiene verifier
│   └── lib/                               # Shared shell & Python config loaders
├── terraform/                             # Apigee X foundation (PSC HTTPS LB, PAYG Intermediate, Analytics)
│   ├── apigee.tf  routing.tf  apis.tf
│   └── variables.tf  outputs.tf  versions.tf
├── services/                              # Cloud Run REST backends (one image, SERVICE env var)
│   ├── Dockerfile
│   ├── customer-service.js                # customer-service-api
│   ├── business-insights.js               # business-insights-api (aggregates only)
│   ├── shared/seed.js                     # Deterministic seed data
│   └── tests/services.test.js
└── ui/                                    # React 18 + Vite 5 + Tailwind demo studio
    ├── Dockerfile                         # node:20-alpine, serves dist/ via server.js
    ├── server.js                          # Production Node server: static + /api/* + reverse proxy
    ├── server/                            # Server-side modules (COPYed by Dockerfile)
    │   ├── adminAgentCore.js              # Ask Apigee pure logic: guards, diffs, tool loop
    │   ├── adminAgentService.js           # Ask Apigee Apigee/gateway I/O + /api/admin-agent/*
    │   ├── proxyBundles.js                # Ask Apigee proxy bundle inspection + dev policy edits
    │   ├── consoleEnv.js                  # Dev sandbox vs read-only Prod mapping + diffs
    │   ├── mcpGovernance.js               # MCP product Dev clone governance
    │   ├── guardrailCatalog.js            # Policy control catalogue loader
    │   ├── guardrailCatalog.json          # Generated catalogue (read from disk at runtime)
    │   └── generateGuardrailCatalog.js    # Regenerates the JSON from guardrailPolicies.ts
    ├── vite.config.ts                     # Dev server (port 3000) + dev-only /api/* middleware
    ├── index.html                         # <title>AI &amp; Tools Gateway - Live Playground</title>
    ├── package.json
    ├── public/{apigee-color.svg, env-config.js}
    ├── tests/
    │   ├── *.unit.test.mjs                # Offline unit suites (npm test)
    │   ├── gateway-live.test.mjs          # Live integration suite (prod only)
    │   └── adminagent.live.test.mjs       # Live Ask Apigee turn (spends money)
    └── src/
        ├── App.tsx                        # Root app, tab routing, SSO bootstrap
        ├── main.tsx  index.css  vite-env.d.ts
        ├── types/index.ts
        ├── components/
        │   ├── AdminAgentPanel.tsx        AnalyticsDashboard.tsx ApigeeLogo.tsx
        │   ├── ArchitectureBlueprintModal.tsx  AgentFlowDiagram.tsx  CallLogsModal.tsx
        │   ├── ChatPlayground.tsx         DeveloperOnboardingModal.tsx  DonutPieChart.tsx
        │   ├── EnvCompareModal.tsx        GatewaySettingsModal.tsx  GatewayTraceViewer.tsx
        │   ├── GuardrailsPoliciesView.tsx McpPlayground.tsx     McpTraceViewer.tsx
        │   ├── MonetizationManager.tsx    Navbar.tsx            PersonaSelect.tsx
        │   └── ProviderLogos.tsx          ToolsAnalytics.tsx
        └── services/
            ├── api.ts                     # Management/identity client (/api/me, /api/monetization/*)
            ├── apigeeClient.ts            # AI Gateway REST client
            ├── defaultSettings.ts
            └── mcpClient.ts               # JSON-RPC 2.0 tool protocol client
```

### UI navigation

[Navbar.tsx](ui/src/components/Navbar.tsx) renders four primary tabs: **AI Models**,
**MCP Tools**, **Analytics & Cost**, and **Admin Console**, plus an
**Architecture** button.

**Admin Console** (Engineering & IT view only) hosts AI Products, MCP Products, Developer Wallets, Token Pricing, Rate Plans,
**Guardrails & Policies**, and the docked **Ask Apigee** panel.

- A **Dev / Prod** toggle shows either the Dev sandbox products (`Engineering and IT Dev`,
  `Analysts and Knowledge Workers Dev`, `Customer Support and Sales Dev`, plus MCP `<name> Dev` clones) and dev rate card, which
  are editable, or the live Prod config, which is **read-only**: saving there explains that prod
  changes go through a pull request, and the server refuses prod writes with 403 `prod_read_only`
  ([consoleEnv.js](ui/server/consoleEnv.js)).
- **Compare Dev ↔ Prod** ([EnvCompareModal.tsx](ui/src/components/EnvCompareModal.tsx)) lists
  model, quota, MCP tool, attribute and rate-card differences, so you can review Ask Apigee changes before
  raising a PR.

**Architecture** opens [ArchitectureBlueprintModal.tsx](ui/src/components/ArchitectureBlueprintModal.tsx),
an interactive reference diagram with three views:

- **Solution Overview** (the default): an animated walkthrough
  ([AgentFlowDiagram.tsx](ui/src/components/AgentFlowDiagram.tsx)) of one agent loop: User →
  Agent → AI Gateway (policy chips light up) → Vertex AI returns a tool call → Agent → MCP Gateway
  → REST API → tool result back through the AI Gateway → final answer to the user.
- **AI Gateway Flow** and **MCP Tools Flow**: clickable policy XML inspection and live trace
  status correlation.

Every tested request in `ChatPlayground` (`Target URL:`) and `McpTraceViewer` (`JSON-RPC 2.0`) has
a **`Request Flow`** button that opens the modal in **`⚡ Tested Request Flow`** mode. The pipeline
diagram stops at the policy that ended the request (e.g. red perimeter block at Prompt
Sanitization, or green short-circuit at Semantic Cache HIT) and omits the skipped downstream
stages. The "why it stopped" explanation renders as a white callout next to the stopped step.

**Analytics & Cost** has a **Prod / Dev** environment toggle (dev analytics is enabled) next to
the 24H/7D/30D range, and two sections:

- **AI Gateway**: model traffic from [AnalyticsDashboard.tsx](ui/src/components/AnalyticsDashboard.tsx).
  The Smart Routing audit badge reads **"Saved up to $X"**: real prompt/completion tokens priced at
  the most expensive model on the env's rate card, minus actual cost
  ([routingSavings.js](ui/src/utils/routingSavings.js)).
- **Tools Gateway**: MCP traffic from [ToolsAnalytics.tsx](ui/src/components/ToolsAnalytics.tsx) via
  `/api/analytics/tools-stats` ([toolsAnalytics.js](ui/server/toolsAnalytics.js)): tool calls, allowed /
  denied (401/403) / rejected (400) / throttled (429), latency, per tool server (`mcp`) and per caller.
  Admins get the same **user filter** as AI Gateway (real users via `developer_email`; Sales/Loans shown
  as personas); the choice is shared between both sections. **Tools Used** and **Tool Call Logs** come
  from `/api/logs/tools` ([toolLogs.js](ui/server/toolLogs.js)), which reads the MCP proxy's
  `ML-CloudLogging` entries in Cloud Logging and parses the JSON-RPC bodies into per-tool counts, errors,
  latency and an expandable request/response log.

### First-run developer onboarding

> [!NOTE]
> **Disabled (commented out) by default:** User auto-registration, app auto-creation, initial wallet top-up, and rate-plan auto-subscription in [server.js](ui/server.js), [vite.config.ts](ui/vite.config.ts), and [App.tsx](ui/src/App.tsx) are commented out so visitors opening the UI are **not** registered as Apigee developers. `/api/me` performs strictly read-only credential lookups (falling back to `DEMO_ADMIN_EMAIL`'s provisioned apps), while `/api/me/onboard` returns `403`. Uncomment those blocks if you want interactive self-service onboarding enabled.

When enabled, `provisionUserDeveloperAndApp` is called from `/api/me` with `allowCreate: false`,
so when the Management API returns 404 for the signed-in email the server responds with
`needsOnboarding: true` plus a suggested first/last name derived from the identity token, and creates nothing.

`App.tsx` then shows
[DeveloperOnboardingModal.tsx](ui/src/components/DeveloperOnboardingModal.tsx),
which pre-fills the suggested names, requires a non-empty first name, trims both fields, and uses
`lastName = firstName` when only one name is given. Submitting `POST`s to
[`/api/me/onboard`](ui/server.js#L774-L853), which
runs the same provisioning routine with `allowCreate: true` and the confirmed names. That
single call provisions:

| Step | Result |
| :--- | :--- |
| Developer | Created in org `your-gcp-project` with the confirmed first/last name |
| Developer app | `Unified Admin <username> App`, with its consumer key returned to the client |
| Monetization config | `billingType: PREPAID` (set or corrected) |
| Wallet | **$20.00 USD** starting balance, credited once (skipped if a balance or prior credit exists) |
| Subscriptions | `Engineering and IT PayAsYouGo` rate plan (the primary admin account, `admin@example.com`, is subscribed to all three persona products) |

The response returns `needsOnboarding: false` along with the new keys, and the UI closes the
modal and continues without a reload.

### Balance display precision

Wallet and consumption figures render to **2 decimal places**; hover to see the exact
**6-decimal** value (the `Exact balance: $…` / `Exact consumed: $…` `title` attributes in
[MonetizationManager.tsx](ui/src/components/MonetizationManager.tsx#L788-L809)). A single gateway
call is priced in micro-dollars, so check the tooltip when a tile shows `$0.00`.

---

## 🛠️ Local Development & Setup

### Prerequisites

- **Node.js** v20+ and **npm**
- **Python** 3.10+ (for the Apigee bundle validation and provisioning scripts)
- **gcloud CLI** authenticated against GCP project `your-gcp-project`. The dev server runs
  `gcloud auth print-access-token` and `gcloud auth print-identity-token` for Management API and
  SSO simulation

### npm scripts

All scripts live in [ui/package.json](ui/package.json#L6-L15):

| Script | Command | Purpose |
| :--- | :--- | :--- |
| `npm run dev` | `vite` | Dev server with live `/api/*` middleware |
| `npm run build` | `tsc && vite build` | Type-check then emit `dist/` |
| `npm run preview` | `vite preview` | Preview the built bundle |
| `npm test` | `node --test` over the offline `tests/*.unit.test.mjs` suites | Full offline unit set (incl. guardrail catalog + Ask Apigee) |
| `npm run test:unit` | same file list as `npm test` | Alias of `npm test` |
| `npm run test:autorouting` / `test:cost` / `test:products` / `test:monetization` / `test:bundle` | single suite | Run one offline suite |
| `npm run test:admin-agent` | `adminagent` + `adminagentroutes` unit suites | Ask Apigee only, offline |
| `npm run test:admin-agent:live` | `node --test tests/adminagent.live.test.mjs` | Real metered Ask Apigee turn (spends money) |
| `npm run test:live` | `TEST_ALLOW_PROD=1 node --env-file=.env --test tests/gateway-live.test.mjs` | Live gateway suite — **prod only** |
| `npm run test:live:prod` | identical to `test:live` | Alias |
| `npm run test:all` | unit set `&&` `test:live` | Everything |
| `npm run gen:guardrail-catalog` | `node server/generateGuardrailCatalog.js` | Regenerate `server/guardrailCatalog.json` |
| `npm run docs:presets` | `node scripts/generate_scenario_presets_doc.mjs` | Regenerate the scenario presets doc |

### Running the UI playground locally

```bash
cd ui
npm install
npm run dev
```

The Vite dev server listens on **`http://localhost:3000`** (set in
[vite.config.ts](ui/vite.config.ts#L1590-L1591)).

[vite.config.ts](ui/vite.config.ts) registers dev-only
middleware that mirrors the production endpoints (`/api/me`, `/api/kvm/rates`,
`/api/monetization/{balance,credit,rateplans,subscriptions,config,attributions}`,
`/api/analytics/fleet-stats`, `/api/products`, `/api/products/reset`, `/api/demo/reset`, and `/api/admin-agent/*`,
which mounts the same `server/adminAgentService.js` as `server.js`) plus HTTP proxies for
`/api/ai-dev`, `/api/ai-prod`, `/api/mcp-dev`, and `/api/mcp-prod`. `/api/logs/calls` is
served by `server.js` only.

Build the production bundle before a container build (the Dockerfile copies `dist/`; it does not
build it):

```bash
npm run build
```

### Environment configuration

Copy [ui/.env.example](ui/.env.example) to `ui/.env`:

```bash
cp .env.example .env
```

Recognised keys: `VITE_DEFAULT_ENV`, `VITE_ADMIN_API_KEY`, `VITE_ADMIN_USER_EMAIL`,
`VITE_SALES_API_KEY`, `VITE_SALES_AGENT_EMAIL`, `VITE_LOANS_API_KEY`, `VITE_LOANS_AGENT_EMAIL`,
`VITE_SSO_USER_EMAIL` (also the developer whose admin key Ask Apigee uses). A `.env` file is
**mandatory** for `npm run test:live`, which is invoked with `node --env-file=.env`.

> [!IMPORTANT]
> `npm run test:live` targets **prod only** (the script sets `TEST_ALLOW_PROD=1`); there is no
> `TEST_ENV` switch. Validate with `npm test` + `npm run build`, deploy, then run
> `npm run test:live` against prod. It uses prod quota and budget and seeds the prod semantic cache.

---

## 🧪 Test Suites

Suites live in [ui/tests/](ui/tests). `npm test`
(= `npm run test:unit`) runs every offline unit suite listed in `package.json`: auto-routing, cost,
intent labels, cache analytics/attribution, products, monetization sorting, guardrail catalog,
Apigee proxy-bundle integrity, the token-quota threshold signal (`tokenquota`),
Ask Apigee (`adminagent` + `adminagentroutes`, which spawns `server.js` on port 5473 and
checks `vite.config.ts` parity), and the MCP tab / chat UI (`mcpplayground`: tool-form defaults,
coercion and blank pruning, per-persona *Try a task* flows vs the preset catalog, the scenario
bar step picker, Markdown + code highlighting and raw-HTML escaping, and the demo data reset).
No credentials needed. `npm run test:mcp` runs the last one alone.

To add tests for UI logic, put the logic in a plain `.js` module with `.d.ts` types under
[ui/src/utils/](ui/src/utils) (e.g. `mcpArgs`, `mcpFlows`, `scenarioStepMenu`, `markdownConfig`);
`node --test` cannot import the app's `.ts` files. Add new suite files to the `test` / `test:unit`
scripts in `package.json`, which list files explicitly.

| Suite | File | Command | Network |
| :--- | :--- | :--- | :--- |
| Offline unit set | `tests/*.unit.test.mjs` | `npm test` | Offline |
| Live gateway integration | [gateway-live.test.mjs](ui/tests/gateway-live.test.mjs) | `npm run test:live` | Live Apigee (prod) |
| Ask Apigee live | `adminagent.live.test.mjs` | `npm run test:admin-agent:live` | Live: agent turn on the prod gateway, `run_dev_test` on the dev gateway |

The live suite is organised into four describe blocks:

1. Local Auth & Identity Endpoint (`/api/me`)
2. Apigee AI Gateway — Live Vertex AI (Gemini)
3. Apigee Tools Gateway — Live MCP Backend (`tools/list` with the Customer Service / Business
   Insights tools, per-persona filtering, `getOrderStatus` `ORD-1042`, `getSupportMetrics`, 401 on
   a tool outside the product, 403 `REFUND_LIMIT`)
4. Apigee AI Gateway — Intelligent Auto-Routing (`/auto`)

It first probes `http://localhost:3000/api/me`; if the dev server is up it routes through the local
proxy and takes API keys from the `/api/me` response, otherwise it calls
`https://api.example.com` directly. It retries HTTP 429 responses with
backoff (the `claude-haiku-5-5` quota is 300 tokens/min).

Before any test runs, the suite prints a banner naming the target, the JWT identity, and the source
of each API key. Expected results per target:

| Target | Result |
| :--- | :--- |
| Local proxy (`node server.js` on `:3000`) | **24 pass, 0 fail, 0 skipped** |
| Direct Apigee (no local server) | **20 pass, 0 fail, 4 skipped** |

The 4 skips are expected: they are the tests that need the local proxy (the two `/api/me` checks,
the proxy route check, and the SSO-token test, which gets its token from `/api/me`).

When keys are not supplied via `.env` or `/api/me` the suite discovers them from Apigee with
`gcloud`. Two separate developers are involved, and they are selected independently:

| Variable | Default | Selects |
| :--- | :--- | :--- |
| `APIGEE_ORG` | `your-gcp-project` | Org queried for apps and keys |
| `APIGEE_DEVELOPER` | `VITE_SSO_USER_EMAIL` | Developer owning the **admin** app → `ADMIN_KEY` |
| `APIGEE_PERSONA_DEVELOPER` | `persona.owner@example.com` | Developer owning the **sales/loans** apps (MCP personas only) |

> [!IMPORTANT]
> Use an admin key that belongs to the same developer as the JWT identity. The AI Gateway attributes LLM
> token quota to the JWT email (`flow.emailId`) but developer budget to the key's developer
> (`verifyapikey.VA-VerifyAPIKey.developer.id`); if they differ, the suite still passes but
> measures two different subjects. A duplicate admin app exists under `persona.owner@example.com`, and
> the banner prints a `!!` warning whenever the discovered admin key's developer is not the JWT
> identity. A different developer for the sales/loans keys is expected: those personas belong to
> `APIGEE_PERSONA_DEVELOPER` and are used only for the MCP Gateway demo.

```bash
cd ui
npm run test:unit    # offline, no credentials needed (same as npm test)
npm run test:live    # PROD only; requires ui/.env and gcloud auth — run after a deploy
npm run test:all
```

---

## ☁️ Deployment

### Deployed Cloud Run configuration

| Setting | Value |
| :--- | :--- |
| Service | `apigee-ai-gateway-ui` |
| Region / platform | `asia-southeast1` / managed |
| Project | `your-gcp-project` (number `PROJECT_NUMBER`) |
| Image | `asia-southeast1-docker.pkg.dev/your-gcp-project/cloud-run-source-deploy/apigee-ai-gateway-ui:<git-sha>` (the same image is also tagged `:latest`) |
| Container port | `8080` |
| Base image | `node:20-alpine`, `CMD ["node", "server.js"]` |
| Service account | `apigee-ui-mgmt-sa@your-gcp-project.iam.gserviceaccount.com` (also `roles/run.invoker` on `customer-service-api` for the demo data reset) |
| Ingress | `internal-and-cloud-load-balancing` |
| Auth | `--no-allow-unauthenticated` (IAP-fronted) |
| Resources | 1000m CPU, 512Mi memory, concurrency 80, max scale 100, min scale 0 |
| Labels | `git-sha=<short sha>`: the commit the live revision was built from |

### Build and deploy

Use [deploy_prod.sh](ui/scripts/deploy_prod.sh) from a clean, committed tree (normally `main`):

```bash
ui/scripts/deploy_prod.sh <change-name>     # e.g. ui/scripts/deploy_prod.sh demo-reset
```

It:

1. Refuses to run with uncommitted changes, so the image tag always matches a commit
   (`ALLOW_DIRTY=1` overrides and tags `<sha>-dirty`).
2. Tags the commit prod runs now as `prod-YYYY-MM-DD-pre-<change-name>` (the rollback point, read
   from the live revision's `git-sha` label; pass `LIVE_SHA=<commit>` if the live revision has no
   `git-sha` label) and pushes the tag.
3. Runs `npm run build` and `npm test`.
4. Builds `apigee-ai-gateway-ui:<sha>` with Cloud Build and adds `:latest` to the same image.
5. Deploys `:<sha>` with the full security flag set and the `git-sha` label.
6. Resets the demo data, runs `npm run test:live` (`SKIP_LIVE=1` skips it), then resets again.

Find what is live, and roll back:

```bash
gcloud run services describe apigee-ai-gateway-ui --region asia-southeast1 --project your-gcp-project \
  --format='value(status.latestReadyRevisionName,spec.template.metadata.labels.git-sha)'
# Roll back to an earlier revision (instant, no rebuild)
gcloud run services update-traffic apigee-ai-gateway-ui --to-revisions=<revision>=100 \
  --region asia-southeast1 --project your-gcp-project
```

The manual equivalent of steps 3–5:

```bash
cd ui && npm run build && npm test          # the Dockerfile copies dist/, it does not build it
SHA=$(git rev-parse --short=7 HEAD)
IMG=asia-southeast1-docker.pkg.dev/your-gcp-project/cloud-run-source-deploy/apigee-ai-gateway-ui
gcloud builds submit --tag $IMG:$SHA --project=your-gcp-project .
gcloud artifacts docker tags add $IMG:$SHA $IMG:latest
gcloud run deploy apigee-ai-gateway-ui \
  --image=$IMG:$SHA \
  --region=asia-southeast1 \
  --platform=managed \
  --no-allow-unauthenticated \
  --ingress=internal-and-cloud-load-balancing \
  --service-account=apigee-ui-mgmt-sa@your-gcp-project.iam.gserviceaccount.com \
  --update-labels=git-sha=$SHA \
  --project=your-gcp-project
```

Full load balancer, IAP, DNS and troubleshooting detail lives in
[cloud_run_iap_deployment_guide.md](docs/cloud_run_iap_deployment_guide.md).

### Deploying the Apigee proxies

Bundle packaging, validation and deployment are scripted in
[apigee/scripts/](apigee/scripts):
`package_bundle.sh`, `validate_bundle.py`, `deploy_proxy.sh`, `deploy_all.sh`, plus
`provision_unified_credentials.{sh,py}` for developer/app/product provisioning,
`generate_demo_traffic.py` for seeding demo analytics, and
`test_autorouting.sh` / `test_token_limit.sh` for shell-based smoke tests.
`deploy_proxy.sh --proxy mcp` is refused (exit 1): the `mcp` proxy is managed in the Apigee UI.

[generate_demo_traffic.py](apigee/scripts/generate_demo_traffic.py)
populates Apigee Analytics and Monetization with realistic traffic ahead of a demo. It discovers
every active developer and their approved keys through the Management API via `gcloud`
(provisioning a `Unified Admin <username> App` for any developer without one), sends live
requests across `/auto`, `gemini-3.5-flash-lite`, `gemini-4-argon` and the other catalog models,
then applies immediate micro-dollar wallet adjustments so prepaid balances reflect the consumption
straight away.

```bash
python3 apigee/scripts/generate_demo_traffic.py --requests-per-user 3
```

[test_autorouting.sh](apigee/scripts/test_autorouting.sh)
runs the offline unit suite and, when `ui/.env` exists, the live suite.

[test_token_limit.sh](apigee/scripts/test_token_limit.sh)
exercises the 300 tokens/min demo cap against `/models/claude-haiku-5-5:generateContent` with
the same 4 steps as the UI demo (stateless, `maxOutputTokens: 90`), under a fresh per-run email so
it starts from an empty window. It asserts each status and the `x-gateway-token-quota-status`
header: 200 `ok` → 200 `near-threshold` → 200 `exhausted` → **HTTP 429**. `API_KEY` is a
**required** environment variable: the script prints `ERROR: API_KEY is not set.` and exits `1` if
it is missing. `BASE_URL` and `USER_EMAIL` are optional overrides, and `-v` enables `set -x` tracing.

```bash
export API_KEY=<consumer key>
./apigee/scripts/test_token_limit.sh
```

---

## 📄 License

This repository is licensed under the Apache 2.0 License.
