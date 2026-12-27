#!/usr/bin/env python3
"""Offline integration tests. No real computer, live endpoint or keychain."""
from pathlib import Path
import hashlib,json,subprocess
root=Path(__file__).resolve().parents[2]
b=root/'src/ios/Providers/MinisProviders'
# OpenMinis/MinisProviders 9315cc2c96075d817859b3f2299db69efabd4d1e
pins={
 'ollama-native':'89aa14000fee945029855e90a8cef1d01d388c910de2bd8f8d83d0897f6a87a7',
 'openai-relay-with-headers':'be64fe73fe6be34f441fc882b1c410db57cccfd8aa0e0fe8f91ccc0fbc38457e',
 'http-sandbox':'997afc86080873278895fdde9a4c150c87bcb4340893546dbea530e3cbaf4968',
 'ssh-with-phone-commands':'62c7f09e465152832698227e16a357e45d30a4f6b47af7c2e724f5965cbec066',
 'microterm-for-minis':'0fe12c80aeeb83e799b662af6461e1b1585fc14f9b22d1d25db88f6fb5d4adcf'}
files={f.parent.name:f.read_bytes() for f in b.glob('*/*/provider.js')}
assert set(files)==set(pins) and (b/'LICENSE').is_file()
for name,data in files.items():
    assert 0<len(data)<=262144 and hashlib.sha256(data).hexdigest()==pins[name],name
payload=dict(worker=(b/'worker.js').read_text(),files={k:v.decode() for k,v in files.items()})
program='const {worker,files}='+json.dumps(payload)+';\n'+r'''
const vm=require('node:vm'),assert=require('node:assert/strict');
const meta={}, ollama='ollama-native', relay='openai-relay-with-headers',ssh='ssh-with-phone-commands',micro='microterm-for-minis',box='http-sandbox';
function run(name,op,opts={},host=()=>{throw Error('unexpected native access')}){
  const out=[],calls=[];
  return new Promise((resolve,reject)=>{
    const w={crypto:require('node:crypto').webcrypto,URL,URLSearchParams,TextDecoder,TextEncoder,AbortController,btoa,atob,console,setTimeout,clearTimeout};
    w.self=w;
    w.postMessage=async m=>{
      try {
        const msg=JSON.parse(JSON.stringify(m));
        if(msg.done||msg.failed)return resolve({out,calls,...msg});
        const {seq,method,payload}=msg;
        let result=true;
        if(method==='emit')out.push(payload.value);
        else {calls.push([method,payload]);result=await host(method,payload);}
        queueMicrotask(()=>w.onmessage({data:{seq,result}}));
      } catch(e){reject(e);}
    };
    vm.runInNewContext(worker,w,{timeout:2500});
    const m=meta[name]||{};
    const config=Object.fromEntries((m.fields||[]).map(f=>[f.key,f.initial]));
    w.onmessage({data:{source:files[name],id:m.id,computer:m.computer,format:m.format,instance:'test',op,config,
       req:{command:'fixture',env:{},session:'test',timeout:10},...opts}});
  });
}
async function test(){
  for(const name of Object.keys(files)){
    const a=await run(name,'inspect');assert.equal(a.done,true,name);assert.equal(a.out.length,1);assert.equal(a.calls.length,0);
    const m=meta[name]=a.out[0];assert.equal(m.computer,![ollama,relay].includes(name));
    assert.ok(m.fields.every(f=>typeof f.initial==='string' && f.key && f.label && f.type));
    console.log('REGISTER',name,m.id,m.fields.map(f=>f.key).join(','));
  }
  assert.equal(new Set(Object.values(meta).map(m=>m.id)).size,5);
  for(const source of ['',files[ollama].replace('static api = 1','static api = 2'),files[ollama]+';registerProvider(Ollama);'])
    assert.equal((await run('bad','inspect',{source})).failed,true);
  const url='https://fixture.example', req={body:{stream:true,model:'tiny',messages:[{role:'user',content:[{type:'text',text:'hello'}]}],max_tokens:8,tools:[{}],parallel_tool_calls:true}};
  let a=await run(ollama,'models',{config:{baseURL:url}},(k,p)=>{assert.equal(p.url,url+'/api/tags');return {status:200,text:'{"models":[{"name":"tiny"}]}'};});
  assert.equal(a.out[0][0].id,'tiny');
  const lines=['{"message":{"content":"hi"}}','{"done":true,"done_reason":"length"}'];
  a=await run(ollama,'send',{config:{baseURL:url+'/'},req},(k,p)=>{
    if(k==='line')return lines.shift()??null;
    assert.equal(p.url,url+'/api/chat');assert.equal(p.body.messages[0].content,'hello');assert.ok(!p.body.tools);return {status:200,handle:'h'};
  });
  assert.equal(a.out[0].choices[0].delta.content,'hi');assert.equal(a.out[1].choices[0].finish_reason,'length');
  const sse=['data: {"choices":[{"delta":{"content":"ok"}}]}','','data: [DONE]',''];
  a=await run(relay,'send',{config:{baseURL:url+'/v1',region:'eu',strictTools:'true'},req},(k,p)=>{
    if(k==='line')return sse.shift()??null;
    assert.equal(p.headers['X-Relay-Region'],'eu');assert.equal(p.headers['X-Relay-Strict'],'1');assert.equal(p.body.max_completion_tokens,8);
    assert.ok(!('max_tokens' in p.body||'parallel_tool_calls' in p.body));return {status:200,handle:'h'};
  });
  assert.equal(a.out[0].choices[0].delta.content,'ok');
  const http=(text,full=false)=>(k,p)=>p.url.endsWith('/health')?{status:200,text:JSON.stringify({full})}:{status:200,text};
  a=await run(box,'exec',{config:{url}},http('{"output":"mock"}\n{"exitCode":0}'));
  assert.deepEqual(a.out,[{stdout:'mock'},{exit:0}]);
  assert.equal((await run(box,'exec',{config:{url}},http(''))).failed,true);
  assert.equal((await run(box,'exec',{config:{url}},http('',true))).notStarted,true);
  assert.ok(meta[micro].terminal&&meta[ssh].terminal);
  console.log('PASS: five registrations, rejection, discovery, NDJSON, relay rules, SSE, sandbox output, missing exit and capacity');
}
const watchdog=setTimeout(()=>process.exit(2),15000);
test().then(()=>clearTimeout(watchdog),e=>{console.error(e);process.exit(1)});
'''
subprocess.run(['node','-'],input=program,text=True,check=True,timeout=30,cwd=root)
