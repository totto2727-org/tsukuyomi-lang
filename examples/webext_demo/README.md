# webext_demo

Run `npm install` and `tky build --target webext` here. In chrome://extensions enable Developer mode and load the unpacked output directory containing manifest.json. Replace icon.png with your own square RGBA PNG before distribution.

Set `TKY_STD_DIR` to the absolute path of `toolchain/std` in the compiler checkout.
Use a fresh output path for each build. For example, run
`tky app build --target chrome-ext -o _build/demo`, then
`TKY_WEBEXT_DIR="$PWD/_build/demo" tky test --no-sync --e2e ../../toolchain/tests/webext_verify` to check the unpacked files and ZIP together.
The example injects its content script only on https://example.com/*.

The CLI uses the pinned Rolldown 1.3.2 wrapper via `TKY_ROLLDOWN` or resolves `rolldown` on PATH. For a trusted local installation, set `TKY_ROLLDOWN="$PWD/node_modules/.bin/rolldown"`. Packaging requires Node.js and the Info-ZIP `zip` command on PATH. For a
browser smoke test, set `CHROME_BIN` to a Chrome for Testing executable and
run `node smoke.mjs _build/demo` after `npm install`. The test launches
headless Chrome in a temporary profile with a mock keychain. It checks
the worker and content script logs and the text rendered by each UI entry.
The example.com navigation is fulfilled locally.
