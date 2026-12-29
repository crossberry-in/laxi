#!/bin/sh
# Build github.com/crossberry-in/laxi (pure Laxi via crossberry-in/laxi-web, zero Node/npm/Bun).
# Outputs dist/assets/ and dist/worker/ for site/thermite.js.
set -eu

LAXI_WEB_REPO="${LAXI_WEB_REPO:-https://github.com/crossberry-in/laxi-web.git}"
LAXI_WEB_REV="${LAXI_WEB_REV:-3f1b2592314d5529a44578bd515bc5dcc8f164f1}"
LAXI_BIN="${LAXI_BIN:-laxi}"
LAXI_DB="${LAXI_DB:-target/laxi-store}"
BASE_PATH="${BASE_PATH:-}"

cd "$(dirname "$0")"

if [ ! -d .laxi-web/pkg/web ]; then
  if [ -n "${LAXI_WEB_DIR:-}" ]; then
    ln -s "$LAXI_WEB_DIR" .laxi-web
  else
    rm -rf .laxi-web
    git init -q .laxi-web
    git -C .laxi-web remote add origin "$LAXI_WEB_REPO"
    git -C .laxi-web fetch -q --depth 1 origin "$LAXI_WEB_REV"
    git -C .laxi-web checkout -q FETCH_HEAD
  fi
fi

mkdir -p target
export LAXI_CALLS=off

"$LAXI_BIN" --db "$LAXI_DB" check --all-errors
"$LAXI_BIN" --db "$LAXI_DB" lint
if [ "${SKIP_TESTS:-0}" != "1" ]; then
  "$LAXI_BIN" --db "$LAXI_DB" test --engine native worker/worker_tests.laxi
  "$LAXI_BIN" --db "$LAXI_DB" test --engine native builder/changelog_tests.laxi
  "$LAXI_BIN" --db "$LAXI_DB" test --engine native app/motion_tests.laxi
  "$LAXI_BIN" --db "$LAXI_DB" test --engine native app/parity_tests.laxi
fi

"$LAXI_BIN" --db "$LAXI_DB" build bl_app.root -o target/page.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$LAXI_BIN" --db "$LAXI_DB" build bl_worker.root -o target/server.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$LAXI_BIN" --db "$LAXI_DB" build bl_seq.root -o target/seq.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$LAXI_BIN" --db "$LAXI_DB" build bl_anime_seq.root -o target/anime-seq.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$LAXI_BIN" --db "$LAXI_DB" build bl_req.root -o target/requiem.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$LAXI_BIN" --db "$LAXI_DB" build bl_site.main -o target/site-build

rm -rf dist
mkdir -p dist/worker
if [ -n "$BASE_PATH" ]; then
  ./target/site-build dist/assets .. "$BASE_PATH"
else
  ./target/site-build dist/assets ..
fi

mv dist/assets/server/server.wasm dist/worker/server.wasm
mv dist/assets/server/laxi-worker.js dist/worker/laxi-worker.js
rm -rf dist/assets/server
cat > dist/worker/index.js <<'EOF'
import wasm from "./server.wasm";
import { createWorker } from "./laxi-worker.js";
export default createWorker(wasm);
EOF