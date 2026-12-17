'use strict'
// Actual device ETS runner with fake platform IO; no phone/SDK validation.
const {fs,path,assert,repo,lock,read}=require('./lib'),os=require('node:os')
const {loadVera}=require('../vera-harness/source-loader')
globalThis.__veraModules={'@kit.ArkTS':{util:{TextDecoder:{create:()=>({decodeToString:bytes=>Buffer.from(bytes).toString('utf8')})}}}}
const nativePrompts=[]
globalThis.__veraModules['libllama.so']={default:{
  llamaChatInit:async()=>true,
  llamaChatRun:async(params,onPiece)=>{nativePrompts.push(JSON.parse(params));onPiece('native candidate');return {text:'native candidate',finish:'stop',inputTokens:12,cachedTokens:3,outputTokens:2,prefillMs:5,decodeMs:7}},
  llamaChatStop:()=>{}
}}
globalThis.__veraModules['@kit.CoreFileKit']={fileIo:{statSync:file=>{const release=loadVera('LocalModelConfig').LOCAL_MODEL;const adapter=release.adapters.find(a=>file.endsWith('/'+a.file));return {size:adapter?adapter.bytes:release.bytes}}}}
const {deviceRelay}=require('./device-relay')
const {capture}=require('./check-prepared')
const {programTask}=require('./fixture')
const {InferenceSuffix}=loadVera('codewriter/inference/InferenceServer')
const skill=name=>fs.readFileSync(path.join(repo,'entry/src/main/resources/rawfile',name),'utf8')
;(async()=>{
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'request-device-'))
  try{
    const {readJsonBody}=require('./device')
    const payload={prompt:'你好 📚'}
    const bytes=Buffer.from(JSON.stringify(payload))
    assert.deepEqual(await readJsonBody(Array.from(bytes,b=>Buffer.from([b]))),payload)
    await assert.rejects(readJsonBody([Buffer.alloc(12*1024*1024),Buffer.from('x')]),/too large/)
    const checkpoint=await capture(programTask().input),errors=[],results=[],prefixes=[]
    const relay=deviceRelay({checkpoint,directory:root,server:{complete:async(prefix)=>{prefixes.push(prefix);return Object.assign(new InferenceSuffix(),{text:'device candidate'})}},dependency:()=>{throw Error('No dependency')}})
    globalThis.__veraHttp=()=>({destroy(){},async request(url,options){
      const route=url.split('/').at(-1),body=JSON.parse(options.extraData);let value
      if(route==='job')value={prepared:checkpoint,sourceIdentity:'fixture-source',pipelines:'default'}
      else if(route==='done')value={}
      else if(route==='error'){errors.push(body);value={}}
      else{value=await relay.handle(route,body);if(route==='result')results.push(body)}
      return {responseCode:200,result:JSON.stringify(value)}
    }})
    const mgr={getRawFileContent:async name=>new Uint8Array(Buffer.from(name==='codewriter-benchmarks-identity.txt'?'fixture-source':skill(name)))}
    const {runCodewriterBenchmarksDevice}=loadVera('benchmarks/DeviceBenchmarkAdapter')
    const route=loadVera('agent/VeraBuildRoute')
    const whole=route.wholeScreenEnabled()
    try {
      route.setWholeScreenEnabled(!whole)
      await runCodewriterBenchmarksDevice('http://127.0.0.1:28417/'+'a'.repeat(48),mgr)
      assert.match(errors.shift().error,/Workflow controls differ/)
      assert.equal(prefixes.length,0)
    } finally {route.setWholeScreenEnabled(whole)}
    await runCodewriterBenchmarksDevice('http://127.0.0.1:28417/'+'a'.repeat(48),mgr)
    assert.deepEqual(errors,[]);assert.equal(results.length,1);assert.equal(prefixes.length,1)
    assert.equal(prefixes[0].messages[0].content,'fixture language')
    const hostDir=path.join(root,'host');fs.mkdirSync(hostDir)
    const hostPrefixes=[]
    const host=await require('./production-adapter').execute({mode:'resume',task:programTask(),workflowLock:lock(),checkpoint,
      writer:{id:'parity',pipelines:'default'},directory:hostDir,dependencyAdapter:async()=>{throw Error('No dependency')},
      inferenceServer:{complete:async prefix=>{hostPrefixes.push(prefix);return Object.assign(new InferenceSuffix(),{text:'device candidate'})}}})
    assert.deepEqual(JSON.parse(JSON.stringify(hostPrefixes)),prefixes)
    assert.deepEqual(read(path.join(hostDir,'operation-response.json')),results[0].operationResponse)
    for(const field of ['checkpointVerified','served','route','error','note','errors','requestInvocations','inferenceCalls','custom'])assert.deepEqual(host[field],results[0][field],field)
    assert.equal(results[0].requestInvocations,1);assert.equal(results[0].inferenceCalls,1);assert.equal(results[0].served,false)
    await assert.rejects(runCodewriterBenchmarksDevice('http://example.org/'+'a'.repeat(48),mgr),/loopback/)
    const bad=deviceRelay({checkpoint,directory:root,server:{complete:()=>{throw Error('Must not execute')}},dependency:()=>{}})
    await assert.rejects(bad.handle('inference',{invocation:0,index:0}),/outside an active/)
    const request=null
    await assert.rejects(bad.handle('request',{invocation:0,request}),/Invalid request snapshot/)
    const parallelDir=path.join(root,'parallel');fs.mkdirSync(parallelDir)
    const parallelCheckpoint=checkpoint
    let parallelCalls=0
    const parallel=deviceRelay({checkpoint:parallelCheckpoint,directory:parallelDir,server:{complete:async()=>{parallelCalls++;return new InferenceSuffix()}},dependency:()=>{}})
    await parallel.handle('request',{invocation:1,request:programTask().input.program})
    const pending=parallel.handle('inference',{invocation:1,index:1,prefix:{},options:{}})
    await pending;assert.equal(parallelCalls,1,'Inference does not wait for historical sibling requests')
    await parallel.handle('request',{invocation:0,request:programTask().input.program});await pending
    await parallel.handle('inference',{invocation:1,index:0,prefix:{},options:{}})
    await parallel.handle('response',{invocation:1,inferenceCalls:2,response:{}})
    await parallel.handle('response',{invocation:0,inferenceCalls:0,response:{}})
    await parallel.handle('result',{checkpointVerified:true,requestInvocations:2,inferenceCalls:2})
    assert.equal(parallelCalls,2)
    const {screenTask,screenDependency,counterSection}=require('./fixture')
    const screen=screenTask(),captureDir=path.join(root,'screen-capture');fs.mkdirSync(captureDir)
    const captured=await require('./production-adapter').execute({mode:'capture',task:screen,workflowLock:lock(),directory:captureDir,dependencyAdapter:screenDependency})
    assert(captured.checkpoint.responses.some(x=>x.role==='plan'))
    const screenDir=path.join(root,'screen-device');fs.mkdirSync(screenDir)
    let plannerCalls=0
    const screenRelay=deviceRelay({checkpoint:captured.checkpoint,directory:screenDir,
      server:{complete:async()=>Object.assign(new InferenceSuffix(),{text:counterSection,finishReason:'stop'})},
      dependency:async(role,input)=>{if(role==='plan')plannerCalls++;return screenDependency(role,input)}})
    const screenResults=[],screenErrors=[]
    globalThis.__veraHttp=()=>({destroy(){},async request(url,options){
      const route=url.split('/').at(-1),body=JSON.parse(options.extraData);let value
      if(route==='job')value={prepared:captured.checkpoint,sourceIdentity:'fixture-source',pipelines:'default'}
      else if(route==='done')value={}
      else if(route==='error'){screenErrors.push(body);value={}}
      else{value=await screenRelay.handle(route,body);if(route==='result')screenResults.push(body)}
      return {responseCode:200,result:JSON.stringify(value)}
    }})
    await runCodewriterBenchmarksDevice('http://127.0.0.1:28417/'+'c'.repeat(48),mgr)
    assert.deepEqual(screenErrors,[]);assert.equal(screenResults.length,1)
    assert.equal(screenResults[0].served,true);assert.equal(plannerCalls,0)
    console.log('PASS device replays frozen planner/Jev responses and builds via actual selected writer')
    const nativeDir=path.join(root,'native');fs.mkdirSync(nativeDir)
    const release=require('./local-model').loadLocalModel()
    loadVera('LocalModel').initLocalModel('/data/files')
    const nativeRelay=deviceRelay({checkpoint,directory:nativeDir,native:true,server:null,dependency:()=>{throw Error('No dependency')}})
    const nativeResults=[],nativeErrors=[]
    globalThis.__veraHttp=()=>({destroy(){},async request(url,options){
      const route=url.split('/').at(-1),body=JSON.parse(options.extraData)
      let value
      if(route==='job')value={prepared:checkpoint,sourceIdentity:'fixture-source',pipelines:'trained-model',nativeInference:true,model:release.name}
      else if(route==='done')value={}
      else if(route==='error'){nativeErrors.push(body);value={}}
      else{assert.notEqual(route,'inference','native mode must not relay inference');value=await nativeRelay.handle(route,body);if(route==='result')nativeResults.push(body)}
      return {responseCode:200,result:JSON.stringify(value)}
    }})
    await runCodewriterBenchmarksDevice('http://127.0.0.1:28417/'+'b'.repeat(48),mgr)
    assert.deepEqual(nativeErrors,[]);assert.equal(nativeResults.length,1)
    assert.equal(nativeResults[0].operationResponse.text,'native candidate')
    assert.equal(nativeRelay.stats.inferenceCalls,1);assert.equal(nativePrompts.length,1)
    const nativeEvents=fs.readFileSync(path.join(nativeDir,'execution.jsonl'),'utf8').trim().split('\n').map(JSON.parse)
    assert.equal(nativeEvents.find(e=>e.event==='inference-response').suffix.inputTokens,12)
    assert.equal(nativeEvents.find(e=>e.event==='inference-request').options.modelAdapter,'')
    console.log('PASS native device inference journals real invocation and never calls host inference (mock llama NAPI)')
    console.log('PASS actual device ETS pipelines execute locally; request verification is separate from inference relay, typed suffixes return to pipeline decoding, invocation accounting and endpoint/tamper guards; host simulation only')
  }finally{fs.rmSync(root,{recursive:true,force:true})}
})().catch(error=>{console.error(error);process.exitCode=1})
