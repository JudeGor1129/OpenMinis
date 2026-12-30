#!/usr/bin/env python3
"""Offline Minis plugin SDK 1/2/3/4. No network, JS execution or ZIP extraction.

plugin.py check PATH | pack PATH OUT | test [OUT] | schema [rules]
plugin.py event PATH [NAME] STATUS [--settings JSON]
plugin.py args PATH TOOL JSON | output PATH TOOL JSON
"""
import copy
import io
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys
import tempfile
import unicodedata
import zipfile
import zlib

HERE = Path(__file__).resolve().parent
LIMIT, JS_LIMIT, ZIP_LIMIT = 65536, 8192, 262144
GROUPS = {'commands': 'command', 'tools': 'model', 'events': 'event'}
EVENTS_V3 = {'turn.ended': ['finished', 'stopped'], 'turn.started': ['started'],
             'tool.started': ['started'], 'tool.ended': ['finished', 'failed', 'stopped'],
             'session.opened': ['opened'], 'session.closed': ['closed']}
EVENTS = {**EVENTS_V3, 'step.ended': ['tools', 'answer'], 'usage.updated': ['updated'],
          'handoff.started': ['started'], 'handoff.ended': ['saved', 'failed'],
          'queue.changed': ['queued', 'empty']}
BASE_PERMISSIONS = ['command', 'model', 'script', 'draft', 'event', 'storage', 'file']
PERMISSIONS = BASE_PERMISSIONS + ['handoff', 'context', 'export']
BUTTON_PERMISSIONS = {'copy': 'export', 'share': 'export', 'draft': 'draft', 'newDraft': 'draft'}
HOST_TEMPLATES = {'host.now', 'host.unix', 'host.name', 'host.version'}
CONTEXT_TEMPLATES = {'context.messageCount', 'context.queued', 'context.inputTokens',
                     'context.outputTokens', 'context.cacheRead', 'context.cacheWrite',
                     'context.running', 'context.canResume', 'context.grouped'}
KEY_WRITES = ['set', 'append', 'increment', 'remove']
WRITES = KEY_WRITES + ['patch']
V4_FIELDS = ['context', 'scope', 'key', 'buttons', 'live']
RESERVED = set('clear compact memory thinking remember forget'.split())
DRAFT = 'https://json-schema.org/draft/2020-12/schema'


def require(cond, err='E_MANIFEST'):
    if not cond:
        raise ValueError(err)


def obj(**props):
    return dict(type='object', required=list(props), properties=props, additionalProperties=False)


def arr(item, n):
    return dict(type='array', items=item, maxItems=n)


def string(n, rx=None, minimum=1):
    s = dict(type='string', minLength=minimum, maxLength=n)
    if rx:
        s['pattern'] = '^' + rx + '$'
    return s


def _line(n, minimum=1):
    return string(n, r'[^\x00-\x1f\x7f\x85\u2028\u2029]*(?![\s\S])', minimum)


def _when(key, values, yes, no=None):
    test = {'required': [key]}
    if values is not None:
        test['properties'] = {key: {'enum': values}}
    result = {'if': test, 'then': yes}
    if no is not None:
        result['else'] = no
    return result


def _forbid(*keys):
    return {'properties': dict.fromkeys(keys, False)}


alias = string(16, '[a-z][a-z0-9_]{0,15}')


def action(*kinds, command=False):
    a = obj(kind={'enum': list(kinds)}, text=string(2048))
    props = a['properties']
    props.update(script=string(JS_LIMIT), scriptFile={'enum': ['main.js']},
                 condition=obj(key=alias, equals=_line(512, 0)))
    a['allOf'] = [_when('scriptFile', None, _forbid('script'))]
    if 'card' not in kinds:  # Model tools only accept return, with no command/event extensions.
        return a
    props.update(title=_line(64), style={'enum': ['info', 'success', 'warning']},
                 context={'enum': [True]}, scope={'enum': ['session', 'group']}, key=alias)
    card_only = ['title', 'style']
    if command:
        props.update(buttons=dict(arr({'enum': list(BUTTON_PERMISSIONS)}, 4), minItems=1, uniqueItems=True),
                     live={'enum': [True]})
        card_only.extend(['buttons', 'live'])
    a['allOf'].extend([
        _when('kind', ['card'], {}, _forbid(*card_only)),
        _when('kind', ['store'], _forbid('scope')),
        _when('kind', WRITES, {'required': ['scope']}),
        _when('kind', KEY_WRITES, {'required': ['key']}, _forbid('key')),
        _when('kind', ['remove'], {'properties': {'text': {'enum': ['-']}, 'script': False, 'scriptFile': False}}),
        _when('kind', ['patch'], {'anyOf': [{'required': ['script']}, {'required': ['scriptFile']}]})])
    return a


def _setting_schema():
    s = obj(key=alias, label=string(64), value=string(512, minimum=0))
    bound = dict(type='integer', minimum=-1000000, maximum=1000000)
    s['properties'].update(kind={'enum': ['text', 'toggle', 'integer', 'choice']},
                           min=bound, max=bound, options=dict(arr(_line(64), 12), minItems=2, uniqueItems=True))
    decimal = string(8, r'(?:0|-?[1-9][0-9]{0,5}|-?1000000)')
    s['allOf'] = [
        _when('kind', ['integer'], dict(required=['min', 'max'], properties={'value': decimal}),
              _forbid('min', 'max')),
        _when('kind', ['choice'], dict(required=['options'], properties={'value': _line(64)}),
              _forbid('options')),
        _when('kind', ['toggle'], dict(properties={'value': {'enum': ['true', 'false']}}))]
    return s


field = obj(name=alias, description=_line(200), type={'enum': ['string', 'integer', 'number', 'boolean']},
            required={'type': 'boolean'})
fields = dict(arr(field, 8), minItems=1, uniqueItems=True,
              contains={'properties': {'required': {'enum': [True]}}})
