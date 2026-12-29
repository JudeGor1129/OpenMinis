import json, subprocess, sys, tempfile
from pathlib import Path
runner, manifest = sys.argv[1:3]
manifest = json.loads(Path(manifest).read_text())
events = {row['name']: row['action']['script'] for row in manifest['events']}
commands = {row['name']: row['action']['script'] for row in manifest['commands']}

def run(script, state='', target=95, status='finished'):
    with tempfile.TemporaryDirectory(prefix='handoff95-') as temp:
        code = Path(temp) / 'code.js'
        payload = Path(temp) / 'sdk.json'
        code.write_text(script)
        payload.write_text(json.dumps({'version': 3, 'input': '', 'status': status,
            'text': state, 'settings': {'target': str(target)}, 'event': 'turn.ended', 'args': {}}))
        return subprocess.check_output([runner, str(code), str(payload)], text=True)

state = json.loads(run(events['turn.started']))
assert state == {'count': 1, 'pending': 0}, state
state = json.loads(run(events['turn.started'], json.dumps({'count': 94, 'pending': 0})))
assert state == {'count': 95, 'pending': 95}, state
state = json.loads(run(events['turn.started'], json.dumps({'count': 95, 'pending': 95})))
assert state == {'count': 96, 'pending': 0}, state
assert run(events['turn.ended'], json.dumps({'count': 94, 'pending': 0})) == ''
alert = run(events['turn.ended'], json.dumps({'count': 95, 'pending': 95}))
assert '95' in alert and '/handoff95' in alert, alert
assert run(events['turn.ended'], json.dumps({'count': 96, 'pending': 0})) == ''
assert '7 / 95' in run(commands['handoffstatus'], json.dumps({'count': 7, 'pending': 0}))
prompt = run(commands['handoff95'], json.dumps({'count': 95, 'pending': 0}))
assert '已到交接节点' in prompt and '验收标准' in prompt and '未完成工作' in prompt, prompt
prompt = run(commands['handoff95'], json.dumps({'count': 2, 'pending': 0}))
assert '提前交接' in prompt and '下一步具体操作' in prompt, prompt
assert json.loads(run(commands['handoffreset'], 'nonsense')) == {'count': 0, 'pending': 0}
print('PASS: 95-turn counter, one-shot reminder, status, handoff draft, early draft and reset')
