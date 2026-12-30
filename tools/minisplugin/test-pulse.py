"""Exercise the real isolated JS runner and the demo; no network or model."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

here = Path(__file__).resolve().parent
manifest = json.loads((here / 'examples/demo.pulse/manifest.json').read_text())
commands = {c['name']: c['action'] for c in manifest['commands']}
with tempfile.TemporaryDirectory() as base:
    script = Path(base) / 'pulse.js'
    data = Path(base) / 'sdk.json'
    payload = dict(version=4, settings={}, args={}, input='', text='消息 17',
                   host=dict(name='Minis', now='2026-01-01T00:00:00Z'),
                   kv={}, context=dict(messageCount=17, grouped=True))

    def run(source, reject=False):
        script.write_text(source)
        data.write_text(json.dumps(payload))
        p = subprocess.run([sys.argv[1], str(script), str(data)], capture_output=True, text=True, timeout=10)
        if reject:
            assert p.returncode == 70 and 'failed: -6' in p.stderr, (p.returncode, p.stderr)
        else:
            assert p.returncode == 0, p.stderr
        return p.stdout

    assert '暂无' in run(commands['pulse']['script'])
    payload['kv'] = dict(latest='tools', note='早班', marks='3')
    text = run(commands['pulse']['script'])
    assert '消息 17' in text and 'tools' in text and '3' in text and text.endswith('早班')
    patch = json.loads(run(commands['pulsestamp']['script']))
    assert patch == dict(time=payload['host']['now'], atmark='3')
    for field in ('context', 'kv', 'host'):
        run('sdk.' + field + '.changed=true;return "bad";', reject=True)
    assert run('return String(sdk.context.messageCount+1);') == '18'

# Wiring gates supplement (but do not replace) the Swift integration tests on macOS.
agent = here.parents[1] / 'src/ios/Agent'
chat = (agent / 'Plugins/PluginChat.swift').read_text()
vm = (agent / 'Chat/AIChatViewModel.swift').read_text()
center = (agent / 'Plugins/PluginCenter.swift').read_text()
assert 'pluginNotice?.counter != true' in vm and '.id(note.id)' in chat
assert 'PluginMeterLabel(meter: meter)' in chat and '@ObservedObject var meter:' in chat
assert 'try? PluginCenter.shared.reconcile(meter)' in chat and 'guard action.usesHostClock' in chat
assert 'pluginScene == .active ? note.id : nil' in chat and 'refreshing: true' in chat
assert 'context == other.context && source == other.source && token == other.token' in center
assert vm.count('pluginHandoffBoundary(pluginStart, revision: stepPluginRevision') == 2
assert 'self.pluginNotice?.id == cardID' in chat and 'self.pluginNotice?.live != true' in chat
assert 'await vm.authorizePluginButton' in chat and 'pluginNotice?.text == note.text' in chat
assert all('emitPluginEvent("' + event + '"' in chat + vm for event in
           ['step.ended', 'queue.changed', 'usage.updated', 'handoff.started', 'handoff.ended'])
tick = center.split('func tickHandoff(', 1)[1].split('func finishHandoff(', 1)[0]
assert tick.index('p.lastBoundary != stamp') < tick.index('try persistCounter(p, for: plan)')
assert center.count('try persistCounter(') == 3
save = center.split('private func persistCounter(', 1)[1].split('func reconcile(', 1)[0]
assert save.index('try disk.put(') < save.index('meterUpdates.send(')
print('PASS: pulse demo, immutable host/context/kv, durable counter and UI source gates')
