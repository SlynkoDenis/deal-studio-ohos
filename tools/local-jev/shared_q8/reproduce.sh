# shellcheck shell=bash
set -euo pipefail

if [[ $# -ne 4 || $1 != --app || $3 != --out ]]; then
  printf 'Usage: bash shared_q8/reproduce.sh --app APP_CHECKOUT --out NEW_DIRECTORY\n' >&2
  exit 2
fi

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
app=$(cd "$2" && pwd -P)
out=$4
source "$here/train.sh"
q8_prerequisites "$app"
python3.12 "$here/prepare.py" --out "$out"
out=$(cd "$out" && pwd -P)

q8_train "$app" "$out" "$out/fit.jsonl" "$out/selection1.jsonl" "$out/selection2.jsonl"
"$out/venv/bin/python" "$here/benchmark.py" "$out/target/release/local-jev-shared" "$out/bundle" "$out" \
  > "$out/timing.json"
printf 'Reproduction complete. Results in %s\n' "$out"
