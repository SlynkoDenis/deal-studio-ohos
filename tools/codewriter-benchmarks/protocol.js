'use strict'
// The same current artifact contracts used by the on-device workflow.
const protocol=require('../vera-harness/source-loader').loadVera('benchmarks/BenchmarkProtocol')
function requireSchema(value,schema){
  if(value?.schema!==schema)throw Error(`Unsupported benchmark format ${value?.schema}; expected ${schema}`)
}
function requireSuite(suite){
  requireSchema(suite,protocol.BENCHMARK_SUITE_SCHEMA)
  if('version' in suite)throw Error('Unsupported suite version field; only the current suite shape is supported')
}
function requireCheckpoint(cp){
  return require('../vera-harness/source-loader').loadVera('benchmarks/PlanningCheckpoint').requireCheckpoint(cp)
}
module.exports={...protocol,requireSchema,requireSuite,requireCheckpoint}
