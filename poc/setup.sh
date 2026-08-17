#!/usr/bin/env bash
# Reconstruct the compilable source tree for the F-1 PoC.
#
# The PoC compiles the REAL Krystal contracts (SharedVault, SharedV3Strategy, SharedConfigManager,
# SharedVaultPreviewLib) straight out of ../sources. Those live in three separate per-contract compiler
# inputs (folders 02, 03, 06); this script merges them into ./src. The shared interfaces are byte-identical
# across those folders, so the overlay is conflict-free (the script asserts this).
#
# It also fetches forge-std into ./lib. Nothing here is committed to the repo — run this once, then `forge test`.
set -euo pipefail
cd "$(dirname "$0")"
POC="$PWD"
SRC="$POC/../sources"
[ -d "$SRC/02-shared-vault-implementation" ] || { echo "run from repo/poc; ../sources not found"; exit 1; }

rm -rf src && mkdir -p src
copy_tree () {
  local from="$1"
  while IFS= read -r f; do
    local rel="${f#"$from"/}"
    local dest="$POC/src/$rel"
    if [ -f "$dest" ]; then
      diff -q "$f" "$dest" >/dev/null 2>&1 || { echo "CONFLICT: $rel"; exit 1; }
    else
      mkdir -p "$(dirname "$dest")"; cp "$f" "$dest"
    fi
  done < <(find "$from" -name '*.sol' -not -name '_CONTRACT_INFO*')
}
# base = V3 strategy tree (strategy + uniswap/pancake libs + guards + shared ifaces + non-upgradeable OZ)
copy_tree "$SRC/06-strategy-impl-v3"
# overlay the vault (+ OZ-upgradeable) and the config manager
copy_tree "$SRC/02-shared-vault-implementation"
copy_tree "$SRC/03-shared-config-manager"
echo "merged $(find src -name '*.sol' | wc -l) source files into ./src"

if [ ! -f lib/forge-std/src/Test.sol ]; then
  echo "fetching forge-std..."
  git clone --depth 1 https://github.com/foundry-rs/forge-std lib/forge-std
fi
echo "setup complete — now run: forge test -vv"
