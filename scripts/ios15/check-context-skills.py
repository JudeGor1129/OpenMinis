#!/usr/bin/env python3
"""Test the production SQL in memory, then build the Swift delivery methods on macOS."""
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile

root = Path('src/ios/Agent')
store = (root / 'Session/SkillStore.swift').read_text()
policy = (root / 'Chat/ContextPolicy.swift').read_text()
vm = (root / 'Chat/AIChatViewModel.swift').read_text()
fallback = (root / 'Chat/AIChatViewModel+Fallback.swift').read_text()
skills_view = Path('src/ios/Views/Chat/SessionSkillsView.swift').read_text()


def section(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


base = section(store, 'CREATE TABLE IF NOT EXISTS skills (', '"""')
methods = section(store, '    private enum ContextSkillSQL', '    private static let skillCreatorVersion')


def sql(name):
    return methods.split('static let ' + name + ' = """', 1)[1].split('"""', 1)[0]


db = sqlite3.connect(':memory:')
db.executescript(base)
for _ in range(2):
    db.executescript(sql('schema'))
seed = "INSERT INTO skills(id,name,installed_at,updated_at) VALUES('fixture','Test',0,0)"
db.execute(seed)
for sid, threshold in [('A', 80), ('B', 60)]:
    db.execute(sql('save'), (sid, 1, 'fixture', threshold, 0, 'fixture', 83))


def read(sid):
    return db.execute(sql('load'), (sid,)).fetchone()


db.execute("INSERT OR REPLACE INTO session_skill_overrides VALUES('A','fixture',0)")
assert read('A') == (0, 'fixture', 80, 1, None, 83)
assert read('B') == (1, 'fixture', 60, 0, 'fixture', 83)
assert db.execute(sql('skillEnablement'), ('A', 'fixture')).fetchone() == (1, 0)
assert db.execute(sql('skillEnablement'), ('B', 'fixture')).fetchone() == (1, None)
db.execute("INSERT INTO skills(id,name,is_enabled,installed_at,updated_at) VALUES('checked','Checked',0,0,0)")
db.execute("INSERT INTO session_skill_overrides VALUES('A','checked',1)")
assert db.execute(sql('skillEnablement'), ('A', 'checked')).fetchone() == (0, 1)
for row in [('C', 1, 'fixture', 100, 1, None, None), ('C', 0, 'fixture', 80, 1, 'fixture', None),
            ('C', 1, 'fixture', 80, 1, 'other', None)]:
    try:
        db.execute(sql('save'), row)
    except sqlite3.IntegrityError:
        continue
    raise AssertionError(row)
db.execute('UPDATE skills SET is_enabled=0')
assert read('B')[1:5] == ('fixture', 60, 1, None)
db.execute('DELETE FROM skills')
assert all(read(sid)[0:2] == (0, None) for sid in ('A', 'B'))
db.close()
trigger_observation = section(
    vm, 'if completedContextRequest, let triggerSessionId = contextSkillSessionId {',
    '                lastInLoopCompactionMadeNoProgress = false')
assert 'helperConfig == nil && !programmaticSilentTurn' in vm
assert 'let completedContextRequest = !Task.isCancelled && !userDidCancel && !streamResult.isStreamInterrupted' in vm
assert 'actualInputTokens: turnUsage.latestContextTokens' in trigger_observation
assert 'effectiveContextWindow(for: contextSkillModel)' in trigger_observation
assert 'contextSkillModel.contextWindowTokens' not in trigger_observation
assert 'private var contextEligibleSkills: [Skill] {' in skills_view
assert 'store.skills.filter { isEnabled($0) }' in skills_view
assert 'ForEach(eligible) { skill in' in skills_view
assert vm.count('contextTriggeredFragment: pendingContextSkill?.prompt') == 3
assert fallback.count('if let contextTriggeredFragment {') == 3
print('PASS: context window, checked-skill eligibility, SQL and request wiring', flush=True)

# Stub only the logger, skill catalog, override cache and connection setup.
fixture = '''import Foundation
import SQLite3
struct AppLogger {
    let category: String
    func error(_ message: String) { fatalError(message) }
}
struct Skill { let id: String, name: String, body: String }
'''
fixture += section(policy, 'struct ContextSkillTriggerPolicy {', '/// [T-perf-preserve-fixed-context]')
fixture += section(store, 'struct SessionContextSkillTrigger:', '// MARK: - SkillStore')
fixture += section(store, 'private extension String {', '// END Skill enablement precedence')
fixture += '''
@MainActor final class TestStore {
    var db: OpaquePointer?
    let skills = [Skill(id: "fixture", name: "A&B", body: "TEST INSTRUCTIONS")]
    var sessionOverrideVersion = 0
    var groupSkillDefaults: [String: [String: Bool]] = [:]
    private static let SQLITE_TRANSIENT_DB = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    init() {
        precondition(sqlite3_open(":memory:", &db) == SQLITE_OK)
        exec("""
''' + base + '\n""")\n        exec(ContextSkillSQL.schema)\n        exec("' + seed + '")\n    }\n'
fixture += '''    func exec(_ sql: String) { precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
''' + methods + '''}
@main struct Run {
    @MainActor static func main() {
        let store = TestStore()
        defer { sqlite3_close(store.db) }
        store.exec("UPDATE skills SET is_enabled=0")
        store.exec("INSERT OR REPLACE INTO session_skill_overrides VALUES('A','fixture',1)")
        store.groupSkillDefaults["B"] = ["fixture": true]
        var config = SessionContextSkillTrigger(isEnabled: true, selectedSkillId: "fixture", thresholdPercent: 80)
        precondition(store.setContextSkillTrigger(config, for: "A"))
        config.thresholdPercent = 90
        precondition(store.setContextSkillTrigger(config, for: "B"))
        @MainActor func pending(_ id: String) -> TestStore.PendingContextSkill? { store.pendingContextSkill(for: id) }
        @MainActor func report(_ id: String, _ tokens: Int, _ window: Int = 100) {
            _ = store.observeContextSkillUsage(sessionId: id, actualInputTokens: tokens, contextWindowTokens: window)
        }
        report("A", 0); report("A", 80, 0); report("A", 79999, 100000)
        precondition(pending("A") == nil)
        report("A", 80000, 100000); report("B", 80)
        let first = pending("A")
        precondition(first?.prompt.contains("TEST INSTRUCTIONS") == true && pending("B") == nil)
        precondition(!store.consumeContextSkill(sessionId: "A", skillId: "other"))
        precondition(pending("A") == first)
        precondition(store.consumeContextSkill(sessionId: "A", skillId: "fixture"))
        precondition(!store.consumeContextSkill(sessionId: "A", skillId: "fixture"))
        report("A", 76); report("A", 98)
        precondition(pending("A") == nil)
        report("A", 75); report("A", 80); report("B", 90)
        precondition(pending("A") == first && pending("B") == first)
        store.exec("INSERT OR REPLACE INTO session_skill_overrides VALUES('A','fixture',0)")
        let disabled = store.contextSkillTrigger(for: "A")
        precondition(!disabled.isEnabled && disabled.selectedSkillId == "fixture" && pending("A") == nil)
        store.removeContextSkillState(sessionId: "A")
        precondition(store.contextSkillTrigger(for: "A") == SessionContextSkillTrigger())
        precondition(pending("B") == first)
        store.exec("DELETE FROM skills WHERE id='fixture'")
        precondition(store.contextSkillTrigger(for: "B").selectedSkillId == nil && pending("B") == nil)
        print("PASS: production Swift context policy, two sessions, pending retry, consume, rearm, disable and delete")
    }
}
'''

if not shutil.which('swiftc'):
    print('UNAVAILABLE: Swift fixture requires swiftc and SQLite3')
    if '--require-swift' in sys.argv:
        raise SystemExit(2)
else:
    with tempfile.TemporaryDirectory(prefix='context-skills-') as temp:
        src = Path(temp) / 'Fixture.swift'
        exe = Path(temp) / 'fixture'
        src.write_text(fixture)
        subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', str(src), '-lsqlite3', '-o', str(exe)], check=True)
        subprocess.run([str(exe)], check=True)
