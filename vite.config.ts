import { generateIgnorePatterns } from '@totto2727/gitignore-patterns'
import applicationPreset from '@totto2727/oxlint/preset/application'
import { defineConfig } from 'vite-plus'

const gitignorePatterns = await generateIgnorePatterns(import.meta.dirname)

const sharedIgnorePatterns = [
  ...gitignorePatterns,
  '**/_build/**',
  '**/target/**',
  '**/node_modules/**',
  '.vite/**',
  '.ael/**',
  'bridges/**',
  'cmd/**',
  'compiler/**',
  'crates/**',
  'docs-site/**',
  'editors/**',
  'examples/foreign_swift_kotlin_demo/**',
  'examples/ibex_sideload_demo/**',
  'examples/pokedex_app/**',
  'specs/**',
  'std/**',
  'tools/**',
]

const fmtIgnorePatterns = [
  ...sharedIgnorePatterns,
  'AGENTS.md',
  'BOOTSTRAP.md',
  'Cargo.toml',
  'README.md',
  'pnpm-lock.yaml',
  '.github/workflows/actions.lock',
]

// Exclude legacy pre-Item-291 Node demo harnesses from @totto2727/oxlint.
// Format checks still cover them; verify_js_consumer.mjs also imports build-time _build output.
const lintIgnorePatterns = [
  ...sharedIgnorePatterns,
  'examples/wasm_jspi_demo/*.mjs',
  'examples/wasm_tail_opt_demo/*.mjs',
  'examples/wasm_cm_demo/*.mjs',
]

const tkyEnvPrefix = [
  'if [ -z "$TKY_NATIVE_LIB_DIR" ]; then TKY_NATIVE_LIB_DIR="$PWD/_build/bridges/lib"; fi',
  'if [ -z "$TKY_RT_INCLUDE_DIR" ]; then TKY_RT_INCLUDE_DIR="$PWD/crates/tky-runtime/csrc"; fi',
  'if [ -z "$TKY_RT_LIB_PATH" ]; then TKY_RT_LIB_PATH="$TKY_NATIVE_LIB_DIR/libtky_rt.a"; fi',
  'if [ -z "$TKY_STD_DIR" ]; then TKY_STD_DIR="$PWD/std"; fi',
  'if [ -z "$TKY_CRANELIFT_EMIT_BIN" ]; then TKY_CRANELIFT_EMIT_BIN="$PWD/_build/bridges/bin/tky-cranelift-emit"; fi',
  'if [ -z "$TKY_WASMTIME_RUN_BIN" ]; then TKY_WASMTIME_RUN_BIN="$PWD/_build/bridges/bin/tky-wasmtime-run"; fi',
  'export TKY_WASMTIME_RUN_BIN TKY_NATIVE_LIB_DIR TKY_RT_INCLUDE_DIR TKY_RT_LIB_PATH TKY_STD_DIR TKY_CRANELIFT_EMIT_BIN',
]

const buildTkyCommand = (subcommand: string): string => {
  const script = [...tkyEnvPrefix, `exec ./_build/bin/tky ${subcommand} .`].join(' && ')
  return `sh -e -c '${script}'`
}

const ensureTkyx =
  'if [ ! -x "$PWD/_build/bin/tkyx" ]; then ./_build/bin/tky build --backend cranelift cmd/tkyx -o _build/bin/tkyx; fi'

const buildTkyxCommand = (scriptInvocation: string): string => {
  const script = [...tkyEnvPrefix, ensureTkyx, `PATH="$PWD/_build/bin:$PATH" exec ${scriptInvocation}`].join(' && ')
  return `sh -e -c '${script}'`
}

const rustTests = [
  'export PATH="$HOME/.cargo/bin:$PATH"',
  'cargo test --workspace',
  'for bridge in clipboard sqlite tls ui-layout wasmtime; do cargo test --manifest-path "crates/tky-$bridge-bridge/Cargo.toml" --lib; done',
  // The live snapshot test needs a guest image and belongs to VM-enabled verification.
  'cargo test --manifest-path crates/tky-unkernel-bridge/Cargo.toml --lib -- --skip live_vm_snapshot_save_load_exec_file_and_isolation',
  'if [ -d _build/ibex ]; then cargo test --manifest-path crates/tky-ibex-bridge/Cargo.toml --lib; fi',
].join('; ')