HANDOFF = ['handoffStatus', 'handoffReset', 'handoffOpen']
COMMAND_KINDS = ['card', 'draft', 'store']
EVENT_KINDS = ['card', 'store']
command = obj(name=alias, description=string(200), input={'type': 'boolean'},
              action=action(*COMMAND_KINDS, *HANDOFF, *WRITES, command=True))
command['properties']['file'] = {'enum': [True]}
command['allOf'] = [
    _when('file', None, {'properties': {'input': {'enum': [True]}, 'action': {'properties': {
        'kind': {'enum': ['card']}, **dict.fromkeys(V4_FIELDS, False)}}}}),
    _when('input', [True], {'properties': {'action': _forbid('live')}}),
    {'if': {'properties': {'action': {'properties': {'kind': {'enum': HANDOFF}}}}},
     'then': {'properties': {'file': False, 'input': {'enum': [False]},
                             'action': obj(kind={'enum': HANDOFF}, text={'enum': ['-']})}}}]
tool = obj(name=alias, description=string(200), action=action('return'))
tool['properties'].update(parameters=fields, output=fields)
event = obj(name={'enum': list(EVENTS)}, when={'type': 'string'}, action=action(*EVENT_KINDS, *WRITES))
event['allOf'] = [_when('name', [key], {'properties': {'when': {'enum': ['always'] + states}}})
                  for key, states in EVENTS.items()]
rules_schema = obj(commands=arr(command, 8), tools=arr(tool, 8), events=arr(event, len(EVENTS)))
rules_schema['$schema'] = DRAFT
schema = obj(api={'enum': [1, 2, 3, 4]}, id=string(25, '[a-z][a-z0-9]{1,11}[.][a-z][a-z0-9]{1,11}'),
             name=string(64), author=string(64),
             version=string(14, r'(?:0|[1-9][0-9]{0,3})(?:[.](?:0|[1-9][0-9]{0,3})){2}'),
             permissions=dict(arr({'enum': PERMISSIONS}, len(PERMISSIONS)), minItems=1, uniqueItems=True),
             settings=arr(_setting_schema(), 8), **rules_schema['properties'])
schema['properties']['handoff'] = obj(thresholdKey=alias, unitKey=alias)
schema['properties']['rulesFile'] = {'enum': ['rules.json']}
schema['$schema'] = DRAFT
schema['$comment'] = ('Use plugin.py check for UTF-8 byte limits, references, template bindings, '
                      'permissions, name uniqueness, option membership and numeric ranges.')


def _legacy(api):
    prohibited = ['scriptFile', 'title', 'style', 'condition']
    if api == 1:
        prohibited.append('script')
    props = {'rulesFile': False, 'settings': {'items': _forbid('kind', 'min', 'max', 'options')}}
    for group in GROUPS:
        row = {'action': _forbid(*prohibited)}
        if group == 'commands':
            row['file'] = False
        if group == 'tools':
            row.update(parameters=False, output=False)
        if group == 'events':
            row['name'] = {'enum': ['turn.ended']}
        props[group] = {'items': {'properties': row}}
    props['events']['maxItems'] = 1
    return _when('api', [api], {'properties': props})


def _pre4_rows(kinds, **fields):
    props = {'kind': {'enum': kinds}, **dict.fromkeys(V4_FIELDS, False)}
    return {'items': {'properties': {'action': {'properties': props}, **fields}}}


_has_rules = {'anyOf': [{'properties': {g: {'minItems': 1}}} for g in GROUPS]}
rules_schema.update(_has_rules)
schema['allOf'] = [
    _legacy(1), _legacy(2),
    _when('api', [1, 2, 3], {'properties': {
        'permissions': {'items': {'enum': BASE_PERMISSIONS}},
        'commands': _pre4_rows(COMMAND_KINDS),
        'events': dict(_pre4_rows(EVENT_KINDS, name={'enum': list(EVENTS_V3)}), maxItems=len(EVENTS_V3))}}),
    _when('rulesFile', None, {'properties': {g: {'maxItems': 0} for g in GROUPS}},
          _when('handoff', None, {}, _has_rules)),
    _when('handoff', None, {'properties': {'api': {'enum': [4]},
          'permissions': {'contains': {'enum': ['handoff']}}}},
          {'properties': {'commands': {'items': {'properties': {'action': {'properties': {
              'kind': {'enum': COMMAND_KINDS + WRITES}}}}}}}})]


def _matches(x, s, k):
    try:
        check(x, s, k)
        return True
    except ValueError:
        return False


def check(x, s, k='manifest'):
    """Evaluate just the schema vocabulary emitted above, with strict types and byte lengths."""
    require(s is not False, k + ' forbidden')
    if 'enum' in s:
        require(any(type(x) is type(v) and x == v for v in s['enum']), k)
    if 'type' in s:
        types = {'object': dict, 'array': list, 'boolean': bool, 'integer': int, 'string': str}
        require(type(x) is types[s['type']], k)
    if isinstance(x, dict):
        props = s.get('properties', {})
        require(set(s.get('required', [])) <= x.keys(), k + ' missing fields')
        if s.get('additionalProperties') is False:
            require(x.keys() <= props.keys(), k + ' unknown fields')
        for key in x.keys() & props.keys():
            check(x[key], props[key], key)
    elif isinstance(x, list):
        require(s.get('minItems', 0) <= len(x) <= s.get('maxItems', len(x)), k + ' count')
        if 'items' in s:
            for item in x:
                check(item, s['items'], k)
        if s.get('uniqueItems'):
            require(all(v not in x[:i] for i, v in enumerate(x)), k + ' duplicate')
        if 'contains' in s:
            require(any(_matches(v, s['contains'], k) for v in x), k + ' requires a required field')
    elif type(x) is int:
        require(s.get('minimum', x) <= x <= s.get('maximum', x), k + ' range')
    elif isinstance(x, str):
        length = len(x.encode('utf-8'))
        require(s.get('minLength', 0) <= length <= s.get('maxLength', length), k + ' size')
        require(all(32 <= ord(c) != 127 or (k in ('text', 'script') and c == '\n') for c in x), k)
        if 'pattern' in s:
            require(re.fullmatch(s['pattern'], x), k + ' format')
    for sub in s.get('allOf', []):
        check(x, sub, k)
    if 'anyOf' in s:
        require(any(_matches(x, t, k) for t in s['anyOf']), k)
    if 'if' in s:
        branch = 'then' if _matches(x, s['if'], k) else 'else'
        if branch in s:
            check(x, s[branch], k)


