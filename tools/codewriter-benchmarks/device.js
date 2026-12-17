'use strict'
// Device runs ETS workflow. This authenticated loopback relay only supplies IO and journals.
const {fs,path,args,read,save,fresh,sha,verifyLock,dependency,repo,loadSuite}=require('./lib')
const {BENCHMARK_RUN_SCHEMA}=require('./protocol')
const http=require('node:http'),crypto=require('node:crypto'),{spawnSync}=require('node:child_process')
const {makeInferenceServer}=require('./writer')
const {deviceRelay}=require('./device-relay')
function sourceIdentity(lock){return sha(lock.files.filter(f=>f.path.endsWith('.ets')||f.path.includes('/rawfile/')||f.path.includes('/cpp/')))}
async function readJsonBody(req) {
  const chunks=[]
  let bytes=0
  for await(const chunk of req){
    bytes+=chunk.length
    if(bytes>12*1024*1024)throw Error('Request too large')
    chunks.push(chunk)
  }
  return JSON.parse(Buffer.concat(chunks).toString('utf8'))
}
async function device(options){
  // The build identity is embedded in the app built from this project, not the host loader's override.
  const {sourceRoot}=require('../vera-harness/source-loader')
  if(fs.realpathSync(sourceRoot)!==fs.realpathSync(path.join(repo,'entry/src/main/ets'))) {
    throw Error('Device benchmark requires VERA_SOURCE_ROOT to match the project being built')
  }
  const file=path.resolve(options.suite),root=path.dirname(file),{suite,workflowLock:captureLock}=loadSuite(file)
  const lock=await require('./check-suite').verifySuitePreparation(file,suite,captureLock)
  const identity=sourceIdentity(lock)
  if(options.prepare==='1'){
    const target=path.join(repo,'entry/src/main/resources/rawfile/codewriter-benchmarks-identity.txt')
    fs.writeFileSync(target,identity+'\n');console.log('Prepared device build identity:',target,'\nBuild/update the app from this checkout before --target device. No build/install was performed.');return
  }
  if(!options.writer||!options.out||!options.hdc)throw Error('Device: --suite MANIFEST --writer CONFIG --out NEW_DIR --hdc /explicit/hdc [--case ID]')
  const writer=read(path.resolve(options.writer));require('./validate-writer').validateWriter(writer)
  let localProps=null,localAdapters=null
  if(writer.transport==='local'){
    const response=await fetch(writer.endpoint.replace(/\/v1\/?$/,'')+'/props',{signal:AbortSignal.timeout(10000)})
    if(!response.ok)throw Error('Local props HTTP '+response.status)
    const props=await response.json();localProps=props
    if(props.model_alias!==writer.model||props.total_slots!==1||props.default_generation_settings?.n_ctx!==writer.contextTokens)throw Error('Local model/slot/context mismatch')
    localAdapters=await require('./local-model').checkLocalBackend(writer,props)
  }
  const out=path.resolve(options.out);fresh(out);fresh(path.join(out,'cases'))
  const cases=suite.cases.filter(c=>!options.case||c.id===options.case)
  if(!cases.length)throw Error('No matching cases')
  const hdc=(...a)=>{const r=spawnSync(options.hdc,a,{encoding:'utf8'});if(r.status!==0)throw Error('hdc failed: '+r.stderr);return r.stdout}
  // Only additive loopback reverse forwarding. No force-stop/uninstall/project mutation.
  let token=''
  const port=Number(options.port||28417)
  if(!Number.isInteger(port)||port<1024||port>65535)throw Error('Invalid relay port')
  let current=null,resolveCase=null,rejectCase=null,closing=false
  const server=http.createServer(async(req,res)=>{
    try{
      const session=current,requestToken=token
      if(!session||!requestToken||req.method!=='POST'||!req.url.startsWith('/'+requestToken+'/')){res.writeHead(404);res.end();return}
      const body=await readJsonBody(req),route=req.url.slice(requestToken.length+2)
      if(current!==session||closing)throw Error('No active device case')
      let result={}
      if(route==='job')result={prepared:current.checkpoint,sourceIdentity:identity,pipelines:writer.pipelines,caseDeadlineMs:600000,nativeInference:writer.transport==='device-native',model:writer.model}
      else if(route==='done'){if(!current.completed)throw Error('Missing device result');resolveCase()}
      else if(route==='error'){save(path.join(current.directory,'worker-error.json'),body);save(path.join(current.directory,'exit.json'),{code:1,signal:null});rejectCase(Error(body.error))}
      else {
        result=await session.relay.handle(route,body)
        if(current!==session||closing)throw Error('Device session ended')
        if(route==='result'){
          fs.writeFileSync(path.join(current.directory,'program.vera'),body.source)
          const {source,operationResponse,...result}=body
          if(operationResponse!==null&&operationResponse!==undefined)save(path.join(current.directory,'operation-response.json'),operationResponse)
          save(path.join(current.directory,'result.json'),{...result,writer:writer.id,device:true})
          save(path.join(current.directory,'checks.json'),require('./checks').evaluate(body.source,current.checkpoint.id,repo))
          save(path.join(current.directory,'exit.json'),{code:0,signal:null});current.completed=true
        }
      }
      res.writeHead(200,{'Content-Type':'application/json'});res.end(JSON.stringify(result))
    }catch(error){res.writeHead(400,{'Content-Type':'application/json'});res.end(JSON.stringify({error:error.message,name:error.name}))}
  })
  await new Promise((resolve,reject)=>{server.once('error',reject);server.listen(port,'127.0.0.1',resolve)})
  save(path.join(out,'configuration.json'),{schema:BENCHMARK_RUN_SCHEMA,target:'device',suiteFile:file,suiteSha256:sha(fs.readFileSync(file)),workflowLockSha256:sha(captureLock),runLockSha256:sha(lock),writers:[writer],cases:cases.map(c=>c.id),startedAt:new Date().toISOString()})
  save(path.join(out,'run-lock.json'),lock)
  if(localProps)save(path.join(out,writer.id+'-props.json'),localProps)
  if(localAdapters)save(path.join(out,writer.id+'-adapters.json'),localAdapters)
  try{
    const devices=hdc('list','targets').trim().split(/\r?\n/).filter(Boolean)
    if(devices.length!==1||devices[0].includes('Empty'))throw Error('Device benchmark requires exactly one connected phone')
    hdc('rport','tcp:'+port,'tcp:'+port)
    for(const c of cases){verifyLock(lock);token=crypto.randomBytes(24).toString('hex');const cpFile=path.join(root,c.directory,'checkpoint.json');if(sha(fs.readFileSync(cpFile))!==c.checkpointSha256)throw Error('Modified checkpoint');const dir=path.join(out,'cases',c.id);fresh(dir);const directory=path.join(dir,writer.id);fresh(directory)
      const abort=new AbortController(),checkpoint=read(cpFile)
      current={checkpoint,directory,relay:deviceRelay({checkpoint,directory,native:writer.transport==='device-native',server:writer.transport==='device-native'?null:makeInferenceServer(writer,directory,abort.signal),dependency:async(role,input)=>{
        const reply=await dependency(role,input,abort.signal)
        require('./lib').append(path.join(directory,'dependencies.jsonl'),{role,input,...reply});return {value:reply.value}
      }})}
      let timer
      try{await new Promise((resolve,reject)=>{resolveCase=resolve;rejectCase=reject;timer=setTimeout(()=>{abort.abort();reject(Error('Device case deadline'))},600000);hdc('shell','aa','start','-a','EntryAbility','-b','com.vera.probe.dyn','--ps','codewriterBenchmarks','http://127.0.0.1:'+port+'/'+token)})}finally{clearTimeout(timer);abort.abort();current=null}
      require('./report').report(out);console.log(c.id,writer.id,'device complete')
    }
    save(path.join(out,'completed.json'),{endedAt:new Date().toISOString()})
  }catch(error){save(path.join(out,'runner-error.json'),{error:error.message});throw error}
  finally{closing=true;server.close();try{hdc('rport','rm','tcp:'+port,'tcp:'+port)}catch(error){console.error(error.message)}}
}
if(require.main===module)device(args(process.argv.slice(2))).catch(e=>{console.error(e);process.exitCode=1})
module.exports={device,sourceIdentity,readJsonBody}
