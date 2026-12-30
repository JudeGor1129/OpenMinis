"""Source contracts only. Runtime tests live in SDK4Tests.swift and the iOS build."""
from pathlib import Path
import json
sdk = Path(__file__).resolve().parent
agent = sdk.parents[1] / 'src/ios/Agent'
manifest = json.loads((sdk/'examples/handoff-skill/manifest.json').read_text())
assert manifest['version']=='2.1.0'
assert {f['key']:f['value'] for f in manifest['settings']} == {'target':'95', 'unit':'turn'}
assert set(manifest['permissions']) == {'command','draft','handoff'}
center = (agent/'Plugins/PluginCenter.swift').read_text()
chat = (agent/'Plugins/PluginChat.swift').read_text()
vm = (agent/'Chat/AIChatViewModel.swift').read_text()
comp = (agent/'Chat/AIChatViewModel+Compaction.swift').read_text()
views = (agent/'Plugins/PluginViews.swift').read_text()
assert 'flowGrant == entry.flowGrant' in center and 'entry.groups.contains' in center
assert 'flowEnabled = false' in views and 'unitKey] = "turn"' in views
assert 'isEnabledForSession(skillID' in chat and 'PluginDisk.hash(Data(skill.body.utf8)) == skillHash' in chat
assert 'guard !automatic else { return false }' in chat
assert 'let request: String' in chat and 'content: request)' in chat
finish = center.split('func finishHandoff(',1)[1]
steps = ['try await summarize()', 'try await compact(text)', 'try await job.value', 'try disk.put(', 'try disk.latest(plan)', 'progress.count = 0', 'try persistCounter(']
indices = [finish.index(s) for s in steps]
assert sorted(indices)==indices
assert 'stored.id == marker.id' in comp and 'stored.summary == summary' in comp
assert 'entry: handoff.entry' in comp and 'guard completed' in comp
assert 'lastCompactedMessageId == handoff.boundary' in comp
assert 'let next = try await runAgentLoopCore' in vm
assert vm.count('committedBlocks: nil, automatic: next)')==1
assert 'if automatic == nil {\n                if promptQueue.contains(where: { !$0.deferUntilIdle }) {' in vm
assert 'if automatic != nil { break loopLabel }' in vm
assert vm.index('guard await prepareHandoffContinuation(next)') < vm.index('committedBlocks: nil, automatic: next)')
body = chat.split('func prepareHandoffContinuation(',1)[1].split('private func summarizeForHandoff',1)[0]
assert 'parts: [.text(item.flow.message)]' in body
assert 'agentHistory.last?.dbMessageId == item.boundary' in body
assert 'appendHandoffIfCurrent(item)' in body and 'persistAgentMessage(' not in body
store = chat.split('func appendHandoffIfCurrent(', 1)[1].split('\n}', 1)[0]
assert 'await ' not in store and 'session.folderId == item.context.group' in store
assert store.index('marker.id == item.markerID') < store.index('last.id == item.boundary') < store.index('appendMessage(row)') < store.index('saved.id == row.id')
assert 'questionID != p.automaticUserID' in center and 'p.lastQuestion != question' in center
assert 'progress.automaticUserID' in finish and 'userID: userID' in chat
assert not any(k in body for k in ['inputText', 'attachments', 'promptQueue', 'enqueuePrompt(', 'send(overrideText'])
print('PASS: 95-turn defaults, private consent, Skill, selected compact model, marker readback, isolated one-pass continuation (source contracts only)')
