{
  lib,
  stdenv,
  rustPlatform,
  rustc,
  cargo,
  lld,
  wasm-tools,
  binaryen,
  coreutils,
}:
stdenv.mkDerivation {
  pname = "tsukuyomi-wasm-components";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ../toolchain;
    fileset = lib.fileset.unions [
      ../toolchain/wasm-components
      ../toolchain/crates/tky-offscreen-core
      ../toolchain/wit
    ];
  };

  cargoRoot = "wasm-components";
  cargoDeps = rustPlatform.importCargoLock {
    lockFile = ../toolchain/wasm-components/Cargo.lock;
  };

  nativeBuildInputs = [
    rustc
    cargo
    lld
    wasm-tools
    binaryen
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
      -p compress-component \
      -p image-component \
      -p image-core-wasm

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p "$out"
    target_dir="wasm-components/target/wasm32-unknown-unknown/release"

    for pair in "compress_component:compress" "image_component:image"; do
      crate="''${pair%%:*}"
      name="''${pair##*:}"
      core="$target_dir/$crate.wasm"
      opt_core="$TMPDIR/$name.opt.wasm"
      comp="$out/$name.component.wasm"

      wasm-opt -O3 \
        --enable-simd \
        --enable-bulk-memory \
        --enable-sign-ext \
        --enable-mutable-globals \
        --enable-nontrapping-float-to-int \
        "$core" -o "$opt_core"

      # Pure computation components: wrap directly with no WASI preview1 adapter.
      wasm-tools component new "$opt_core" -o "$comp"
      wasm-tools validate "$comp"
      wasm-tools component wit "$comp" > "$TMPDIR/$name.wit"
      if grep -Eq '^[[:space:]]*import ' "$TMPDIR/$name.wit"; then
        echo "ERROR: $name.component.wasm must have zero WIT imports" >&2
        cat "$TMPDIR/$name.wit" >&2
        exit 1
      fi
      wasm-tools print "$comp" > "$TMPDIR/$name.wat"
      if awk '/^  \(import "/ { print; bad=1 } END { exit bad }' "$TMPDIR/$name.wat"; then
        :
      else
        echo "ERROR: $name.component.wasm must have zero top-level component imports" >&2
        exit 1
      fi
    done

    # Zero-import linear-memory core submodule for wasm-jspi LayerOffscreen.
    core_in="$target_dir/image_core_wasm.wasm"
    core_out="$out/image.core.wasm"
    wasm-opt -O3 \
      --enable-simd \
      --enable-bulk-memory \
      --enable-sign-ext \
      --enable-mutable-globals \
      --enable-nontrapping-float-to-int \
      "$core_in" -o "$core_out"
    wasm-tools validate "$core_out"
    wasm-tools print "$core_out" > "$TMPDIR/image.core.wat"
    if grep -Eq '\(import ' "$TMPDIR/image.core.wat"; then
      echo "ERROR: image.core.wasm must have zero imports" >&2
      grep -n '\(import ' "$TMPDIR/image.core.wat" >&2
      exit 1
    fi
    for exp in memory alloc dealloc render_canvas_ops render_svg decode_image encode_image resize_image; do
      if ! grep -Fq "(export \"$exp\"" "$TMPDIR/image.core.wat"; then
        echo "ERROR: image.core.wasm missing required export $exp" >&2
        exit 1
      fi
    done

    (cd "$out" && sha256sum compress.component.wasm image.component.wasm image.core.wasm > manifest.sha256)

    runHook postInstall
  '';

  meta = {
    description = "Zero-import pure-Rust WebAssembly Components and core submodule for Tsukuyomi compression and offscreen image/SVG/CanvasOp processing";
    license = lib.licenses.mit;
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
  };
}
