'use strict'
const fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict')
const root=path.resolve(__dirname,'../../entry/src/main/ets')
const allowed=new Map([
  ['vera/codewriter/inference/implementations/LlamaPrefixInferenceServer.ets',1],
  // This is display content (no source/bytecode), not a coding operation.
  ['vera/VeraTemplateContent.ets',1]
])
let calls=0
function scan(dir){for(const row of fs.readdirSync(dir,{withFileTypes:true})){
  const file=path.join(dir,row.name)
  if(row.isDirectory()){scan(file);continue}
  if(!file.endsWith('.ets'))continue
  const relative=path.relative(root,file),source=fs.readFileSync(file,'utf8')
  const direct=[...source.matchAll(/\b(?:deepseek|engine|this\.model)\.(?:generate|completePrefix)\s*\(/g)]
  if(direct.length){assert.equal(direct.length,allowed.get(relative),'Direct inference bypass in '+relative);calls+=direct.length}
  if(relative==='vera/DeepSeekEngine.ets'){
    const rounds=source.slice(source.indexOf('private async generateRounds'),source.indexOf('/** Runs one discovery'))
    assert.ok(!rounds.includes('streamOnce('),'Tool workflow bypasses CodeRequestHandler')
    assert.ok(rounds.includes('writingTurn('))
  }
}}
scan(root)
assert.equal(calls,2,'Audit allowlist changed; classify every new inference caller')
console.log('PASS production code-writing bypass audit; tools remain in workflow; native inference only in inference server')
