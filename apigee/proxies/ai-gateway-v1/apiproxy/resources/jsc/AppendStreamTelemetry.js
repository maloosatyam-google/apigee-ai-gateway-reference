// Appends a final `event: gateway-telemetry` SSE frame once `LTQ-TokenCount` has
// incremented the rolling-window token counter on the closing stream event.
//
// In SSE streaming, HTTP response headers are flushed on the initial 200 OK before token
// usage is known. This script evaluates the token-quota threshold (`ratelimit.LTQ-TokenCount.used.count`)
// and budget accounting counters, and emits a final `event: gateway-telemetry` SSE frame so
// SSE-aware clients (like the AI Models playground) populate the exact same cost, token-quota,
// and budget telemetry fields as non-streaming calls, while standard Gemini SSE readers ignore
// non-candidates events.
//
// Apigee JS is Rhino/ES5: no let/const, arrow functions, or template literals.

try {
  function num(name) {
    var raw = context.getVariable(name);
    if (raw === null || raw === undefined || raw === "") { return null; }
    var parsed = parseFloat(String(raw));
    return isFinite(parsed) ? parsed : null;
  }

  // 1. Evaluate LLM token-quota threshold from LTQ-TokenCount (which just ran in EventFlow)
  var used = num("ratelimit.LTQ-TokenCount.used.count");
  var allowed = num("verifyapikey.VA-VerifyAPIKey.apiproduct.developer.llmQuota.limit");
  if (allowed === null) {
    var counterAllowed = num("ratelimit.LTQ-TokenCount.allowed.count");
    if (counterAllowed !== null && counterAllowed < 1e12) { allowed = counterAllowed; }
  }
  if (used !== null && allowed !== null && allowed > 0) {
    var threshold = 0.5;
    var pct = Math.round((used / allowed) * 1000) / 10;
    var qStatus = pct >= 100 ? "exhausted" : (pct > threshold * 100 ? "near-threshold" : "ok");
    context.setVariable("flow.token_quota_used", String(used));
    context.setVariable("flow.token_quota_limit", String(allowed));
    context.setVariable("flow.token_quota_used_pct", String(pct));
    context.setVariable("flow.token_quota_threshold_pct", String(Math.round(threshold * 100)));
    context.setVariable("flow.token_quota_status", qStatus);
    if (qStatus === "near-threshold") {
      context.setVariable("flow.token_quota_warning",
        "Nearing token quota threshold: " + pct + "% of " + allowed + " tokens used in the current window");
    } else if (qStatus === "exhausted") {
      context.setVariable("flow.token_quota_warning",
        "Token quota exhausted: " + pct + "% of " + allowed + " tokens used; further requests will be rejected until the window resets");
    }
  }

  // 2. Evaluate budget accounting counters from QC-EnforceBudgetLimit + current tx_cost_micros
  var enforceUsed = num("ratelimit.QC-EnforceBudgetLimit.used.count");
  var enforceAllowed = num("ratelimit.QC-EnforceBudgetLimit.allowed.count");
  var costMicros = num("flow.tx_cost_micros");
  if (enforceUsed !== null) {
    var totalUsedMicros = enforceUsed + (costMicros !== null ? costMicros : 0);
    context.setVariable("flow.budget_used_usd", (totalUsedMicros / 1000000).toFixed(6));
    context.setVariable("flow.budget_status", "ok");
  }
  if (enforceAllowed !== null) {
    context.setVariable("flow.budget_limit_usd", (enforceAllowed / 1000000).toFixed(6));
  }

  // 3. Emit final `event: gateway-telemetry` SSE frame
  var currentChunk = context.getVariable("response.event.current.content") || "";
  var telemetryPayload = {
    gatewayTelemetry: {
      model: context.getVariable("flow.target_model") || context.getVariable("flow.model") || "",
      provider: context.getVariable("flow.target_provider") || "",
      autoRouted: context.getVariable("flow.autoRouted") || "false",
      routerCategory: context.getVariable("flow.routerCategory") || "",
      routerEngine: context.getVariable("flow.routerEngine") || "",
      routerConfidence: context.getVariable("flow.routerConfidence") || "",
      costUsd: context.getVariable("flow.tx_cost_usd") || "0.000000",
      costTier: context.getVariable("flow.costTier") || "unknown",
      costSource: context.getVariable("flow.cost_source") || "",
      promptTokens: context.getVariable("flow.promptTokenCount") || "0",
      candidatesTokens: context.getVariable("flow.candidatesTokenCount") || "0",
      thoughtsTokens: context.getVariable("flow.thoughtsTokenCount") || "0",
      totalTokens: context.getVariable("flow.totalTokenCount") || "0",
      tokenQuotaUsed: context.getVariable("flow.token_quota_used") || "",
      tokenQuotaLimit: context.getVariable("flow.token_quota_limit") || "",
      tokenQuotaUsedPct: context.getVariable("flow.token_quota_used_pct") || "",
      tokenQuotaThresholdPct: context.getVariable("flow.token_quota_threshold_pct") || "",
      tokenQuotaStatus: context.getVariable("flow.token_quota_status") || "",
      tokenQuotaWarning: context.getVariable("flow.token_quota_warning") || "",
      budgetStatus: context.getVariable("flow.budget_status") || "",
      budgetUsedUsd: context.getVariable("flow.budget_used_usd") || "",
      budgetLimitUsd: context.getVariable("flow.budget_limit_usd") || "",
      prepaidBalance: context.getVariable("mint.limitscheck.prepaid_developer_balance") || "",
      prepaidCurrency: context.getVariable("mint.limitscheck.prepaid_developer_currency") || "USD",
      balanceRemaining: context.getVariable("flow.prepaid_balance_remaining") || ""
    }
  };

  var prefix = String(currentChunk);
  if (prefix && !/\n\n$/.test(prefix)) {
    prefix = prefix.replace(/\s*$/, "\n\n");
  }
  var eventFrame = "event: gateway-telemetry\ndata: " + JSON.stringify(telemetryPayload) + "\n\n";
  context.setVariable("response.event.current.content", prefix + eventFrame);
} catch (e) {
  // Never interrupt stream on telemetry frame append
}
