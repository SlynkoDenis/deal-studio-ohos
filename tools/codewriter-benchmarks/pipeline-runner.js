'use strict'
// Host journal adapter; the invocation implementation and composition are shared ETS.
const {path,append}=require('./lib')
const {loadVera}=require('../vera-harness/source-loader')
const {writerPipelines}=loadVera('benchmarks/BenchmarkWriters')
const {BenchmarkPipelineRunner}=loadVera('benchmarks/BenchmarkRunner')
function pipelineRunner({composition='default',server,cancellation,directory,pipelines}) {
  if(composition==='trained-model')require('./local-model').loadLocalModel()
  return new BenchmarkPipelineRunner(pipelines||writerPipelines(composition),()=>server,
    async row=>append(path.join(directory,'execution.jsonl'),row),()=>performance.now(),cancellation)
}
module.exports={pipelineRunner}