const tkyTests = [
  ...tkyEnvPrefix,
  './_build/bin/tky test --no-sync .',
  './_build/bin/tky run examples/advanced_demo',
  './_build/bin/tky run examples/ibex_sideload_demo',
  'if [ "$(uname -s)" = Darwin ]; then bash nix/test-demo.sh swift; ./examples/foreign_swift_kotlin_rt_check/run_swift_e2e.sh; fi',
  'if command -v kotlinc >/dev/null && [ -f "$JAVA_HOME/include/jni.h" ]; then bash nix/test-demo.sh kotlin; ./examples/foreign_swift_kotlin_rt_check/run_kotlin_e2e.sh; else echo "Skipping Kotlin demo (requires kotlinc and JAVA_HOME with JNI headers)"; fi',
  'if [ -z "$TKY_GO_BIN" ]; then TKY_GO_BIN="$(command -v go || true)"; fi',
  `if [ -n "$TKY_GO_BIN" ]; then export TKY_GO_BIN; bash nix/test-demo.sh go; ${ensureTkyx}; ./_build/bin/tkyx examples/foreign_go_demo/verify_foreign_go.tkyx; else echo "Skipping Go demo (requires Go)"; fi`,
].join('; ')

const docsApiScript = [
  ...tkyEnvPrefix,
  `TKY_STD_DIR=std exec ./_build/bin/tky doc --html --url-format "\${TKY_DOC_URL_FORMAT:-clean}" --include-std --package std/ --mount-prefix "\${TKY_DOC_PREFIX:-/api}" --out "docs-site/_site\${TKY_DOC_PREFIX:-/api}" .`,
].join(' && ')

const docsBuildScript = [
  ...tkyEnvPrefix,
  'rm -rf docs-site/_site',
  './_build/bin/tky build --target wasm-core --emit-js docs-site/search',
  'TKY_STD_DIR=std ./_build/bin/tky run --backend cranelift docs-site',
  'node docs-site/search/verify.mjs',
  'exec node docs-site/verify_docs_site.mjs',
].join(' && ')

const aelCheckScript = [
  'if [ -z "$AEL_BIN" ]; then AEL_BIN=$(command -v ael || printf %s /nix/store/aza2wns7ag6vdcd3jp5p9z19md7lwvb3-ael-0.2.0-unstable-2026-12-15/bin/ael); fi',
  'AEL_NO_DAEMON=1 exec "$AEL_BIN" check',
].join(' && ')

