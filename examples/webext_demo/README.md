# webext_demo

Run `npm install` and `tky build --target webext` here. In chrome://extensions enable Developer mode and load the unpacked output directory containing manifest.json. Replace icon.png with your own square RGBA PNG before distribution.

Set `TKY_STD_DIR` to the absolute path of `toolchain/std` in the compiler checkout.
Use a fresh output path for each build. For example, run
`tky package --target chrome-ext -o _build/demo`, then
`python3 verify.py _build/demo` to check the unpacked files and ZIP together.
The example injects its content script only on https://example.com/*.
