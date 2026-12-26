{
  description = "Tsukuyomi (tky) self-hosted compiler, runtime bridges, and developer toolchain";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    # The release optimization fixtures require Binaryen 129.
    binaryenPkgs.url = "github:NixOS/nixpkgs/048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c";
  };

  outputs =
    {
      self,
      nixpkgs,
      binaryenPkgs,
    }:
    let
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      jsFor = pkgs: pkgs.callPackage ./nix/javascript.nix { };
      tasksFor = pkgs: import ./nix/tasks.nix { inherit pkgs; js = jsFor pkgs; };
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f (
            import nixpkgs {
              inherit system;
              overlays = [ self.overlays.default ];
            }
          )
        );
    in
    {
      overlays.default = final: prev: {
        # Cranelift in 50.0.1 and 51.0.2 can panic linking large AArch64 calls.
        wasmtime =
          if final.stdenv.hostPlatform.system == "aarch64-linux" then
            final.callPackage ./nix/packages/wasmtime-aarch64-linux.nix { }
          else
            prev.wasmtime;
        fsl = final.callPackage ./nix/packages/fsl.nix { };
        fsl-testgen = final.callPackage ./nix/packages/fsl-testgen.nix { };
        ael = final.callPackage ./nix/packages/ael.nix { };
        wasm-opt =
          let
            binaryen = binaryenPkgs.legacyPackages.${final.stdenv.hostPlatform.system}.binaryen;
          in
          final.runCommand "wasm-opt-${binaryen.version}"
            {
              meta.mainProgram = "wasm-opt";
            }
            ''
              mkdir -p "$out/bin"
              ln -s ${binaryen}/bin/wasm-opt "$out/bin/wasm-opt"
            '';
        wasmComponents = final.callPackage ./nix/wasm-components.nix { };
        tsukuyomi = final.callPackage ./toolchain/package.nix {
          binaryen = final.wasm-opt;
          commandBinaryen = final.binaryen;
          inherit (final) wasmComponents wac-cli;
        };
      };

      packages = forAllSystems (
        pkgs:
        {
          rolldown = (jsFor pkgs).rolldownCli;
          vp = (jsFor pkgs).vp;
          cf = (jsFor pkgs).cf;
          seed = pkgs.tsukuyomi.seedWasm;
          bridges = pkgs.tsukuyomi.bridgeBundle;
          inherit (pkgs)
            tsukuyomi
            wasmComponents
            fsl
            fsl-testgen
            wasm-opt
            ael
            ;
          default = pkgs.buildEnv {
            name = "tsukuyomi-toolchain";
            paths = with pkgs; [
              tsukuyomi
              wasmtime
              fsl
              fsl-testgen
              wasm-opt
              ael
            ];
            postBuild = ''
              for tool in tky tkyx wasmtime wasm-opt fslc fslc-lsp fsl-testgen fsl-testgen-target-tky ael; do
                test -x "$out/bin/$tool"
              done
              "$out/bin/tky" --version
              test "$("$out/bin/wasm-opt" --version)" = "wasm-opt version 129"
              "$out/bin/fslc" --version
              "$out/bin/fsl-testgen" --version
              "$out/bin/ael" --version
            '';
            meta.mainProgram = "tky";
          };
        }
      );

      apps = forAllSystems (
        pkgs:
        (tasksFor pkgs).apps
        // rec {
          tky = {
            type = "app";
            program = "${pkgs.tsukuyomi}/bin/tky";
            meta.description = "Run the Tsukuyomi compiler and toolchain CLI";
          };
          tkyx = {
            type = "app";
            program = "${pkgs.tsukuyomi}/bin/tkyx";
            meta.description = "Run the Tsukuyomi single-file script runner";
          };
          default = tky;
        }
      );

      devShells = forAllSystems (pkgs: (tasksFor pkgs).shells);
    };
}
