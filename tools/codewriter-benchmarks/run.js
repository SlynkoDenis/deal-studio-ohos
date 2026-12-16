'use strict'
const {fs,path,args,read,save,fresh,sha,verifyLock,loadSuite}=require('./lib'),{spawn}=require('node:child_process')
const {BENCHMARK_RUN_SCHEMA}=require('./protocol')
const options=args(process.argv.slice(2))
if(!options.suite||!options.writers||!options.out)throw Error('run.js --suite MANIFEST --writers CONFIG,CONFIG --out NEW_DIR [--case ID]')
const suiteFile=path.resolve(options.suite),suiteRoot=path.dirname(suiteFile),{suite,workflowLock}=loadSuite(suiteFile)
const writers=options.writers.split(',').map(p=>read(path.resolve(p)))
for(const w of writers){require('./validate-writer').validateWriter(w);if(w.transport==='device-native')throw Error('Native inference requires --target device')}
if(new Set(writers.map(w=>w.id)).size!==writers.length)throw Error('Duplicate writer IDs')
const out=path.resolve(options.out);fresh(out);fresh(path.join(out,'cases'))
const selected=suite.cases.filter(c=>!options.case||c.id===options.case)
if(!selected.length)throw Error('No cases selected')
const configuration={schema:BENCHMARK_RUN_SCHEMA,target:'host',suiteFile,suiteSha256:sha(fs.readFileSync(suiteFile)),workflowLockSha256:sha(workflowLock),writers,cases:selected.map(c=>c.id),node:process.version,startedAt:new Date().toISOString(),jobs:1,caseDeadlineMs:600000}

async function child(jobFile,dir) {return new Promise(resolve=>{const fd=fs.openSync(path.join(dir,'workflow.log'),'wx',0o600);const started=performance.now();const p=spawn(process.execPath,[path.join(__dirname,'worker.js'),'--job',jobFile],{stdio:['ignore',fd,fd]});fs.closeSync(fd);const timer=setTimeout(()=>{p.kill('SIGTERM');setTimeout(()=>p.kill('SIGKILL'),3000).unref()},configuration.caseDeadlineMs);p.once('exit',(code,signal)=>{clearTimeout(timer);const exit={code,signal,ms:performance.now()-started};save(path.join(dir,'exit.json'),exit);resolve(exit)})})}
;(async()=>{
  const runLock=await require('./check-suite').verifySuitePreparation(suiteFile,suite,workflowLock)
  configuration.runLockSha256=sha(runLock)
  // Restore real wall clock for runner metadata; deterministic workflow clocks are worker-local.
  save(path.join(out,'run-lock.json'),runLock)
  save(path.join(out,'configuration.json'),configuration)
  for(const w of writers.filter(w=>w.transport==='local')) {const response=await fetch(w.endpoint.replace(/\/v1\/?$/,'')+'/props',{signal:AbortSignal.timeout(10000)});if(!response.ok)throw Error('Local props HTTP '+response.status);const props=await response.json();if(props.model_alias!==w.model||props.total_slots!==1||props.default_generation_settings?.n_ctx!==w.contextTokens)throw Error('Local model/slot/context mismatch');save(path.join(out,w.id+'-props.json'),props);const adapters=await require('./local-model').checkLocalBackend(w,props);if(adapters)save(path.join(out,w.id+'-adapters.json'),adapters)}
  for(const c of selected) {
    const cpFile=path.join(suiteRoot,c.directory,'checkpoint.json')
    if(sha(fs.readFileSync(cpFile))!==c.checkpointSha256)throw Error('Checkpoint changed: '+c.id)
    const checkpoint=read(cpFile),caseDir=path.join(out,'cases',c.id);fresh(caseDir)
    for(const writer of writers) {
      const directory=path.join(caseDir,writer.id);fresh(directory)
      const jobFile=path.join(directory,'job.json');save(jobFile,{mode:'resume',workflowLock:runLock,checkpoint,writer,directory})
      const exit=await child(jobFile,directory)
      if(exit.code!==0||!fs.existsSync(path.join(directory,'result.json'))) {
        throw Error(c.id+'/'+writer.id+': worker failed or missing result (code='+exit.code+', signal='+exit.signal+')')
      }
      console.log(c.id,writer.id,read(path.join(directory,'result.json')).served?'served':'not-built')
      require('./report').report(out)
    }
  }
  save(path.join(out,'completed.json'),{endedAt:new Date().toISOString()});require('./report').report(out)
})().catch(error=>{save(path.join(out,'runner-error.json'),{error:error.message});console.error(error);process.exitCode=1})
