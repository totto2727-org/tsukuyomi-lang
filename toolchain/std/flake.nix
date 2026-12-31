{
  description = "Tsukuyomi standard library optional native bridges and zero-import Wasm components";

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
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f (import nixpkgs { inherit system; })
        );
    in
    {
      legacyPackages = forAllSystems (
        pkgs:
        let
          hermeticLlvm = pkgs.callPackage ./nix/hermetic-llvm-noclang.nix { };
          bridges = pkgs.callPackage ./bridges.nix { inherit hermeticLlvm; };
          wasmComponents = pkgs.callPackage ./wasm-components.nix { };
        in
        {
          inherit hermeticLlvm bridges wasmComponents;
        }
      );

      packages = forAllSystems (
        pkgs:
        let
          hermeticLlvm = pkgs.callPackage ./nix/hermetic-llvm-noclang.nix { };
          bridges = pkgs.callPackage ./bridges.nix { inherit hermeticLlvm; };
          wasmComponents = pkgs.callPackage ./wasm-components.nix { };
        in
        {
          bridge-tls = bridges.tls;
          bridge-unkernel = bridges.unkernel;
          bridge-ui-offscreen = bridges.ui_offscreen;
          bridge-ui-layout = bridges.ui_layout;
          bridge-git = bridges.git;
          bridge-treesitter = bridges.treesitter;
          bridge-crypto = bridges.crypto;
          bridge-compress = bridges.compress;
          bridge-sqlite = bridges.sqlite;
          bridge-clipboard = bridges.clipboard;
          bridge-guest-sys = bridges.guest_sys;
          bridge-hot-reload = bridges.hot_reload;
          wasm-compress = wasmComponents.compress;
          wasm-image = wasmComponents.image;
          wasm-image-core = wasmComponents.image_core;
        }
      );
    };
}
