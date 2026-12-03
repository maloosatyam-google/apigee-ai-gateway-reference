// Processes each Server-Sent Event (SSE) chunk inside TargetEndpoint EventFlow.
//
// Responsibilities:
// 1. Parses all `data:` JSON frames in `response.event.current.content`.
// 2. For Anthropic Claude targets (`flow.convert_claude_to_gemini_resp == "true"`),
//    translates Anthropic SSE events (`message_start`, `content_block_start`,
//    `content_block_delta`, `content_block_stop`, `message_delta`, `message_stop`)
//    into Gemini-compatible SSE `data: {"candidates":[...]}` frames so callers use
//    one wire format across every provider.
// 3. Buffers text chunks into `flow.stream_partial_text` / `flow.stream_buff_ready`
//    for incremental Model Armor response screening (`SMR-SanitizeModelResponse`),
//    and accumulates `flow.responseText` for `ML-CloudLogging`.
// 4. On the final event of the stream, populates `flow.promptTokenCount`,
//    `flow.candidatesTokenCount`, `flow.thoughtsTokenCount`, and
//    `flow.totalTokenCount`, computes micro-dollar cost and monetization variables
//    from `flow.model_rates_json`, and sets `flow.stream_done = "true"` once so
//    downstream `LTQ-TokenCount`, `JS-AppendStreamTelemetry`, and `DC-ModelAnalytics`
//    execute once.
//
// Apigee JS is Rhino/ES5: no let/const, arrow functions, or template literals.

context.setVariable("flow.stream_done", "false");
context.setVariable("flow.stream_buff_ready", "false");
context.removeVariable("flow.stream_partial_text");

