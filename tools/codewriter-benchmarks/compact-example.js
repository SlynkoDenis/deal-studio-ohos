'use strict'
// A minimal frozen planning fixture, with real local or cloud inference for both arms.
const {fs,path,args,assert,lock,read,save,fresh}=require('./lib')
const {execute}=require('./production-adapter')
const {makeInferenceServer}=require('./writer')
const {screenTask,screenDependency}=require('./fixture')
const {validateWriter}=require('./validate-writer')
const {loadVera}=require('../vera-harness/source-loader')
function verifyCounter(directory){
  const {compileVeraSource}=loadVera('VeraCompiler')
  const {VirtualMachine,deserializeVbc2,VeraNumberValue}=loadVera('VeraInterpreter')
  const {UiHostEnvironment,decodeVeraUi}=loadVera('VeraUi')
  const compiled=compileVeraSource(fs.readFileSync(path.join(directory,'program.vera'),'utf8'))
  const vm=new VirtualMachine(deserializeVbc2(compiled.vbc2),new UiHostEnvironment())
  const flatten=nodes=>nodes.flatMap(node=>[node,...flatten(node.children)])
  let state=vm.execute('init')
  const steps=[]
  for(let expected=0;expected<=2;expected++){
    assert.equal(state.fields.get('c_count')?.value,expected,'Counter state')
    const nodes=flatten(decodeVeraUi(vm.execute('view',[state])))
    assert(nodes.some(n=>(n.kind==='text'&&n.text===String(expected))||
      (['numberstat','numbertext'].includes(n.kind)&&n.numberValue===expected)),'Visible count '+expected)
    const button=nodes.find(n=>n.kind==='button'&&n.enabled&&n.action)
    assert(button,'Enabled increment button')
    steps.push({count:expected,button:button.action})
    if(expected<2)state=vm.execute(button.action,[state,new VeraNumberValue(button.eventValue)])
  }
  return {passed:true,steps}
}
;(async()=>{
  const options=args(process.argv.slice(2))
  if(!options.out)throw Error('compact-example.js --out NEW_DIR [--provider local|cloud]')
  const provider=options.provider||'local';assert(['local','cloud'].includes(provider),'Unknown provider')
  const root=path.resolve(options.out)
  const writers=(provider==='cloud'?['cloud-production','cloud-compact-section']:['host-small-default','host-compact-section']).map(id=>read(path.join(__dirname,'writers',id+'.json')))
  for(const writer of writers)validateWriter(writer)
  fresh(root)
  if(provider==='local'){
    const first=writers[0],props=await fetch(first.endpoint.replace(/\/v1$/,'')+'/props',{signal:AbortSignal.timeout(10000)}).then(r=>{if(!r.ok)throw Error('Local props HTTP '+r.status);return r.json()})
    assert.equal(props.model_alias,first.model);assert.equal(props.total_slots,1);assert.equal(props.default_generation_settings?.n_ctx,first.contextTokens)
    save(path.join(root,'backend-props.json'),props)
  }
  const task=screenTask(),workflowLock=lock(),capture=path.join(root,'capture')
  fresh(capture);save(path.join(root,'workflow-lock.json'),workflowLock);save(path.join(root,'writers.json'),writers)
  const {checkpoint}=await execute({mode:'capture',task,workflowLock,directory:capture,dependencyAdapter:screenDependency})
  save(path.join(capture,'checkpoint.json'),checkpoint)
  for(const writer of writers){
    const directory=path.join(root,writer.id);fresh(directory)
    try{
      const result=await execute({mode:'resume',task,workflowLock,checkpoint,writer,directory,dependencyAdapter:screenDependency,inferenceServer:makeInferenceServer(writer,directory)})
      let proof
      try{
        assert(result.served&&result.custom&&!result.custom.failed&&!result.custom.missed.length,'Custom section not accepted')
        proof=verifyCounter(directory)
      }catch(error){proof={passed:false,error:error.message};if(provider==='cloud')process.exitCode=1}
      save(path.join(directory,'counter-proof.json'),proof)
      console.log(writer.id,JSON.stringify({served:result.served,custom:result.custom,requestInvocations:result.requestInvocations,inferenceCalls:result.inferenceCalls,continuationMs:result.continuationMs,counterProof:proof}))
    }catch(error){save(path.join(directory,'comparison-error.json'),{error:error.message});console.log(writer.id,error.message);if(provider==='cloud')process.exitCode=1}
  }
})().catch(error=>{console.error(error);process.exitCode=1})