def _nfc(s):
    return unicodedata.normalize('NFC', s)


def unique(pairs):
    require(len({_nfc(k) for k, v in pairs}) == len(pairs), 'duplicate JSON key')
    return dict(pairs)


def _invalid_number(value):
    raise ValueError('invalid JSON number: ' + value)


def _json(data):
    try:
        return json.loads(data.decode('utf-8') if isinstance(data, bytes) else data,
                          object_pairs_hook=unique, parse_constant=_invalid_number)
    except RecursionError as exc:
        raise ValueError('JSON nesting') from exc


def _encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), allow_nan=False).encode('utf-8')


def _setting(s, value):
    item = dict(s, value=value)
    check(item, schema['properties']['settings']['items'], 'settings')
    if s.get('kind') == 'integer':
        require(s['min'] <= int(value) <= s['max'], 'integer range')
    if s.get('kind') == 'choice':
        choices = {_nfc(v) for v in s['options']}
        require(len(choices) == len(s['options']) and _nfc(value) in choices, 'options')


def _names(rows):
    names = {r['name'] for r in rows}
    require(len(names) == len(rows), 'E_CONFLICT duplicate name')
    return names


def _template(text, allowed, scoped=False):
    def substitute(match):
        name = match[1]
        kv = scoped and name.startswith('kv.') and re.fullmatch(alias['pattern'], name[3:])
        require(name in allowed or kv, 'E_MANIFEST ' + name)
        return ''
    rest = re.sub(r'\{\{([^{}]*)\}\}', substitute, text)
    require(not set('{}').intersection(rest), 'braces')


def validate(m):
    """Check an in-memory manifest. Use read(path) to resolve/verify external files."""
    check(m, schema)
    require('rulesFile' not in m, 'rulesFile requires read(path)')
    require(len(_encode(m)) <= LIMIT, 'E_LIMIT expanded manifest')
    settings = {s['key']: s for s in m['settings']}
    require(len(settings) == len(m['settings']), 'duplicate settings')
    for s in settings.values():
        _setting(s, s['value'])
    need = set()
    if 'handoff' in m:
        cfg = m['handoff']
        limit = settings.get(cfg['thresholdKey'], {})
        unit = settings.get(cfg['unitKey'], {})
        require(limit.get('kind') == 'integer' and 1 <= limit['min'] <= limit['max'] <= 1000,
                'handoff thresholdKey needs a bounded positive integer')
        require(unit.get('kind') == 'choice' and sorted(unit['options']) == ['step', 'turn'],
                'handoff unitKey needs step/turn')
        need.add('handoff')
    for group, cap in GROUPS.items():
        names = _names(m[group])
        if group == 'commands':
            require(not RESERVED.intersection(names), 'E_CONFLICT')
        for row in m[group]:
            need.add(cap)
            if row.get('file'):
                need.add('file')
            a = row['action']
            if 'script' in a or 'scriptFile' in a:
                need.add('script')
            if 'condition' in a:
                c = a['condition']
                require(c['key'] in settings, 'condition.key')
                _setting(settings[c['key']], c['equals'])
            if a['kind'] == 'draft':
                need.add('draft')
            if a['kind'] == 'store' or 'scope' in a or '{{state}}' in a['text']:
                need.add('storage')
            allowed = {'setting.' + key for key in settings}
            if m['api'] == 4:
                allowed.update(HOST_TEMPLATES)
                if 'context' in a:
                    need.add('context')
                    allowed.update(CONTEXT_TEMPLATES)
                if 'live' in a:
                    need.add('event')
                need.update(BUTTON_PERMISSIONS[b] for b in a.get('buttons', []))
            if cap != 'model':
                allowed.add('state')
            if cap == 'event':
                allowed.add('status')
                if m['api'] >= 3:
                    allowed.add('event')
            if cap == 'model' or row.get('input'):
                allowed.add('input')
            if cap == 'model':
                allowed.update('arg.' + key for key in _names(row.get('parameters', [])))
                _names(row.get('output', []))
            _template(a['text'], allowed, scoped='scope' in a)
    require(need and sorted(need) == sorted(m['permissions']), 'E_PERMISSION ' + str(sorted(need)))
    return m


def _object(spec, value, where):
    require(type(value) is dict and value.keys() <= _names(spec), where + ' fields')
    for f in spec:
        key = f['name']
        if key not in value:
            require(not f['required'], where + ' missing ' + key)
            continue
        v = value[key]
        t = f['type']
        if t == 'number':
            ok = type(v) in (int, float) and abs(v) <= sys.float_info.max
        elif t == 'integer':
            ok = type(v) in (int, float) and abs(v) <= 9007199254740991 and int(v) == v
        elif t == 'string':
            ok = type(v) is str and '\0' not in v
        else:
            ok = t == 'boolean' and type(v) is bool
        require(ok, where + '.' + key + ' expected ' + t)
    require(len(_encode(value)) <= (4096 if where == 'output' else 2048), 'E_LIMIT ' + where)
    return value


def validate_parameters(tool, value):
    if 'parameters' in tool:
        return _object(tool['parameters'], value, 'parameters')
    require(type(value) is dict and set(value) == {'text'}, 'parameters.text')
    text = value['text']
    require(type(text) is str and 1 <= len(text.encode()) <= 2048, 'parameters.text')
    return value