export default defineConfig({
  fmt: {
    arrowParens: 'always',
    experimentalSortImports: {
      ignoreCase: true,
      newlinesBetween: true,
      order: 'asc',
    },
    experimentalSortPackageJson: true,
    ignorePatterns: fmtIgnorePatterns,
    jsxSingleQuote: true,
    printWidth: 120,
    proseWrap: 'preserve',
    semi: false,
    singleQuote: true,
  },
  lint: {
    ...applicationPreset,
    ignorePatterns: lintIgnorePatterns,
    options: { ...applicationPreset.options, typeCheck: true },
  },
  run: {
    tasks: {
      check: {
        command: '',
        dependsOn: ['check:js', 'check:rust', 'check:tky', 'check:prove', 'check:ael', 'check:compat'],
      },
      'check:ael': {
        cache: {
          env: ['AEL_BIN'],
          input: ['.ael/**', 'cmd/**', 'compiler/**', 'crates/**', 'specs/**', 'std/**', '!crates/*/target/**'],
        },
        command: `sh -e -c '${aelCheckScript}'`,
      },
      'check:compat': {
        cache: {
          env: ['TKY_NATIVE_LIB_DIR', 'TKY_RT_INCLUDE_DIR', 'TKY_RT_LIB_PATH', 'TKY_STD_DIR', 'TKY_CRANELIFT_EMIT_BIN'],
          input: [
            'docs/COMPATIBILITY.md',
            'docs/compatibility/**',
            'docs-site/content/compatibility.md',
            'scripts/gen_compatibility_docs.tkyx',
            'cmd/tkyx/**',
            'std/**',
            'specs/**',
          ],
        },
        command: buildTkyxCommand('./scripts/gen_compatibility_docs.tkyx --check'),
      },
      'check:js': {
        cache: {
          input: [{ auto: true }, '!_build/**', '!target/**', '!crates/*/target/**', '!.vite/**'],
        },
        command: 'vp check',
      },
      'check:prove': {
        cache: {
          env: ['TKY_NATIVE_LIB_DIR', 'TKY_RT_INCLUDE_DIR', 'TKY_RT_LIB_PATH', 'TKY_STD_DIR', 'TKY_CRANELIFT_EMIT_BIN'],
          input: [
            'tky.mod',
            'cmd/**',
            'compiler/**',
            'docs-site/*.tky',
            'docs-site/tky.pkg',
            'std/**',
            'specs/**',
            'examples/advanced_demo/**',
            '_build/bin/tky',
          ],
        },
        command: `sh -e -c '${[...tkyEnvPrefix, './_build/bin/tky prove --no-sync .', './_build/bin/tky prove --no-sync std/ui', 'exec ./_build/bin/tky prove --no-sync examples/advanced_demo'].join(' && ')}'`,
      },
      'check:rust': {
        cache: {
          env: ['CARGO', 'RUSTFLAGS', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET'],
          input: [{ auto: true }, '!target/**', '!crates/*/target/**', '!_build/**', '!.vite/**'],
        },
        command:
          'sh -eu -c \'export PATH="$HOME/.cargo/bin:$PATH"; cargo fmt --all -- --check && cargo clippy --workspace --all-targets -- -D warnings -D unused -D dead_code && if [ -d _build/ibex ]; then cargo clippy --manifest-path crates/tky-ibex-bridge/Cargo.toml --all-targets -- -D warnings -D unused -D dead_code; fi\'',
      },
      'check:tky': {
        cache: {
          env: ['TKY_NATIVE_LIB_DIR', 'TKY_RT_INCLUDE_DIR', 'TKY_RT_LIB_PATH', 'TKY_STD_DIR', 'TKY_CRANELIFT_EMIT_BIN'],
          input: [
            'tky.mod',
            'cmd/**',
            'compiler/**',
            'docs-site/*.tky',
            'docs-site/tky.pkg',
            'std/**',
            '_build/bin/tky',
          ],
        },
        command: buildTkyCommand('check'),
      },
      ci: {
        command: '',
        dependsOn: ['check', 'test'],
      },
      'docs:api': {
        cache: false,
        command: `sh -e -c '${docsApiScript}'`,
      },
      'docs:build': {
        cache: false,
        command: `sh -e -c '${docsBuildScript}'`,
      },
      'docs:deploy': {
        cache: false,
        command: 'WRANGLER_HIDE_BANNER=true npx --yes wrangler deploy --config docs-site/wrangler.jsonc',
        dependsOn: ['docs:build'],
      },
      fix: {
        command: 'vp check --fix',
      },
      test: {
        command: '',
        dependsOn: ['test:rust', 'test:tky'],
      },
      'test:e2e:qa': {
        cache: false,
        command: buildTkyxCommand('./scripts/e2e_host_qa.tkyx'),
      },
      'test:e2e:vm': {
        cache: false,
        command: buildTkyxCommand('./scripts/e2e_vm_qa.tkyx'),
      },
      'test:rust': {
        cache: {
          env: ['CARGO', 'RUSTFLAGS', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET'],
          input: [{ auto: true }, '!target/**', '!crates/*/target/**', '!_build/**', '!.vite/**'],
        },
        command: `sh -eu -c '${rustTests}'`,
        dependsOn: ['check:rust'],
      },
      'test:tky': {
        cache: false,
        command: `sh -e -c '${tkyTests}'`,
        dependsOn: ['check:tky'],
      },
    },
  },
})
