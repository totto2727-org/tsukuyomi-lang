# webext_demo

Chrome Manifest V3 extension example with five WebAssembly JSPI entrypoints (`background`, `content`, `popup`, `sidepanel`, and `options`).

## Build and verify

From the repository root inside the development shell:

```sh
tky app build --target webext -o examples/webext_demo/_build/demo examples/webext_demo
```

The alias `--target chrome-ext` uses the same packager and writes both the unpacked extension directory and a sibling `.zip` archive. Load the unpacked directory containing `manifest.json` in `chrome://extensions` with Developer mode enabled. Replace `icon.png` with your own square RGBA PNG before distribution.

Run checks and unit tests for each entrypoint:

```sh
for entry in background content popup sidepanel options; do
  tky check "examples/webext_demo/$entry"
  tky test --no-sync "examples/webext_demo/$entry"
done
```

To verify the packaged extension directory and ZIP archive invariants:

```sh
(cd toolchain && TKY_WEBEXT_DIR="$PWD/../examples/webext_demo/_build/demo" tky test --no-sync --e2e tests/webext_verify)
```

Packaging requires Node.js, Rolldown, Effect, and Info-ZIP `zip` on `PATH` (or provided by the Nix development shell). The example injects its content script only on `https://example.com/*`.
