{
  lib,
  stdenv,
  rustPlatform,
  rustc,
  cargo,
  lld,
  wasm-tools,
  coreutils,
  runCommand,
}:
let
  componentSrc = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./wasm-components
      ./bridges/tky-offscreen-core
      ./compress/compress.wit
      ./ui_media/image.wit
    ];
  };
  cargoDeps = rustPlatform.importCargoLock {
    lockFile = ./wasm-components/Cargo.lock;
  };
  buildComponent =
    {
      pname,
      cargoPkg,
      crateOut,
      outFile,
      isCore ? false,
    }:
    stdenv.mkDerivation {
      inherit pname cargoDeps;
      version = "0.1.0";
      src = componentSrc;
      cargoRoot = "wasm-components";
      nativeBuildInputs = [
        rustc
        cargo
        lld
        wasm-tools
        coreutils
        rustPlatform.cargoSetupHook
      ];
      dontConfigure = true;
      buildPhase = ''
        runHook preBuild
        export HOME="$TMPDIR"
        export CARGO_BUILD_JOBS="''${NIX_BUILD_CORES:-2}"
        export CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_LINKER="${lld}/bin/wasm-ld"
        export CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_RUSTFLAGS="-C target-feature=+simd128"
        cargo build \
          --manifest-path wasm-components/Cargo.toml \
          --offline \
          --frozen \
          --release \
          --target wasm32-unknown-unknown \
          -p ${cargoPkg}
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p "$out"
        target_dir="wasm-components/target/wasm32-unknown-unknown/release"
        ${
          if isCore then
            ''
              core_in="$target_dir/${crateOut}.wasm"
              core_out="$out/${outFile}"
              cp "$core_in" "$core_out"
              wasm-tools validate "$core_out"
              wasm-tools print "$core_out" > "$TMPDIR/image.core.wat"
              if grep -Eq '\(import ' "$TMPDIR/image.core.wat"; then
                echo "ERROR: ${outFile} must have zero imports" >&2
                grep -n '\(import ' "$TMPDIR/image.core.wat" >&2
                exit 1
              fi
              for exp in memory alloc dealloc render_canvas_ops render_svg decode_image encode_image resize_image; do
                if ! grep -Fq "(export \"$exp\"" "$TMPDIR/image.core.wat"; then
                  echo "ERROR: ${outFile} missing required export $exp" >&2
                  exit 1
                fi
              done
            ''
          else
            ''
              core="$target_dir/${crateOut}.wasm"
              comp="$out/${outFile}"
              wasm-tools component new "$core" -o "$comp"
              wasm-tools validate "$comp"
              wasm-tools component wit "$comp" > "$TMPDIR/out.wit"
              if grep -Eq '^[[:space:]]*import ' "$TMPDIR/out.wit"; then
                echo "ERROR: ${outFile} must have zero WIT imports" >&2
                cat "$TMPDIR/out.wit" >&2
                exit 1
              fi
              wasm-tools print "$comp" > "$TMPDIR/out.wat"
              if awk '/^  \(import "/ { print; bad=1 } END { exit bad }' "$TMPDIR/out.wat"; then
                :
              else
                echo "ERROR: ${outFile} must have zero top-level component imports" >&2
                exit 1
              fi
            ''
        }
        (cd "$out" && sha256sum ${outFile} > manifest.sha256)
        runHook postInstall
      '';
      meta = {
        description = "Zero-import pure-Rust WebAssembly provider (${outFile}) for Tsukuyomi std";
        license = lib.licenses.mit;
        platforms = [
          "aarch64-darwin"
          "aarch64-linux"
          "x86_64-linux"
        ];
      };
    };
  compress = buildComponent {
    pname = "tsukuyomi-wasm-compress";
    cargoPkg = "compress-component";
    crateOut = "compress_component";
    outFile = "compress.component.wasm";
  };
  image = buildComponent {
    pname = "tsukuyomi-wasm-image";
    cargoPkg = "image-component";
    crateOut = "image_component";
    outFile = "image.component.wasm";
  };
  image_core = buildComponent {
    pname = "tsukuyomi-wasm-image-core";
    cargoPkg = "image-core-wasm";
    crateOut = "image_core_wasm";
    outFile = "image.core.wasm";
    isCore = true;
  };
  all = runCommand "tsukuyomi-wasm-components-all" { } ''
    mkdir -p "$out"
    cp "${compress}/compress.component.wasm" "$out/"
    cp "${image}/image.component.wasm" "$out/"
    cp "${image_core}/image.core.wasm" "$out/"
    (cd "$out" && sha256sum compress.component.wasm image.component.wasm image.core.wasm > manifest.sha256)
  '';
in
{
  inherit
    compress
    image
    image_core
    all
    ;
}
