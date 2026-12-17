'use strict'
// IO protocol shared by the device host and offline tests. Never renders or decodes code.
const {requireCheckpoint}=require('./protocol')
const assert=require('node:assert/strict')
const {path,append}=require('./lib')
function deviceRelay({checkpoint,server,directory,dependency,native=false}) {
  requireCheckpoint(checkpoint)
  const active=new Map(),seen=new Set(),nativeCalls=new Map(),stats={requests:0,inferenceCalls:0}
  const log=row=>append(path.join(directory,'execution.jsonl'),row)
  return {stats,async handle(route,body){
    if(route==='request'){
      assert(Number.isSafeInteger(body.invocation)&&body.invocation>=0&&!seen.has(body.invocation),'Invalid/duplicate invocation')
      assert(body.request && typeof body.request==='object' && !Array.isArray(body.request),'Invalid request snapshot')
      seen.add(body.invocation);active.set(body.invocation,{indices:new Set(),completed:0});stats.requests++
      log({event:'code-request',seq:body.invocation,requestKind:body.requestKind,request:body.request})
      return {}
    }
    if(route==='native-event'){
      if(!native)throw Error('Native inference journal disabled')
      const invocation=active.get(body.requestInvocation);if(!invocation)throw Error('Inference outside an active request')
      if(body.event==='inference-request'){
        assert(!nativeCalls.has(body.seq),'Duplicate native inference sequence')
        nativeCalls.set(body.seq,{invocation:body.requestInvocation,done:false});invocation.indices.add(invocation.indices.size);stats.inferenceCalls++
      }else{
        const record=nativeCalls.get(body.seq);assert(record&&!record.done&&record.invocation===body.requestInvocation,'Unknown native inference completion')
        assert(['inference-response','inference-error'].includes(body.event),'Invalid native inference event');record.done=true;invocation.completed++
      }
      log(body);return {}
    }
    if(route==='inference'){
      if(native)throw Error('Native run cannot relay inference')
      const invocation=active.get(body.invocation);if(!invocation)throw Error('Inference outside an active request')
      assert(Number.isSafeInteger(body.index)&&body.index>=0&&!invocation.indices.has(body.index),'Invalid/duplicate inference index');invocation.indices.add(body.index)
      const seq=stats.inferenceCalls++,started=performance.now()
      log({event:'inference-request',seq,requestInvocation:body.invocation,prefix:body.prefix,options:body.options})
      try{const suffix=await server.complete(body.prefix,body.options);log({event:'inference-response',seq,requestInvocation:body.invocation,ms:performance.now()-started,suffix});return suffix}
      catch(error){log({event:'inference-error',seq,requestInvocation:body.invocation,ms:performance.now()-started,error:error.message});throw error}finally{invocation.completed++}
    }
    if(route==='response'||route==='request-error'){
      const invocation=active.get(body.invocation);if(!invocation)throw Error('Unknown completed request')
      if(route==='response'){assert.equal(body.inferenceCalls,invocation.indices.size);assert.equal(invocation.completed,invocation.indices.size);for(let i=0;i<body.inferenceCalls;i++)assert(invocation.indices.has(i),'Missing inference index')}
      log({event:route==='response'?'code-response':'code-error',seq:body.invocation,response:body.response,error:body.error})
      active.delete(body.invocation);return {}
    }
    if(route==='dependency'){
      return dependency(body.role,body.input)
    }
    if(route==='result'){
      if(!body.checkpointVerified||active.size)throw Error('Unverified or unfinished device result')
      assert.equal(body.requestInvocations,stats.requests);for(let i=0;i<stats.requests;i++)assert(seen.has(i),'Missing request invocation');assert.equal(body.inferenceCalls,stats.inferenceCalls)
      return body
    }
    throw Error('Unknown device operation')
  }}
}
module.exports={deviceRelay}
