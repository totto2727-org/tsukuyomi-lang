{
  description = "Tsukuyomi (tky) self-hosted compiler, runtime bridges, and developer toolchain";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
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
        wasmComponents = final.callPackage ./nix/wasm-components.nix { };
        hermetic-llvm-noclang = final.callPackage ./nix/packages/hermetic-llvm-noclang.nix { };
        wasiCommandAdapter = final.callPackage ./nix/packages/wasi-preview1-adapter.nix { };
        tsukuyomi = final.callPackage ./toolchain/package.nix {
          hermeticLlvm = final.hermetic-llvm-noclang;
          inherit (final) wasmComponents wac-cli wasiCommandAdapter;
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
            hermetic-llvm-noclang
            wasmComponents
            wasiCommandAdapter
            fsl
            fsl-testgen
            ael
            ;
          default = pkgs.buildEnv {
            name = "tsukuyomi-toolchain";
            paths = with pkgs; [
              tsukuyomi
              hermetic-llvm-noclang
              wasmtime
              fsl
              fsl-testgen
              ael
            ];
            postBuild = ''
              for tool in tky tkyx wasmtime llvm-as opt llc llvm-ar ld.lld ld64.lld wasm-ld fslc fslc-lsp fsl-testgen fsl-testgen-target-tky ael; do
                test -x "$out/bin/$tool"
              done
              "$out/bin/tky" --version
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
