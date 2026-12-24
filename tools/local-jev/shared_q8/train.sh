# shellcheck shell=bash
# Shared by the historical and fresh Q8 launchers.

here=${here:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)}

build_revision=e1d642655668a480752a9a7bb14d7c874cadca22
guide_revision=403c9d592a6b13a79a1f6c709789d0adc0be0e7d
model_revision=abc32620dd4f6ab06f5fbe905dc25f310618e09f
asset_path=tools/vera-playground/models/mmbert-shared-state-q8

q8_prerequisites() {
  local app=$1
  git -C "$app" cat-file -e "$build_revision:native/local-jev/Cargo.toml"
  git -C "$app" cat-file -e "$build_revision:$asset_path/tokenizer.json"
  git -C "$app" cat-file -e "$guide_revision:docs/local-jev-shared-q8-reproduction.md"
  cargo +1.93.1 --version
  command -v curl >/dev/null
  python3.12 -c 'import ensurepip, sqlite3, venv'
}

q8_train() {
  local app=$1 out=$2 fit=$3 assets py
  shift 3

  git -C "$app" archive "$build_revision" native/local-jev \
    "$asset_path/tokenizer.json" "$asset_path/NOTICE" "$asset_path/LICENSE-MMBERT-MIT" \
    "$asset_path/GEMMA-TERMS.md" "$asset_path/prohibited-use.md" | tar -x -C "$out"
  git -C "$app" show "$guide_revision:docs/local-jev-shared-q8-reproduction.md" | awk '
    /^```python$/ && !found { found = active = 1; next }
    /^```$/ && active { active = 0; next }
    active { print }
  ' > "$out/rebuild.py"

  curl -q --fail --location --retry 3 --progress-bar \
    --output "$out/pytorch_model.bin" \
    "https://huggingface.co/jhu-clsp/mmBERT-small/resolve/$model_revision/pytorch_model.bin"

  assets="$out/$asset_path"
  python3.12 - "$out/rebuild.py" "$assets/tokenizer.json" "$out/pytorch_model.bin" <<'PY'
from hashlib import file_digest
import sys

expected = (
    "81563dde480d8723b8a083241ccfff41845da0bcf322ca4994cb3a493fc8fd99",
    "4bf112bb984187f0ebc5698b0e63c035dd3e3089171d9687fb3499299093aaf8",
    "be7c9ce2af947fb5bb17a3bc919552f898c5ef4164bf0a7190cf25a0f98f85b6",
)
for path, checksum in zip(sys.argv[1:], expected, strict=True):
    with open(path, "rb") as stream:
        actual = file_digest(stream, "sha256").hexdigest()
    if actual != checksum:
        raise SystemExit(f"{path}: expected SHA-256 {checksum}, got {actual}")
PY

  python3.12 -m venv "$out/venv"
  py="$out/venv/bin/python"
  "$py" -m pip install -r "$here/requirements.txt"
  "$py" -m pip freeze > "$out/python-versions.txt"
  "$py" "$out/rebuild.py" \
    --checkpoint "$out/pytorch_model.bin" --tokenizer "$assets/tokenizer.json" \
    --fit "$fit" --selection "$@" \
    --out "$out/bundle"

  (
    cd "$out" || exit 1
    env -u JEV_BUNDLE_DIR -u LAYA_BUNDLE_DIR \
      CARGO_TARGET_DIR="$out/target" CARGO_PROFILE_RELEASE_LTO=true \
      CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_OPT_LEVEL=3 \
      cargo +1.93.1 build --locked --release \
      --manifest-path "$out/native/local-jev/Cargo.toml" --bin local-jev-shared
  )
}
