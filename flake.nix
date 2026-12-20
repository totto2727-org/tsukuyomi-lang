{
  description = "Tsukuyomi (tky) self-hosted compiler, runtime bridges, and developer toolchain";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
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
      overlays.default = final: _prev: {
        tsukuyomi = final.callPackage ./package.nix { };
      };

      packages = forAllSystems (pkgs: {
        tsukuyomi = pkgs.tsukuyomi;
        default = pkgs.tsukuyomi;
      });

      apps = forAllSystems (pkgs: rec {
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
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.clang
            pkgs.rustc
            pkgs.cargo
            pkgs.wasmtime
            pkgs.binaryen
            pkgs.wasm-tools
            pkgs.go
            pkgs.nodejs
            pkgs.pnpm
          ];
        };
      });
    };
}
