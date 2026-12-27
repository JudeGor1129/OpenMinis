// One worker per invocation. Host policy is enforced in Swift, never by this file alone.
'use strict';
const calls=new Map(), aborter=new AbortController();
let seq=0,terminal,C,computer;
function rpc(method,payload={}) {
  return new Promise((resolve,reject)=>{calls.set(++seq,{resolve,reject});postMessage({seq,method,payload});});
}
const emit=value=>rpc('emit',{value});
const encode=s=>btoa(unescape(encodeURIComponent(s)));
const decode=s=>new TextDecoder().decode(Uint8Array.from(atob(s),c=>c.charCodeAt(0)));
class Provider {}
class OpenAIProvider extends Provider { static format='openai-chat' }
class OpenAIResponsesProvider extends Provider { static format='openai-responses' }
class AnthropicProvider extends Provider { static format='anthropic' }
class GeminiProvider extends Provider { static format='gemini' }
class ComputerProvider {}
class ProviderError extends Error {constructor({status,body}){super('HTTP '+status);Object.assign(this,{status,body});}}
function register(type,isComputer) {
  if(C || !(type.prototype instanceof (isComputer?ComputerProvider:Provider)) || type.api!==1 ||
    !/^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$/.test(type.id) || !type.name || !type.version) throw Error('definition');
  C=type; computer=isComputer;
}
async function fetchAPI(url,opts={}) {
  if(opts.signal?.aborted) throw Error('abort');
  const r=await rpc('fetch',{...opts,signal:undefined,url});
  async function* lines(){
    if(!r.handle){yield* r.text.split(/\r?\n/);return;}
    while(true){const s=await rpc('line',{handle:r.handle}); if(s==null)break;yield s;}
  }
  async function* events(){
    let event='',data=[];
    for await(const l of lines()){
      if(l.startsWith('event:'))event=l.slice(6).trim();
      if(l.startsWith('data:'))data.push(l.slice(5).trimStart());
      if(!l&&data.length){yield {event,data:data.join('\n')};event='';data=[];}
    }
    if(data.length)yield {event,data:data.join('\n')};
  }
  async function readText(){if(!r.handle)return r.text;let v='';for await(const s of lines())v+=s+'\n';return v;}
  let json;try{json=JSON.parse(r.text);}catch{}
  return {...r,ok:r.status>=200&&r.status<300,json,lines,events,readText};
}
function sshConnection(){
  const send=(op,p={})=>rpc('ssh',{op,...p});
  const channel=async(op,p)=>{
    const {channel}=await send(op,p);
    const fn=(k,m)=>send(k,{channel,...m});
    const close=()=>fn('cancel').catch(()=>{});
    return {close,write:data=>fn('write',{data}),resize:(cols,rows)=>fn('resize',{cols,rows}),
      async *[Symbol.asyncIterator](){
        try{while(true){const m=await fn('pull');yield m;if(m.exit!==undefined)return;}}finally{await close();}
      }};
  };
  return {alive:async()=> (await send('alive')).alive,close:()=>send('close'),forwardPhone:async()=> (await send('forward')).port,
    run:(cmd,{stdin}={})=>send('run',{cmd,stdin}),
    async *exec(cmd,{stdin}={}){yield* await channel('exec',{cmd,stdin});},shell:({cols,rows})=>channel('shell',{cols,rows})};
}
async function browserOpen(options){
  const call=(op,p={})=>rpc('browser',{op,...p});
  const page=await call('open',options);
  return {...page,alive:()=>call('alive'),close:()=>call('close'),evaluate:(code,arg)=>call('eval',{code,arg}),
    async messages(channel){
      await call('subscribe',{channel});
      return {[Symbol.asyncIterator](){return this;},
        async next(){const v=await call('next',{channel});return {done:v==null,value:v};},
        async return(){await call('unsubscribe',{channel});return {done:true};}};
    }};
}
async function phoneConnection(){
  const {id}=await rpc('phone',{op:'connect'});
  const send=(op,data)=>rpc('phone',{op,id,data});
  return {close:()=>send('close'),write:d=>send('write',d),end:()=>send('end'),
    async *[Symbol.asyncIterator](){while(true){const d=await send('read');if(!d)return;yield d;}}};
}
function buildHost(p){
  let store=p.store||{};
  const save=next=>{if(new TextEncoder().encode(JSON.stringify(next)).length>65536)throw Error('storage');store=next;return rpc('store',store);};
  return {fetch:fetchAPI,uuid:()=>crypto.randomUUID?crypto.randomUUID():Array.from(crypto.getRandomValues(new Uint8Array(16)),x=>x.toString(16).padStart(2,'0')).join(''),
    store:{get:k=>store[k],set:(k,v)=>save({...store,[k]:v}),delete:k=>{delete store[k];return save(store);}},
    now:Date.now,sleep:ms=>new Promise(r=>setTimeout(r,ms)),app:p.app,console,base64:{encode,decode},
    crypto:{sha256:s=>rpc('hash',{s}),hmacSHA256:(key,s)=>rpc('hash',{key,s})},
    notStarted:s=>Object.assign(Error(s),{notStarted:true}),shellQuote:s=>"'"+String(s).replace(/'/g,"'\\''")+"'",
    ssh:{connect:async()=>{await rpc('ssh',{op:'connect'});return sshConnection();}},phone:{connect:phoneConnection},browser:{open:browserOpen}};
}

async function* send(o,body,ctx){
  const base=(ctx.config.baseURL||'').replace(/\/+$/,'');
  if(o.send){yield* o.send({body},ctx);return;}
  const adjust=async(k,v)=> typeof o[k]==='function'? (await o[k](v,ctx))??v : o[k]??v;
  let headers=ctx.config.apiKey?{Authorization:'Bearer '+ctx.config.apiKey}:{};
  headers=await adjust('headers',headers);
  const auth=typeof o.auth==='function'?await o.auth(ctx):o.auth;
  Object.assign(headers,auth?.headers);
  const path=C.format==='openai-responses'?'/responses':'/chat/completions';
  let url=await adjust('url',base+path);
  if(auth?.query)url+='?'+new URLSearchParams(auth.query);
  for(const k of ['messages','tools','system'])if(k in body)body[k]=await adjust(k,body[k]);
  body=await adjust('params',body);
  for(const r of o.rules||[]){
    if(Object.keys(r.when||{}).some(k=>r.when[k]!==ctx[k]))continue;
    for(const [k,to] of Object.entries(r.rename||{}))if(k in body){body[to]??=body[k];delete body[k];}
    for(const k of r.remove||[])delete body[k];
    for(const [k,v] of Object.entries(r.default||{}))body[k]??=v;
    Object.assign(body,r.set);
  }
  const res=await fetchAPI(url,{headers,method:'POST',body,stream:true,signal:ctx.signal});
  if(!res.ok)throw new ProviderError(res);
  for await(const ev of res.events()){if(ev.data==='[DONE]')return;yield JSON.parse(ev.data);}
}
async function invoke(p){
  const host=buildHost(p);
  const globals={host,Provider,ProviderError,ComputerProvider,OpenAIProvider,OpenAIResponsesProvider,AnthropicProvider,GeminiProvider,
    registerProvider:t=>register(t,false),registerComputerProvider:t=>register(t,true)};
  new Function(...Object.keys(globals),'"use strict";\n'+p.source)(...Object.values(globals));
  if(!C)throw Error('unregistered');
  const o=new C(),caps=C.capabilities||{};
  if(computer && typeof o.exec!=='function')throw Error('exec');
  if(!computer&&!['openai-chat','openai-responses'].includes(C.format))throw Error('format');
  if(p.op==='inspect'){
    const fields=[...(C.fields||[])];
    if(!computer&&!o.send){
      if(!fields.some(f=>f.key==='baseURL'))fields.unshift({key:'baseURL',type:'text',label:'Base URL (…/v1)',required:true});
      if(!fields.some(f=>f.key==='apiKey'))fields.push({key:'apiKey',type:'secret',label:'API Key',required:true});
    }
    return emit({id:C.id,name:C.name,version:C.version,computer,format:C.format,capabilities:JSON.stringify(caps),terminal:!!o.terminal,
      fields:fields.map(f=>({...f,initial:String(f.default??'')}))});
  }
  if(C.id!==p.id||computer!==p.computer||(!computer&&C.format!==p.format))throw Error('identity');
  const config={...p.config};
  for(const f of C.fields||[]){if(f.type==='number')config[f.key]=Number(config[f.key]);if(f.type==='toggle')config[f.key]=String(config[f.key])==='true';}
  const req=p.req||{},body=req.body||{};
  const ctx={config,signal:aborter.signal,model:body.model,hasTools:!!body.tools?.length,messageCount:body.messages?.length||0,
    thinking:!!body.reasoning_effort,isAgentLoop:p.agent,hasImages:false,computer:{id:p.instance},phoneCommands:p.names||[],
    phone:{files:{allowed:false},network:{allowed:false},commands:{allowed:!!p.names?.length,names:p.names||[]},env:api=>({MINIS_PHONE_TOKEN:p.token,MINIS_PHONE_API:api})}};
  if(!computer){
    if(p.op==='models'){
      if(o.models)return emit(typeof o.models==='function'?await o.models(ctx):o.models);
      const r=await fetchAPI(config.baseURL.replace(/\/+$/,'')+'/models',{headers:{Authorization:'Bearer '+config.apiKey}});
      if(!r.ok)throw new ProviderError(r);
      return emit(r.json.data);
    }
    const disabled=caps.tools===false||caps.tools?.reason;
    if(disabled){delete body.tools;delete body.tool_choice;delete body.parallel_tool_calls;ctx.hasTools=false;}
    let seen=false;
    for await(const chunk of send(o,body,ctx)){
      if(disabled&&chunk.choices?.some(c=>c.delta?.tool_calls||c.message?.tool_calls))throw Error('tools');
      await emit(chunk);seen=true;
    }
    if(!seen)throw Error('empty');
    return;
  }
  if(p.op==='test')return emit((o.describe?await o.describe(ctx):await o.connect?.(ctx))??true);
  if (p.names?.length && o.setUp && o.describe) await o.describe(ctx);
  if(p.op==='terminal')terminal=await o.terminal(req,ctx);
  let done=false;
  for await(const m of terminal||o.exec(req,ctx)){
    if(done)throw Error('extra exit');
    if(m.base64)for(const k of ['stdout','stderr'])if(typeof m[k]==='string')m[k]=decode(m[k]);
    await emit(m);done=Number.isInteger(m.exit);
  }
  if(!done)throw Error('missing exit');
}
self.onmessage=({data:p})=>{
  if(p.seq){const q=calls.get(p.seq);calls.delete(p.seq);if(q)p.error?q.reject(Error('host')):q.resolve(p.result);return;}
  if(p.abort){aborter.abort();terminal?.close();return;}
  if(p.input){terminal?.write(encode(p.input));return;}
  invoke(p).then(()=>postMessage({done:true}),e=>postMessage({failed:true,notStarted:!!e.notStarted,status:Number(e.status)||0}));
};
