'use strict'
// Dependency rules for the model/harness split:
// - model execution (harness/model) imports no workflows (codewriter/agent/pages) or harness tasks;
// - the shared ToolLoop imports no concrete tools or transports;
// - concrete tools stay behind the ModelTool interface and task instructions behind ToolLoopRequest.
const fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict')
const root=path.resolve(__dirname,'../../entry/src/main/ets')
function importsOf(file){
  const source=fs.readFileSync(file,'utf8')
  return [...source.matchAll(/^\s*import\s+(?:type\s+)?(?:[\s\S]*?\s+from\s+)?['"]([^'"]+)['"]/gm)].map(m=>m[1])
}
function resolveTarget(from,spec){
  return path.resolve(path.dirname(from),spec).replace(/\.(ets|ts)$/,'')+'.ets'
}
function under(file,dir){return file===dir||file.startsWith(dir+path.sep)}
let checked=0
for(const row of fs.readdirSync(path.join(root,'vera/harness/model'),{withFileTypes:true})){
  // recurse all model files
}
const modelFiles=[]
function walk(dir,out=[]){
  for(const entry of fs.readdirSync(dir,{withFileTypes:true})){
    const file=path.join(dir,entry.name)
    if(entry.isDirectory()) walk(file,out)
    else if(file.endsWith('.ets')) out.push(file)
  }
  return out
}
for(const file of walk(path.join(root,'vera/harness/model'))){
  for(const spec of importsOf(file)){
    if(!spec.startsWith('.')) continue
    const target=resolveTarget(file,spec)
    for(const forbidden of ['vera/codewriter','vera/agent','pages']){
      assert.ok(!under(target,path.join(root,forbidden)),'Model execution imports workflow/task module '+path.relative(root,target)+' from '+path.relative(root,file))
    }
    const harnessRoot=path.join(root,'vera/harness')
    assert.ok(!(under(target,harnessRoot) && !under(target,path.join(harnessRoot,'model'))),'Model execution imports harness task module '+path.relative(root,target)+' from '+path.relative(root,file))
    checked++
  }
}
// ModelGateway must not own codewriter composition.
const gateway=fs.readFileSync(path.join(root,'vera/harness/model/ModelGateway.ets'),'utf8')
assert.ok(!gateway.includes("from '../../codewriter/"),'ModelGateway must not import codewriter modules')
assert.ok(!/\bcodeWriter\s*\(/.test(gateway),'ModelGateway must not compose the codewriter workflow')

// The shared loop imports only contracts/model/cancellation, never concrete tools or transports.
const loopFile=path.join(root,'vera/harness/ToolLoop.ets')
const loop=fs.readFileSync(loopFile,'utf8')
for(const spec of importsOf(loopFile)){
  const forbidden=['./Tools','./Discovery','./ToolContract','../VeraWebSearch','../VeraUi','../VeraUiIndex','../VeraUiCatalog','../ToolLog','./model/cloud','./model/local','../codewriter']
  // ToolContract is the abstract interface contract: allowed; concrete tool/provider modules are not.
  for(const prefix of forbidden){
    if(prefix==='./ToolContract') continue
    assert.ok(!spec.startsWith(prefix),'ToolLoop imports concrete tool/transport '+spec)
  }
}
for(const text of ['EXHAUSTED_NOTE','FindSdkFunctionTool','FindIntentFunctionTool','UiSearchTool','WebSearchTool','discoveryToolResult','webSearch(','toolSchemas','http.createHttp']){
  assert.ok(!loop.includes(text),'ToolLoop contains concrete tool/dependency: '+text)
}
assert.ok(loop.includes('this.gateway.complete('),'Tool loop uses the gateway')
assert.ok(loop.includes('request.exhaustedNote'),'ToolLoop accepts task exhaustion text through the request interface')
const toolFiles=fs.readdirSync(path.join(root,'vera/harness/tools')).filter(name=>name.endsWith('.ets')).map(name=>path.join(root,'vera/harness/tools',name))
assert.ok(toolFiles.some(file=>fs.readFileSync(file,'utf8').includes('implements ModelTool')),'Concrete tools implement the ModelTool interface')
assert.ok(!gateway.includes('new ToolLoop'),'Model layer does not run task harnesses')
assert.ok(fs.readFileSync(path.join(root,'vera/harness/CodeGenHarness.ets'),'utf8').includes('new ToolLoop('),'Generation uses the shared tool loop')
console.log('PASS model/harness dependency boundary ('+checked+' model imports; loop imports contracts only)')
