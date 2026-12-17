'use strict'
const {fs,path,args,read,save,verifyLock,repo}=require('./lib')
const {execute}=require('./production-adapter')
const options=args(process.argv.slice(2)),job=read(options.job)
const controller=new AbortController()
process.on('SIGTERM',()=>controller.abort(Error('Case stopped by runner deadline')))
;(async()=>{
  verifyLock(job.workflowLock)
  const task=job.task
  if(job.mode==='capture') {
    const result=await execute({...job,signal:controller.signal})
    save(path.join(job.directory,'checkpoint.json'),result.checkpoint)
  } else {
    await execute({...job,signal:controller.signal})
    const source=fs.readFileSync(path.join(job.directory,'program.vera'),'utf8')
    save(path.join(job.directory,'checks.json'),require('./checks').evaluate(source,job.checkpoint.id,repo))
  }
})().catch(error=>{save(path.join(job.directory,'worker-error.json'),{error:error.message,stack:error.stack});console.error(error);process.exitCode=1})
