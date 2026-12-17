#!/usr/bin/env node
'use strict'
// Named suite driver; explicit target, no accidental device probing/build/inference.
const {args}=require('./lib'),options=args(process.argv.slice(2))
if(options.target==='device')require('./device').device(options).catch(e=>{console.error(e);process.exitCode=1})
else if(options.target==='host'){
  const at=process.argv.indexOf('--target');process.argv.splice(at,2)
  require('./run')
}else throw Error('codewriter-benchmarks.js --target host|device --suite MANIFEST ...')
