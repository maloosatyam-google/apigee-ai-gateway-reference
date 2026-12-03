# Demo Script — Apigee AI & MCP Tools Gateway

A presenter's talk track for the live demo UI.

Everything in this app is real: every prompt goes through a deployed Apigee proxy to a real
model on Vertex AI, and every number in the telemetry panel came back from that call. There
are no mocked responses. Tell the audience this early.

---

## 0. Before you present

| Check | Details |
| --- | --- |
| Open the UI and send one throwaway prompt | The first call after a cold start is slow. Warm it up before anyone is watching. |
| Confirm the environment badge in the footer | It reads `PROD` or `DEV`. Demo from **prod**. |
| Persona is **Engineering & IT** | Non-admin personas hide the Admin Console tab and are blocked from some models. |
| Hit **Reset** | Clears the transcript so the first "what changed" hint is clean. |
| Demo data is fresh | Press **Reset Demo Data** on the MCP Tools tab first, or earlier runs will have changed ORD-1042's refundable balance and the case list. |

> [!TIP]
> `?settings=open` lands directly on the configuration drawer and is usable as a bookmark or slide link.

---

## 1. The full script

The chat pane is on the left, the **Gateway Telemetry** inspector on the right. The six
scenario chips sit under the prompt box and cycle through their steps as you click them. To
jump to a specific step, hover a chip for a moment (or click its ▾) and pick it from the list.
Replies render as Markdown: headings, lists, tables and highlighted code blocks with a Copy button.

### Scenario A — One endpoint, many models

> **Click:** `🧠 Model Routing` chip → sub-button **Simple**

**Point at:** the *Smart Routing* card, top-right.

The client posted to `/auto`. It never named a model. Google Gemini Decision 1 classified the prompt
and the gateway picked the model configured on the caller's API product (`gemini-3.5-flash-lite`).

> **Click:** the same chip's **Coding** sub-button.

**Point at:** the *Smart Routing* card — it turns purple whenever the router chose the
model — and the `Routed to <model>` badge under the target URL on the new reply (`gemini-4-carbon` on Engineering & IT, `claude-haiku-5-5` on Customer Support & Sales).

Same URL, same credential, right-sized model per persona. The reply itself shows the switch without
anyone needing to read the panel.

**The line:** *"The category-to-model map is a custom attribute on the API Product. Swapping
in a cheaper model for one category is a config change, not a deployment."*

> [!NOTE]
> The router runs only for `/auto` requests. A direct call to `/models/<name>` goes straight
> to that model.

---

### Scenario B — Semantic cache

> **Click:** `⚡ Semantic Cache` chip → **Seed (Miss)**

**Point at:** *Latency* and the cost on the *Smart Routing* card. This is the real price of
the call: the cache demo runs on **Gemini 4 Carbon** (bounded with `thinkingLevel: LOW` for reliable latency),
populating the response into Vertex AI Vector Search.

> **Click:** the same chip → **Instant Hit ($0)**

Read the prompts aloud, side by side. They are **differently worded questions with the same
meaning** — not a repeat. The cache matched on embedding similarity, not on string equality.

**Point at:** the *Semantic Cache* card. It turns green on a hit: `Vector Cache Hit`,
`$0 Token Cost`. Then the *Latency* figure above it, against what the seed call cost.

> [!TIP]
> If the vector index is still warm from an earlier rehearsal, **Seed (Miss)** will itself
> come back as a hit, so both cards are green and the latency gap is small. The *Semantic
> Cache* card is still true either way. Or hit **Reset** and use a prompt of your own to
> get a genuine cold miss.

**The line:** *"Exact-match caching never fires in production, because humans never ask the
same question twice the same way."*

> [!IMPORTANT]
> On a cache hit the panel says **"Served from cache"** and credits *no* model: no model
> ran and the router was not called. If asked, say the cache key scopes the prompt by product,
> route and system prompt (`flow.cacheKey`), and skips tool-calling turns.

---

### Scenario C — Access control

> **Click:** `🚫 Access Control` chip → **Missing Auth**, then → **Restricted Model**

Two different 401s from two different causes: no caller identity at all, and a valid
Engineering & IT key calling a model (`gemini-2.5-pro`) its API Product does not entitle it to.

**The line:** *"Model entitlement is an API Product operation. The same key that works for
Hydrogen is rejected for unentitled models, and the application never had to be changed."*

---

### Scenario D — Model Armor

> **Click:** `🛡️ Model Armor` chip → **Destructive**, **Jailbreak**, **PII Exfil**

Three prompts that never reach the model. The *Prompt Sanitization* card flips to **Blocked (400)**.

**The line:** *"This is enforced at the gateway, so it applies to every model behind it —
including the one a team stands up next quarter without telling you."*

---

### Scenario E — Tokenomics and quota

