#!/usr/bin/env python3
"""Guard removal of context-triggered Skills and retention of context safety."""
from pathlib import Path

root = Path("src/ios")
store = (root / "Agent/Session/SkillStore.swift").read_text()
vm = (root / "Agent/Chat/AIChatViewModel.swift").read_text()
fallback = (root / "Agent/Chat/AIChatViewModel+Fallback.swift").read_text()
view = (root / "Views/Chat/SessionSkillsView.swift").read_text()
policy = (root / "Agent/Chat/ContextPolicy.swift").read_text()
chat_store = (root / "Agent/Chat/ChatStore.swift").read_text()

retired = (
    "SessionContextSkillTrigger", "ContextSkillTriggerPolicy", "contextSkillTrigger",
    "pendingContextSkill", "contextTriggeredFragment", "observeContextSkillUsage",
    "consumeContextSkill", "completedContextRequest", "contextSkillTransaction",
    "ContextSkillSQL", "ContextSkillDB", "Context-triggered Skill",
    "Enable context-triggered Skill", "Trigger threshold", "loadContextTrigger",
)
for label, source in (("SkillStore", store), ("Agent loop", vm), ("fallback", fallback),
                      ("session Skill UI", view), ("ContextPolicy", policy),
                      ("ChatStore", chat_store)):
    for token in retired:
        assert token not in source, f"retired context Skill trigger remains in {label}: {token}"

# Context limit / compaction and ordinary session Skill overrides must remain.
assert "checkContextBeforeSend" in vm and "offloadContextIfNeeded" in vm
assert "ContextSizeMeter" in policy and "FixedContextTokenCache" in policy
assert "fixedContextCache.measure(systemPrompt: requestSystemPrompt, tools: tools)" in vm
assert "session_skill_overrides" in store and "setSessionOverride(skillId:" in store
assert "resetSessionOverrides(sessionId:" in store
assert "skillConfigurationSource(skill.id, sessionId:" in view
assert "isEnabledForSession(skill.id, sessionId: sid)" in view
# Existing installs must lose the retired table and its hooks on next open.
for sql in (
    "DROP TABLE IF EXISTS session_context_skill_triggers",
    "DROP TRIGGER IF EXISTS context_skill_after_delete",
    "DROP TRIGGER IF EXISTS context_skill_after_global_disable",
    "DROP TRIGGER IF EXISTS context_skill_after_session_disable",
    "DROP TRIGGER IF EXISTS context_skill_after_session_override_delete",
):
    assert sql in store, f"legacy context trigger cleanup missing: {sql}"
assert "removeSessionOverrides(sessionId: id)" in chat_store
print("PASS: context-trigger Skill removed; context management and normal Skill overrides retained")
