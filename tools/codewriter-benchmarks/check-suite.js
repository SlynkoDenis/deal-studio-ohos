'use strict'
// Replay frozen planning responses offline before any writer or device IO.
const {fs,path,assert,read,sha,lock,determinism,repo,args,packed,loadSuite}=require('./lib')
const {requireSchema,BENCHMARK_CHECKPOINT_SCHEMA}=require('./protocol')
const {loadVera}=require('../vera-harness/source-loader')
async function check(checkpoint){
  requireSchema(checkpoint,BENCHMARK_CHECKPOINT_SCHEMA)
  const {CodewriterBenchmarkEnvironment}=loadVera('benchmarks/BenchmarkEnvironment')
  const {restoreWriterPreparation}=loadVera('benchmarks/PlanningCheckpoint')
  const {OperationController}=loadVera('OperationCancellation')
  const env=new CodewriterBenchmarkEnvironment()
  const raw=path.join(repo,'entry/src/main/resources/rawfile')
  env.language=fs.readFileSync(path.join(raw,'vera-skill.txt'),'utf8').replace('{{UI_CATALOG}}',loadVera('VeraUiCatalog').describeCatalogForPrompt()).replace('{{UI_TOOL_NOTE}}\n','')
  env.surfaceGuide=fs.readFileSync(path.join(raw,'vera-surface-skill.txt'),'utf8')
  env.worldGuide=fs.readFileSync(path.join(raw,'vera-world-skill.txt'),'utf8')
  env.dependency=async role=>{throw Error('Unexpected live preparation: '+role)}
  await restoreWriterPreparation(checkpoint,env,new OperationController())
}
// Capture locks remain immutable provenance. Replay every saved planning response
// against the current sources before execution, and record an independent run lock.
async function verifySuitePreparation(file,suite,captureLock,onCase=()=>{}){
  const current=lock()
  assert.deepEqual(current.settings,captureLock.settings,'Preparation settings changed')
  const realDate=globalThis.Date,realRandom=Math.random,timezone=process.env.TZ
  try {
  for(const row of suite.cases){
    globalThis.Date=realDate;Math.random=realRandom
    determinism(captureLock.settings)
    const cp=path.join(path.dirname(file),row.directory,'checkpoint.json')
    assert.equal(sha(fs.readFileSync(cp)),row.checkpointSha256)
    await check(read(cp));onCase(row)
  }
  }finally{globalThis.Date=realDate;Math.random=realRandom;if(timezone===undefined)delete process.env.TZ;else process.env.TZ=timezone}
  // Do not silently substitute a source revision during the proof.
  assert.deepEqual(lock(),current,'Sources changed during planning replay')
  return current
}
if(require.main===module){const o=args(process.argv.slice(2));(async()=>{
  if(!o.suite)throw Error('check-suite.js --suite NEW_SUITE_MANIFEST')
  globalThis.fetch=()=>{throw Error('Network forbidden')}
  const file=path.resolve(o.suite),{suite,workflowLock}=loadSuite(file)
  const runLock=await verifySuitePreparation(file,suite,workflowLock,row=>console.log('PASS',row.id))
  console.log('Capture identity:',sha(workflowLock),'Current execution identity:',sha(runLock))
})().catch(error=>{console.error(error);process.exitCode=1})}
module.exports={check,verifySuitePreparation}