try {
  var rawContent = context.getVariable("response.event.current.content") || "";
  if (rawContent) {
    var targetProvider = String(context.getVariable("flow.target_provider") || "google");
    var convertClaudeToGemini = String(context.getVariable("flow.convert_claude_to_gemini_resp") || "") === "true";
    var modelVersion = String(
      context.getVariable("flow.responseModelVersion") ||
      context.getVariable("flow.target_model") ||
      context.getVariable("flow.model") ||
      "gemini-4-hydrogen"
    );

    var lines = String(rawContent).split(/\r?\n/);
    var dataPayloads = [];
    for (var l = 0; l < lines.length; l++) {
      var trimmed = lines[l].trim();
      if (trimmed.indexOf("data:") === 0) {
        var payloadStr = trimmed.substring(5).trim();
        if (payloadStr) {
          dataPayloads.push(payloadStr);
        }
      }
    }

    var chunkText = "";
    var isFinished = false;
    var geminiOutChunks = [];
    var sawAnthropicEvent = false;

    for (var d = 0; d < dataPayloads.length; d++) {
      var eventStr = dataPayloads[d];
      if (eventStr === "[DONE]") {
        if (
          context.getVariable("flow.stream_tokens_counted") !== "true" &&
          (context.getVariable("flow.saved_stream_prompt_tokens") ||
            context.getVariable("flow.saved_stream_candidates_tokens"))
        ) {
          isFinished = true;
        }
        continue;
      }

      var parsedEvent = null;
      try {
        parsedEvent = JSON.parse(eventStr);
      } catch (parseErr) {
        continue;
      }
      if (!parsedEvent || typeof parsedEvent !== "object") {
        continue;
      }

      if (targetProvider === "anthropic" || parsedEvent.type) {
        sawAnthropicEvent = true;
        var evType = String(parsedEvent.type || "");

        if (evType === "message_start") {
          if (parsedEvent.message) {
            if (parsedEvent.message.model) {
              modelVersion = String(parsedEvent.message.model);
              context.setVariable("flow.responseModelVersion", modelVersion);
            }
            if (parsedEvent.message.usage) {
              var inTok = parsedEvent.message.usage.input_tokens || 0;
              var outTok = parsedEvent.message.usage.output_tokens || 0;
              if (inTok > 0) {
                context.setVariable("flow.saved_stream_prompt_tokens", String(inTok));
              }
              if (outTok > 0) {
                context.setVariable("flow.saved_stream_candidates_tokens", String(outTok));
              }
            }
          }
        } else if (evType === "content_block_start") {
          var cb = parsedEvent.content_block || {};
          if (cb.type === "tool_use") {
            context.setVariable("flow.stream_tool_id", String(cb.id || ""));
            context.setVariable("flow.stream_tool_name", String(cb.name || ""));
            context.setVariable("flow.stream_tool_json", "");
          } else if (cb.type === "thinking") {
            context.setVariable("flow.stream_thinking_text", String(cb.thinking || ""));
            context.setVariable("flow.stream_thinking_sig", String(cb.signature || ""));
          }
        } else if (evType === "content_block_delta") {
          var delta = parsedEvent.delta || {};
          if (delta.type === "text_delta" && delta.text) {
            chunkText += delta.text;
            if (convertClaudeToGemini) {
              geminiOutChunks.push(
                "data: " +
                  JSON.stringify({
                    candidates: [
                      {
                        content: {
                          role: "model",
                          parts: [{ text: delta.text }]
                        }
                      }
                    ],
                    modelVersion: modelVersion
                  })
              );
            }
          } else if (delta.type === "thinking_delta" && delta.thinking) {
            var prevThink = context.getVariable("flow.stream_thinking_text") || "";
            context.setVariable("flow.stream_thinking_text", prevThink + delta.thinking);
          } else if (delta.type === "signature_delta" && delta.signature) {
            var prevSig = context.getVariable("flow.stream_thinking_sig") || "";
            context.setVariable("flow.stream_thinking_sig", prevSig + delta.signature);
          } else if (delta.type === "input_json_delta" && delta.partial_json) {
            var prevToolJson = context.getVariable("flow.stream_tool_json") || "";
            context.setVariable("flow.stream_tool_json", prevToolJson + delta.partial_json);
          }
        } else if (evType === "content_block_stop") {
          var savedSig = context.getVariable("flow.stream_thinking_sig") || "";
          var savedThink = context.getVariable("flow.stream_thinking_text") || "";
          if (savedSig && convertClaudeToGemini) {
            geminiOutChunks.push(
              "data: " +
                JSON.stringify({
                  candidates: [
                    {
                      content: {
                        role: "model",
                        parts: [
                          {
                            thought: true,
                            text: savedThink,
                            thoughtSignature: savedSig
                          }
                        ]
                      }
                    }
                  ],
                  modelVersion: modelVersion
                })
            );
          }
          context.removeVariable("flow.stream_thinking_text");
          context.removeVariable("flow.stream_thinking_sig");

          var savedToolName = context.getVariable("flow.stream_tool_name") || "";
          if (savedToolName && convertClaudeToGemini) {
            var savedToolId = context.getVariable("flow.stream_tool_id") || "";
            var savedToolJson = context.getVariable("flow.stream_tool_json") || "{}";
            var parsedArgs = {};
            try {
              parsedArgs = JSON.parse(savedToolJson);
            } catch (toolErr) {
              parsedArgs = {};
            }
            geminiOutChunks.push(
              "data: " +
                JSON.stringify({
                  candidates: [
                    {
                      content: {
                        role: "model",
                        parts: [
                          {
                            functionCall: {
                              id: savedToolId,
                              name: savedToolName,
                              args: parsedArgs
                            }
                          }
                        ]
                      }
                    }
                  ],
                  modelVersion: modelVersion
                })
            );
          }
          context.removeVariable("flow.stream_tool_id");
          context.removeVariable("flow.stream_tool_name");
          context.removeVariable("flow.stream_tool_json");
        } else if (evType === "message_delta") {
          if (parsedEvent.usage) {
            if (parsedEvent.usage.output_tokens !== undefined) {
              context.setVariable("flow.saved_stream_candidates_tokens", String(parsedEvent.usage.output_tokens));
            }
            if (parsedEvent.usage.input_tokens !== undefined) {
              context.setVariable("flow.saved_stream_prompt_tokens", String(parsedEvent.usage.input_tokens));
            }
          }
          var stopReason = (parsedEvent.delta && parsedEvent.delta.stop_reason) || "end_turn";
          var mappedFinish = "STOP";
          if (stopReason === "max_tokens") {
            mappedFinish = "MAX_TOKENS";
          } else if (stopReason === "refusal") {
            mappedFinish = "SAFETY";
          }
          context.setVariable("flow.stream_finish_reason", mappedFinish);
          isFinished = true;

          if (convertClaudeToGemini) {
            var pTok = parseInt(context.getVariable("flow.saved_stream_prompt_tokens") || "0", 10);
            var cTok = parseInt(context.getVariable("flow.saved_stream_candidates_tokens") || "0", 10);
            geminiOutChunks.push(
              "data: " +
                JSON.stringify({
                  candidates: [
                    {
                      content: {
                        role: "model",
                        parts: [{ text: "" }]
                      },
                      finishReason: mappedFinish
                    }
                  ],
                  usageMetadata: {
                    promptTokenCount: pTok,
                    candidatesTokenCount: cTok,
                    totalTokenCount: pTok + cTok,
                    trafficType: "ON_DEMAND"
                  },
                  modelVersion: modelVersion
                })
            );
          }
        } else if (evType === "message_stop") {
          isFinished = true;
        }
      } else {
        // Native Google Gemini SSE chunk
        if (parsedEvent.modelVersion) {
          context.setVariable("flow.responseModelVersion", String(parsedEvent.modelVersion));
        }
        if (parsedEvent.usageMetadata) {
          var um = parsedEvent.usageMetadata;
          if (um.promptTokenCount !== undefined) {
            context.setVariable("flow.saved_stream_prompt_tokens", String(um.promptTokenCount));
          }
          if (um.candidatesTokenCount !== undefined) {
            context.setVariable("flow.saved_stream_candidates_tokens", String(um.candidatesTokenCount));
          }
          if (um.thoughtsTokenCount !== undefined) {
            context.setVariable("flow.saved_stream_thoughts_tokens", String(um.thoughtsTokenCount));
          }
          if (um.totalTokenCount !== undefined) {
            context.setVariable("flow.saved_stream_total_tokens", String(um.totalTokenCount));
          }
        }
        if (parsedEvent.candidates && parsedEvent.candidates.length > 0) {
          var cand = parsedEvent.candidates[0] || {};
          if (cand.content && cand.content.parts && cand.content.parts.length > 0) {
            for (var p = 0; p < cand.content.parts.length; p++) {
              var part = cand.content.parts[p];
              if (part && part.text && !part.thought) {
                chunkText += part.text;
              }
            }
          }
          if (cand.finishReason) {
            isFinished = true;
          }
        } else if (parsedEvent.usageMetadata) {
          isFinished = true;
        }
      }
    }

    if (sawAnthropicEvent && convertClaudeToGemini) {
      if (geminiOutChunks.length > 0) {
        context.setVariable("response.event.current.content", geminiOutChunks.join("\n\n") + "\n\n");
      } else {
        context.setVariable("response.event.current.content", ": sse-sync\n\n");
      }
    }

    if (chunkText) {
      var prevRespText = context.getVariable("flow.responseText") || "";
      if (prevRespText.length < 4096) {
        context.setVariable("flow.responseText", (prevRespText + chunkText).substring(0, 4096));
      }
    }

    var bufferSize = 10;
    var idx = parseInt(context.getVariable("response.event.current.count") || "1", 10);
    if (isNaN(idx) || idx < 1) {
      idx = 1;
    }
    var prevBuf = context.getVariable("flow.stream_tmp_buffer") || "";
    var newBuf = prevBuf + chunkText;
    if ((idx % bufferSize === 0 || isFinished) && newBuf.length > 0) {
      context.setVariable("flow.stream_partial_text", newBuf);
      context.setVariable("flow.stream_buff_ready", "true");
      context.setVariable("flow.stream_tmp_buffer", "");
    } else {
      context.setVariable("flow.stream_buff_ready", "false");
      context.setVariable("flow.stream_tmp_buffer", newBuf);
    }

    if (isFinished && context.getVariable("flow.stream_tokens_counted") !== "true") {
      var finalPrompt = parseInt(context.getVariable("flow.saved_stream_prompt_tokens") || "0", 10);
      var finalCandidates = parseInt(context.getVariable("flow.saved_stream_candidates_tokens") || "0", 10);
      var finalThoughts = parseInt(context.getVariable("flow.saved_stream_thoughts_tokens") || "0", 10);
      var finalTotal = parseInt(context.getVariable("flow.saved_stream_total_tokens") || "0", 10);

      if (isNaN(finalPrompt) || finalPrompt < 0) { finalPrompt = 0; }
      if (isNaN(finalCandidates) || finalCandidates < 0) { finalCandidates = 0; }
      if (isNaN(finalThoughts) || finalThoughts < 0) { finalThoughts = 0; }
      if (isNaN(finalTotal) || finalTotal < 0) { finalTotal = 0; }

      var completionTokens = finalCandidates + finalThoughts;
      var computedTotal = finalPrompt + completionTokens;
      if (finalTotal < computedTotal) {
        finalTotal = computedTotal;
      }

      context.setVariable("flow.promptTokenCount", String(finalPrompt));
      context.setVariable("flow.candidatesTokenCount", String(completionTokens));
      context.setVariable("flow.thoughtsTokenCount", String(finalThoughts));
      context.setVariable("flow.totalTokenCount", String(finalTotal));
      context.setVariable("flow.stream_done", "true");
      context.setVariable("flow.stream_tokens_counted", "true");

      // Compute cost from the ai-model-rates KVM (loaded into flow.model_rates_json)
      var model = context.getVariable("flow.target_model") || context.getVariable("flow.model") || "gemini-4-hydrogen";
      var modelNormalized = String(model).toLowerCase().trim();
      var inputRate = null;
      var outputRate = null;
      var costSource = "unavailable: rate card not loaded";
      var kvmRatesJson = context.getVariable("flow.model_rates_json");
      if (kvmRatesJson) {
        try {
          var rateCard = (typeof kvmRatesJson === "string") ? JSON.parse(kvmRatesJson) : JSON.parse(String(kvmRatesJson));
          var pick = function (key) {
            var r = rateCard[key];
            if (r && r.input !== undefined && r.output !== undefined && !isNaN(parseFloat(r.input)) && !isNaN(parseFloat(r.output))) {
              inputRate = parseFloat(r.input);
              outputRate = parseFloat(r.output);
              return true;
            }
            return false;
          };
          var found = pick(modelNormalized) || (modelNormalized.indexOf("@") !== -1 && pick(modelNormalized.split("@")[0]));
          if (!found) {
            var prefixes = [
              "gemini-4-carbon", "gemini-4-neon", "gemini-4-hydrogen", "gemini-4-argon",
              "gemini-3.5-flash-lite", "gemini-3.6-flash",
              "gemini-3.8-flash",
              "gemini-3.1-pro-preview", "gemini-2.5-pro", "gemini-2.5-flash",
              "claude-opus-5-5", "claude-sonnet-5", "claude-opus-5", "claude-haiku-5-5",
              "gemini-3.1-flash-lite", "gemini-3-flash-preview", "gemini-3.7-flash", "gemini-3.5-flash",
              "claude-opus-4-5", "claude-haiku-4-5",
              "claude-opus"
            ];
            for (var i = 0; i < prefixes.length && !found; i++) {
              if (modelNormalized.indexOf(prefixes[i]) !== -1) found = pick(prefixes[i]);
            }
          }
          if (!found) found = pick("default");
          costSource = found ? "kvm" : "unavailable: no rate for " + modelNormalized + " in the rate card";
        } catch (rateErr) {
          costSource = "unavailable: rate card is not valid JSON";
        }
      }
      context.setVariable("flow.cost_source", costSource);

      var rated = inputRate !== null && outputRate !== null;
      var derivedTier = "unknown";
      if (rated) {
        derivedTier = "medium";
        if (outputRate >= 5.0) { derivedTier = "high"; }
        else if (outputRate <= 0.30) { derivedTier = "low"; }
      }
      context.setVariable("flow.costTier", derivedTier);

      if (rated) {
        var inputCost = (finalPrompt / 1000000.0) * inputRate;
        var outputCost = (completionTokens / 1000000.0) * outputRate;
        var totalCostUSD = inputCost + outputCost;
        var costMicros = Math.max(1, Math.round(totalCostUSD * 1000000));

        context.setVariable("flow.tx_cost_usd", totalCostUSD.toFixed(6));
        context.setVariable("flow.tx_cost_micros", String(costMicros));

        var ratePlanMultiplier = totalCostUSD * 1000.0;
        context.setVariable("perUnitPriceMultiplier", ratePlanMultiplier.toFixed(6));
        context.setVariable("currency", "USD");
        context.setVariable("transactionSuccess", "true");

        var initialBalanceStr = context.getVariable("mint.limitscheck.prepaid_developer_balance");
        if (initialBalanceStr) {
          var initialBal = parseFloat(initialBalanceStr);
          if (!isNaN(initialBal)) {
            var remBal = Math.max(0, initialBal - totalCostUSD);
            context.setVariable("flow.prepaid_balance_remaining", remBal.toFixed(6));
          }
        }
      } else {
        context.setVariable("transactionSuccess", "false");
      }
    }
  }
} catch (e) {
  // Never fail a streaming response chunk
}
