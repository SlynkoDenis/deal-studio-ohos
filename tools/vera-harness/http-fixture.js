// A stand-in for @kit.NetworkKit's client that answers a whole request at once, streamed or not: what DealerBridge.ets
// and the plain requests of the app see. `answer(url, options)` gives {responseCode, result}, result being the body text.
'use strict'

/** The body of a Chat Completions stream that says `text`. */
function said(text, usage = {prompt_tokens: 1, completion_tokens: 1}) {
  return 'data: ' + JSON.stringify({choices: [{index: 0, delta: {content: text}, finish_reason: null}]}) + '\n\n' +
    'data: ' + JSON.stringify({choices: [{index: 0, delta: {}, finish_reason: 'stop'}], usage}) + '\n\ndata: [DONE]\n\n'
}

function client(answer, destroyed = () => {}) {
  const on = {}
  return {
    on(event, handler) { on[event] = handler },
    off(event) { delete on[event] },
    destroy() { destroyed() },
    async request(url, options) { return answer(url, options) },
    async requestInStream(url, options) {
      const given = await answer(url, options)
      const bytes = Buffer.from(String(given.result))
      if (on.dataReceive) on.dataReceive(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength))
      return given.responseCode
    }
  }
}

module.exports = {client, said}