def validate_output(tool, value):
    """Check a supplied result (parsed object or JSON string); never evaluate the tool."""
    if type(value) is str:
        require(len(value.encode()) <= 4096, 'E_LIMIT output')
    if 'output' in tool:
        return _object(tool['output'], _json(value) if type(value) is str else value, 'output')
    require(type(value) is str, 'output expected text')
    return value


def matches_condition(action, settings):
    c = action.get('condition')
    return c is None or (c['key'] in settings and _nfc(settings[c['key']]) == _nfc(c['equals']))


def event_action(m, name, status, settings=None):
    events = EVENTS if m['api'] == 4 else EVENTS_V3
    require(name in events and (m['api'] >= 3 or name == 'turn.ended'), 'event name')
    require(status in events[name], 'event status')
    values = {s['key']: s['value'] for s in m['settings']}
    if settings is not None:
        require(type(settings) is dict and settings.keys() <= values.keys(), 'settings')
        for s in m['settings']:
            if s['key'] in settings:
                _setting(s, settings[s['key']])
        values.update(settings)
    for e in m['events']:
        if e['name'] == name and e['when'] in ('always', status) and matches_condition(e['action'], values):
            return e['action']
    return None


# Fixed ZIP profile used by PluginArchive. Parse the bounded snapshot in place;
# do not let a generic ZIP reader truncate inflated data to a declared length.
BASE_FILES = {'manifest.json', 'README.md', 'icon.png'}
EXTERNAL = {'rules.json', 'main.js'}


def _archive(data):
    error = 'E_ARCHIVE'
    end = len(data) - 22
    require(0 <= end and len(data) <= ZIP_LIMIT, error)
    sig, disk, start, n, total, length, center, comment = struct.unpack_from('<4s4H2IH', data, end)
    require(sig == b'PK\x05\x06' and not (disk or start or comment) and 1 <= n == total <= 5
            and center + length == end, error)
    files = {}
    p, q = center, 0
    for _ in range(n):
        require(p + 46 <= end and q + 30 <= center, error)
        (sig, made, ver, flags, method, tm, dt, crc, packed, size, nl, extra, comment, disk,
         internal, attrs, offset) = struct.unpack_from('<4s6H3I5H2I', data, p)
        require(sig == b'PK\x01\x02' and ver <= 20 and offset == q and not flags & ~2048
                and method in (0, 8) and not (extra or comment or disk or attrs & 0x418)
                and attrs >> 28 in (0, 8) and size <= LIMIT, error)
        require(data[q:q+4] == b'PK\x03\x04' and data[p+6:p+30] == data[q+4:q+28]
                and data[q+28:q+30] == b'\0\0', error)
        p += 46
        q += 30
        require(p + nl <= end and q + nl + packed <= center and data[p:p+nl] == data[q:q+nl], error)
        name = data[p:p+nl].decode('ascii')
        require(name in BASE_FILES | EXTERNAL and name not in files, error)
        require(name != 'main.js' or size <= JS_LIMIT, 'E_LIMIT main.js')
        p += nl
        q += nl
        payload = data[q:q+packed]
        q += packed
        if method == 8:
            stream = zlib.decompressobj(-15)
            try:
                payload = stream.decompress(payload, size + 1)
            except zlib.error as exc:
                raise ValueError(error) from exc
            require(stream.eof and not stream.unused_data and not stream.unconsumed_tail, error)
        require(len(payload) == size and zlib.crc32(payload) == crc, error)
        files[name] = payload
    require('manifest.json' in files and p == end and q == center, error)
    return files


def _regular(path, limit):
    """Read a bounded snapshot; reject links and non-regular files before opening."""
    try:
        require(not path.parent.is_symlink() and stat.S_ISREG(path.lstat().st_mode),
                'not a regular file: ' + path.name)
        flags = os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0) | getattr(os, 'O_NONBLOCK', 0)
        with os.fdopen(os.open(path, flags), 'rb') as src:
            require(stat.S_ISREG(os.fstat(src.fileno()).st_mode), 'not a regular file')
            data = src.read(limit + 1)
    except OSError as exc:
        raise ValueError('E_IO ' + str(path)) from exc
    require(len(data) <= limit, 'E_LIMIT ' + path.name)
    return data


def _expand(files, parent=None):
    # Check the wire format before replacing anything; never merge over bad fields.
    used = set()

    def external(name):
        require(name in EXTERNAL, 'E_ARCHIVE')
        used.add(name)
        if name not in files:
            require(parent is not None, 'missing ' + name)
            files[name] = _regular(parent / name, JS_LIMIT if name == 'main.js' else LIMIT)
        return files[name]

    m = _json(files['manifest.json'])
    check(m, schema)
    if 'rulesFile' in m:
        rules = _json(external(m.pop('rulesFile')))
        check(rules, rules_schema, 'rules')
        m.update(rules)
    for group in GROUPS:
        for row in m[group]:
            a = row['action']
            if 'scriptFile' in a:
                a['script'] = external(a.pop('scriptFile')).decode('utf-8')
    require(files.keys() & EXTERNAL == used, 'E_ARCHIVE unused external file')
    return validate(m)


def _load(path):
    path = Path(path)
    if path.suffix == '.minisplugin':
        files = _archive(_regular(path, ZIP_LIMIT))
        return _expand(files), files
    files = {'manifest.json': _regular(path, LIMIT)}
    return _expand(files, path.parent), files


def read(p):
    """Return the validated, fully expanded manifest, never the source stubs."""
    return _load(p)[0]


def _zip(files):
    out = io.BytesIO()
    with zipfile.ZipFile(out, 'w') as z:
        for name, data in files.items():
            z.writestr(zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED)
    return out.getvalue()


