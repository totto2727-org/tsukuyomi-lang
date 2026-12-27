{ pkgs, js }:
let
  inherit (pkgs) lib;
  bridges = pkgs.tsukuyomi.bridgeBundle;
  wasmComponents = pkgs.wasmComponents;
  hermeticLlvm = pkgs.hermetic-llvm-noclang;
  wasiAdapter = pkgs.wasiCommandAdapter;
  darwin = pkgs.stdenv.hostPlatform.isDarwin;
  # The shell supplies inputs only. Never interpolate tsukuyomi, a demo or
  # the release bundle into a shell hook or a workspace launcher.
  common = {
    TKY_NODE = "${pkgs.nodejs}/bin/node";
    TKY_EFFECT_ENTRY = "${js.effect}/node_modules/effect/dist/index.js";
    AEL_NO_DAEMON = "1";
    packages = [
      pkgs.nodejs
      js.oxfmt
      js.oxlint
      pkgs.ael
    ];
  };
  native =
    common
    // {
      TKY_HOST_TRIPLE = pkgs.stdenv.hostPlatform.config;
      TKY_FSLC = "${pkgs.fsl}/bin/fslc";
      TKY_ROLLDOWN = "${js.rolldownCli}/bin/rolldown";
      TKY_LLVM_BIN_DIR = "${hermeticLlvm}/bin";
      TKY_LLVM_SANITIZER_RT_DIR = hermeticLlvm.passthru.sanitizerRtDir;
      TKY_WASM_TOOLS = "${pkgs.wasm-tools}/bin/wasm-tools";
      TKY_WASMTIME = "${pkgs.wasmtime}/bin/wasmtime";
      TKY_WAC = "${pkgs.wac-cli}/bin/wac";
      TKY_WASI_COMMAND_ADAPTER = "${wasiAdapter}";
      TKY_WASM_COMPONENT_DIR = "${wasmComponents}";
      TKY_WASM_COMPONENT_MANIFEST = "${wasmComponents}/manifest.sha256";
      TKY_IBEX_BRIDGE_DIR = "${bridges}";
      TKY_IBEX_SOURCE = "${bridges.ibexSource}";
      TKY_NATIVE_LIB_DIR = "${bridges}/lib";
      TKY_RT_INCLUDE_DIR = "${bridges}/include";
      TKY_RT_LIB_PATH = "${bridges}/lib/libtky_rt.bc";
      TKY_LLVM_WASM_RT_BC = "${bridges}/lib/libtky_rt_wasm32.bc";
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
          bridges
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
          zstd.bin
        ]);
    }
    // lib.optionalAttrs darwin {
      TKY_APPLE_SDK = hermeticLlvm.passthru.appleSdk;
    }
    // lib.optionalAttrs (!darwin) {
      TKY_LINUX_GLIBC_LIB_DIR = hermeticLlvm.passthru.glibcLibDir;
      TKY_LINUX_CRT_DIR = hermeticLlvm.passthru.gccCrtDir;
      TKY_LINUX_GCC_LIB_DIR = hermeticLlvm.passthru.gccLibDir;
      TKY_LINUX_DYNAMIC_LINKER = hermeticLlvm.passthru.dynamicLinker;
    };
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
            ${js.oxfmt}/bin/oxfmt --check "$@"
            ${js.oxlint}/bin/oxlint --deny-warnings "$@"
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
            ${js.oxfmt}/bin/oxfmt --write "$@"
            ${js.oxlint}/bin/oxlint --fix --deny-warnings "$@"
          ''
        );
      };
      fmt-js = {
        type = "app";
        meta.description = "Apply oxfmt and oxlint fixes";
        program = toString (
          pkgs.writeShellScript "tky-fmt-js" ''
            set -euo pipefail
            ${js.oxfmt}/bin/oxfmt --write "$@"
            ${js.oxlint}/bin/oxlint --fix --deny-warnings "$@"
          ''
        );
      };
    };
}
