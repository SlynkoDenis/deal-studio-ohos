'use strict'
const fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict')
const root=path.resolve(__dirname,'../../entry/src/main/ets')
const allowed=new Map()
let calls=0
function scan(dir){for(const row of fs.readdirSync(dir,{withFileTypes:true})){
  const file=path.join(dir,row.name)
  if(row.isDirectory()){scan(file);continue}
  if(!file.endsWith('.ets'))continue
  const relative=path.relative(root,file),source=fs.readFileSync(file,'utf8')
  const direct=[...source.matchAll(/\b(?:deepseek|engine|this\.model)\.(?:generate|completePrefix)\s*\(/g)]
  if(direct.length){assert.equal(direct.length,allowed.get(relative),'Direct inference bypass in '+relative);calls+=direct.length}
  if(relative==='vera/CloudChatCompletions.ets'){
    assert.match(source, /class CloudChatCompletions implements InferenceServer/)
    assert.match(source, /async complete\(/)
    assert.match(source, /async completeBuffered\(/)
    assert.doesNotMatch(source, /\b(?:CodeRequestRouter|runGenerationLoop|GenerationToolBox|extractVeraSource|localChat)\b/)
  } else {
    assert.doesNotMatch(source, /['"]\/chat\/completions['"]/, 'Cloud chat-completions transport bypass in '+relative)
  }
  if(relative==='vera/harness/AppGeneration.ets'){
    assert.match(source, /\bmodels\.runGeneration\(/)
  }
  if(relative==='vera/harness/AppModelCalls.ets'){
    assert.match(source, /\brunGenerationLoop\(/)
  }
  if(/^vera\/harness\/(?:GenerationLoop|TrainedGenerationInference)\.ets$/.test(relative)){
    assert.match(source, /\.complete\(/)
    assert.doesNotMatch(source, /\b(?:CodeRequestRouter|CloudChatCompletions|HttpInferenceServer|LlamaChatInferenceServer)\b|<\|im_(?:start|end)\|>/)
  }
}}
scan(root)
assert.equal(calls,0,'Audit allowlist changed; classify every new inference caller')
console.log('PASS production code-writing bypass audit; tools remain in workflow')
