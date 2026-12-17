#!/usr/bin/env python3
"""Source contract for selected OpenMinis 1.16 Claude backports."""
from pathlib import Path
import re
ROOT = Path(__file__).resolve().parents[2]
types = (ROOT / "src/ios/Providers/LLMTypes.swift").read_text()
thinking = (ROOT / "src/ios/Providers/ThinkingLevelCatalog.swift").read_text()
provider = (ROOT / "src/ios/Providers/Anthropic/AnthropicProvider.swift").read_text()
agent = (ROOT / "src/ios/Providers/Anthropic/AnthropicAgentProvider.swift").read_text()
resolver = (ROOT / "src/ios/Providers/Thinking/ThinkingRuleResolver.swift").read_text()
client = (ROOT / "src/ios/Providers/Anthropic/OAuthHTTPClient.swift").read_text()
model_test = (ROOT / "src/ios/MinisTests/Standalone/ClaudeFable52Tests.swift").read_text()
oauth_test = (ROOT / "src/ios/MinisTests/Standalone/ClaudeOAuthTokenRequestTests.swift").read_text()
def check(name, condition):
    if not condition: raise SystemExit(f"FAIL: {name}")
    print(f"PASS: {name}")
start = types.index("static let claudeFable52 = LLMModel(")
entry = types[start:types.index("\n    )", start) + 6]
check("Fable 5.2 id, name, provider, context and output caps", all(x in entry for x in [
    'id: "claude-fable-5-2"', 'displayName: "Claude Fable 5.2"', 'provider: "Anthropic"',
    'contextWindow: 1_000_000', 'maxOutputTokens: 128_000']))
sonnet_start = types.index("static let claudeSonnet55 = LLMModel(")
sonnet = types[sonnet_start:types.index("\n    )", sonnet_start) + 6]
check("Sonnet 5.5 id, name, provider, context and output caps", all(x in sonnet for x in [
    'id: "claude-sonnet-5-5"', 'displayName: "Claude Sonnet 5.5"', 'provider: "Anthropic"',
    'contextWindow: 1_000_000', 'maxOutputTokens: 128_000']))
anthropic = types.split("static let allAnthropic: [LLMModel] = [", 1)[1]
check("static list offers Fable 5.2 before Fable 5.1", anthropic.lstrip().startswith(".claudeFable52, .claudeFable51,"))
check("static list offers Sonnet 5.5 before Sonnet 5", ".claudeSonnet55, .claudeSonnet5," in anthropic)
check("manual max fallback covers Fable 5.2 and Sonnet 5.5", all(
    f'normalizedHasPrefix($0, "{model}")' in thinking for model in ("claude-fable-5-2", "claude-sonnet-5-5")))
check("Claude OFF resolver forwards model-specific intent", 'AnthropicProvider.offThinking(for: modelId) == .omit' in resolver and '"disabled": true' in resolver)
check("adaptive effort resolver passes model id", 'thinkingEffort(for: level, modelId: modelId)' in resolver)
check("xhigh uses the model capability gate", 'static func supportsXhighEffort(_ modelId: String)' in provider and 'case .xhigh where AnthropicProvider.supportsXhighEffort(modelId): return "xhigh"' in agent)
check("Sonnet 5.5 OFF maps to between_tools; Claude 5 fallback is low effort", 'case .betweenTools:' in client and 'thinking = ["type": "between_tools"]' in client and 'case .lowEffort:' in client and 'effort = "low"' in client)
check("request patcher keeps the mutated effort variable mutable", 'var effort = takeThinkingEffort()' in client)
app_project = (ROOT / "src/ios/Minis.xcodeproj/project.pbxproj").read_text()
app_target_list = re.search(
    r'Build configuration list for PBXNativeTarget "Minis" \*/ = \{.*?buildConfigurations = \(\s*(.*?)\s*\);',
    app_project, re.S)
app_config_ids = re.findall(r'([A-F0-9]+) /\* (?:Debug|Release) \*/', app_target_list.group(1)) if app_target_list else []
def app_config_matches(config_id):
    match = re.search(rf'\b{re.escape(config_id)} /\* (?:Debug|Release) \*/ = \{{(.*?)\n\s*\}};', app_project, re.S)
    return bool(match and 'MARKETING_VERSION = 1.17;' in match.group(1) and
                'PRODUCT_BUNDLE_IDENTIFIER = com.openminis.app;' in match.group(1))
check("main App target Debug and Release report marketing version 1.17",
      len(app_config_ids) == 2 and all(app_config_matches(config_id) for config_id in app_config_ids))
ua = re.search(r'"User-Agent": "claude-cli/([0-9.]+)', client)
check("measured Claude CLI clears Fable 5.2's 2.1.290 gate", bool(ua) and tuple(map(int, ua.group(1).split("."))) >= (2, 1, 290))
betas = client.split("let mimicryBetas = [", 1)[1].split("]", 1)[0]
actual_betas = re.findall(r'"([^"]+)"', betas)
check("2.1.321 OAuth beta set/order matches measured client", actual_betas == [
    "claude-code-20250219", "oauth-2025-04-20", "interleaved-thinking-2025-05-14",
    "context-management-2025-06-27", "prompt-caching-scope-2026-01-05",
    "thinking-token-count-2026-05-13", "effort-2025-11-24", "extended-cache-ttl-2025-04-11",
])
check("redacted thinking remains disabled", "redact-thinking-2026-02-12" not in betas)
check("mid-conversation system beta remains disabled", "mid-conversation-system-2026-04-07" not in betas)
check("Swift behavioral harness and OAuth assertion present", "production thinking catalog and Claude gates compile" in model_test and "claude-cli/2.1.321" in oauth_test)
print("NOTE: source contract only; Swift/Xcode execution is separate.")
