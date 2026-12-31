{ pkgs, js }:
let
  inherit (pkgs) lib;
  coreBridges = pkgs.tkyCoreBridges;
  stdBridges = pkgs.tkyStdBridges;
  coreRuntime = coreBridges.coreRuntimeBundle;
  wasmComponents = pkgs.wasmComponents;
  hermeticLlvm = pkgs.hermetic-llvm-noclang;
  wasiAdapter = pkgs.wasiCommandAdapter;
  darwin = pkgs.stdenv.hostPlatform.isDarwin;
  devArtifactMap = pkgs.writeText "tky-dev-artifact-map.json" (
    builtins.toJSON {
      "std/http_native#tky_tls" = "${stdBridges.tls}/lib/libtky_tls_bridge.a";
      "libtky_tls_bridge.a" = "${stdBridges.tls}/lib/libtky_tls_bridge.a";
      "std/sandbox_vm#tky_unkernel" = "${stdBridges.unkernel}/lib/libtky_unkernel_bridge.a";
      "libtky_unkernel_bridge.a" = "${stdBridges.unkernel}/lib/libtky_unkernel_bridge.a";
      "std/sandbox_vm#tky_crypto" = "${stdBridges.crypto}/lib/libtky_crypto_bridge.a";
      "std/crypto_backend#tky_crypto" = "${stdBridges.crypto}/lib/libtky_crypto_bridge.a";
      "libtky_crypto_bridge.a" = "${stdBridges.crypto}/lib/libtky_crypto_bridge.a";
      "std/ui_desktop#tky_ui_offscreen" = "${stdBridges.ui_offscreen}/lib/libtky_ui_offscreen_bridge.a";
      "std/ui_media#tky_ui_offscreen" = "${stdBridges.ui_offscreen}/lib/libtky_ui_offscreen_bridge.a";
      "libtky_ui_offscreen_bridge.a" = "${stdBridges.ui_offscreen}/lib/libtky_ui_offscreen_bridge.a";
      "std/ui_desktop#tky_ui_layout" = "${stdBridges.ui_layout}/lib/libtky_ui_layout_bridge.a";
      "std/ui_media#tky_ui_layout" = "${stdBridges.ui_layout}/lib/libtky_ui_layout_bridge.a";
      "std/ui_tui#tky_ui_layout" = "${stdBridges.ui_layout}/lib/libtky_ui_layout_bridge.a";
      "std/ui_mobile#tky_ui_layout" = "${stdBridges.ui_layout}/lib/libtky_ui_layout_bridge.a";
      "libtky_ui_layout_bridge.a" = "${stdBridges.ui_layout}/lib/libtky_ui_layout_bridge.a";
      "std/git#tky_git" = "${stdBridges.git}/lib/libtky_git_bridge.a";
      "libtky_git_bridge.a" = "${stdBridges.git}/lib/libtky_git_bridge.a";
      "std/highlight#tky_treesitter" = "${stdBridges.treesitter}/lib/libtky_treesitter_bridge.a";
      "libtky_treesitter_bridge.a" = "${stdBridges.treesitter}/lib/libtky_treesitter_bridge.a";
      "std/compress#tky_compress" = "${stdBridges.compress}/lib/libtky_compress_bridge.a";
      "libtky_compress_bridge.a" = "${stdBridges.compress}/lib/libtky_compress_bridge.a";
      "std/sql_sqlite#tky_sqlite" = "${stdBridges.sqlite}/lib/libtky_sqlite_bridge.a";
      "libtky_sqlite_bridge.a" = "${stdBridges.sqlite}/lib/libtky_sqlite_bridge.a";
      "std/clipboard#tky_clipboard" = "${stdBridges.clipboard}/lib/libtky_clipboard_bridge.a";
      "libtky_clipboard_bridge.a" = "${stdBridges.clipboard}/lib/libtky_clipboard_bridge.a";
      "std/sandbox_guest_driver#guest_sys" = "${stdBridges.guest_sys}/lib/guest_sys.o";
      "guest_sys.o" = "${stdBridges.guest_sys}/lib/guest_sys.o";
      "std/hot_reload#hot_reload_native" = "${stdBridges.hot_reload}/lib/hot_reload_native.o";
      "hot_reload_native.o" = "${stdBridges.hot_reload}/lib/hot_reload_native.o";
      "tky/core#ibex" = "${coreBridges.ibex}/lib/libtky_ibex.a";
      "libtky_ibex.a" = "${coreBridges.ibex}/lib/libtky_ibex.a";
      "tsukuyomi/compiler/wasm_runner_native#wasmtime" =
        "${coreBridges.wasmtime}/lib/libtky_wasmtime_bridge.a";
      "libtky_wasmtime_bridge.a" = "${coreBridges.wasmtime}/lib/libtky_wasmtime_bridge.a";
      "preview.o" = "${coreBridges.preview}/lib/preview.o";
      "tsukuyomi/compiler/llvm_inproc#llvm_inproc" = "${coreBridges.llvm_inproc}/lib/tky_llvm_inproc.o";
      "tky_llvm_inproc.o" = "${coreBridges.llvm_inproc}/lib/tky_llvm_inproc.o";
      "std/compress#compress_component" = "${wasmComponents.compress}/compress.component.wasm";
      "compress.component.wasm" = "${wasmComponents.compress}/compress.component.wasm";
      "std/ui_media#image_component" = "${wasmComponents.image}/image.component.wasm";
      "image.component.wasm" = "${wasmComponents.image}/image.component.wasm";
      "std/ui_media#image_core" = "${wasmComponents.image_core}/image.core.wasm";
      "image.core.wasm" = "${wasmComponents.image_core}/image.core.wasm";
    }
  );
  # The shell supplies inputs only. Never interpolate tsukuyomi, a demo or
  # the release bundle into a shell hook or a workspace launcher.
  common = {
    TKY_NODE = "${pkgs.nodejs}/bin/node";
    TKY_EFFECT_ENTRY = "${js.effect}/node_modules/effect/dist/index.js";
    AEL_NO_DAEMON = "1";
    packages = [
      pkgs.nodejs
      pkgs.oxfmt
      pkgs.oxlint
      pkgs.ael
    ];
  };
  native =
    common
    // {
      TKY_HOST_TRIPLE = pkgs.stdenv.hostPlatform.config;
      TKY_FSLC = "${pkgs.fsl}/bin/fslc";
      TKY_ROLLDOWN = "${js.rolldownCli}/bin/rolldown";
      TKY_VSCODE_NODE_MODULES = "${js.vscodeClient}/node_modules";
      TKY_LLVM_BIN_DIR = "${hermeticLlvm}/bin";
      TKY_LIBLLVM_PATH = "${hermeticLlvm}/lib/libLLVM${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";
      TKY_LLVM_THINLTO_PATH = "${coreBridges.llvm_thinlto}/lib/libtky_llvm_thinlto${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";
      TKY_LLVM_SANITIZER_RT_DIR = hermeticLlvm.passthru.sanitizerRtDir;
      TKY_WASM_TOOLS = "${pkgs.wasm-tools}/bin/wasm-tools";
      TKY_WASMTIME = "${pkgs.wasmtime}/bin/wasmtime";
      TKY_WAC = "${pkgs.wac-cli}/bin/wac";
      TKY_WASI_COMMAND_ADAPTER = "${wasiAdapter}";
      TKY_WASM_COMPONENT_DIR = "${wasmComponents.all}";
      TKY_WASM_COMPONENT_MANIFEST = "${wasmComponents.all}/manifest.sha256";
      TKY_ARTIFACT_MAP = "${devArtifactMap}";
      TKY_IBEX_BRIDGE_DIR = "${coreBridges.ibex}";
      TKY_IBEX_SOURCE = "${coreBridges.ibexSource}";
      TKY_NATIVE_LIB_DIR = "${coreRuntime}/lib";
      TKY_RT_INCLUDE_DIR = "${coreRuntime}/include";
      TKY_RT_LIB_PATH = "${coreRuntime}/lib/libtky_rt.bc";
      TKY_LLVM_RT_BC = "${coreRuntime}/lib/libtky_rt.bc";
      TKY_LLVM_WASM_RT_BC = "${coreRuntime}/lib/libtky_rt_wasm32.bc";
      TKY_GO_BIN = "${pkgs.go}/bin/go";
      TKY_OPENSSL = "${lib.getBin pkgs.openssl}/bin/openssl";
      shellHook = ''
        export TKY_STD_DIR="$PWD/toolchain/std" TKY_REPO_ROOT="$PWD/toolchain"
        export PATH="$PWD/toolchain/_build/bin:$PATH"
        export TKY_BIN="$PWD/toolchain/_build/bin/tky"
      '';
      packages =
        common.packages
        ++ (with pkgs; [
          coreRuntime
          hermeticLlvm
          libiconv
          rustc
          cargo
          lld
          clippy
          rustfmt
          cmake
          pkg-config
          zig
          wasmtime
          wasm-tools
          wac-cli
          fsl
          fsl-testgen
          go
          coreutils
          gzip
          zip
          zstd.bin
        ]);
    }
    // hermeticLlvm.passthru.linkerEnv;
  ci =
    native
    // {
      JAVA_HOME = "${pkgs.jdk_headless}";
      KOTLIN_LIB = "${pkgs.kotlin}/lib";
      # The foreign emitter compiles its Swift wrapper on every test host.
      packages = native.packages ++ [
        pkgs.kotlin
        pkgs.jdk_headless
        pkgs.unzip
        pkgs.swift
      ];
    }
    // lib.optionalAttrs darwin {
      TKY_SWIFT_LIB_DIR = "${lib.getLib pkgs.swift}/lib/swift/macosx";
    };
  # These apps run in the caller's checkout, outside the Nix builder.
  launcher = name: {
    type = "app";
    meta.description = "Run the Tsukuyomi ${name} workspace task";
    program = toString (
      pkgs.writeShellScript "tky-${name}" ''
        exec bash scripts/dev.sh ${name} "$@"
      ''
    );
  };
