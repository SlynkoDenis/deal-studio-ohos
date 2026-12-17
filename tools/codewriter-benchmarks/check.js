'use strict'
const {fs,path,assert,lock,read}=require('./lib')
const {BENCHMARK_RUN_SCHEMA}=require('./protocol')
const os=require('node:os')
const {loadVera}=require('../vera-harness/source-loader')
const {execute}=require('./production-adapter')
const {programTask}=require('./fixture')
const {InferenceSuffix,InferenceOptions,inferencePrompt:chatPrefix}=loadVera('codewriter/inference/InferenceServer')
const {ProgramInitialResponse}=loadVera('codewriter/routing/CodeRequestRouter')
const {CodeRequestPipelines}=loadVera('codewriter/routing/CodeRequestRouter')
const {OperationController}=loadVera('OperationCancellation')
;(async()=>{
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'code-request-runner-'))
  const directory=name=>{const dir=path.join(root,name);fs.mkdirSync(dir);return dir}
  const settings=lock(),task=programTask(),dep=async()=>{throw Error('No dependency expected')}
  try{
    const {validateWriter}=require('./validate-writer')
    for(const file of fs.readdirSync(path.join(__dirname,'writers')).filter(f=>f.endsWith('.json')))validateWriter(read(path.join(__dirname,'writers',file)))
    const plain=read(path.join(__dirname,'writers','host-default.json'))
    assert.throws(()=>validateWriter({...plain,pipelines:'trained-model'}),/explicit adapter control/)
    assert.throws(()=>validateWriter({...plain,pipelines:'trained-model',transport:'cloud'}),/explicit adapter control/)
    const {checkpoint}=await execute({mode:'capture',task,workflowLock:settings,directory:directory('capture'),dependencyAdapter:dep})
    assert(!('frontier' in checkpoint));assert.deepEqual(checkpoint.responses,[])
    let calls=0
    const server={complete:async(prefix,options)=>{calls++;assert.equal(options.maxOutputTokens,100);assert.equal(prefix.assistantPrefill,null);return Object.assign(new InferenceSuffix(),{text:'\`\`\`vera\ncandidate\n\`\`\`',inputTokens:7,outputTokens:2})}}
    const dir=directory('resume')
    const result=await execute({mode:'resume',task,workflowLock:settings,checkpoint,writer:{id:'fake',pipelines:'default'},directory:dir,inferenceServer:server,dependencyAdapter:dep})
    assert.equal(result.requestInvocations,1);assert.equal(result.inferenceCalls,1);assert.equal(result.served,false);assert.equal(calls,1)
    assert.equal(read(path.join(dir,'operation-response.json')).text,'candidate')
    // Same checkpoint, alternate strategy composition, same universal inference prompt.
    const other=await execute({mode:'resume',task,workflowLock:settings,checkpoint,writer:{id:'replacement',pipelines:'replacement-program'},directory:directory('replacement'),inferenceServer:{complete:async prefix=>{assert.equal(prefix.assistantPrefill,null);assert(Array.isArray(prefix.messages));return new InferenceSuffix()}},dependencyAdapter:dep})
    assert.equal(other.inferenceCalls,1)
    const pipelines=new CodeRequestPipelines()
    pipelines.programInitial={handle:async(request,inference,owner)=>{
      await inference.complete(chatPrefix('stage one','derive'),new InferenceOptions(10),owner)
      await inference.complete(chatPrefix('stage two','implement'),new InferenceOptions(20),owner)
      return Object.assign(new ProgramInitialResponse(),{text:'composed'})
    }}
    const multiDir=directory('multi')
    const multi=await execute({mode:'resume',task,workflowLock:settings,checkpoint,writer:{id:'multi'},directory:multiDir,inferenceServer:{complete:async()=>new InferenceSuffix()},pipelines,dependencyAdapter:dep})
    assert.equal(multi.requestInvocations,1);assert.equal(multi.inferenceCalls,2)
    const records=fs.readFileSync(path.join(multiDir,'execution.jsonl'),'utf8').trim().split('\n').map(JSON.parse)
    assert.equal(records.filter(r=>r.event==='code-request').length,1);assert.equal(records.filter(r=>r.event==='inference-request').length,2)
    assert(records.filter(r=>r.event==='inference-request').every(r=>r.requestInvocation===0))
    pipelines.programInitial={handle:async()=>new ProgramInitialResponse()}
    const zero=await execute({mode:'resume',task,workflowLock:settings,checkpoint,writer:{id:'zero'},directory:directory('zero'),inferenceServer:{complete:async()=>{throw Error('Unexpected inference')}},pipelines,dependencyAdapter:dep})
    assert.equal(zero.inferenceCalls,0);assert.equal(zero.requestInvocations,1)
    const tampered=JSON.parse(JSON.stringify(checkpoint));tampered.responses=[{role:'plan',key:'',value:'{}'}]
    await assert.rejects(execute({mode:'resume',task,workflowLock:settings,checkpoint:tampered,writer:{id:'bad'},directory:directory('tampered'),inferenceServer:server,dependencyAdapter:dep}),/Unused frozen planning responses/)
    await assert.rejects(execute({mode:'resume',task,workflowLock:settings,checkpoint:{...checkpoint,schema:'codewriter-prepared-checkpoint-v2'},writer:{id:'old'},directory:directory('old'),inferenceServer:server,dependencyAdapter:dep}),/Unsupported benchmark format/)
    // A real screen continuation compiles/smokes and makes response-induced Jev calls.
    const {screenTask,screenDependency,counterSection}=require('./fixture'),screen=screenTask()
    const captured=await execute({mode:'capture',task:screen,workflowLock:settings,directory:directory('screen-capture'),dependencyAdapter:screenDependency})
    assert(captured.checkpoint.responses.some(r=>r.role==='plan'));assert(captured.checkpoint.responses.some(r=>r.role==='selector'));assert(!('frontier' in captured.checkpoint))
    const screenResult=await execute({mode:'resume',task:screen,workflowLock:settings,checkpoint:captured.checkpoint,writer:{id:'screen',pipelines:'default'},directory:directory('screen'),
      inferenceServer:{complete:async()=>Object.assign(new InferenceSuffix(),{text:counterSection,finishReason:'stop'})},dependencyAdapter:async(role,input)=>{assert.notEqual(role,'plan','planner must be replayed');return screenDependency(role,input)}})
    assert.equal(screenResult.served,true);assert.equal(screenResult.requestInvocations,1);assert.equal(screenResult.custom.failed,'')
    const brokenResult=await execute({mode:'resume',task:screen,workflowLock:settings,checkpoint:captured.checkpoint,writer:{id:'broken',pipelines:'default'},directory:directory('broken'),
      inferenceServer:{complete:async()=>Object.assign(new InferenceSuffix(),{text:'not a section',finishReason:'stop'})},dependencyAdapter:screenDependency})
    assert(brokenResult.requestInvocations>1,'Malformed pipeline output induces actual workflow repair requests')
    assert(brokenResult.custom.failed.length>0)
    // Records feed the new report without conflating request invocations and calls.
    fs.writeFileSync(path.join(multiDir,'exit.json'),JSON.stringify({code:0}))
    const reportRoot=directory('report');fs.mkdirSync(path.join(reportRoot,'cases'));fs.mkdirSync(path.join(reportRoot,'cases','case'))
    fs.cpSync(multiDir,path.join(reportRoot,'cases','case','multi'),{recursive:true})
    fs.writeFileSync(path.join(reportRoot,'configuration.json'),JSON.stringify({schema:BENCHMARK_RUN_SCHEMA,suiteFile:'fixture',workflowLockSha256:'fixture',cases:['case'],writers:[{id:'multi'}]}))
    const summary=require('./report').report(reportRoot)[0]
    assert.equal(summary.requestInvocations,1);assert.equal(summary.inferenceCalls,2)
    const {makeInferenceServer}=require('./writer'),httpDir=directory('http')
    const http=makeInferenceServer({transport:'local',model:'fake',endpoint:'http://127.0.0.1:1/v1',contextTokens:32,timeoutMs:100},httpDir,undefined,{postImpl:async(url,body)=>{
      if(url.endsWith('/apply-template'))return {prompt:'backend prefix'}
      if(url.endsWith('/tokenize'))return {tokens:[1,2,3]}
      assert.equal(body.temperature,.7);assert.equal(body.max_tokens,10)
      return {model:'fake',choices:[{message:{content:'answer'},finish_reason:'stop'}],usage:{prompt_tokens:3,completion_tokens:1}}
    }})
    const options=new InferenceOptions(10);options.temperature=.7
    assert.equal((await http.complete(chatPrefix('s','u'),options)).text,'answer')
    await assert.rejects(http.complete({kind:'text',text:'literal',messages:[]},options),/ordered messages/)
    await assert.rejects(http.complete(chatPrefix('s','u','code prefill'),options),/assistant prefill/)
    options.maxOutputTokens=40;await assert.rejects(http.complete(chatPrefix('s','u'),options),/overflow/)
    const cancelled=new OperationController();cancelled.cancel();await assert.rejects(http.complete(chatPrefix('s','u'),new InferenceOptions(10),cancelled),/cancelled/)
    // Parallel request invocations keep their inference parent, independent of resolution order.
    const parallelDir=directory('parallel'),parallelPipelines=new CodeRequestPipelines()
    parallelPipelines.programInitial={handle:async(request,inference)=>{await new Promise(r=>setImmediate(r));const suffix=await inference.complete(chatPrefix('parallel',request.prompt),new InferenceOptions(10));return Object.assign(new ProgramInitialResponse(),{text:suffix.text})}}
    const runner=require('./pipeline-runner').pipelineRunner({server:{complete:async prefix=>Object.assign(new InferenceSuffix(),{text:prefix.messages[1].content})},pipelines:parallelPipelines,directory:parallelDir})
    const {ProgramInitialRequest}=loadVera('codewriter/routing/CodeRequestRouter')
    const pair=await Promise.all(['one','two'].map(prompt=>runner.handleCodeRequest(Object.assign(new ProgramInitialRequest(10),{prompt}))))
    assert.deepEqual(pair.map(r=>r.text),['one','two'])
    const parallelRecords=fs.readFileSync(path.join(parallelDir,'execution.jsonl'),'utf8').trim().split('\n').map(JSON.parse)
    assert.deepEqual(parallelRecords.filter(e=>e.event==='inference-request').map(e=>[e.requestInvocation,e.prefix.messages[1].content]),[[0,'one'],[1,'two']])
    console.log('PASS actual configured pipelines from frozen planning checkpoints: zero/one/multiple calls, alternate compositions, typed outputs, invocation linkage, tamper/old-format rejection and inference-only HTTP transport; no live inference')
  }finally{fs.rmSync(root,{recursive:true,force:true})}
})().catch(error=>{console.error(error);process.exitCode=1})
