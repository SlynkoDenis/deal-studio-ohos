'use strict'
const {fs,path,repo}=require('./lib')
const {loadVera}=require('../vera-harness/source-loader')
function loadLocalModel(){
  const raw=path.join(repo,'entry/src/main/resources/rawfile')
  const config=loadVera('LocalModelConfig')
  const error=config.useLocalModelConfig(fs.readFileSync(path.join(raw,'local-model.json'),'utf8'))
  if(error)throw Error(error)
  if(config.LOCAL_MODEL.requestsV2)loadVera('LocalSignatures').setRequestIndexText(fs.readFileSync(path.join(raw,'local-requests.json'),'utf8'))
  return config.LOCAL_MODEL
}
async function checkLocalBackend(writer,props){
  if(!writer.templateName)return null
  const release=loadLocalModel(),base=writer.endpoint.replace(/\/v1\/?$/,'').replace(/\/$/,'')
  if(writer.templateName!==release.template||writer.contextTokens!==release.nCtx)throw Error('Trained release template/context mismatch')
  const response=await fetch(base+'/lora-adapters',{signal:AbortSignal.timeout(10000)})
  if(!response.ok)throw Error('LoRA metadata HTTP '+response.status)
  const adapters=await response.json()
  if(!Array.isArray(adapters))throw Error('Malformed LoRA metadata')
  for(const a of release.adapters){
    const actual=adapters.find(x=>x.id===writer.adapters[a.name])
    if(!actual||typeof actual.path!=='string'||!actual.path.endsWith('/'+a.file)&&actual.path!==a.file)throw Error('LoRA identity mismatch: '+a.name)
  }
  if(adapters.length!==release.adapters.length)throw Error('Unexpected additional LoRA adapters')
  return adapters
}
module.exports={loadLocalModel,checkLocalBackend}