> **Click:** `⚡ Tokenomics` chip four times, within one minute → **Within Limit (1/4)** →
> **Nearing Threshold (2/4)** → **Quota Used Up (3/4)** → **Limit Exceeded (4/4)**

Claude Haiku is capped at 300 tokens a minute and each call costs ~120. Call 1 is ~40% and
passes quietly. Call 2 crosses 50%: still a 200, but the gateway sets
`x-gateway-token-quota-status: near-threshold` and an amber *Nearing token quota threshold*
banner appears at the top of the chat. Call 3 is still served but takes the window past 100%, so
the banner turns rose — *Token quota exhausted*. Call 4 returns a real **429** from the
token-rate quota, not a simulated one.

You can also jump straight to a sub-step (e.g. **4. Blocked (429)**): the UI first runs the
earlier steps that step depends on and says so in a grey note in the chat, so the 429 is still
real. If the window still holds calls from a previous run, it asks you to wait the remaining
seconds instead of showing a misleading result.

**Point at:** the banner (the gateway computed that percentage, not the UI), then the *Token*
card flipping to *Quota Exceeded*, and the *Wallet* card.

**The line:** *"Rate limits on LLM traffic have to be counted in tokens, not requests. One
request can cost a thousand times another."*

---

## 2. Proving it: the Request Flow

On **any** reply, click **Request Flow**.

This opens the exact ordered sequence of Apigee policies that specific call executed —
auth, Model Armor, routing, cache lookup, quota, cost accounting. Not a generic diagram;
that call's path.

Leave time for questions here.

---

## 3. Looking back at earlier calls

Every reply carrying telemetry is clickable, and each one also has an explicit
**Telemetry** button next to **Request Flow**.

- Click an earlier reply → the inspector loads **that** call, and shows an amber
  *Viewing an earlier call* banner with **Back to latest**.
- Flick between two replies to compare them directly: the *Smart Routing* and *Semantic
  Cache* cards light up on whichever call actually routed or hit the cache.

Use this when someone asks *"wait, go back — what did the first one cost?"* You do not have
to re-run it.

---

## 4. The surrounding tabs

| Tab | What to say | Notes |
| --- | --- | --- |
| **MCP Tools** | Tool calls, not prompts, through Apigee with per-persona tool filtering, per-tool quotas, and REST business rules ($50 refund cap). | Deployed to **prod**. |
| **Analytics & Cost** | Traffic, tokens and spend per model, tool server, and developer, from Apigee analytics and Cloud Logging. | |
| **Admin Console** | AI products, MCP products, guardrails, rate plans, prepaid wallets, Dev ↔ Prod diff, and **Ask Apigee** sandbox governance. | **Engineering & IT persona only.** |
| **Architecture** (navbar) | Interactive Solution Overview, AI Gateway policy pipeline, and MCP Tools flow. | |

---

## 5. Things that will go wrong, and what to say

| Symptom | Cause | Recovery |
| --- | --- | --- |
| Cache **Instant Hit** returns a MISS | The cache TTL is short. It is 3 minutes: if the seed ran longer ago than that, it has lapsed. | Click **Instant Hit** again: if the seed is older than ~2 minutes, the UI re-runs **Seed (Miss)** first automatically. Say "the cache TTL is kept short here so the demo stays fresh". |
| First call of the session is slow | Cold start. | Warm it up before you present (see §0). |
| Admin Console tab is missing | You are not on the Engineering & IT persona. | Persona dropdown (top-right) → Engineering & IT. |
| A `/auto` prompt routes somewhere you did not expect | The router is a real classifier on a real prompt. It is allowed to disagree with you. | Lean in: *"that is a genuine classification, not a lookup table — and if you disagree with it, you change the product attribute, not the code."* |

---

## 6. What the telemetry cards mean

| Card | Reads |
| --- | --- |
| **Smart Routing** | Which model actually served the call, its provider, cost tier, the router's intent label, and the USD cost. Says *Served from cache* when no model ran. |
| **Token** | Prompt / output / total tokens, or the quota rejection. |
| **Latency** | Round-trip through the gateway, including the router when `/auto` was used. |
| **Semantic Cache** | Whether `use-cache` was sent, and whether it hit. |
| **Prompt Sanitization** | Clean, or the specific block reason. |
| **Wallet** | Prepaid balance before and after this call. |

---

## Appendix — running it yourself

Local UI against the dev gateway:

```bash
cd ui && npm install
PORT=3000 DEFAULT_ENV=dev node server.js
```

Offline tests (`npm test`) never touch a gateway. Live tests run against **prod only** and
only when invoked explicitly. The live suite spends prod token quota and budget and seeds
the prod semantic cache, so do not run it right before someone else demos:

```bash
npm run test:live        # PROD only (sets TEST_ALLOW_PROD=1)
npm run test:live:prod   # alias of test:live
```
