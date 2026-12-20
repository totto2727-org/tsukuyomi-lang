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

// Exclude legacy pre-Item-291 Node harness scripts from @totto2727/oxlint until migrated to .tkyx.
// Format checks still cover them; verify_js_consumer.mjs also imports build-time _build output.
const lintIgnorePatterns = [
  ...sharedIgnorePatterns,
  'scripts/*.mjs',
  'examples/wasm_jspi_demo/*.mjs',
  'examples/wasm_tail_opt_demo/*.mjs',
  'examples/wasm_cm_demo/*.mjs',
]

const buildTkyCommand = (subcommand: string): string => {
  const script = [
    'if [ -z "$TKY_RT_INCLUDE_DIR" ]; then TKY_RT_INCLUDE_DIR="$PWD/crates/tky-runtime/csrc"; fi',
    'if [ -z "$TKY_RT_LIB_PATH" ]; then TKY_RT_LIB_PATH="$PWD/target/release/libtky_rt.a"; fi',
    'if [ -z "$TKY_STD_DIR" ]; then TKY_STD_DIR="$PWD/std"; fi',
    'if [ -z "$TKY_CRANELIFT_EMIT_BIN" ]; then TKY_CRANELIFT_EMIT_BIN="$PWD/target/release/tky-cranelift-emit"; fi',
    'export TKY_RT_INCLUDE_DIR TKY_RT_LIB_PATH TKY_STD_DIR TKY_CRANELIFT_EMIT_BIN',
    `exec ./_build/bin/tky ${subcommand} .`,
  ].join(' && ')
  return `sh -e -c '${script}'`
}

const compatCheckScript = [
  'if [ -z "$TKY_RT_INCLUDE_DIR" ]; then TKY_RT_INCLUDE_DIR="$PWD/crates/tky-runtime/csrc"; fi',
  'if [ -z "$TKY_RT_LIB_PATH" ]; then TKY_RT_LIB_PATH="$PWD/target/release/libtky_rt.a"; fi',
  'if [ -z "$TKY_STD_DIR" ]; then TKY_STD_DIR="$PWD/std"; fi',
  'if [ -z "$TKY_CRANELIFT_EMIT_BIN" ]; then TKY_CRANELIFT_EMIT_BIN="$PWD/target/release/tky-cranelift-emit"; fi',
  'export TKY_RT_INCLUDE_DIR TKY_RT_LIB_PATH TKY_STD_DIR TKY_CRANELIFT_EMIT_BIN',
  'if [ ! -x "$PWD/_build/bin/tkyx" ]; then ./_build/bin/tky build --backend cranelift cmd/tkyx -o _build/bin/tkyx; fi',
  'PATH="$PWD/_build/bin:$PATH" exec ./scripts/gen_compatibility_docs.tkyx --check',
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
        dependsOn: ['check:js', 'check:rust', 'check:tky', 'check:ael', 'check:compat'],
      },
      'check:compat': {
        cache: {
          env: ['TKY_RT_INCLUDE_DIR', 'TKY_RT_LIB_PATH', 'TKY_STD_DIR', 'TKY_CRANELIFT_EMIT_BIN'],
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
        command: `sh -e -c '${compatCheckScript}'`,
      },
      'check:ael': {
        cache: {
          env: ['AEL_BIN'],
          input: ['.ael/**', 'cmd/**', 'compiler/**', 'crates/**', 'specs/**', 'std/**', '!crates/*/target/**'],
        },
        command: `sh -e -c '${aelCheckScript}'`,
      },
      'check:js': {
        cache: {
          input: [{ auto: true }, '!_build/**', '!target/**', '!crates/*/target/**', '!.vite/**'],
        },
        command: 'vp check',
      },
      'check:rust': {
        cache: {
          env: ['CARGO', 'RUSTFLAGS', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET'],
          input: [{ auto: true }, '!target/**', '!crates/*/target/**', '!_build/**', '!.vite/**'],
        },
        command:
          'sh -eu -c \'export PATH="$HOME/.cargo/bin:$PATH"; cargo fmt --all -- --check && cargo clippy --workspace --all-targets -- -D warnings -D unused -D dead_code && if [ -d /Users/totto2727/.orca/bots/ai/work/repos/ibex ]; then cargo clippy --manifest-path crates/tky-ibex-bridge/Cargo.toml --all-targets -- -D warnings -D unused -D dead_code; fi\'',
      },
      'check:tky': {
        cache: {
          env: ['TKY_RT_INCLUDE_DIR', 'TKY_RT_LIB_PATH', 'TKY_STD_DIR', 'TKY_CRANELIFT_EMIT_BIN'],
          input: ['tky.mod', 'cmd/**', 'compiler/**', 'std/**', '_build/bin/tky'],
        },
        command: buildTkyCommand('check'),
      },
      ci: {
        command: '',
        dependsOn: ['check', 'test'],
      },
      fix: {
        command: 'vp check --fix',
      },
      test: {
        command: '',
        dependsOn: ['test:rust', 'test:tky'],
      },
      'test:rust': {
        cache: {
          env: ['CARGO', 'RUSTFLAGS', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET'],
          input: [{ auto: true }, '!target/**', '!crates/*/target/**', '!_build/**', '!.vite/**'],
        },
        command: 'sh -eu -c \'export PATH="$HOME/.cargo/bin:$PATH"; cargo test --workspace\'',
        dependsOn: ['check:rust'],
      },
      'test:tky': {
        cache: false,
        command: buildTkyCommand('test'),
        dependsOn: ['check:tky'],
      },
    },
  },
})
