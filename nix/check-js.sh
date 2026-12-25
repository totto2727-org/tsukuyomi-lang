#!/usr/bin/env bash
set -euo pipefail
# The previous type-check target was vite.config.ts. All remaining Node
# entrypoints are JavaScript, including demos which need generated imports.
lint=(docs-site/*.mjs docs-site/search/*.mjs editors/vscode/*.mjs editors/vscode/test/*.mjs
      examples/wasm_*_demo/*.mjs std/ui_web/*.mjs std/vscode/*.mjs)
if [[ ${1:-} == --fix ]]; then
  oxlint --fix "${lint[@]}"
  oxfmt --write
fi
oxfmt --check
oxlint --deny-warnings "${lint[@]}"
find docs-site editors examples std -type d \( -name _build -o -name node_modules -o -name target -o -name _site \) -prune \
  -o -type f \( -name '*.mjs' -o -name '*.js' \) -print0 | xargs -0 -n1 node --check
node --input-type=module -e '
  import { readFileSync } from "node:fs"
  for (const file of process.argv.slice(1)) JSON.parse(readFileSync(file, "utf8"))
' docs/compatibility/data/*.json docs/compatibility/data/details/*.json
node --test docs-site/site_target.test.mjs std/vscode/launch_policy.test.mjs