in
{
  shells = lib.mapAttrs (name: inputs: pkgs.mkShell (inputs // { TKY_DEV_ENV = name; })) {
    default = native;
    inherit ci;
    tools = common;
    vm = native;
    deploy = native // {
      TKY_CF_RUNTIME_NODE_MODULES = "${js.cfRuntime}/node_modules";
      TKY_WORKERD = "${js.cfRuntime}/bin/workerd";
      packages = native.packages ++ [
        js.cf
        js.cfRuntime
      ];
    };
  };
  apps =
    lib.genAttrs (
      [
        "dev"
        "check"
        "check-tky"
        "check-prove"
        "check-compat"
        "test-compat"
        "check-js"
        "check-ael"
        "check-rust"
        "test"
        "test-tky"
        "test-rust"
        "test-sanitizers"
        "ci"
        "ci-tky"
        "verify"
        "fix"
        "setup-js"
        "docs-api"
        "docs-build"
        "docs-deploy"
        "test-e2e"
        "test-e2e-snapshot"
        "test-e2e-qa"
        "test-e2e-vm"
        "demo-advanced"
        "demo-ibex"
        "demo-go"
        "demo-kotlin"
      ]
      ++ lib.optional darwin "demo-swift"
    ) launcher
    // {
      check-js = {
        type = "app";
        meta.description = "Run oxfmt and oxlint checks and Node tests";
        program = toString (
          pkgs.writeShellScript "tky-check-js" ''
            set -euo pipefail
            ${pkgs.oxfmt}/bin/oxfmt --check "$@"
            ${pkgs.oxlint}/bin/oxlint --deny-warnings "$@"
            ${pkgs.nodejs}/bin/node --test docs/site/site_target.test.mjs toolchain/std/vscode/launch_policy.test.mjs
          ''
        );
      };
      fix = {
        type = "app";
        meta.description = "Apply oxfmt and oxlint fixes";
        program = toString (
          pkgs.writeShellScript "tky-fix" ''
            set -euo pipefail
            ${pkgs.oxfmt}/bin/oxfmt --write "$@"
            ${pkgs.oxlint}/bin/oxlint --fix --deny-warnings "$@"
          ''
        );
      };
      fmt-js = {
        type = "app";
        meta.description = "Apply oxfmt and oxlint fixes";
        program = toString (
          pkgs.writeShellScript "tky-fmt-js" ''
            set -euo pipefail
            ${pkgs.oxfmt}/bin/oxfmt --write "$@"
            ${pkgs.oxlint}/bin/oxlint --fix --deny-warnings "$@"
          ''
        );
      };
    };
}
