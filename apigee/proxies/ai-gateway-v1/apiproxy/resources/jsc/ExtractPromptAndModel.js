// Extract Prompt and Model from Request Payload for Model Armor & Routing

// The model id the LLM token quota is keyed on. Persona products grant /auto as an
// llmOperation with model "auto", but JS-AutoRouting later overwrites flow.model with
// the routed model (e.g. gemini-3.5-flash-lite). LTQ-TokenCount / LTQ-TokenEnforce
// resolved their limit from {flow.model}, found no matching operation, and failed
// silently (ratelimit.failed=true) - so /auto was never counted or limited. They now
// read flow.quota_model first; direct model paths leave it unset and fall back to
// flow.model.
var pathSuffix = context.getVariable("proxy.pathsuffix") || "";
if (/^\/auto/.test(pathSuffix)) {
  context.setVariable("flow.quota_model", "auto");
}

// Detect Server-Sent Events (SSE) streaming from URI suffix (:streamGenerateContent / :streamRawPredict)
// or ?alt=sse query parameter, and set the upstream method names for Gemini and Anthropic targets.
var altParam = String(context.getVariable("request.queryparam.alt") || "").toLowerCase();
var isStreaming =
  /:streamGenerateContent$/i.test(pathSuffix) ||
  /:streamRawPredict$/i.test(pathSuffix) ||
  altParam === "sse";

context.setVariable("flow.is_streaming", isStreaming ? "true" : "false");
context.setVariable("flow.gemini_method", isStreaming ? "streamGenerateContent?alt=sse" : "generateContent");
context.setVariable("flow.claude_method", isStreaming ? "streamRawPredict" : "rawPredict");

// Normalize flow.model if EV-RequestDetails left a method suffix (e.g. :streamGenerateContent)
var extractedModel = context.getVariable("flow.model");
if (extractedModel && String(extractedModel).indexOf(":") !== -1) {
  context.setVariable("flow.model", String(extractedModel).split(":")[0]);
}

var reqContent = context.getVariable("request.content") || "";
if (reqContent) {
  try {
    var payload = JSON.parse(reqContent);
    var prompt = "";

    // 1. Google Gemini format: contents[].parts[].text
    if (payload.contents && Array.isArray(payload.contents) && payload.contents.length > 0) {
      var lastContent = payload.contents[payload.contents.length - 1];
      if (lastContent && lastContent.parts && Array.isArray(lastContent.parts)) {
        var partsText = [];
        for (var p = 0; p < lastContent.parts.length; p++) {
          if (lastContent.parts[p] && lastContent.parts[p].text) {
            partsText.push(lastContent.parts[p].text);
          }
        }
        prompt = partsText.join(" ");
      }
    }
    // 2. Anthropic Claude / OpenAI format: messages[].content
    else if (payload.messages && Array.isArray(payload.messages) && payload.messages.length > 0) {
      var lastMsg = payload.messages[payload.messages.length - 1];
      if (lastMsg) {
        if (typeof lastMsg.content === "string") {
          prompt = lastMsg.content;
        } else if (Array.isArray(lastMsg.content)) {
          var msgParts = [];
          for (var m = 0; m < lastMsg.content.length; m++) {
            if (lastMsg.content[m] && lastMsg.content[m].text) {
              msgParts.push(lastMsg.content[m].text);
            }
          }
          prompt = msgParts.join(" ");
        }
      }
    }
    // 3. Flat prompt format
    else if (payload.prompt) {
      prompt = (typeof payload.prompt === "string") ? payload.prompt : JSON.stringify(payload.prompt);
    }

    if (payload.tools && Array.isArray(payload.tools) && payload.tools.length > 0) {
      context.setVariable("flow.has_tools", "true");
    }
    if (payload.systemInstruction && payload.systemInstruction.parts && Array.isArray(payload.systemInstruction.parts)) {
      var sysText = "";
      for (var si = 0; si < payload.systemInstruction.parts.length; si++) {
        if (payload.systemInstruction.parts[si] && payload.systemInstruction.parts[si].text) {
          sysText += payload.systemInstruction.parts[si].text;
        }
      }
      if (sysText) {
        var h = 5381;
        for (var ci = 0; ci < sysText.length; ci++) {
          h = ((h << 5) + h) + sysText.charCodeAt(ci);
          h = h & 0x7fffffff;
        }
        context.setVariable("flow.sys_tag", h.toString(16));
      }
    }
    if (prompt) {
      context.setVariable("flow.userPrompt", prompt);
    }
    if (payload.model) {
      context.setVariable("flow.payloadModel", payload.model);
      var currentModel = context.getVariable("flow.model");
      if (!currentModel) {
        context.setVariable("flow.model", payload.model);
      }
      var currentTargetModel = context.getVariable("flow.target_model");
      if (!currentTargetModel) {
        context.setVariable("flow.target_model", payload.model);
      }
    }
  } catch (e) {
    // Non-JSON or parsing error; continue flow
  }
}