def pack(p, out):
    m, files = _load(p)
    blob = _zip(files)  # Keep original bytes, not re-encoded JSON or expanded scripts.
    require(_expand(_archive(blob)) == m, 'E_ARCHIVE round trip')
    out = Path(out)
    require(not out.is_symlink(), 'output directory symlink')
    out.mkdir(exist_ok=True, parents=True)
    dest = out / (m['id'] + '-' + m['version'] + '.minisplugin')
    require(not dest.is_symlink(), 'output file symlink')
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        f = Path(tmp) / dest.name
        f.write_bytes(blob)
        f.replace(dest)
    print(dest)


def _event_cli(m, args):
    settings = None
    if '--settings' in args:
        require(len(args) >= 3 and args[-2] == '--settings', 'expected --settings JSON')
        settings = _json(args[-1])
        require(type(settings) is dict, 'settings')
        args = args[:-2]
    require(len(args) in (1, 2), 'event PATH [NAME] STATUS')
    if len(args) == 1:
        name, status = 'turn.ended', args[0]
    elif args[1] in EVENTS:
        status, name = args
    else:
        name, status = args
    a = event_action(m, name, status, settings)
    if a:
        preview = a['text'].replace('{{status}}', status).replace('{{event}}', name)
        print(a['kind'], preview, '(template only)')


def main(args):
    require(args, __doc__)
    op = args[0]
    if op == 'schema':
        require(len(args) == 1 or list(args[1:]) == ['rules'], 'schema [rules]')
        print(json.dumps(schema if len(args) == 1 else rules_schema, indent=2))
    elif op == 'test' and len(args) in (1, 2):
        with tempfile.TemporaryDirectory(prefix='minis-sdk-') as tmp:
            _test(Path(tmp), Path(args[1]) if len(args) == 2 else Path(tmp) / 'dist')
    elif op == 'check' and len(args) == 2:
        print(read(args[1])['id'], 'OK')
    elif op == 'pack' and len(args) == 3:
        pack(Path(args[1]), Path(args[2]))
    elif op == 'event' and len(args) >= 3:
        _event_cli(read(args[1]), args[2:])
    elif op in ('args', 'output') and len(args) == 4:
        m = read(args[1])
        tools = {t['name']: t for t in m['tools']}
        require(args[2] in tools, 'tool name')
        t = tools[args[2]]
        if op == 'args':
            validate_parameters(t, _json(args[3]))
        else:
            validate_output(t, args[3])
        print(args[2], op, 'OK')
    else:
        raise ValueError(__doc__)


# Fixtures are local to test; a standalone copy of plugin.py needs no example tree.
def _legacy_fixtures():
    base = dict(api=1, author='Example', version='1.0.0', settings=[], commands=[], tools=[], events=[])

    def cmd(name, text, kind='card', **options):
        return dict(name=name, description='显示输入内容', input=True,
                    action=dict(kind=kind, text=text, **options))

    yield dict(base, id='org.starter', name='示例', permissions=['command'],
               commands=[cmd('hello', '{{input}}')])
    yield dict(base, api=2, id='demo.count', name='字符统计', permissions=['command', 'script'],
               commands=[cmd('countchars', '{{input}}', script='return String([...sdk.input].length) + " characters";')])
    text = '{{setting.label}}：{{input}}'
    yield dict(base, id='demo.format', name='组内格式化', permissions=['command', 'model', 'draft'],
               settings=[dict(key='label', label='前缀', value='备注')],
               commands=[cmd('formatnote', text, 'draft')],
               tools=[dict(name='wraptext', description='Add a configured prefix to the given text',
                           action=dict(kind='return', text=text))])
    yield dict(base, id='demo.turn', name='回合状态', permissions=['event', 'storage', 'command'],
               commands=[dict(cmd('lastturn', '上次：{{state}}'), description='查看本组上次结束状态', input=False)],
               events=[dict(name='turn.ended', when='always', action=dict(kind='store', text='{{status}}'))])


def _demo():
    m = dict(api=3, id='demo.structured', name='整数求和', version='1.0.0', author='Example',
             permissions=['model', 'script', 'event'],
             settings=[dict(key='notify', label='失败时提醒', kind='toggle', value='true')],
             commands=[], tools=[], events=[], rulesFile='rules.json')

    def integer(key, desc):
        return dict(name=key, description=desc, type='integer', required=True)

    add = dict(name='sumints', description='返回两个整数的和',
               parameters=[integer('a', '第一个整数'), integer('b', '第二个整数')],
               output=[integer('total', '两个整数的和')],
               action=dict(kind='return', text='{{arg.a}} + {{arg.b}}', scriptFile='main.js'))
    alarm = dict(name='tool.ended', when='failed', action=dict(kind='card', title='工具执行失败',
                 style='warning', text='{{event}}: {{status}}', condition=dict(key='notify', equals='true')))
    rules = dict(commands=[], tools=[add], events=[alarm])
    js = b'return JSON.stringify({total:sdk.args.a+sdk.args.b});'
    return {'manifest.json': _encode(m), 'rules.json': _encode(rules), 'main.js': js}


