'use strict'
const {assert}=require('./lib')
const {BENCHMARK_CHECKPOINT_SCHEMA}=require('./protocol')
const {loadVera}=require('../vera-harness/source-loader')
const {CodewriterBenchmarkEnvironment}=loadVera('benchmarks/BenchmarkEnvironment')
const {prepareWriterCheckpoint,resumeWriterCheckpoint,restoreWriterPreparation}=loadVera('benchmarks/PlanningCheckpoint')
const {OperationInput}=loadVera('agent/PreparedOperation')
const {OperationController}=loadVera('OperationCancellation')
async function capture(input){
  const env=new CodewriterBenchmarkEnvironment();env.language='fixture language'
  env.dependency=async role=>{if(input.entry==='editSection'&&role==='lookup')return '';throw Error('Unexpected preparation dependency '+role)}
  const cp=await prepareWriterCheckpoint('fixture',Object.assign(new OperationInput(),input),env)
  env.dependency=async role=>{throw Error('Live preparation: '+role)}
  await restoreWriterPreparation(JSON.parse(JSON.stringify(cp)),env,new OperationController())
  assert(!('frontier' in cp));assert(!('state' in cp))
  return cp
}
async function checkFallback(checkpoint){
  const env=new CodewriterBenchmarkEnvironment()
  env.language='fixture language'
  const {SectionInitialResponse}=loadVera('codewriter/routing/CodeRequestRouter')
  const requests=[]
  env.dependency=async role=>{assert.equal(role,'lookup');return ''}
  env.handleCodeRequest=async request=>{
    requests.push(request.section)
    // An empty reply to a narrow hole can be served as a notice. A writer failure leaves the route unbuilt.
    if (!request.section.whole) { throw Error('fixture section writer failed') }
    return new SectionInitialResponse()
  }
  await resumeWriterCheckpoint(checkpoint,env)
  assert.equal(requests[0].whole,false)
  const fallback=requests.find(r=>r.whole)
  assert(fallback,'missing whole-screen fallback')
  assert(fallback.needs.length>0)
}

async function main(){
  globalThis.fetch=()=>{throw Error('Network forbidden')}
  const {editTask,screenTask,screenDependency}=require('./fixture')
  const edit=editTask().input
  const cp=await capture(edit)
  assert.equal(cp.schema,BENCHMARK_CHECKPOINT_SCHEMA)
  assert.deepEqual(cp.responses,[])
  const env=new CodewriterBenchmarkEnvironment()
  const cancelled=new OperationController();cancelled.cancel()
  env.handleCodeRequest=async()=>assert.fail('Invalid or cancelled replay must not invoke a writer')
  env.dependency=async()=>assert.fail('Invalid or cancelled replay must not invoke a dependency')
  for(const [entry,field] of [['editProgram','change'],['settleProgram','source'],['writeWidget','saved'],['editSection','composition']]){
    const malformed={...cp,input:{...cp.input,entry,[field]:null}}
    await assert.rejects(resumeWriterCheckpoint(malformed,env),new RegExp(`Invalid operation input: ${field}`))
  }
  await assert.rejects(resumeWriterCheckpoint(cp,env,cancelled),{name:'OperationCancelledError'})
  for(const schema of ['codewriter-benchmarks-checkpoint','codewriter-prepared-checkpoint-v1'])await assert.rejects(resumeWriterCheckpoint({...cp,schema},env),/Unsupported/)
  const input=Object.assign(new OperationInput(),screenTask().input)
  env.language='fixture language';env.dependency=async(role,request)=>screenDependency(role,request).value
  const frozen=await prepareWriterCheckpoint('screen',input,env)
  assert(frozen.responses.some(r=>r.role==='plan'))
  assert(frozen.responses.some(r=>r.role==='selector'))
  assert(frozen.responses.every(r=>Object.keys(r).sort().join(',')==='key,role,value'))
  assert(!('frontier' in frozen));assert(!('state' in frozen))
  await checkFallback(frozen)
  const route=loadVera('VeraWholeScreenFlag')
  const whole=route.wholeScreenEnabled()
  try {
    route.setWholeScreenEnabled(!whole)
    await assert.rejects(resumeWriterCheckpoint(frozen,env),/Workflow controls differ/)
  } finally {route.setWholeScreenEnabled(whole)}
  await assert.rejects(capture({...edit,prompt:null}),/Invalid operation input/)
  for(const entry of ['editProgram','writeWidget','settleProgram','editSection']){
    const op=Object.assign(new OperationInput(),{entry,prompt:'counter',source:'source',change:'add reset',saved:'data'})
    if(entry==='editSection')op.composition={blocks:[]}
    const restored=await capture(op)
    assert.deepEqual(restored.input,JSON.parse(JSON.stringify(op)))
  }
  await prepareWriterCheckpoint('agent',Object.assign(new OperationInput(),input,{entry:'runAgent',widget:true}),env)
    .then(cp=>restoreWriterPreparation(JSON.parse(JSON.stringify(cp)),env,new OperationController()))
  const before=JSON.stringify(frozen)
  env.dependency=async()=>{throw Error('Live planning is forbidden')}
  await restoreWriterPreparation(JSON.parse(before),env,new OperationController())
  await restoreWriterPreparation(JSON.parse(before),env,new OperationController())
  assert.equal(JSON.stringify(frozen),before)
  const missing={...frozen,responses:frozen.responses.slice(1)}
  await assert.rejects(restoreWriterPreparation(missing,env,new OperationController()),/Frozen planning response differs/)
  const mismatch={...frozen,input:{...frozen.input,prompt:'different request'}}
  await assert.rejects(restoreWriterPreparation(mismatch,env,new OperationController()),/Frozen planning response differs/)
  const malformed=JSON.parse(before)
  delete malformed.responses.find(r=>r.role==='selector').value
  await assert.rejects(restoreWriterPreparation(malformed,env,new OperationController()),/Invalid frozen planning response/)
  const extra={...frozen,responses:frozen.responses.concat(frozen.responses[0])}
  await assert.rejects(restoreWriterPreparation(extra,env,new OperationController()),/Unused frozen planning responses/)
  console.log('PASS frozen planner/Jev response capture and offline replay, missing/extra decision rejection, no persisted code request frontier')
}
if(require.main===module)main().catch(e=>{console.error(e);process.exitCode=1})
module.exports={capture}
