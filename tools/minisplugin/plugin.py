#!/usr/bin/env python3
"""Minis plugin SDK 1/2. No network; never execute JS during package inspection."""
import json, re, sys, zipfile, struct, unicodedata, copy
from pathlib import Path
HERE=Path(__file__).resolve().parent

def require(cond, err='E_MANIFEST'):
    if not cond: raise ValueError(err)

def obj(**props): return dict(type='object',required=list(props),properties=props,additionalProperties=False)
def arr(item,n): return dict(type='array',items=item,maxItems=n)
def string(n,rx=None,minimum=1):
    s=dict(type='string',minLength=minimum,maxLength=n)
    if rx: s['pattern']='^'+rx+'$'
    return s
alias=string(16,'[a-z][a-z0-9_]{0,15}')
def action(*kinds):
    a=obj(kind={'enum':kinds},text=string(2048));a['properties']['script']=string(8192);return a
schema=obj(api={'enum':[1,2]},id=string(25,'[a-z][a-z0-9]{1,11}[.][a-z][a-z0-9]{1,11}'),name=string(64),author=string(64),version=string(14,r'(?:0|[1-9][0-9]{0,3})(?:[.](?:0|[1-9][0-9]{0,3})){2}'),permissions=arr({'enum':['command','model','script','draft','event','storage']},6),settings=arr(obj(key=alias,label=string(64),value=string(512,minimum=0)),8),commands=arr(obj(name=alias,description=string(200),input={'type':'boolean'},action=action('card','draft','store')),8),tools=arr(obj(name=alias,description=string(200),action=action('return')),8),events=arr(obj(name={'enum':['turn.ended']},when={'enum':['always','finished','stopped']},action=action('card','store')),1))
schema['$schema']='https://json-schema.org/draft/2020-12/schema'
schema['properties']['permissions']['uniqueItems']=True

def check(x,s,k='manifest'):
    if 'enum' in s:
        require(x in s['enum'] and type(x)==type(s['enum'][0]),k);return
    t=s['type']; require(type(x)=={'object':dict,'array':list,'boolean':bool,'string':str}[t],k)
    if t=='object':
        require(set(s['required'])<=set(x)<=set(s['properties']),k+' fields')
        for a,b in x.items(): check(b,s['properties'][a],a)
    if t=='array':
        require(len(x)<=s['maxItems'],k)
        for item in x: check(item,s['items'],k)
    if t=='string':
        require(s['minLength']<=len(x.encode())<=s['maxLength'] and all((ord(c)>=32 and ord(c)!=127) or (k in ('script','text') and c=='\n') for c in x),k)
        if 'pattern' in s: require(re.fullmatch(s['pattern'],x),k)

def validate(m):
    check(m,schema); need=set(); settings={'setting.'+s['key'] for s in m['settings']}
    require(len(settings)==len(m['settings']),'duplicate settings')
    for group,cap in [('commands','command'),('tools','model'),('events','event')]:
        names=set('clear compact memory thinking remember forget'.split()) if group=='commands' else set()
        for row in m[group]:
            require(row['name'] not in names,'E_CONFLICT');names.add(row['name']);need.add(cap)
            a=row['action']; text=a['text']; allowed=set(settings)
            if 'script' in a: require(m['api']==2,'E_API');need.add('script')
            if a['kind']=='draft': need.add('draft')
            if a['kind']=='store' or '{{state}}' in text: need.add('storage')
            if cap!='model': allowed.add('state')
            if cap=='event': allowed.add('status')
            if cap=='model' or row.get('input'): allowed.add('input')
            for v in re.findall(r'\{\{([^{}]*)\}\}',text):
                require(v in allowed,'E_MANIFEST '+v);text=text.replace('{{'+v+'}}','')
            require(not set('{}').intersection(text),'braces')
    require(need and sorted(need)==sorted(m['permissions']),'E_PERMISSION '+str(sorted(need)))
    return m

def unique(pairs):
    require(len({unicodedata.normalize('NFC',k) for k,v in pairs})==len(pairs),'duplicate JSON key');return dict(pairs)

def read(p):
    require(p.stat().st_size<=262144,'E_LIMIT'); data=p.read_bytes()
    if p.suffix=='.minisplugin':
        with zipfile.ZipFile(p) as z:
            names=set(z.namelist());require('manifest.json' in names and names<={'manifest.json','README.md','icon.png'} and len(names)==len(z.infolist()) and not z.comment,'E_ARCHIVE')
            offset=0
            for i in z.infolist():
                require(i.header_offset==offset and i.file_size<=65536 and i.compress_type in (0,8) and not (i.flag_bits&~2048) and not (i.comment or i.extra or i.external_attr&0x418) and (i.external_attr>>28) in (0,8),'E_ARCHIVE')
                h=struct.unpack_from('<4s5H3I2H',data,offset)
                require(h[-1]==0 and h[2]==i.flag_bits and h[3]==i.compress_type and h[6:9]==(i.CRC,i.compress_size,i.file_size),'E_ARCHIVE')
                offset+=30+h[-2]+i.compress_size;z.read(i)
            require(offset==z.start_dir,'E_ARCHIVE');data=z.read('manifest.json')
    require(len(data)<=65536,'E_LIMIT');return validate(json.loads(data.decode(),object_pairs_hook=unique))

def pack(p,out):
    m=read(p);out.mkdir(exist_ok=True,parents=True);f=out/(m['id']+'-'+m['version']+'.minisplugin')
    with zipfile.ZipFile(f,'w') as z: z.writestr(zipfile.ZipInfo('manifest.json'),p.read_bytes(),compress_type=8)
    require(read(f)==m);print(f)

def main(args):
    op=args[0]
    if op=='schema': print(json.dumps(schema,indent=2));return
    p=Path(args[1])
    if op=='check': print(read(p)['id'],'OK')
    elif op=='pack': pack(p,Path(args[2]))
    elif op=='event':
        m=read(p); status=args[2]; require(status in ('finished','stopped'))
        for e in m['events']:
            if e['when'] in ('always',status): print(e['action']['kind'],e['action']['text'].replace('{{status}}',status),'(template only)')
    elif op=='test':
        read(HERE/'template/manifest.json')
        for f in sorted((HERE/'examples').glob('*/manifest.json')): pack(f,p)
        for update in [dict(permissions=[]),dict(api=9),dict(id='../bad'),dict(unknown=1),dict(name='a'*65)]:
            try: validate(dict(read(f),**update))
            except ValueError: continue
            raise AssertionError(update)
        print('PASS: pack, round trip and negative cases')
    else: raise ValueError(op)
if __name__=='__main__': main(sys.argv[1:])