def _test_api4(reject, auto):
    base = dict(api=4, author='Example', id='demo.live', name='Live', version='1.0.0',
                settings=[], commands=[], tools=[], events=[], permissions=['event'])
    card = dict(kind='card', text='ok')
    cmd = dict(name='show', description='Show', input=False, action=card)
    ev = dict(name='turn.ended', when='always', action=card)
    model = dict(name='show', description='Show', action=dict(kind='return', text='ok'))

    def with_command(a, *permissions, **options):
        return dict(base, commands=[dict(cmd, action=a, **options)], permissions=['command', *permissions])

    added = {'step.ended': ['tools', 'answer'], 'usage.updated': ['updated'],
             'handoff.started': ['started'], 'handoff.ended': ['saved', 'failed'],
             'queue.changed': ['queued', 'empty']}
    rows = [dict(ev, name=name) for name in [*EVENTS_V3, *added]]
    all_events = validate(dict(base, events=rows))
    reject(check, dict(base, events=rows + [ev]), schema)
    reject(check, dict(base, api=3, events=rows[:6] + [ev]), schema)
    for name, states in added.items():
        row = dict(ev, name=name)
        reject(validate, dict(base, events=[dict(row, when='finished')]))
        reject(event_action, all_events, name, 'always')  # Filter, not a delivered status.
        for api in (1, 2, 3):
            reject(validate, dict(base, api=api, events=[row]))
            reject(event_action, dict(base, api=api), name, states[0])
        for status in states:
            require(event_action(all_events, name, status) == card)
            one = validate(dict(base, events=[dict(row, when=status)]))
            for actual in states:
                require(bool(event_action(one, name, actual)) == (actual == status))

    host = '{{host.now}} {{host.unix}} {{host.name}} {{host.version}}'
    context = ('{{context.messageCount}} {{context.queued}} {{context.inputTokens}} {{context.outputTokens}} '
               '{{context.cacheRead}} {{context.cacheWrite}} {{context.running}} {{context.canResume}} {{context.grouped}}')
    info = dict(card, context=True, scope='session', text=context + ' {{kv.a_1}} ' + host)
    validate(with_command(dict(card, text=host)))
    file_cmd = dict(cmd, name='read', file=True, input=True, action=dict(card, text=host + ' {{input}}'))
    model['action']['text'] = host + ' {{input}}'
    validate(dict(base, commands=[file_cmd], tools=[model], permissions=['command', 'file', 'model']))
    validate(with_command(dict(info, kind='draft'), 'storage', 'context', 'draft'))
    validate(with_command(dict(kind='store', context=True, text=context + ' {{state}}'), 'storage', 'context'))
    validate(dict(base, permissions=['event', 'storage', 'context'], events=[dict(ev, action=info)]))
    for token in ('{{host.time}}', '{{context.input}}', '{{kv.}}', '{{kv.A}}', '{{kv.a.b}}', '{{kv.a1234567890123456}}'):
        reject(validate, with_command(dict(info, text=token), 'context', 'storage'))
    for text in ('{{context.queued}}', '{{kv.a}}'):
        # Permissions from another action must not enable these bindings here.
        other = dict(cmd, name='other', action=dict(card, text=text))
        reject(validate, dict(with_command(info, 'context', 'storage'), commands=[dict(cmd, action=info), other]))
    for api in (1, 2, 3):
        reject(validate, dict(with_command(dict(card, text=host)), api=api))
        for permission in ('context', 'export'):
            reject(check, dict(with_command(card, permission), api=api), schema)

    features = [(dict(context=True), 'context'), (dict(scope='group'), 'storage'), (dict(live=True), 'event'),
                (dict(buttons=['copy']), 'export'), (dict(buttons=['share']), 'export'),
                (dict(buttons=['draft']), 'draft'), (dict(buttons=['newDraft']), 'draft')]
    for feature, permission in features:
        a = dict(card, **feature)
        validate(with_command(a, permission))
        reject(validate, with_command(a))
        reject(validate, with_command(card, permission))
        reject(check, dict(cmd, **feature), command)
        reject(check, dict(file_cmd, action=a), command)
        reject(check, dict(model, action=dict(model['action'], **feature)), tool)
        for kind in HANDOFF:
            reject(check, dict(cmd, action=dict(kind=kind, text='-', **feature)), command)
        for api in (1, 2, 3):
            reject(check, dict(with_command(a), api=api), schema)
        if 'buttons' in feature or 'live' in feature:
            reject(check, dict(ev, action=a), event)
            for kind in ('draft', 'store'):
                reject(check, dict(cmd, action=dict(a, kind=kind)), command)
    buttons = ['copy', 'share', 'draft', 'newDraft']
    validate(with_command(dict(card, buttons=buttons), 'draft', 'export', input=True))
    reject(check, dict(cmd, input=True, action=dict(card, live=True)), command)
    for bad in ([], ['copy', 'copy'], ['open'], buttons + ['share'], 'draft'):
        reject(check, dict(cmd, action=dict(card, buttons=bad)), command)
    for bad in (dict(context=False), dict(context=1), dict(live=False), dict(live=1), dict(scope='global'),
                dict(kind='store', scope='group'), dict(key='k'), dict(kind='draft', key='k'), dict(kind='store', key='k')):
        reject(check, dict(cmd, action=dict(card, **bad)), command)
    for kind in ('set', 'append', 'increment', 'remove', 'patch'):
        a = dict(kind=kind, scope='group', text='-' if kind == 'remove' else '{{kv.count}}')
        perms = ['storage']
        if kind == 'patch':
            reject(check, dict(cmd, action=a), command)
            a['script'] = 'return "{}";'
            perms.append('script')
            reject(check, dict(cmd, action=dict(a, key='count')), command)
        else:
            reject(check, dict(cmd, action=a), command)
            for key in ('', 'Upper', 'a.b', 'a'*17):
                reject(check, dict(ev, action=dict(a, key=key)), event)
            a['key'] = 'count'
        validate(with_command(a, *perms))
        validate(dict(base, events=[dict(ev, action=a)], permissions=['event', *perms]))
        reject(validate, with_command(a, *perms[1:]))
        reject(check, dict(file_cmd, action=a), command)
        reject(check, dict(model, action=a), tool)
        reject(check, dict(cmd, action={k: v for k, v in a.items() if k != 'scope'}), command)
        for api in (1, 2, 3):
            reject(validate, dict(with_command(a, *perms), api=api))
        if kind == 'remove':
            for extra in (dict(text='x'), dict(script='x'), dict(scriptFile='main.js')):
                reject(check, dict(ev, action=dict(a, **extra)), event)

    # Expand the external form and enforce the enclosing API and exact permissions again.
    panel = dict(cmd, action=dict(info, live=True, buttons=buttons))
    patch = dict(kind='patch', text='-', scope='session', scriptFile='main.js')
    rules = dict(commands=[panel, file_cmd], tools=[model],
                 events=[dict(ev, name='queue.changed', when='empty', action=patch)])
    permissions = ['command', 'model', 'script', 'draft', 'event', 'storage', 'file', 'handoff', 'context', 'export']
    stub = dict(auto, permissions=permissions, rulesFile='rules.json')
    files = {'manifest.json': _encode(stub), 'rules.json': _encode(rules), 'main.js': b'return "{}";'}
    expanded = _expand(_archive(_zip(files)))
    require(event_action(expanded, 'queue.changed', 'empty')['script'] == files['main.js'].decode())
    for p in permissions:
        bad = dict(stub, permissions=[x for x in permissions if x != p])
        reject(_expand, dict(files, **{'manifest.json': _encode(bad)}))
    for row in (dict(ev, name='step.ended'), dict(ev, action=dict(card, text=host)),
                dict(ev, action=dict(card, scope='group'))):
        raw = dict(base, rulesFile='rules.json', permissions=['event'] + (['storage'] if 'scope' in row['action'] else []))
        external = _encode(dict(commands=[], tools=[], events=[row]))
        _expand({'manifest.json': _encode(raw), 'rules.json': external})
        reject(_expand, {'manifest.json': _encode(dict(raw, api=3)), 'rules.json': external})


