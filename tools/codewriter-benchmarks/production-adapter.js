'use strict'
// Captures external preparation responses, then replays preparation before configured pipeline execution.
const {fs,path,assert,repo,packed,save,append,determinism,dependency}=require('./lib')
const {requireCheckpoint}=require('./protocol')
const {loadVera}=require('../vera-harness/source-loader')
const {CodewriterBenchmarkEnvironment}=loadVera('benchmarks/BenchmarkEnvironment')
const {prepareWriterCheckpoint}=loadVera('benchmarks/PlanningCheckpoint')
const {OperationInput}=loadVera('agent/PreparedOperation')
const {OperationController}=loadVera('OperationCancellation')
async function execute({mode,task,workflowLock,checkpoint,writer,directory,signal,inferenceServer,pipelines,dependencyAdapter=dependency}) {
  determinism(workflowLock.settings)
  const environment=new CodewriterBenchmarkEnvironment()
  environment.cancelled=()=>Boolean(signal?.aborted)
  environment.language=fs.readFileSync(path.join(repo,'entry/src/main/resources/rawfile/vera-skill.txt'),'utf8').replace('{{UI_CATALOG}}',loadVera('VeraUiCatalog').describeCatalogForPrompt()).replace('{{UI_TOOL_NOTE}}\n','')
  environment.surfaceGuide=fs.readFileSync(path.join(repo,'entry/src/main/resources/rawfile/vera-surface-skill.txt'),'utf8')
  environment.worldGuide=fs.readFileSync(path.join(repo,'entry/src/main/resources/rawfile/vera-world-skill.txt'),'utf8')
  environment.dependency=async(role,input)=>{
    const begin=performance.now()
    try{const reply=await dependencyAdapter(role,input,signal);append(path.join(directory,'dependencies.jsonl'),{role,input:packed(input),...reply,ms:performance.now()-begin});return reply.value}
    catch(error){append(path.join(directory,'dependencies.jsonl'),{role,input:packed(input),error:error.message});throw error}
  }
  environment.observe=(event,value)=>append(path.join(directory,event+'s.jsonl'),value)
  const started=performance.now()
  if(mode==='capture') {
    const input=Object.assign(new OperationInput(),task.input)
    const frozen=await prepareWriterCheckpoint(task.id,input,environment)
    return {checkpoint:frozen}
  }
  requireCheckpoint(checkpoint)
  const controller=new OperationController(),off=signal?(()=>{const cancel=()=>controller.cancel();signal.addEventListener('abort',cancel,{once:true});if(signal.aborted)cancel();return()=>signal.removeEventListener('abort',cancel)})():()=>{}
  const runner=require('./pipeline-runner').pipelineRunner({composition:writer?.pipelines||'default',server:inferenceServer||require('./writer').makeInferenceServer(writer,directory,signal),cancellation:controller,directory,pipelines})
  try {
    const outcome=await loadVera('benchmarks/BenchmarkRunner').runBenchmarkCheckpoint(checkpoint,environment,runner,controller,()=>performance.now())
    save(path.join(directory,'checkpoint-use.json'),{id:checkpoint.id,verified:true})
    const {source,operationResponse,...fields}=outcome
    fs.writeFileSync(path.join(directory,'program.vera'),source)
    if(operationResponse!==null)save(path.join(directory,'operation-response.json'),operationResponse)
    const result={id:checkpoint.id,writer:writer?.id||'injected',...fields}
    save(path.join(directory,'result.json'),result)
    return result
  }finally{off()}
}
module.exports={execute}
