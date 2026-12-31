{
  description = "Tsukuyomi (tky) self-hosted compiler, runtime bridges, and optional platform toolchains";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs =
    {
      self,
      nixpkgs,
    }:
    let
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      jsFor = pkgs: pkgs.callPackage ./nix/javascript.nix { };
      tasksFor =
        pkgs:
        import ./nix/tasks.nix {
          inherit pkgs;
          js = jsFor pkgs;
        };
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f (
            import nixpkgs {
              inherit system;
              overlays = [ self.overlays.tky ];
            }
          )
        );
    in
    {
      overlays.tky =
        final: prev:
        let
          js = final.callPackage ./nix/javascript.nix { };
          tkyCoreBridges = final.callPackage ./nix/bridges.nix {
            hermeticLlvm = final.hermetic-llvm-noclang;
          };
          tkyStdBridges = final.callPackage ./toolchain/std/bridges.nix {
            hermeticLlvm = final.hermetic-llvm-noclang;
            tkyRuntimeHeaders = ./toolchain/crates/tky-runtime/csrc;
          };
          wasmComponents = final.callPackage ./toolchain/std/wasm-components.nix { };
          tkyLib = final.callPackage ./nix/tky-lib.nix {
            inherit (final) tky wasmComponents;
            inherit tkyCoreBridges tkyStdBridges;
          };
        in
        {
          # Uniform cross-platform override until NixOS/nixpkgs#607501 (wasmtime 52.0.1) lands in nixpkgs;
          # Cranelift in 50.0.1 and 51.0.2 can panic linking large AArch64 calls.
          wasmtime = prev.wasmtime.overrideAttrs (
            finalAttrs: _prevAttrs:
            let
              version = "52.0.1";
              src = final.fetchFromGitHub {
                owner = "bytecodealliance";
                repo = "wasmtime";
                tag = "v${version}";
                hash = "sha256-Y3qZ4e0EclQ4RSAVb4vCSmLzmRTLdIxovZt1c/P4kK4=";
                fetchSubmodules = true;
              };
              cargoHash = "sha256-I3slbc7RhMEMhZeNnvJonhUYRo6FAaR3pwHpq3NztIo=";
            in
            {
              inherit version src cargoHash;
              cargoDeps = final.rustPlatform.fetchCargoVendor {
                inherit (finalAttrs) pname;
                inherit src version;
                hash = cargoHash;
              };
            }
          );
          fsl = final.callPackage ./nix/packages/fsl.nix { };
          fsl-testgen = final.callPackage ./nix/packages/fsl-testgen.nix { };
          ael = final.callPackage ./nix/packages/ael.nix { };
          inherit tkyCoreBridges tkyStdBridges wasmComponents;
          hermetic-llvm-noclang = final.callPackage ./nix/packages/hermetic-llvm-noclang.nix { };
          wasiCommandAdapter = final.callPackage ./nix/packages/wasi-preview1-adapter.nix { };
          tsukuyomi = final.callPackage ./toolchain/package.nix {
            hermeticLlvm = final.hermetic-llvm-noclang;
            coreBridges = tkyCoreBridges;
            stdBridges = tkyStdBridges;
            inherit wasmComponents;
            inherit (final) wac-cli wasiCommandAdapter;
          };
          tky = final.buildEnv {
            name = "tky-toolchain";
            paths = with final; [
              tsukuyomi
              hermetic-llvm-noclang
              wasmtime
              wasm-tools
              wac-cli
              fsl
              fsl-testgen
              ael
            ];
            postBuild = ''
              for tool in tky tkyx wasmtime wasm-tools wac llvm-as opt llc llvm-ar ld.lld ld64.lld wasm-ld fslc fslc-lsp fsl-testgen fsl-testgen-target-tky ael; do
                test -x "$out/bin/$tool"
              done
              test -e "$out/lib/libLLVM${final.stdenv.hostPlatform.extensions.sharedLibrary}"
              "$out/bin/tky" --version
              "$out/bin/fslc" --version
              "$out/bin/fsl-testgen" --version
              "$out/bin/ael" --version
            '';
            passthru = {
              inherit (final)
                tsukuyomi
                hermetic-llvm-noclang
                wasmComponents
                wasiCommandAdapter
                fsl
                fsl-testgen
                ael
                ;
              inherit (final.tsukuyomi)
                stageA
                fixedPointCheck
                nativeTools
                coreRuntimeBundle
                compilerBuildBridges
                coreBridges
                stdBridges
                bridges
                seedWasm
                ;
              inherit (tkyLib)
                buildPackage
                mkShell
                resolveLockInputs
                ;
            };
            meta = {
              description = "Core Tsukuyomi compiler toolchain (no Node/Effect/Rolldown/wrangler/vp/clang/binaryen)";
              mainProgram = "tky";
            };
          };
          tky-cf = final.symlinkJoin {
            name = "tky-cf";
            paths = [
              final.tky
              js.cf
              js.cfRuntime
              final.nodejs
            ];
            nativeBuildInputs = [ final.makeWrapper ];
            postBuild = ''
              for tool in tky tkyx; do
                rm -f "$out/bin/$tool"
                makeWrapper "${final.tky}/bin/$tool" "$out/bin/$tool" \
                  --set-default TKY_BIN "$out/bin/tky" \
                  --set-default TKY_CF_RUNTIME_NODE_MODULES "${js.cfRuntime}/node_modules" \
                  --set-default TKY_WORKERD "${js.cfRuntime}/bin/workerd" \
                  --set-default TKY_NODE "${final.nodejs}/bin/node" \
                  --prefix PATH : "${
                    final.lib.makeBinPath [
                      js.cf
                      js.cfRuntime
                      final.nodejs
                    ]
                  }"
              done
              test -x "$out/bin/workerd"
              test -x "$out/bin/cf"
            '';
            meta = {
              description = "Tsukuyomi toolchain with direct miniflare/workerd Cloudflare runtime (zero vp/wrangler)";
              mainProgram = "tky";
            };
          };
          tky-web = final.symlinkJoin {
            name = "tky-web";
            paths = [
              final.tky
              js.rolldownCli
              final.nodejs
              final.zip
            ];
            nativeBuildInputs = [ final.makeWrapper ];
            postBuild = ''
              for tool in tky tkyx; do
                rm -f "$out/bin/$tool"
                makeWrapper "${final.tky}/bin/$tool" "$out/bin/$tool" \
                  --set-default TKY_BIN "$out/bin/tky" \
                  --set-default TKY_ROLLDOWN "${js.rolldownCli}/bin/rolldown" \
                  --set-default TKY_EFFECT_ENTRY "${js.effect}/node_modules/effect/dist/index.js" \
                  --set-default TKY_VSCODE_NODE_MODULES "${js.vscodeClient}/node_modules" \
                  --set-default TKY_NODE "${final.nodejs}/bin/node" \
                  --prefix PATH : "${
                    final.lib.makeBinPath [
                      js.rolldownCli
                      final.nodejs
                      final.zip
                    ]
                  }"
              done
              test -x "$out/bin/rolldown"
              test -x "$out/bin/zip"
              test -d "${js.vscodeClient}/node_modules/vscode-languageclient"
            '';
            meta = {
              description = "Tsukuyomi toolchain with Rolldown, Effect, Node.js, and zip for web and VS Code extension bundling";
              mainProgram = "tky";
            };
          };
        };

      packages = forAllSystems (pkgs: {
        inherit (pkgs) tky tky-cf tky-web;
      });

      legacyPackages = forAllSystems (pkgs: {
        bridges = pkgs.tkyCoreBridges;
        stdBridges = pkgs.tkyStdBridges;
        wasmComponents = pkgs.wasmComponents;
      });

      apps = forAllSystems (
        pkgs:
        (tasksFor pkgs).apps
        // {
          tky = {
            type = "app";
            program = "${pkgs.tky}/bin/tky";
            meta.description = "Run the Tsukuyomi compiler and toolchain CLI";
          };
          tkyx = {
            type = "app";
            program = "${pkgs.tky}/bin/tkyx";
            meta.description = "Run the Tsukuyomi single-file script runner";
          };
        }
      );

      devShells = forAllSystems (pkgs: (tasksFor pkgs).shells);
    };
}
