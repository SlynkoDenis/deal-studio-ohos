'use strict'
const {fs,path,assert,lock,save,read,sha,loadSuite}=require('./lib')
const os=require('node:os'),{spawnSync}=require('node:child_process')
const protocol=require('./protocol')
async function main(){
  globalThis.fetch=()=>{throw Error('Network forbidden')}
  assert(fs.existsSync(path.join(__dirname,'suite/manifest.json')),'The current suite must be present')
  assert.equal(fs.existsSync(path.join(__dirname,'suites')),false,'No parallel deprecated suites')
  assert.equal(fs.existsSync(path.join(__dirname,'upgrade-suite.js')),false,'No migration tooling')
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'benchmark-protocol-'))
  try{
    const tasks=path.join(root,'tasks.json'),suite=path.join(root,'arbitrary-capture-label')
    const task=require('./fixture').editTask()
    save(tasks,[{...task,input:{...task.input,prompt:null}}])
    const capture=out=>spawnSync(process.execPath,[path.join(__dirname,'capture.js'),'--requests',tasks,'--out',out],{encoding:'utf8'})
    const invalid=capture(path.join(root,'invalid-capture'))
    assert.equal(invalid.status,1)
    assert.match(invalid.stderr,/Invalid operation prompt for counter-edit/)
    save(tasks,[task])
    const result=capture(suite)
    assert.equal(result.status,0,result.stdout+result.stderr)
    const file=path.join(suite,'manifest.json'),manifest=read(file)
    assert.equal('version' in manifest,false)
    for(const schema of ['BENCHMARK_SUITE_SCHEMA','BENCHMARK_CHECKPOINT_SCHEMA','BENCHMARK_LOCK_SCHEMA','BENCHMARK_RUN_SCHEMA'])assert.doesNotMatch(protocol[schema], /-v\d+$/)
    const loaded=loadSuite(file)
    assert.equal(loaded.workflowLock.schema,protocol.BENCHMARK_LOCK_SCHEMA)
    const cpFile=path.join(suite,manifest.cases[0].directory,'checkpoint.json'),cp=read(cpFile)
    for(const [key,value] of Object.entries(task.input))assert.deepEqual(cp.input[key],value)
    assert(!('generation' in cp.input) && !('thinking' in cp.input))
    assert.deepEqual(cp.responses,[])
    assert(!('prompt' in cp) && !('prompt' in manifest.cases[0]))
    assert.throws(()=>protocol.requireCheckpoint({...cp,resolved:null}),/Unsupported/)
    assert.throws(()=>protocol.requireCheckpoint({...cp,controls:'invalid',input:{...cp.input,entry:'unknown-entry'}}),/Unsupported prepared operation: unknown-entry/)
    assert.equal(cp.schema,protocol.BENCHMARK_CHECKPOINT_SCHEMA)
    assert.deepEqual(fs.readdirSync(path.dirname(cpFile)).sort(),['checkpoint.json'],'No capture diagnostics in the suite')
    await require('./check-suite').check(cp)
    save(file,{...manifest,version:1});assert.throws(()=>loadSuite(file),/Unsupported suite version/);save(file,manifest)
    const bad={...cp,schema:'unknown-checkpoint'};save(cpFile,bad)
    const tampered={...manifest,cases:manifest.cases.map(row=>({...row,checkpointSha256:sha(fs.readFileSync(cpFile))}))}
    save(file,tampered);assert.throws(()=>loadSuite(file),/Unsupported benchmark format/)
    save(cpFile,cp);save(file,manifest)
    const runner=fs.readFileSync(path.join(__dirname,'run.js'),'utf8'),device=fs.readFileSync(path.join(__dirname,'device.js'),'utf8')
    assert.match(runner,/loadSuite\(suiteFile\)/);assert.match(device,/loadSuite\(file\)/)
    // Simulate infrastructure failure at the worker boundary, before any provider call.
    const fault=path.join(root,'fault.cjs')
    fs.writeFileSync(fault,"if(process.argv[1]?.endsWith('/worker.js'))process.exit(7)")
    const out=path.join(root,'failed-run')
    const failed=spawnSync(process.execPath,[path.join(__dirname,'run.js'),'--suite',file,
      '--writers',path.join(__dirname,'writers/cloud-production.json'),'--out',out],
      {encoding:'utf8',env:{...process.env,NODE_OPTIONS:'--require='+fault}})
    assert.equal(failed.status,1,failed.stderr)
    assert.match(read(path.join(out,'runner-error.json')).error,/worker failed.*code=7/)
    assert(!fs.existsSync(path.join(out,'completed.json')))
    // A worker may load an alternate ETS checkout while keeping repository resources.
    const alternate=path.join(root,'alternate')
    fs.cpSync(require('../vera-harness/source-loader').sourceRoot,alternate,{recursive:true})
    const runnerPath='vera/benchmarks/BenchmarkRunner.ets'
    const marker=path.join(alternate,runnerPath)
    fs.appendFileSync(marker,'\n// alternate benchmark implementation\n')
    const script=`const {lock}=require('./lib')
      process.stdout.write(lock().files.find(f=>f.path==='entry/src/main/ets/${runnerPath}').sha256)`
    const child=spawnSync(process.execPath,['-e',script],{cwd:__dirname,encoding:'utf8',
      env:{...process.env,VERA_SOURCE_ROOT:alternate}})
    assert.equal(child.status,0,child.stderr)
    assert.equal(child.stdout,sha(fs.readFileSync(marker)),'lock must identify the loaded runner')
    assert(lock().engineFiles.some(f=>f.path==='protocol.js'))
    console.log('PASS single benchmark protocol, capture/runner/device synchronization, incompatible artifact rejection before IO and arbitrary capture labels; no inference')
  }finally{fs.rmSync(root,{recursive:true,force:true})}
}
if(require.main===module)main().catch(error=>{console.error(error);process.exitCode=1})
module.exports={main}
