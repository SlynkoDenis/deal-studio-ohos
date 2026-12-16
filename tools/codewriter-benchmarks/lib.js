'use strict'
const fs = require('node:fs'), path = require('node:path'), crypto = require('node:crypto'), assert = require('node:assert/strict')
const {BENCHMARK_LOCK_SCHEMA,BENCHMARK_CHECKPOINT_SCHEMA,requireSchema,requireSuite,requireCheckpoint}=require('./protocol')
const {sourceRoot} = require('../vera-harness/source-loader')
const repo = path.resolve(process.env.VERA_REPO_ROOT || path.join(__dirname,'../..'))
const sha = value => crypto.createHash('sha256').update(typeof value === 'string' || Buffer.isBuffer(value) ? value : stable(value)).digest('hex')
function packed(value) {
  if (value === undefined) return {$undefined:true}
  if (value instanceof Map) return {$map:[...value].map(([k,v])=>[packed(k),packed(v)])}
  if (Array.isArray(value)) return value.map(packed)
  if (value && typeof value === 'object') return Object.fromEntries(Object.keys(value).sort().map(k=>[k,packed(value[k])]))
  return value
}
function stable(value) { return JSON.stringify(packed(value)) }
function save(file, value) { fs.writeFileSync(file, JSON.stringify(value,null,2)+'\n',{mode:0o600}) }
function read(file) { return JSON.parse(fs.readFileSync(file,'utf8')) }
function append(file,value) { fs.appendFileSync(file,JSON.stringify(value)+'\n',{mode:0o600}) }
function fresh(dir) { fs.mkdirSync(dir,{recursive:false,mode:0o700}) }
function args(argv) {
  const out={}
  for(let i=0;i<argv.length;i++) {const k=argv[i];if(!k.startsWith('--')||out[k.slice(2)]!==undefined)throw Error('Invalid/duplicate option '+k);const v=argv[++i];if(!v||v.startsWith('--'))throw Error('Missing value for '+k);out[k.slice(2)]=v}
  return out
}
function lock() {
  const files=[]
  // Keep portable repository-relative names, but read bytes from the loader's actual tree.
  function recordEts(relative) {
    files.push({path:'entry/src/main/ets/'+relative,sha256:sha(fs.readFileSync(path.join(sourceRoot,relative)))})
  }
  function scan(dir) {
    const entries=fs.readdirSync(path.join(sourceRoot,dir),{withFileTypes:true})
    for(const entry of entries.sort((a,b)=>a.name.localeCompare(b.name))) {
      const file=path.posix.join(dir,entry.name)
      if(entry.isDirectory())scan(file)
      else if(entry.name.endsWith('.ets'))recordEts(file)
    }
  }
  scan('vera')
  scan('runtime')
  for(const name of ['llama_chat.h','napi_llama.cpp','CMakeLists.txt']){const f='entry/src/main/cpp/'+name;files.push({path:f,sha256:sha(fs.readFileSync(path.join(repo,f)))})}
  for(const f of ['entryability/EntryAbility.ets','components/LaunchTrust.ets','pages/GeneratePage.ets'])recordEts(f)
  for(const name of ['vera-skill.txt','vera-surface-skill.txt','vera-world-skill.txt','local-model.json','local-requests.json']) {const f='entry/src/main/resources/rawfile/'+name;files.push({path:f,sha256:sha(fs.readFileSync(path.join(repo,f)))})}
  for(const f of ['tools/vera-harness/source-loader.js','tools/vera-harness/src/VeraSdkIndex.ts','tools/vera-harness/writer-transport.js','tools/vera-harness/trained-local-inference.js'])files.push({path:f,sha256:sha(fs.readFileSync(path.join(__dirname,'../..',f)))})
  const engineFiles=['lib.js','production-adapter.js','writer.js','checks.js','run.js','worker.js','capture.js','device.js','validate-writer.js','codewriter-benchmarks.js','pipeline-runner.js','device-relay.js','protocol.js','check-suite.js','report.js','local-model.js'].map(f=>({path:f,sha256:sha(fs.readFileSync(path.join(__dirname,f)))}))
  return {schema:BENCHMARK_LOCK_SCHEMA,files,engineFiles,settings:{epoch:1767268800000,timezone:'UTC',randomSeed:324508639,temperature:0,planningModel:'deepseek-flash',selectorModel:'jev-latest',deviceLookup:false,personAnswer:null}}
}
function verifyLock(expected) {requireSchema(expected,BENCHMARK_LOCK_SCHEMA);assert.deepEqual(lock(),expected,'Workflow implementation/settings changed; create a new suite, do not recapture silently')}
function loadSuite(file) {
  const suite=read(file),root=path.dirname(file)
  requireSuite(suite)
  const workflowLock=read(path.join(root,'workflow-lock.json'))
  requireSchema(workflowLock,BENCHMARK_LOCK_SCHEMA)
  assert(suite.captureComplete,'Incomplete suite');assert.equal(sha(workflowLock),suite.workflowLockSha256,'Modified suite lock')
  assert(Array.isArray(suite.cases));assert.equal(new Set(suite.cases.map(row=>row.id)).size,suite.cases.length,'Duplicate case IDs')
  for(const row of suite.cases){
    assert(/^[-a-zA-Z0-9_]+$/.test(row.id));assert.equal(row.directory,'cases/'+row.id)
    const bytes=fs.readFileSync(path.join(root,row.directory,'checkpoint.json'))
    assert.equal(sha(bytes),row.checkpointSha256,'Modified checkpoint: '+row.id)
    const checkpoint=JSON.parse(bytes);requireCheckpoint(checkpoint)
    assert.equal(checkpoint.id,row.id)
  }
  return {suite,workflowLock}
}
function determinism(settings) {
  process.env.TZ=settings.timezone
  const RealDate=Date
  function FixedDate(...args) {if(!new.target)return new RealDate(settings.epoch).toString();return Reflect.construct(RealDate,args.length?args:[settings.epoch],new.target)}
  Object.setPrototypeOf(FixedDate,RealDate);FixedDate.prototype=RealDate.prototype;FixedDate.now=()=>settings.epoch;globalThis.Date=FixedDate
  let seed=settings.randomSeed
  Math.random=()=>{seed^=seed<<13;seed^=seed>>>17;seed^=seed<<5;return(seed>>>0)/4294967296}
}
async function post(url,body,key,signal,timeoutMs=120000) {
  const response=await fetch(url,{method:'POST',redirect:'error',signal:signal?AbortSignal.any([signal,AbortSignal.timeout(timeoutMs)]):AbortSignal.timeout(timeoutMs),headers:{'Content-Type':'application/json',...(key?{Authorization:'Bearer '+key}:{})},body:JSON.stringify(body)})
  const text=await response.text()
  let value;try{value=JSON.parse(text)}catch{value={raw:text}}
  if(!response.ok)throw Object.assign(Error('HTTP '+response.status+' '+JSON.stringify(value).slice(0,600)),{status:response.status,response:value})
  return value
}
function key(name) {if(!process.env[name])throw Error('Missing '+name);return process.env[name]}
function deepseekBody(system,user,budget,thinking,json=false) {return {model:'deepseek-flash',stream:false,temperature:0,max_tokens:budget,thinking:{type:thinking?'enabled':'disabled'},...(thinking?{reasoning_effort:'low'}:{}),...(json?{response_format:{type:'json_object'}}:{}),messages:[{role:'system',content:system},{role:'user',content:user}]}}
async function dependency(role,input,signal) {
  if(role==='plan'||role==='content') {
    const body=deepseekBody(input.system,input.user,input.budget,input.thinking,input.json)
    const wire=await post('https://api.deepseek.com/chat/completions',body,key('ARKESTR_API_KEY'),signal)
    if(typeof wire.choices?.[0]?.message?.content!=='string')throw Error('Invalid cloud dependency response')
    return {value:wire.choices[0].message.content,wire}
  }
  if(role==='selector') {const wire=await post('https://api.typesafe.ai/v1/systemone',JSON.parse(input.body),key('TYPESAFE_API_KEY'),signal,30000);return {value:JSON.stringify(wire),wire}}
  if(role==='lookup')return {value:'',wire:null}
  if(role==='person')return {value:null,wire:null}
  throw Error('Unsupported dependency '+role)
}
module.exports={fs,path,assert,repo,sha,stable,packed,save,read,append,fresh,args,lock,verifyLock,loadSuite,determinism,post,key,deepseekBody,dependency}
