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

      packages = forAllSystems (
        pkgs:
        {
          bridges = pkgs.tsukuyomi.bridgeBundle;
          tsukuyomi = pkgs.tsukuyomi;
          default = pkgs.tsukuyomi;
        }
        // (import ./nix/examples.nix {
          inherit pkgs;
          tky = pkgs.tsukuyomi;
          bridges = pkgs.tsukuyomi.passthru.bridgeBundle;
        })
      );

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
        default =
          let
            bridges = pkgs.tsukuyomi.bridgeBundle;
          in
          pkgs.mkShell {
            TKY_IBEX_BRIDGE_DIR = "${bridges}";
            TKY_NATIVE_LIB_DIR = "${bridges}/lib";
            TKY_RT_INCLUDE_DIR = "${bridges}/include";
            TKY_RT_LIB_PATH = "${bridges}/lib/libtky_rt.a";
            TKY_WASMTIME_RUN_BIN = "${bridges}/bin/tky-wasmtime-run";
            TKY_OPENSSL = "${pkgs.lib.getBin pkgs.openssl}/bin/openssl";
            shellHook = ''
              export TKY_STD_DIR="$PWD/std" TKY_REPO_ROOT="$PWD"
            '';
            packages = [
              bridges
              pkgs.clang
              pkgs.libiconv
              pkgs.rustc
              pkgs.cargo
              pkgs.wasmtime
              pkgs.binaryen
              pkgs.wasm-tools
              pkgs.coreutils
              pkgs.gzip
              pkgs.zstd.bin
              pkgs.go
              pkgs.nodejs
              pkgs.pnpm
            ] ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.mold;
          };
      });
    };
}
