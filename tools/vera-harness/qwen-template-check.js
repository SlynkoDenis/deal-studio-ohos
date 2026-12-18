// Native Qwen template/parser check: the managed QwenTemplate.ets is gone; local_chat.cpp owns the
// templates and reply parser. This compiles and runs tools/qwen-template-test.cpp against the same
// C++ source on the host when the vendored JSON header and Dealer header are available.
'use strict'
const fs = require('node:fs')
const path = require('node:path')
const os = require('node:os')
const {execFileSync} = require('node:child_process')
const root = path.resolve(__dirname, '../..')
const candidates = [
  process.env.VERA_LLAMA_DIR && path.join(process.env.VERA_LLAMA_DIR, 'vendor'),
  path.join(root, 'entry/src/main/cpp/llama.cpp/vendor'),
  path.join(root, '../deal-studio-ohos/entry/src/main/cpp/llama.cpp/vendor'),
].filter(Boolean).filter(p => fs.existsSync(path.join(p, 'nlohmann/json.hpp')))
const headers = [
  path.join(root, 'entry/src/main/cpp/dealer/include'),
  path.join(root, '../dev-dealer/crates/dealer-ffi/include'),
  path.join(root, '../dealer/crates/dealer-ffi/include'),
].filter(p => fs.existsSync(path.join(p, 'dealer_api.h')))
if (candidates.length === 0 || headers.length === 0) {
  console.log('qwen-template: native test skipped (need llama.cpp vendor JSON and Dealer header)')
  process.exit(0)
}
const out = path.join(os.tmpdir(), 'vera-qwen-template-test-' + process.pid)
const args = ['-std=c++17', '-DVERA_LLAMA_STUB=1', '-I', path.join(root, 'entry/src/main/cpp'), '-I', headers[0], '-I', candidates[0],
  path.join(root, 'tools/qwen-template-test.cpp'), '-o', out]
try {
  execFileSync('g++', args, {stdio: 'inherit'})
  execFileSync(out, [], {stdio: 'inherit'})
} finally {
  try { fs.unlinkSync(out) } catch (_e) {}
}
