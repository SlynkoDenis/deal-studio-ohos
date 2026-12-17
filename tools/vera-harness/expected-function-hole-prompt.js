'use strict'
const {loadVera}=require('./source-loader')
const {SYSTEM_PROMPT,SYSTEM_PROMPT_SDK,usesSdk,describeHoles}=loadVera('codewriter/pipelines/function/FunctionBodyFormat')
// Expected historical messages for harness fixtures.
function buildFunctionHolePrompt(request) {
    let holes = request
    let system = usesSdk(holes.holes) ? SYSTEM_PROMPT_SDK : SYSTEM_PROMPT
    let sdk = usesSdk(holes.holes) && holes.sdkContext.length > 0 ? '\n\nSDK functions found for this request (use only these):\n' + holes.sdkContext : ''
    let user
    if (holes.attempt === 0) {
      user = 'Functions to write:\n' + describeHoles(holes.holes) + sdk + '\n\nRequest: ' + holes.requirement
    } else {
      let previous = []
      for (let hole of holes.holes) {
        let body = holes.previous.get(hole.key)
        if (body !== undefined) { previous.push('"' + hole.key + '": ' + JSON.stringify(body)) }
      }
      let report = []
      for (let e of holes.errors) { report.push('{"hole": "' + e.hole + '", "message": ' + JSON.stringify(e.message) + '}') }
      user = 'These functions did not compile. Write them again, only these keys.\n' +
        describeHoles(holes.holes) + sdk + '\n\nYour previous bodies: {' + previous.join(', ') + '}\nCompiler errors: [' + report.join(', ') +
        ']\n\nRequest: ' + holes.requirement
    }
    return [system,user]
}
module.exports={buildFunctionHolePrompt}
