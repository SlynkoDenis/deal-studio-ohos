'use strict'
// Run the same real workflow fixtures against an explicit upstream ETS snapshot and this checkout.
const fs = require('node:fs')
const path = require('node:path')
const os = require('node:os')
const assert = require('node:assert/strict')
const {spawnSync} = require('node:child_process')
const before = process.argv[2]
if (!before) throw Error('Usage: node tools/vera-harness/writer-parity-check.js UPSTREAM_ETS_ROOT')
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'vera-writer-parity-'))
const child = `
const fs=require('fs');
const loader=require(process.argv[1]+'/source-loader');
const rows=[],seen=new Set(),original=loader.loadVera;
const calls=new (require('node:async_hooks').AsyncLocalStorage)();
function wrap(ask){return async(...args)=>{const parent=calls.getStore();if(parent)parent.child=true;const row={args,child:false};rows.push(row);return calls.run(row,()=>ask(...args))}}
globalThis.__veraTextAskWrap=wrap;
loader.loadVera=function(name){const mod=original(name);if(seen.has(name))return mod;seen.add(name);
if(name==='agent/AgentCustom'){const fn=mod.writeSection;mod.writeSection=(...args)=>{args[2]=wrap(args[2]);return fn(...args)}}
if(name==='agent/AgentRepair'){const fn=mod.repairProgram;mod.repairProgram=(...args)=>{args[4]=wrap(args[4]);return fn(...args)}}

if(name==='agent/AgentHost'&&process.env.VERA_PARITY_PROVIDER==='legacy'){Object.defineProperty(mod.AgentHost.prototype,'askCode',{get(){return this.__ask},set(fn){this.__ask=fn?wrap(fn):fn},configurable:true})}
return mod};
process.on('exit',()=>fs.writeFileSync(process.argv[3],JSON.stringify(rows.filter(r=>!r.child).map(r=>r.args))));
if(process.argv[2]==='hole-prompts'){
 const core=original('VeraHoles'),holes=core.holesOf(['filter_box','master_list','detail_view','timer']);
 const errors=[{hole:holes[0].key,message:'bad type'}],bodies=new Map([[holes[0].key,'return true;']]);
 if(process.env.VERA_PARITY_PROVIDER==='legacy') rows.push({args:[core.buildHolePrompt('Literal request',holes,'found SDK'),core.buildRepairPrompt('Literal request',holes,bodies,errors,'found SDK')]});
 else {const {FunctionBodiesRequest} = original('codewriter/routing/CodeRequestRouter');const {FunctionBodiesRepairRequest} = original('codewriter/routing/CodeRequestRouter'),requested=holes.filter(h=>errors.some(e=>e.hole===h.key)),pair=[];
 const {HttpInferenceServer}=original('codewriter/inference/implementations/HttpInferenceServer');
 const server=new HttpInferenceServer(async(prefix,options)=>{require('assert/strict').deepEqual([options.maxOutputTokens,options.thinking],[500,false]);pair.push(prefix.messages.map(m=>m.content));return {text:null,finishReason:''}});
 const provider=original('codewriter/CodeRequestHandlers').createCodeRequestHandler(process.env.VERA_PARITY_PROVIDER,server);
 const first=Object.assign(new FunctionBodiesRequest(500),{functionHoles:core.holeRequest('Literal request',holes,'found SDK')});
 const repair=Object.assign(new FunctionBodiesRepairRequest(500),{attempt:1,functionHoles:core.holeRequest('Literal request',requested,'found SDK',1,bodies,errors)});
 provider(first).then(()=>provider(repair)).then(()=>rows.push({args:pair})).catch(e=>{console.error(e);process.exitCode=1})}
}else require(process.argv[1]+'/'+process.argv[2]+'-check.js');
`
try {
  for (const test of ['agent', 'app-plan', 'surface-route', 'surface-edit', 'widget-refine', 'scene-hole', 'camera-review', 'hole-prompts']) {
    let baseline
    for (const provider of ['legacy', 'cloud', 'local']) {
      const trace = path.join(temp, test + '-' + provider + '.json')
      const source = provider === 'legacy' ? path.resolve(before) : path.resolve(__dirname, '../../entry/src/main/ets')
      const result = spawnSync(process.execPath, ['-e', child, __dirname, test, trace], {encoding: 'utf8',
        env: {...process.env, VERA_SOURCE_ROOT: source, VERA_PARITY_PROVIDER: provider}, timeout: 90000, maxBuffer: 10 * 1024 * 1024})
      assert.equal(result.status, 0, provider + ' ' + test + ': ' + result.stderr + '\n' + result.stdout.slice(-3000))
      const rows = JSON.parse(fs.readFileSync(trace))
      if (baseline) assert.deepEqual(rows, baseline, test + ': ' + provider + ' prompt/settings changed')
      else baseline = rows
    }
    console.log('PASS ' + test + ': ' + (test === 'hole-prompts' ? 'initial/repair prompt pair' :
      baseline.length + ' leaf prompt/budget/thinking calls') + ' identical across upstream/cloud/local')
  }
} finally { fs.rmSync(temp, {recursive: true, force: true}) }