def _test(tmp, out):
    rejected = 0

    def reject(fn, *args):
        nonlocal rejected
        try:
            fn(*args)
        except ValueError:
            rejected += 1
            return
        raise AssertionError('accepted by ' + fn.__name__ + ': ' + str(args)[:180])

    src = tmp / 'manifest.json'
    for fixture in _legacy_fixtures():
        folder = 'template' if fixture['id'] == 'org.starter' else 'examples/' + fixture['id']
        original = HERE / folder / src.name
        src.write_bytes(_regular(original, LIMIT) if original.exists() else _encode(fixture))
        old = read(src)
        if folder != 'template':
            pack(src, out)
        for update in [dict(permissions=[]), dict(api=9), dict(id='../bad'), dict(unknown=1),
                       dict(name='a'*65), dict(api=True), dict(name='界'*22)]:
            reject(validate, dict(old, **update))
    require(event_action(old, 'turn.ended', 'finished')['kind'] == 'store')
    for api in (1, 2):
        for feature in ('kind', 'condition', 'title', 'style', 'parameters', 'output', 'event', 'scriptFile'):
            one = dict(old, api=api)
            if feature == 'kind':
                one['settings'] = [dict(key='x', label='X', value='', kind='text')]
            elif feature in ('parameters', 'output'):
                one['permissions'] = one['permissions'] + ['model']
                one['tools'] = [dict(name='x', description='X', action=dict(kind='return', text='x'),
                                     **{feature: [dict(name='x', description='X', type='string', required=True)]})]
            elif feature == 'event':
                one['events'] = [dict(old['events'][0], action=dict(kind='store', text='{{event}}'))]
            else:
                one = copy.deepcopy(one)
                one['settings'] = [dict(key='x', label='X', value='')]
                one['commands'][0]['action'][feature] = dict(condition=dict(key='x', equals=''),
                    title='X', style='info', scriptFile='main.js')[feature]
                if feature == 'scriptFile':
                    one['permissions'].append('script')
            reject(validate, one)

    files = _demo()
    for name, data in files.items():
        (tmp / name).write_bytes(data)
    pack(src, out)
    package = out / 'demo.structured-1.0.0.minisplugin'
    m = read(src)
    require(read(package) == m and 'rulesFile' not in m)
    require(_archive(package.read_bytes()) == files)
    add = m['tools'][0]
    require('scriptFile' not in add['action'] and add['action']['script'].encode() == files['main.js'])
    validate_parameters(add, {'a': 2, 'b': 3})
    require(validate_output(add, '{"total":5}') == {'total': 5})
    for bad in ({'a': True, 'b': 3}, {'a': 2}, {'a': 2, 'b': 3, 'z': 1}):
        reject(validate_parameters, add, bad)
    for bad in ('[]', '{}', '{"total":false}', '{"total":1.2}', '{"total":1,"total":2}', '{"total":1,"x":3}'):
        reject(validate_output, add, bad)
    require(event_action(m, 'tool.ended', 'failed') and not event_action(m, 'tool.ended', 'finished'))
    require(not event_action(m, 'tool.ended', 'failed', {'notify': 'false'}))
    reject(event_action, m, 'turn.ended', 'failed')

    def change(path, replacement):
        clone = copy.deepcopy(m)
        obj = clone
        for key in path[:-1]:
            obj = obj[key]
        obj[path[-1]] = replacement
        return clone

    setting = dict(key='limit', label='Limit', kind='integer', min=-1000000, max=1000000, value='0')
    choice = dict(key='flavor', label='Flavor', kind='choice', options=['甲', '乙'], value='甲')
    text = dict(key='prefix', label='Prefix', value='')
    more = m['settings'] + [setting, choice, text, dict(text, key='suffix', kind='text')]
    validate(dict(m, settings=more))
    for val in ('-1000000', '0', '1000000'):
        _setting(setting, val)
    for val in ('-0', '+1', ' 1', '1 ', '00', '01', '-01', '１', '1.0', '1000001', 0, False):
        reject(_setting, setting, val)
    for bad in (dict(setting, min=True), dict(setting, max=2.0), dict(setting, min=1),
                dict(setting, min=-1000001), dict(setting, options=['1', '2']),
                dict(text, options=['a', 'b']), dict(text, kind='toggle', value='1'),
                dict(choice, value='丙'), dict(choice, max=1), dict(choice, options=['甲']*2),
                dict(choice, options=['甲', '']), dict(choice, options=['甲', '乙\n']),
                dict(choice, options=['甲', '乙'*22])):
        reject(validate, dict(m, settings=m['settings'] + [bad]))
    for part in ('parameters', 'output'):
        f = add[part][0]
        for bad in ([], [f]*9, [f, dict(f, description='conflict')], [dict(f, required=False)],
                    [dict(f, name='0x')], [dict(f, required=1)], [dict(f, type='object')],
                    [dict(f, description='')], [dict(f, description='界'*67)], [dict(f, extra=1)]):
            reject(validate, change(['tools', 0, part], bad))
    for template in ('{{event}}', '{{arg.z}}', '{{state}}', '{{arg.a}}}', '{{arg}}'):
        reject(validate, change(['tools', 0, 'action', 'text'], template))
    mixed = change(['tools', 0, 'action', 'text'], '{{input}}:{{arg.b}}')
    validate(mixed)
    del mixed['tools'][0]['parameters']
    reject(validate, mixed)
    mixed['tools'][0]['action']['text'] = '{{input}}'
    validate(mixed)
    validate_parameters(mixed['tools'][0], {'text': 'ok'})
    reject(validate, change(['tools', 0, 'action', 'style'], 'info'))
    for key, v in [('condition', {'key': 'bad', 'equals': ''}), ('title', 'x\ny'), ('title', ''),
                   ('title', '界'*22), ('style', 'error'), ('kind', 'draft'), ('text', '{{arg.a}}')]:
        reject(validate, change(['events', 0, 'action', key], v))
    all_events = [dict(m['events'][0], name=name, when='always') for name in EVENTS_V3]
    validate(dict(m, events=all_events))
    for name, states in EVENTS_V3.items():
        for state in states:
            e = dict(m['events'][0], name=name, when=state)
            require(event_action(validate(dict(m, events=[e])), name, state))
    reject(validate, dict(m, events=m['events']*2))
    reject(validate, change(['events', 0, 'when'], 'started'))
    reject(validate, dict(m, permissions=['event', 'model']))

    raw = _json(files['manifest.json'])
    rules = _json(files['rules.json'])
    for update in (dict(api=2), dict(events=m['events']), dict(rulesFile='./rules.json')):
        reject(_expand, dict(files, **{'manifest.json': _encode(dict(raw, **update))}))
    for bad in (dict(rules, extra=[]), dict(tools=[]), dict(rules, events=None)):
        reject(_expand, dict(files, **{'rules.json': _encode(bad)}))
    for update in (dict(script='x'), dict(scriptFile='../main.js'), dict(scriptFile='other.js')):
        bad = copy.deepcopy(rules)
        bad['tools'][0]['action'].update(update)
        reject(_expand, dict(files, **{'rules.json': _encode(bad)}))
    for name in EXTERNAL:
        reject(_expand, {k: v for k, v in files.items() if k != name})
        reject(_expand, {'manifest.json': _encode(m), name: files[name]})
        path = tmp / name
        path.unlink()
        path.symlink_to(src)
        reject(pack, src, out)
        path.unlink()
        path.write_bytes(files[name])
    for name, limit in [('manifest.json', LIMIT), ('rules.json', LIMIT), ('main.js', JS_LIMIT)]:
        path = tmp / name
        path.write_bytes(files[name].ljust(limit))
        read(src)
        path.write_bytes(files[name].ljust(limit + 1))
        reject(read, src)
        path.write_bytes(files[name])
    many = dict(rules, tools=[dict(rules['tools'][0], name='t'+str(i)) for i in range(8)])
    reject(_expand, dict(files, **{'rules.json': _encode(many), 'main.js': b'x'*JS_LIMIT}))
    reject(_expand, dict(files, **{'rules.json': b'{"tools":[],' + files['rules.json'][1:]}))
    reject(_expand, dict(files, **{'main.js': b'\xff'}))
    full = dict(files, **{'README.md': b'info', 'icon.png': b'image'})
    require(_expand(_archive(_zip(full))) == m)
    reject(_archive, _zip(dict(full, extra=b'')))
    reject(_archive, _zip(dict(files, **{'dir/x': b''})))
    reject(_archive, _zip(files) + b'junk')
    auto = dict(api=4, id='qa.bridge', name='qa', author='qa', version='1.0.0',
                handoff=dict(thresholdKey='n', unitKey='u'), permissions=['handoff'],
                settings=[dict(key='n', label='n', kind='integer', value='95', min=1, max=1000),
                          dict(key='u', label='u', kind='choice', value='step', options=['step','turn'])],
                commands=[], tools=[], events=[])
    validate(auto)
    for x in [dict(api=3), dict(permissions=['model']), dict(handoff=dict(auto['handoff'], path='x')),
              dict(settings=auto['settings'][1:]), dict(settings=[auto['settings'][0], dict(auto['settings'][1], options=['step','x'])])]:
        reject(validate, dict(auto, **x))
    for limits in [dict(min=0),dict(max=1001)]:
        reject(validate, dict(auto,settings=[dict(auto['settings'][0],**limits),auto['settings'][1]]))
    for k in HANDOFF:
        cmd = {'name':'demo','description':'demo','input':False,'action':{'kind':k,'text':'-'}}
        a = dict(auto, commands=[cmd], permissions=['command','handoff'])
        require(_expand(_archive(_zip({'manifest.json':_encode(a)}))) == a)
        for param in [dict(text='{{state}}'),dict(script='return sdk.input;'),dict(title='TITLE')]:
            reject(validate,dict(a,commands=[dict(cmd,action=dict(cmd['action'], **param))]))
        reject(validate,dict(a,commands=[dict(cmd,input=True)]))
        for api in [1,2,3,4]:
            old = dict(a,api=api,settings=[],permissions=['command'])
            del old['handoff']
            reject(validate,old)
    print('PASS: API 4 handoff schema, reference, permission and closed-action tests')
    _test_api4(reject, auto)
    print('PASS: API 4 events, templates, storage, buttons, live, permissions and rulesFile')
    print('PASS: pack, round trip and negative cases; API 1/2/3/4,', rejected, 'rejected')


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except (OSError, ValueError) as exc:
        sys.exit(str(exc))
