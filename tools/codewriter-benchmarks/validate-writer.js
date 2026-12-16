'use strict'
const {loadVera}=require('../vera-harness/source-loader')
const {loadLocalModel}=require('./local-model')
function validateWriter(w){
  if(!w||typeof w.id!=='string'||!/^[-a-zA-Z0-9_]+$/.test(w.id)||!['cloud','local','device-native'].includes(w.transport)||
      typeof w.pipelines!=='string'||typeof w.model!=='string'||'template' in w||'contract' in w||
      !Number.isSafeInteger(w.timeoutMs)||w.timeoutMs<1)throw Error('Unsupported writer configuration')
  if(w.pipelines==='trained-model'&&w.transport!=='device-native'&&!(w.transport==='local'&&typeof w.templateName==='string'))
    throw Error('Trained-model pipelines require inference with explicit adapter control')
  const release=w.pipelines==='trained-model'||w.transport==='device-native'||typeof w.templateName==='string'?loadLocalModel():null
  loadVera('benchmarks/BenchmarkWriters').writerPipelines(w.pipelines)
  if(w.transport==='device-native'){
    if(w.model!==release.name)throw Error('Native release identity mismatch')
    return
  }
  if(w.transport==='cloud'){
    if(w.endpoint!=='https://api.deepseek.com/chat/completions'||w.model!=='deepseek-flash'||w.templateName!==undefined)throw Error('Unsupported cloud configuration')
    return
  }
  const u=new URL(w.endpoint)
  if(u.protocol!=='http:'||!['localhost','127.0.0.1','[::1]'].includes(u.hostname)||u.username||u.password||u.search||u.hash)throw Error('Local endpoint must be loopback')
  if(!Number.isSafeInteger(w.contextTokens)||w.contextTokens<1)throw Error('Expected explicit local context capacity')
  if(w.templateName!==undefined){
    if(!release||w.templateName!==release.template||w.contextTokens!==release.nCtx||!w.adapters||
      Object.keys(w.adapters).length!==release.adapters.length||release.adapters.some(a=>!Number.isSafeInteger(w.adapters[a.name])||w.adapters[a.name]<0)||
      new Set(Object.values(w.adapters)).size!==Object.values(w.adapters).length)throw Error('Trained chat transport requires release context, template and adapter IDs')
  }
}
module.exports={validateWriter}
