#!/usr/bin/env bash
# Builds entry/src/main/cpp/napi_dealer.cpp with the real dealer as a node addon, so the host checks that make model
# requests run through the same bridge as the phone. Use the same Dealer checkout as tools/build-dealer.sh:
#
#   tools/dealer-host/build.sh /tmp/dealer.node
#   VERA_DEALER_ADDON=/tmp/dealer.node node tools/vera-harness/dealer-check.js
#
# Needs rustup, a C++ compiler and node's own headers (beside its binary). DEALER_DIR defaults to a compatible sibling checkout.
set -euo pipefail

out="${1:?usage: build.sh OUT.node}"
here="$(cd "$(dirname "$0")/../.." && pwd)"
dealer="${DEALER_DIR:-}"
if [ -z "$dealer" ]; then
  for candidate in "$here/../dealer" "$here/../dev-dealer"; do
    if [ -f "$candidate/crates/dealer-ffi/include/dealer_api.h" ] &&
       grep -q DEALER_API_VERSION_MAJOR "$candidate/crates/dealer-ffi/include/dealer_api.h"; then
      dealer="$candidate"
      break
    fi
  done
  dealer="${dealer:-$here/../dealer}"
fi
if [ ! -f "$dealer/crates/dealer-ffi/include/dealer_api.h" ]; then
  echo "dealer-host: no dealer checkout with crates/dealer-ffi at $dealer (set DEALER_DIR)" >&2
  exit 1
fi
headers="$(cd "$(dirname "$(command -v node)")/../include/node" && pwd)"
export PATH="$HOME/.cargo/bin:$PATH"
target="${CARGO_TARGET_DIR:-$dealer/target}"
mkdir -p "$target"
export CARGO_TARGET_DIR="$(cd "$target" && pwd)"
(cd "$dealer" && cargo build -p dealer-ffi --release --locked)
g++ -std=c++17 -O1 -g -fPIC -shared -Wall -Wextra ${DEALER_HOST_FLAGS:-} \
  -I "$here/tools/dealer-host/shim" -I "$headers" -I "$dealer/crates/dealer-ffi/include" \
  -I "$here/entry/src/main/cpp" \
  "$here/entry/src/main/cpp/napi_dealer.cpp" "$here/entry/src/main/cpp/local_chat_stub.cpp" \
  "$CARGO_TARGET_DIR/release/libdealer_ffi.a" \
  -Wl,--exclude-libs,ALL -lpthread -ldl -lm -o "$out"
echo "dealer-host: $(git -C "$dealer" rev-parse --short HEAD) -> $out"
