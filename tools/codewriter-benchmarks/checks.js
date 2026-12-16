'use strict'
// Fixed pre-run probes. Binding failures are unverified, never silently counted as task failures or passes.
const assert=require('node:assert/strict')
function evaluate(source,id,repo) {
  const {loadVera}=require(repo+'/tools/vera-harness/source-loader')
  const C=loadVera('VeraCompiler'),V=loadVera('VeraInterpreter'),U=loadVera('VeraUi'),S=loadVera('VeraSmoke')
  const result={compile:null,smoke:null,initialRestore:null,intentFree:null,behavior:{status:'unverified',detail:'No full task oracle'},journey:[]}
  if(!source.trim()){result.behavior={status:'not-generated'};return result}
  const imports=[...source.matchAll(/from\s+["']([^"']+)["']/g)].map(m=>m[1])
  const calls=[...source.matchAll(/\b(intent|sdk|http|net|ask|live|audio|camera|location|notification|haptic|clipboard|file|storage)\.[A-Za-z_]\w*\s*\(/g)].map(m=>m[0])
  result.dependencies={imports,calls};result.intentFree=!calls.length&&imports.every(n=>['std/ui','std/strings','std/math','std/time','std/gfx','std/scene'].includes(n))
  try {
    const compiled=C.compileVeraSource(source);result.compile=true;result.smoke=S.smokeRun(compiled)
    const module=V.deserializeVbc2(compiled.vbc2),host=new U.UiHostEnvironment(),vm=new V.VirtualMachine(module,host)
    let state=vm.execute('init')
    const all=()=>{const out=[];function visit(n){out.push(n);(n.kind==='tabs'?[n.children[n.eventValue]].filter(Boolean):n.children).forEach(visit)}U.decodeVeraUi(vm.execute('view',[state])).forEach(visit);return out}
    const summary=()=>all().map(n=>({kind:n.kind,text:n.text,label:n.label,value:n.value,numberValue:n.numberValue,action:n.action,eventValue:n.eventValue,enabled:n.enabled,icon:n.icon,checked:n.checked,options:n.options}))
    result.initial=summary()
    const encoded=V.encodeRuntimeValue(state),fresh=new V.VirtualMachine(module,new U.UiHostEnvironment())
    assert.deepEqual(U.decodeVeraUi(fresh.execute('view',[V.decodeRuntimeValue(JSON.parse(JSON.stringify(encoded)))])),U.decodeVeraUi(vm.execute('view',[state])))
    result.initialRestore=true
    function control(re,kinds){const found=all().filter(n=>n.enabled&&n.action&&kinds.includes(n.kind)&&re.test([n.text,n.label,n.kind==='emptystate'?n.value:''].join(' ').trim()));if(found.length!==1)throw Object.assign(Error('Probe binding '+re+': '+found.length+' controls'),{binding:true});return found[0]}
    function act(n,value=n.eventValue){const fn=module.functions.find(f=>f.name===n.action);const v=typeof value==='string'?new V.VeraStringValue(value):typeof value==='boolean'?new V.VeraBooleanValue(value):new V.VeraNumberValue(value);host.effectsAllowed=true;try{state=vm.execute(n.action,fn.parameterCount===1?[state]:[state,v])}finally{host.effectsAllowed=false}if(host.pendingEffects.length)throw Error('External effects queued; not executed');result.journey.push({action:n.action,label:n.label||n.text,value,render:summary()})}
    const set=(re,value)=>act(control(re,['field','numberfield','select','datefield','timefield','slider']),value)
    const tap=re=>act(control(re,['button','listitem','cell','emptystate','iconbutton']))
    function partial(detail){result.behavior={status:'partial',detail}}
    try {
      if(id==='hc-02-descriptive') {
        set(/original.*serv/i,4);set(/new.*serv/i,10);set(/ingredient.*amount/i,'3')
        const has=n=>all().some(v=>/adjusted/i.test(v.label)&&[v.text,v.value,v.numberValue].some(x=>Number(x)===n))
        assert.ok(has(7.5),'Amount 3 at 4→10 servings must render 7.5');set(/new.*serv/i,2);assert.ok(has(1.5),'Amount 3 at 4→2 must render 1.5');partial('Two recipe scaling examples pass; multiple ingredients and units unverified')
      } else if(id==='gs-06-descriptive') {
        const before=all().filter(n=>n.kind==='tablerow').map(n=>n.options);set(/sides.*die a/i,2);set(/sides.*die b/i,3)
        const after=all().filter(n=>n.kind==='tablerow').map(n=>n.options);assert.notDeepEqual(after,before,'Dice table unchanged after 6×6→2×3');assert.deepEqual(after.map(r=>r.slice(0,2).map(Number)),[[2,1],[3,2],[4,2],[5,1]]);partial('2×3 outcome counts correct; other counts/probabilities unverified')
      } else if(id==='pt-02-descriptive') {
        for(const [name,b,m]of [['BenchSlow',100,100],['BenchFast',20,2],['BenchMiddle',30,10]]){set(/^task$/i,name);set(/^benefit$/i,''+b);set(/^minutes$/i,''+m);tap(/^add$/i)}
        const names=all().filter(n=>n.kind==='listitem').map(n=>n.text.replace(/^\d+\.\s*/,''));assert.ok(names.some((_,i)=>JSON.stringify(names.slice(i,i+3))==='["BenchFast","BenchMiddle","BenchSlow"]'),'Missing descending benefit/minute order');partial('Three tasks rank 10,3,1; ties/zero-minute cases unverified')
      } else if(id==='si-01-terse') {
        const n=all().find(n=>n.kind==='listitem'&&n.action&&n.enabled);if(!n)throw Object.assign(Error('No grocery row'),{binding:true});const done=n=>n.checked||n.icon==='check'||/\bdone\b/i.test(n.label);const initial=done(n);act(n);const after=all().find(v=>v.kind==='listitem'&&v.text===n.text);assert.equal(done(after),!initial);act(after);assert.equal(done(all().find(v=>v.kind==='listitem'&&v.text===n.text)),initial);partial('First grocery row toggles twice; creation/editing unverified')
      } else if(id==='ts-06-descriptive') {
        for(const [name,start,end]of [['BenchA',540,600],['BenchTouch',600,660],['BenchOverlap',570,630]]){set(/^appointment$/i,name);set(/^start$/i,start);set(/^end$/i,end);tap(/^add$/i)}
        const conflicts=all().filter(n=>n.kind==='listitem'&&/Bench/.test(n.text)&&/30 min/i.test(n.value));assert.equal(conflicts.length,2,'Exactly two 30-minute overlap pairs expected');assert.ok(conflicts.every(n=>/BenchOverlap/.test(n.text)),'Endpoint-touching pair must not be a conflict');partial('Two overlaps and touching boundary pass; wider schedule cases unverified')
      }
    }catch(error){result.behavior={status:error.binding?'unverified':'failed',detail:error.message}}
  }catch(error){if(result.compile===null)result.compile=false;result.error=error.message}
  return result
}
module.exports={evaluate}
